import Foundation
import Network

/// Nearby delivery for shortMessage game messages.
///
/// Each copy of Battleship Radar advertises a Bonjour service "_bsradar._tcp" named
/// "bsr-<first 16 hex of its shortMessage id>", and browses for the same service.
/// When another copy is found on the local network, the two open a TCP connection and
/// exchange their shortMessage ids. A game message to a peer connected this way goes
/// straight over that connection and is acknowledged, so it does not wait for the relay.
/// If the peer is not nearby, or the local send is not acknowledged quickly, the caller
/// falls back to the normal shortMessage relay send, unchanged.
///
/// Local frames are length-prefixed JSON. Each message carries a random id so a message
/// that arrives locally and later again through the relay is delivered to the game once.
final class NearbyLink {
    static let serviceType = "_bsradar._tcp"

    private let queue = DispatchQueue(label: "battleship.nearby")
    private var myID = ""
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var started = false
    private var listenerRetryPending = false
    private var browserRetryPending = false
    /// Bonjour services seen in the latest browse results.
    private var advertised: Set<String> = []
    private var advertisedEndpoints: [String: NWEndpoint] = [:]

    private final class Peer {
        let conn: NWConnection
        var id: String?
        var buffer = Data()
        /// Bonjour service name this connection came from, when known.
        var serviceName: String?
        /// When the connection first went to waiting (no network path), or nil.
        var waitingSince: Date?
        init(_ c: NWConnection) { conn = c }
    }
    private var peers: [ObjectIdentifier: Peer] = [:]
    /// shortMessage id -> peer with a finished hello.
    private var byID: [String: Peer] = [:]
    private var pendingAcks: [String: (Bool) -> Void] = [:]
    private var seenOrder: [String] = []
    private var seen: Set<String> = []
    private var onMessage: ((String, String, String) -> Void)?
    private let lock = NSLock()
    private var _nearbyIDs: Set<String> = []
    private var lines: [String] = []

    /// shortMessage ids of peers currently connected over the local network.
    var nearbyIDs: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return _nearbyIDs
    }

    /// Recent nearby events, for the startup log.
    var log: [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }

    private func note(_ s: String) {
        lock.lock()
        lines.append(s)
        if lines.count > 20 { lines.removeFirst(lines.count - 20) }
        lock.unlock()
    }

    private func refreshNearby() {
        lock.lock()
        _nearbyIDs = Set(byID.keys)
        lock.unlock()
    }

    static func isID(_ s: String) -> Bool {
        s.count == 32 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private var serviceName: String { "bsr-" + String(myID.prefix(16)) }

    func start(myID: String, onMessage: @escaping (_ senderID: String, _ senderName: String, _ text: String) -> Void) {
        let me = myID.lowercased()
        guard NearbyLink.isID(me) else { return }
        queue.async {
            guard !self.started else { return }
            self.started = true
            self.myID = me
            self.onMessage = onMessage
            self.startListener()
            self.startBrowser()
        }
    }

    private func startListener() {
        do {
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let l = try NWListener(using: params)
            l.service = NWListener.Service(name: serviceName, type: NearbyLink.serviceType,
                                           txtRecord: NWTXTRecord(["id": myID]))
            l.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                self.attach(conn)
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, self.listener === l else { return }
                switch state {
                case .failed(let e):
                    self.note("Nearby: listener failed (\(e)). Relay still used; trying Bonjour again in 3 s.")
                    self.retryListener()
                case .waiting(let e):
                    self.note("Nearby: listener waiting (\(e)). Relay still used.")
                default:
                    break
                }
            }
            l.start(queue: queue)
            listener = l
            note("Nearby: looking for other Battleship Radar computers with Bonjour.")
        } catch {
            note("Nearby: could not listen (\(error)). Relay still used.")
        }
    }

    private func startBrowser() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: NearbyLink.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self, weak b] results, changes in
            guard let self, let b, self.browser === b else { return }
            var names: Set<String> = []
            for r in results {
                if case let .service(n, _, _, _) = r.endpoint {
                    names.insert(n)
                    self.advertisedEndpoints[n] = r.endpoint
                }
            }
            self.advertised = names
            // A friend's Bonjour advertisement went away: drop the nearby connection now, so
            // messages go through the shortMessage relay straight away instead of waiting for
            // the dead local connection to time out.
            for change in changes {
                guard case let .removed(result) = change,
                      case let .service(name, _, _, _) = result.endpoint else { continue }
                if results.contains(where: { r in
                    if case let .service(n, _, _, _) = r.endpoint { return n == name }
                    return false
                }) { continue }
                for peer in Array(self.peers.values) where peer.serviceName == name
                    || (peer.serviceName == nil && peer.id.map { "bsr-" + String($0.prefix(16)) } == name) {
                    if let id = peer.id { self.note("Nearby: Bonjour lost \(id.prefix(8)). Messages go through the relay.") }
                    self.drop(peer)
                }
            }
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint else { continue }
                guard name.hasPrefix("bsr-"), name != self.serviceName else { continue }
                // Only the lower name opens the connection, so the pair gets one connection.
                guard self.serviceName < name else { continue }
                let already = self.peers.values.contains { p in
                    if case let .service(n, _, _, _) = p.conn.endpoint { return n == name }
                    return false
                }
                if already { continue }
                self.attach(NWConnection(to: r.endpoint, using: params))
            }
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self, let b, self.browser === b else { return }
            switch state {
            case .failed(let e):
                self.note("Nearby: Bonjour browse failed (\(e)). Relay still used; trying Bonjour again in 3 s.")
                self.retryBrowser()
            case .waiting(let e):
                self.note("Nearby: Bonjour browse waiting (\(e)). Relay still used.")
            default:
                break
            }
        }
        b.start(queue: queue)
        browser = b
    }

    /// Bonjour can fail or stop (for example local network permission or a network change).
    /// Start it again instead of staying without nearby delivery until the app restarts.
    private func retryListener() {
        guard !listenerRetryPending else { return }
        listenerRetryPending = true
        listener?.cancel()
        listener = nil
        queue.asyncAfter(deadline: .now() + 3) {
            self.listenerRetryPending = false
            guard self.started else { return }
            self.startListener()
        }
    }

    private func retryBrowser() {
        guard !browserRetryPending else { return }
        browserRetryPending = true
        browser?.cancel()
        browser = nil
        queue.asyncAfter(deadline: .now() + 3) {
            self.browserRetryPending = false
            guard self.started else { return }
            self.startBrowser()
        }
    }

    private func attach(_ conn: NWConnection) {
        let peer = Peer(conn)
        if case let .service(name, _, _, _) = conn.endpoint { peer.serviceName = name }
        peers[ObjectIdentifier(peer)] = peer
        conn.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .ready:
                peer.waitingSince = nil
                self.sendFrame(peer, ["t": "hello", "id": self.myID])
                self.receive(peer)
            case .failed, .cancelled:
                self.drop(peer)
            case .waiting(let e):
                // No network path. It can be brief, so give it 3 s; if still waiting, drop it so
                // messages go through the relay, and connect again if the friend is still advertised.
                if peer.waitingSince == nil { peer.waitingSince = Date() }
                self.queue.asyncAfter(deadline: .now() + 3) { [weak self, weak peer] in
                    guard let self, let peer, self.peers[ObjectIdentifier(peer)] != nil,
                          case .waiting = peer.conn.state else { return }
                    self.note("Nearby: local connection lost (\(e)). Messages go through the relay.")
                    let name = peer.serviceName
                    self.drop(peer)
                    if let name, name != self.serviceName, self.serviceName < name,
                       self.advertised.contains(name), self.started {
                        self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                            guard let self, self.started, self.advertised.contains(name) else { return }
                            let already = self.peers.values.contains { p in
                                if case let .service(n, _, _, _) = p.conn.endpoint { return n == name }
                                return false
                            }
                            if !already, let ep = self.advertisedEndpoints[name] {
                                self.attach(NWConnection(to: ep, using: NWParameters.tcp))
                            }
                        }
                    }
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
        // Do not keep a half-open local connection forever if it never becomes ready.
        self.queue.asyncAfter(deadline: .now() + 10) { [weak self, weak peer] in
            guard let self, let peer, self.peers[ObjectIdentifier(peer)] != nil, peer.id == nil else { return }
            if peer.conn.state != .ready { self.drop(peer) }
        }
    }

    private var reconnectPending: Set<String> = []

    /// A nearby connection ended while the friend's Bonjour advertisement is still there
    /// (for example the local path failed for a moment). Messages go through the relay in the
    /// meantime; the side that opens connections tries the local connection again, so nearby
    /// delivery comes back without waiting for the advertisement to disappear and return.
    private func reconnectIfAdvertised(_ peer: Peer) {
        guard started else { return }
        let name = peer.serviceName ?? peer.id.map { "bsr-" + String($0.prefix(16)) }
        guard let name, name != serviceName, serviceName < name, advertised.contains(name),
              !reconnectPending.contains(name) else { return }
        reconnectPending.insert(name)
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.reconnectPending.remove(name)
            guard self.started, self.advertised.contains(name) else { return }
            let already = self.peers.values.contains { p in
                if case let .service(n, _, _, _) = p.conn.endpoint { return n == name }
                return p.serviceName == name || p.id.map { "bsr-" + String($0.prefix(16)) } == name
            }
            if !already, let ep = self.advertisedEndpoints[name] {
                self.note("Nearby: trying the local connection to \(name.dropFirst(4).prefix(8)) again.")
                self.attach(NWConnection(to: ep, using: NWParameters.tcp))
            }
        }
    }

    private func drop(_ peer: Peer) {
        let key = ObjectIdentifier(peer)
        guard peers[key] != nil else { return }
        peers[key] = nil
        reconnectIfAdvertised(peer)
        if let id = peer.id, byID[id] === peer {
            byID[id] = nil
            note("Nearby: \(id.prefix(8)) left the local network. Messages go through the relay.")
        }
        peer.conn.cancel()
        refreshNearby()
    }

    private func receive(_ peer: Peer) {
        peer.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak peer] data, _, done, error in
            guard let self, let peer else { return }
            if let data { peer.buffer.append(data) }
            while peer.buffer.count >= 4 {
                let len = peer.buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                if len <= 0 || len > 1_000_000 { self.drop(peer); return }
                if peer.buffer.count < 4 + len { break }
                let body = peer.buffer.subdata(in: 4..<(4 + len))
                peer.buffer.removeSubrange(0..<(4 + len))
                if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
                    self.handle(peer, obj)
                }
            }
            if done || error != nil { self.drop(peer); return }
            self.receive(peer)
        }
    }

    private func handle(_ peer: Peer, _ obj: [String: Any]) {
        let t = obj["t"] as? String ?? ""
        switch t {
        case "hello":
            guard let id = (obj["id"] as? String)?.lowercased(), NearbyLink.isID(id), id != myID else {
                drop(peer); return
            }
            peer.id = id
            if let old = byID[id], old !== peer { old.conn.cancel() }
            byID[id] = peer
            refreshNearby()
            note("Nearby: found \(id.prefix(8)) on the local network. Game messages go directly.")
        case "msg":
            // Only accept messages from the id this connection announced.
            guard let peerID = peer.id, let from = (obj["from"] as? String)?.lowercased(), from == peerID,
                  let mid = obj["mid"] as? String, let text = obj["text"] as? String else { return }
            sendFrame(peer, ["t": "ack", "mid": mid])
            if seen.contains(mid) { return }
            remember(mid)
            onMessage?(from, "Battleship Radar", text)
        case "ack":
            guard let mid = obj["mid"] as? String, let done = pendingAcks.removeValue(forKey: mid) else { return }
            done(true)
        default:
            break
        }
    }

    /// Records a message id as delivered. Returns true if it was already delivered
    /// (for example it came over the local network and now arrives again from the relay).
    func isDuplicate(_ mid: String) -> Bool {
        queue.sync {
            if seen.contains(mid) { return true }
            remember(mid)
            return false
        }
    }

    private func remember(_ mid: String) {
        seen.insert(mid)
        seenOrder.append(mid)
        if seenOrder.count > 500 {
            let old = seenOrder.removeFirst()
            seen.remove(old)
        }
    }

    private func sendFrame(_ peer: Peer, _ obj: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var len = UInt32(body.count).bigEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(body)
        peer.conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// Sends text to a nearby peer and waits for its acknowledgement (at most timeout seconds).
    /// completion(delivered, mid). delivered == false with an empty mid: peer not nearby.
    /// delivered == false with a mid: sent locally but not acknowledged; the caller should
    /// send through the relay wrapped with that mid so a late local copy is not applied twice.
    func send(to id: String, text: String, timeout: TimeInterval = 1.5,
              completion: @escaping (_ delivered: Bool, _ mid: String) -> Void) {
        let target = id.lowercased()
        queue.async {
            guard let peer = self.byID[target] else {
                completion(false, "")
                return
            }
            let mid = "lan-" + UUID().uuidString.lowercased()
            var finished = false
            self.pendingAcks[mid] = { ok in
                guard !finished else { return }
                finished = true
                completion(ok, mid)
            }
            self.sendFrame(peer, ["t": "msg", "from": self.myID, "mid": mid, "text": text])
            self.queue.asyncAfter(deadline: .now() + timeout) {
                guard !finished else { return }
                finished = true
                self.pendingAcks[mid] = nil
                completion(false, mid)
            }
        }
    }
}

/// Marks a relay message so a copy that also went over the local network can be recognised.
/// Format: "BSN1 <mid> <original text>". Only sent to a peer that was seen nearby, which
/// therefore runs a build that understands it.
enum NearbyEnvelope {
    static let prefix = "BSN1 "

    static func wrap(_ text: String, mid: String) -> String { prefix + mid + " " + text }

    static func unwrap(_ text: String) -> (mid: String?, text: String) {
        guard text.hasPrefix(prefix) else { return (nil, text) }
        let rest = text.dropFirst(prefix.count)
        guard let space = rest.firstIndex(of: " ") else { return (nil, text) }
        return (String(rest[..<space]), String(rest[rest.index(after: space)...]))
    }
}
