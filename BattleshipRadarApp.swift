import SwiftUI
import AVFoundation
import AppKit
import Vision
import ImageIO
import UniformTypeIdentifiers

/// Debug log for game messages and decisions, written to
/// ~/Library/Application Support/BattleshipRadar/debug.log. When the file passes
/// 1 MB it is moved to debug.log.1 (replacing the previous one), so it stays bounded.
/// Game text, flags, turns and ship state are logged; keys and secrets are not.
enum DebugLog {
    private static let queue = DispatchQueue(label: "BattleshipRadar.DebugLog")
    private static let maxBytes: UInt64 = 1_000_000
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone.current
        return f
    }()
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BattleshipRadar", isDirectory: true)
    }
    static func log(_ message: String) {
        let stamp = formatter.string(from: Date())
        let line = "\(stamp) \(message)\n"
        queue.async {
            let fm = FileManager.default
            let dir = directory
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("debug.log")
            if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? UInt64, size > maxBytes {
                let old = dir.appendingPathComponent("debug.log.1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            guard let data = line.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}



enum GameSound: String {
    case rocket, cannon, explosion, splash
}

final class SoundPlayer {
    static let shared = SoundPlayer()
    private var players: [AVAudioPlayer] = []

    func play(_ sound: GameSound, after delay: TimeInterval = 0) {
        let start = { [weak self] in
            guard let self else { return }
            guard let url = Bundle.main.url(forResource: sound.rawValue, withExtension: "wav") else { return }
            guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
            player.prepareToPlay()
            player.play()
            self.players.append(player)
            self.players.removeAll { !$0.isPlaying && $0 !== player }
        }
        if delay <= 0 {
            start()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: start)
        }
    }

    func impact(hit: Bool, after delay: TimeInterval) {
        play(hit ? .explosion : .splash, after: delay)
    }
}

/// Very quiet, short reminder tone for "Your turn": an 880 Hz sine, about 0.12 s,
/// generated in memory so none of the provided game sounds are changed or replaced.
final class TurnBeep {
    static let shared = TurnBeep()
    private var player: AVAudioPlayer?

    func play() {
        if player == nil {
            player = try? AVAudioPlayer(data: TurnBeep.wav())
            player?.volume = 0.18
            player?.prepareToPlay()
        }
        guard let player else { return }
        player.currentTime = 0
        player.play()
    }

    private static func wav() -> Data {
        let rate = 22050
        let count = Int(Double(rate) * 0.12)
        var pcm = Data()
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            // Fade in and out so the tone starts and ends without a click.
            let fade = min(1.0, Double(min(i, count - i)) / (Double(rate) * 0.015))
            let v = sin(2 * Double.pi * 880 * t) * fade * 0.6
            var sample = Int16(v * Double(Int16.max)).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        var d = Data()
        func str(_ s: String) { d.append(s.data(using: .ascii)!) }
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        str("RIFF"); u32(UInt32(36 + pcm.count)); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        str("data"); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }
}

enum Mark: String, Codable {
    case hit, miss
}

enum PlaceMode: String, CaseIterable, Identifiable {
    case hit = "Hit"
    case miss = "Miss"
    case clear = "Clear"
    var id: String { rawValue }
}

enum BoardSide: String, CaseIterable, Identifiable {
    case mine = "My view"
    case theirs = "Their view"
    var id: String { rawValue }
}

enum ShipKind: String, CaseIterable, Identifiable, Codable {
    case carrier, battleship, cruiser, submarine, destroyer
    var id: String { rawValue }
    var title: String {
        switch self {
        case .carrier: return "Carrier"
        case .battleship: return "Battleship"
        case .cruiser: return "Cruiser"
        case .submarine: return "Submarine"
        case .destroyer: return "Destroyer"
        }
    }
    var length: Int {
        switch self {
        case .carrier: return 5
        case .battleship: return 4
        case .cruiser, .submarine: return 3
        case .destroyer: return 2
        }
    }
    var imageName: String { "ship_\(rawValue)" }
}

struct PlacedShip: Codable, Identifiable {
    var kind: ShipKind
    var row: Int
    var col: Int
    var horizontal: Bool
    var id: String { kind.rawValue }

    var cells: [(row: Int, col: Int)] {
        (0..<kind.length).map { i in
            horizontal ? (row, col + i) : (row + i, col)
        }
    }
}

enum EnemyShipState: String, Codable {
    case unknown = "Not hit yet"
    case hit = "Hit"
    case sunk = "Sunk"
}

final class GameModel: ObservableObject {
    @Published var view: BoardSide = .mine
    /// Shots on my own board (their shots at me). Kept separate from their waters.
    @Published var myMarks: [String: Mark] = [:]
    /// My shots on their waters: the red fire (hit) and blue water (miss) icons.
    @Published var theirMarks: [String: Mark] = [:]
    @Published var mode: PlaceMode = .hit
    @Published var ships: [PlacedShip] = []
    @Published var selectedShip: ShipKind? = .carrier
    @Published var horizontal = true
    /// Set by the Start button. Once started, ships cannot be moved or rotated.
    @Published var gameStarted = false
    /// Account id (md5) of the player whose turn it is. nil until the game and opponent are known.
    @Published var turnID: String? = nil
    /// Friend-game coin toss. Nil until the toss is known. The lower account id tosses.
    @Published var coinFirstID: String? = nil
    /// Cell name (e.g. "C4") of our most recent outgoing SHOT awaiting a HIT/MISS reply.
    @Published var pendingShotCell: String? = nil
    /// Shot clicked when it was not my turn. Fired automatically when my turn arrives.
    @Published var queuedShotCell: String? = nil
    /// Friend game: cells of my shots that got a result, and cells of the friend's shots I answered.
    /// Only real shots. Cells filled in by a SUNK report are not counted, so the turn can be worked out from these.
    var shotsFiredCells: [String] = []
    var shotsReceivedCells: [String] = []
    @Published var enemyShips: [String: EnemyShipState] = [:]
    @Published var status = "My view: pick a ship on the left, then click a square to place it."
    @Published var linkStatus = "shortMessage starting…"
    @Published var startupLog = ["Waiting to start shortMessage."]
    /// True once shortMessage has loaded this computer's identity. A later relay error does not
    /// turn this off, so the "Starting shortMessage" overlay does not come back over the game.
    @Published var shortMessageStarted = false
    var shortMessageReady: Bool { shortMessageStarted }
    private var lastLoggedRelayProblem: String? = nil
    @Published var contacts: [(md5: String, name: String)] = []
    /// This player's own name, sent to friends so they know who they are playing against.
    @Published var myName: String = UserDefaults.standard.string(forKey: "myPlayerName") ?? ""
    /// Names friends told us about themselves, by account id (learned from NAME messages).
    @Published var friendNames: [String: String] = (UserDefaults.standard.dictionary(forKey: "friendNames") as? [String: String]) ?? [:]
    /// Names this player gave friends on this computer, by account id. These win over the name a friend sent.
    @Published var friendNicknames: [String: String] = (UserDefaults.standard.dictionary(forKey: "friendNicknames") as? [String: String]) ?? [:]
    /// Text in the "Friend's name" field.
    @Published var friendNameDraft = ""
    @Published var opponentMD5: String? = UserDefaults.standard.string(forKey: "opponentMD5")

    /// Friend chat: messages typed here and received from the friend, oldest first. Saved in board.json.
    struct ChatLine: Identifiable, Equatable, Codable {
        let id: String
        let mine: Bool
        let who: String
        let text: String
    }
    @Published var chatLines: [ChatLine] = []
    @Published var chatNote = ""
    private var seenChatTokens: Set<String> = []
    private var chatFriend: String?
    /// One-person play against the built-in CLI Opponent login. Shots stay inside the app.
    @Published var soloPlay = false
    @Published var showNewGameWizard = false
    /// 0 chooses computer or friend. 1 shows the friend QR PNG.
    @Published var newGameWizardStep = 0
    /// Image imported from a friend during the new-game wizard.
    @Published var friendQRImage: NSImage?
    /// Friend chosen in the new-game wizard; waiting for the friend's CONNECT message
    /// or for this app to import the friend's QR.
    @Published var awaitingFriendConnection = false
    /// A friend is connected and ships are being set up. Play starts only when both are ready.
    @Published var friendSetup = false
    /// This player pressed "Ships ready". Ships are locked from then on.
    @Published var myShipsReady = false
    /// The friend sent READY (or fired, which means they are ready).
    @Published var theirShipsReady = false
    /// Ships can no longer be moved or rotated.
    var shipsLocked: Bool { gameStarted || myShipsReady }
    /// The computer opponent's hidden fleet. Not drawn until a ship is sunk.
    var computerShips: [PlacedShip] = []
    static let builtInOpponentMD5 = "fdbe74c7fd0fe3e21fe4db9411055b72"
    @Published var qrStatus = ""
    @Published var ownQR: NSImage?
    @Published var showOwnQR = false
    let link = ShortMessageLink()
    /// Bonjour/local-network delivery, used in addition to the shortMessage relay.
    let nearby = NearbyLink()
    private var nearbyStarted = false

    /// Optional transport hook for automated tests. Nil in normal app runs.
    var outgoingTextHook: ((_ to: String, _ text: String, _ completion: @escaping (Bool, String) -> Void) -> Void)? = nil

    /// Sends a game message. If the other computer was found nearby with Bonjour, the
    /// message goes directly over the local network; otherwise (or if the local send is
    /// not acknowledged) it goes through the shortMessage relay as before.
    func sendGameText(to md5: String, text: String, completion: @escaping (Bool, String) -> Void) {
        DebugLog.log("OUT to=\(md5.prefix(8)) text=\(text) | \(debugState())")
        if let hook = outgoingTextHook {
            hook(md5, text, completion)
            return
        }
        nearby.send(to: md5, text: text) { [weak self] delivered, mid in
            guard let self else { return }
            if delivered {
                DispatchQueue.main.async { completion(true, "nearby") }
                return
            }
            let relayText = mid.isEmpty ? text : NearbyEnvelope.wrap(text, mid: mid)
            self.link.sendText(to: md5, text: relayText, completion: completion)
        }
    }

    // MARK: numbered packets (protocol 3+)

    struct SavedPacket: Codable, Equatable {
        var seq: Int
        var text: String
    }

    /// Outbound numbered packet stream for the current friend.
    var packetOutPeerID: String? = nil
    var packetOutEpoch: UInt64 = 0
    var packetOutSeq: Int = 0
    var packetSent: [Int: String] = [:]
    /// Inbound numbered packet stream from the current friend.
    var packetInPeerID: String? = nil
    var packetInEpoch: UInt64 = 0
    var packetInNextSeq: Int = 1
    var packetInBuffer: [Int: String] = [:]

    private var sentShipReports: Set<String> = []
    private var sentReliableHandshakes: Set<String> = []
    private var lastReliableNameSent: (peer: String, name: String)? = nil
    private var lastPacketSyncSent = Date.distantPast
    private var lastPacketReqSent = Date.distantPast
    private var lastPacketReqKey = ""
    private var resumedAfterIdentity = false

    func nextPacketEpoch() -> UInt64 {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        return max(packetOutEpoch + 1, now)
    }

    /// True once we know this friend understands numbered packets (protocol 3+).
    func peerSupportsPackets(_ md5: String) -> Bool {
        (friendProtoVersions[md5.lowercased()] ?? 0) >= 3
    }

    /// Numbers a stateful friend-game message, saves it for retransmission on REQ,
    /// and sends it wrapped in PKT when the friend supports protocol 3+ (or plain for older builds).
    func sendReliableGameText(to md5: String, text: String, completion: @escaping (Bool, String) -> Void) {
        let target = md5.lowercased()
        guard target != GameModel.builtInOpponentMD5,
              let gid = GameModel.gameID(myID: link.identity, opponentID: target) else {
            sendGameText(to: md5, text: text, completion: completion)
            return
        }
        if packetOutPeerID != target || packetOutEpoch == 0 {
            packetOutPeerID = target
            packetOutEpoch = nextPacketEpoch()
            packetOutSeq = 0
            packetSent = [:]
        }
        packetOutSeq += 1
        let seq = packetOutSeq
        packetSent[seq] = text
        if packetSent.count > 1000 {
            let overflow = packetSent.count - 1000
            for oldKey in packetSent.keys.sorted().prefix(overflow) {
                packetSent.removeValue(forKey: oldKey)
            }
        }
        save()
        if peerSupportsPackets(target) {
            let wire = GameModel.outgoingPacket(gameID: gid, epoch: packetOutEpoch, seq: seq, payload: text)
            sendGameText(to: target, text: wire, completion: completion)
        } else {
            sendGameText(to: target, text: text, completion: completion)
        }
    }

    func sendPacketSync(to md5: String, force: Bool = false) {
        let target = md5.lowercased()
        guard peerSupportsPackets(target),
              packetOutPeerID == target, packetOutEpoch > 0, packetOutSeq > 0,
              let gid = GameModel.gameID(myID: link.identity, opponentID: target) else { return }
        if !force, Date().timeIntervalSince(lastPacketSyncSent) < 4.0 { return }
        lastPacketSyncSent = Date()
        let wire = GameModel.outgoingPacketSync(gameID: gid, epoch: packetOutEpoch, lastSeq: packetOutSeq)
        sendGameText(to: target, text: wire) { _, _ in }
    }

    func requestMissingPackets(from md5: String, epoch: UInt64, upTo targetSeq: Int, force: Bool = false) {
        let target = md5.lowercased()
        guard targetSeq >= packetInNextSeq,
              let gid = GameModel.gameID(myID: link.identity, opponentID: target) else { return }
        let missing = (packetInNextSeq...targetSeq).filter { packetInBuffer[$0] == nil }
        guard !missing.isEmpty else { return }
        let batch = Array(missing.prefix(20))
        let reqKey = "\(target):\(epoch):\(batch.map(String.init).joined(separator: ","))"
        if !force, reqKey == lastPacketReqKey, Date().timeIntervalSince(lastPacketReqSent) < 1.5 { return }
        lastPacketReqKey = reqKey
        lastPacketReqSent = Date()
        DebugLog.log("PKT gap from=\(target.prefix(8)) epoch=\(epoch) missing=\(batch.map(String.init).joined(separator: ","))")
        let wire = GameModel.outgoingPacketRequest(gameID: gid, epoch: epoch, seqs: batch)
        sendGameText(to: target, text: wire) { _, _ in }
    }

    /// Starts Bonjour once shortMessage has loaded this computer's id.
    func startNearbyIfReady() {
        guard !nearbyStarted, !link.identity.isEmpty else { return }
        nearbyStarted = true
        nearby.start(myID: link.identity) { [weak self] senderID, sender, text in
            DispatchQueue.main.async {
                self?.applyMessage(senderID: senderID, sender: sender, text: text)
            }
        }
    }

    private var saveURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BattleshipRadar/board.json")
    }

    struct Saved: Codable {
        var ships: [PlacedShip]
        var myMarks: [String: Mark]
        var theirMarks: [String: Mark]
        var enemyShips: [String: EnemyShipState]
        var gameStarted: Bool?
        var turnID: String?
        var pendingShotCell: String?
        var queuedShotCell: String?
        var lastAnswerSent: String?
        var opponentMD5: String?
        var soloPlay: Bool?
        var computerShips: [PlacedShip]?
        var awaitingFriendConnection: Bool?
        var friendSetup: Bool?
        var myShipsReady: Bool?
        var theirShipsReady: Bool?
        var friendWizardOpen: Bool?
        var coinFirstID: String?
        /// Friend game: opponent ships the friend told us were sunk, so they can be drawn.
        var knownEnemyShips: [PlacedShip]?
        var shotsFiredCells: [String]?
        var shotsReceivedCells: [String]?
        var chatLines: [ChatLine]?
        var seenChatTokens: [String]?
        var chatFriend: String?
        var friendProtoVersions: [String: Int]?
        var sentShipReports: [String]?
        var packetOutPeerID: String?
        var packetOutEpoch: UInt64?
        var packetOutSeq: Int?
        var packetSent: [SavedPacket]?
        var packetInPeerID: String?
        var packetInEpoch: UInt64?
        var packetInNextSeq: Int?
        var packetInBuffer: [SavedPacket]?
    }

    init() {
        if let data = try? Data(contentsOf: saveURL),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            ships = saved.ships
            myMarks = saved.myMarks
            theirMarks = saved.theirMarks
            enemyShips = saved.enemyShips
            gameStarted = saved.gameStarted ?? false
            turnID = saved.turnID
            coinFirstID = saved.coinFirstID
            pendingShotCell = saved.pendingShotCell
            queuedShotCell = saved.queuedShotCell
            lastAnswerSent = saved.lastAnswerSent
            if let savedOpp = saved.opponentMD5, !savedOpp.isEmpty {
                opponentMD5 = savedOpp
            }
            soloPlay = saved.soloPlay ?? false
            computerShips = saved.computerShips ?? []
            knownEnemyShips = saved.knownEnemyShips ?? []
            if let lines = saved.chatLines { chatLines = lines }
            if let tokens = saved.seenChatTokens { seenChatTokens = Set(tokens) }
            if let cf = saved.chatFriend { chatFriend = cf }
            if let protos = saved.friendProtoVersions { friendProtoVersions = protos }
            if let reports = saved.sentShipReports { sentShipReports = Set(reports) }
            packetOutPeerID = saved.packetOutPeerID
            packetOutEpoch = saved.packetOutEpoch ?? 0
            packetOutSeq = saved.packetOutSeq ?? 0
            if let sent = saved.packetSent {
                packetSent = Dictionary(uniqueKeysWithValues: sent.map { ($0.seq, $0.text) })
            }
            packetInPeerID = saved.packetInPeerID
            packetInEpoch = saved.packetInEpoch ?? 0
            packetInNextSeq = max(1, saved.packetInNextSeq ?? 1)
            if let buf = saved.packetInBuffer {
                packetInBuffer = Dictionary(uniqueKeysWithValues: buf.map { ($0.seq, $0.text) })
            }
            if let fired = saved.shotsFiredCells, let received = saved.shotsReceivedCells {
                shotsFiredCells = fired
                shotsReceivedCells = received
            } else {
                // Saved by an older build: take the marked cells, but not cells of a reported sunk ship that I never fired at
                // myself. Those were filled in by the report. A sunk ship was hit on every cell, so this only drops extras
                // when the marks cannot tell; keep every marked cell that is not part of a reported sunk ship, plus the
                // sunk cells, because a sunk ship was hit by real shots.
                shotsFiredCells = Array(theirMarks.keys)
                shotsReceivedCells = Array(myMarks.keys)
            }
            if let awaiting = saved.awaitingFriendConnection {
                awaitingFriendConnection = awaiting
                friendSetup = saved.friendSetup ?? false
                myShipsReady = saved.myShipsReady ?? false
                theirShipsReady = saved.theirShipsReady ?? false
                if saved.friendWizardOpen ?? false {
                    newGameWizardStep = 1
                    showNewGameWizard = true
                }
            } else if !(saved.soloPlay ?? false) && !(saved.gameStarted ?? false) {
                // Saved by an older build during a friend new game that had not started:
                // keep waiting for the friend, with the friend step of the wizard open.
                awaitingFriendConnection = true
                newGameWizardStep = 1
                showNewGameWizard = true
            }
            if awaitingFriendConnection {
                status = "Waiting for your friend. Export your QR PNG, or import the image your friend sent."
            } else if friendSetup && !gameStarted {
                status = friendSetupStatus
                if myShipsReady { view = .theirs }
            } else if gameStarted {
                if let end = endMessage {
                    status = end
                } else if let pending = pendingShotCell {
                    status = "Waiting for result of \(pending)…"
                } else {
                    status = "Resuming game…"
                }
            }
        }
        selectedShip = ShipKind.allCases.first { k in !ships.contains { $0.kind == k } }
    }

    /// Refreshes view/status and kicks off protocol + packet sync once our identity is known after restart.
    func resumeRestoredGameIfNeeded() {
        guard !resumedAfterIdentity, !link.identity.isEmpty else { return }
        resumedAfterIdentity = true
        if gameStarted {
            if let end = endMessage {
                status = end
            } else if let pending = pendingShotCell {
                status = "Waiting for result of \(pending)…"
                view = .theirs
            } else if turnID != nil {
                view = isMyTurn ? .theirs : .mine
                status = isMyTurn ? "Your turn." : "Their turn."
            }
        } else if friendSetup && myShipsReady {
            view = .theirs
            status = friendSetupStatus
        }
        if !soloPlay, friendSetup || awaitingFriendConnection || gameStarted,
           let opp = opponentMD5?.lowercased(), opp != GameModel.builtInOpponentMD5,
           opp != link.identity.lowercased() {
            sendProtoVersion(to: opp, force: true)
            if peerSupportsPackets(opp) {
                sendPacketSync(to: opp, force: true)
                if let maxBuf = packetInBuffer.keys.max(), maxBuf >= packetInNextSeq {
                    requestMissingPackets(from: opp, epoch: packetInEpoch, upTo: maxBuf - 1, force: true)
                }
            }
            if pendingShotCell != nil || gameStarted {
                sendHeartbeatIfNeeded()
            }
        }
    }

    func save() {
        logEndDecisionIfChanged()
        let sentList = packetSent.keys.sorted().compactMap { k in packetSent[k].map { SavedPacket(seq: k, text: $0) } }
        let bufList = packetInBuffer.keys.sorted().compactMap { k in packetInBuffer[k].map { SavedPacket(seq: k, text: $0) } }
        let saved = Saved(
            ships: ships, myMarks: myMarks, theirMarks: theirMarks, enemyShips: enemyShips,
            gameStarted: gameStarted, turnID: turnID, pendingShotCell: pendingShotCell,
            queuedShotCell: queuedShotCell, lastAnswerSent: lastAnswerSent, opponentMD5: opponentMD5,
            soloPlay: soloPlay, computerShips: computerShips,
            awaitingFriendConnection: awaitingFriendConnection, friendSetup: friendSetup,
            myShipsReady: myShipsReady, theirShipsReady: theirShipsReady,
            friendWizardOpen: showNewGameWizard && newGameWizardStep == 1 && awaitingFriendConnection,
            coinFirstID: coinFirstID, knownEnemyShips: knownEnemyShips,
            shotsFiredCells: shotsFiredCells, shotsReceivedCells: shotsReceivedCells,
            chatLines: chatLines, seenChatTokens: Array(seenChatTokens.suffix(500)), chatFriend: chatFriend,
            friendProtoVersions: friendProtoVersions, sentShipReports: Array(sentShipReports),
            packetOutPeerID: packetOutPeerID, packetOutEpoch: packetOutEpoch, packetOutSeq: packetOutSeq,
            packetSent: sentList, packetInPeerID: packetInPeerID, packetInEpoch: packetInEpoch,
            packetInNextSeq: packetInNextSeq, packetInBuffer: bufList
        )
        let dir = saveURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: saveURL, options: .atomic)
        }
    }

    func startLink() {
        loadKnownEnemyShips()
        link.start { [weak self] senderID, sender, text in
            DispatchQueue.main.async {
                guard let self else { return }
                // A relay copy of a message that also went over the local network.
                let unwrapped = NearbyEnvelope.unwrap(text)
                if let mid = unwrapped.mid, self.nearby.isDuplicate(mid) { return }
                self.applyMessage(senderID: senderID, sender: sender, text: unwrapped.text)
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.linkStatus != self.link.status {
                self.linkStatus = self.link.status
            }
            if !self.shortMessageStarted, self.link.identityLoaded {
                self.shortMessageStarted = true
                DebugLog.log("shortMessage identity loaded; startup overlay closed")
                self.resumeRestoredGameIfNeeded()
            }
            let relayProblem = self.link.relayProblem
            if relayProblem != self.lastLoggedRelayProblem {
                self.lastLoggedRelayProblem = relayProblem
                DebugLog.log(relayProblem.map { "shortMessage relay problem: \($0)" } ?? "shortMessage relay ok")
            }
            self.startNearbyIfReady()
            let log = self.link.startupLog + self.nearby.log
            if self.startupLog != log {
                self.startupLog = log
            }
            self.beginTurnIfNeeded()
            self.updateTurnReminder()
            self.sendPendingNewGame()
            self.handshakeTick()
            if !self.link.identityLoaded { return }
            if self.contacts.isEmpty && !self.contactsLoaded {
                self.contactsLoaded = true
                self.link.contacts { list in self.contacts = list }
            }
        }
    }
    private var contactsLoaded = false

    func key(row: Int, col: Int) -> String { "\(row),\(col)" }

    func switchView(_ side: BoardSide) {
        view = side
        if side == .mine {
            status = gameStarted
                ? "My view: your ships. The game has started, so ships are locked."
                : "My view: your ships. Drag a ship from the left onto the board. Click a ship to rotate it."
        } else {
            if opponentMD5 == nil {
                status = "Their view: their waters. Choose Hit, Miss or Clear, then click a square."
            } else if !gameStarted {
                status = "Their view: start the game on My view before firing."
            } else if isMyTurn {
                status = "Their view: your turn. Click a square to fire."
            } else {
                status = "Their view: their turn. Waiting for their shot."
            }
        }
    }

    func place(row: Int, col: Int) {
        switch view {
        case .mine:
            if let existing = ship(at: row, col: col) {
                rotateShip(existing.kind)
            } else if !gameStarted {
                placeShip(row: row, col: col)
            }
        case .theirs:
            let k = key(row: row, col: col)
            let name = cellName(row: row, col: col)
            // Keep manual Hit/Miss/Clear only when no opponent is set (local test mode).
            guard let opp = opponentMD5 else {
                switch mode {
                case .hit:
                    theirMarks[k] = .hit
                    SoundPlayer.shared.play(.explosion)
                    status = "Hit at \(name) on their waters"
                case .miss:
                    theirMarks[k] = .miss
                    SoundPlayer.shared.play(.splash)
                    status = "Miss at \(name) on their waters"
                case .clear:
                    theirMarks[k] = nil
                    status = "Cleared \(name) on their waters"
                }
                save()
                return
            }
            guard gameStarted else {
                status = "Start the game on My view before firing."
                return
            }
            guard let gid = gameID else {
                status = "shortMessage is still starting; try again in a moment."
                return
            }
            beginTurnIfNeeded()
            if theirMarks[k] != nil {
                status = "You already fired at \(name). Pick another square."
                return
            }
            if queuedShotCell == name {
                status = "\(name) is already queued. It will fire on your turn."
                return
            }
            if waitingForCoinToss {
                status = "Coin toss: waiting to see who shoots first."
                return
            }
            guard isMyTurn, pendingShotCell == nil else {
                queuedShotCell = name
                if let pending = pendingShotCell {
                    status = "Queued \(name). It will fire after the result of \(pending)."
                } else {
                    status = "Queued \(name). It will fire on your turn."
                }
                save()
                return
            }
            if soloPlay {
                resolveSoloShot(row: row, col: col, name: name)
                return
            }
            SoundPlayer.shared.play(.cannon)
            let payload = GameModel.outgoingShot(gameID: gid, cell: name)
            pendingShotCell = name
            setTurn(mine: false)
            status = "Firing at \(name)…"
            save()
            let willRetryViaPackets = peerSupportsPackets(opp)
            sendReliableGameText(to: opp, text: payload) { [weak self] ok, detail in
                guard let self else { return }
                if ok {
                    self.status = "Fired at \(name). Waiting for result — their turn."
                } else if willRetryViaPackets {
                    self.status = "Shot at \(name) queued — will resend when reconnected (\(detail))."
                } else {
                    if self.pendingShotCell == name {
                        self.pendingShotCell = nil
                    }
                    self.setTurn(mine: true)
                    self.status = "Could not send shot at \(name): \(detail)"
                    self.save()
                }
            }
        }
    }

    var myFleetSunk: Bool {
        !ships.isEmpty && ships.allSatisfy { isSunk($0) }
    }

    /// True in a game against a friend over the protocol, where the friend's fleet is not known here.
    var isFriendGame: Bool {
        !soloPlay && opponentMD5?.lowercased() != GameModel.builtInOpponentMD5
    }

    var enemyFleetSunk: Bool {
        if isFriendGame {
            // In a friend game knownEnemyShips only lists the ships the friend reported sunk,
            // so "every known ship is sunk" is true after the first sunk report.
            // Win only when all five ship kinds have been reported sunk, or all 17 ship cells are hits.
            let sunkKinds = Set(knownEnemyShips.filter { enemyShipSunk($0) }.map { $0.kind })
            let reported = Set(ShipKind.allCases.filter { enemyShips[$0.rawValue] == .sunk })
            if sunkKinds.count == ShipKind.allCases.count || reported.count == ShipKind.allCases.count { return true }
            return theirMarks.values.filter { $0 == .hit }.count >= 17
        }
        let fleet = enemyFleet()
        if !fleet.isEmpty {
            return fleet.allSatisfy { enemyShipSunk($0) }
        }
        return theirMarks.values.filter { $0 == .hit }.count >= 17
    }

    /// Snapshot of the game state for the debug log.
    func debugState() -> String {
        let known = knownEnemyShips.map { $0.kind.rawValue }.sorted().joined(separator: ",")
        let enemy = enemyShips.keys.sorted().map { "\($0)=\(enemyShips[$0]!)" }.joined(separator: ",")
        let hits = theirMarks.values.filter { $0 == .hit }.count
        return "started=\(gameStarted) friend=\(friendSetup) solo=\(soloPlay) myReady=\(myShipsReady) theirReady=\(theirShipsReady) "
            + "turn=\(turnID?.prefix(8) ?? "nil") myTurn=\(isMyTurn) coin=\(coinFirstID?.prefix(8) ?? "nil") "
            + "knownEnemyShips=[\(known)] enemyShips={\(enemy)} theirHits=\(hits) mySunk=\(myFleetSunk) enemySunk=\(enemyFleetSunk)"
    }

    private var lastLoggedEnd: String? = nil
    /// Logs the end-of-game decision, with the reason, whenever it changes.
    func logEndDecisionIfChanged() {
        let end = endMessage
        guard end != lastLoggedEnd else { return }
        lastLoggedEnd = end
        var reason = "game still going"
        if !gameStarted { reason = "game not started" }
        else if enemyFleetSunk {
            let sunkKinds = knownEnemyShips.filter { enemyShipSunk($0) }.map { $0.kind.rawValue }.sorted()
            let hits = theirMarks.values.filter { $0 == .hit }.count
            reason = "enemy fleet sunk: friendGame=\(isFriendGame) sunkKnownKinds=\(sunkKinds) theirHits=\(hits)"
        } else if myFleetSunk { reason = "all my ships sunk" }
        DebugLog.log("END decision=\(end ?? "none") reason: \(reason) | \(debugState())")
    }

    /// Obvious end-of-game result. Nil while the game is still going.
    /// The winner sees "You won"; the loser sees "You lost".
    var endMessage: String? {
        guard gameStarted else { return nil }
        if enemyFleetSunk { return "You won" }
        if myFleetSunk { return "You lost" }
        return nil
    }

    /// Start over: clear the shots and unlock the ships so they can be placed again.
    /// In a friend game, also tell the friend over the protocol so their screen resets too.
    func newGame() {
        let tellFriend = !soloPlay && friendSetup && opponentMD5 != nil
            && opponentMD5?.lowercased() != GameModel.builtInOpponentMD5
        let friend = opponentMD5
        let gid = gameID
        DebugLog.log("NEWGAME pressed locally; tellFriend=\(tellFriend) | \(debugState())")
        resetForNewGame()
        if tellFriend, let friend, let gid {
            let token = String(Int(Date().timeIntervalSince1970 * 1000))
            let text = "\(gid) NEWGAME \(token)"
            sendReliableGameText(to: friend, text: text) { ok, detail in
                DebugLog.log("NEWGAME initial send result ok=\(ok) \(detail)")
            }
            pendingNewGame = (friend, text, Date().addingTimeInterval(60))
            lastNewGameSend = Date()
        }
    }

    private var pendingNewGame: (friend: String, text: String, until: Date)? = nil
    private var lastNewGameSend = Date.distantPast

    /// Sends the pending NEWGAME, repeating every 3 seconds for up to 60 seconds in case it is lost.
    /// For protocol 3+ peers, SYNC/REQ handles recovery; repeats stay unnumbered for older builds.
    func sendPendingNewGame() {
        guard let p = pendingNewGame else { return }
        if Date() > p.until || gameStarted {
            DebugLog.log("NEWGAME repeats stopped (\(gameStarted ? "a new game started here" : "60 seconds passed"))")
            pendingNewGame = nil
            return
        }
        guard Date().timeIntervalSince(lastNewGameSend) >= 3 else { return }
        lastNewGameSend = Date()
        if peerSupportsPackets(p.friend) {
            sendPacketSync(to: p.friend, force: true)
            return
        }
        sendGameText(to: p.friend, text: p.text) { ok, detail in
            DebugLog.log("NEWGAME send result ok=\(ok) \(detail)")
        }
    }

    private func stopNewGameRepeats(from senderID: String, why: String) {
        if let p = pendingNewGame, p.friend.lowercased() == senderID {
            DebugLog.log("NEWGAME repeats stopped: \(why) from \(senderID.prefix(8))")
            pendingNewGame = nil
        }
    }

    /// The friend pressed New game. Reset this game the same way, keep the friend and names,
    /// and do not send NEWGAME back.
    func receiveNewGame(game: String, token: String, senderID: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == game else {
            DebugLog.log("NEWGAME ignored from \(senderID.prefix(8)): not this pair")
            return
        }
        let isCurrent = opponentMD5?.lowercased() == senderID
        guard isCurrent || awaitingFriendConnection else {
            DebugLog.log("NEWGAME ignored from \(senderID.prefix(8)): not the opponent")
            return
        }
        let key = "lastNewGameToken." + senderID
        if let last = UserDefaults.standard.string(forKey: key), let l = UInt64(last), let t = UInt64(token), t <= l {
            DebugLog.log("NEWGAME repeat ignored from \(senderID.prefix(8)) token=\(token)")
            return
        }
        UserDefaults.standard.set(token, forKey: key)
        if soloPlay {
            DebugLog.log("NEWGAME ignored from \(senderID.prefix(8)): playing the computer")
            return
        }
        DebugLog.log("NEWGAME received from \(senderID.prefix(8)) token=\(token); resetting | \(debugState())")
        pendingNewGame = nil
        resetForNewGame(preserveIncomingStream: true)
        status = "Your friend started a new game. Choose the computer or a friend."
        save()
    }

    private func resetForNewGame(preserveIncomingStream: Bool = false) {
        awaitingFriendConnection = false
        friendSetup = false
        myShipsReady = false
        theirShipsReady = false
        myMarks = [:]
        theirMarks = [:]
        pendingShotCell = nil
        queuedShotCell = nil
        lastAnswerSent = nil
        enemyShips = [:]
        knownEnemyShips = []
        shotsFiredCells = []
        shotsReceivedCells = []
        sentShipReports = []
        sentReliableHandshakes = []
        packetOutEpoch = nextPacketEpoch()
        packetOutSeq = 0
        packetSent = [:]
        if !preserveIncomingStream {
            packetInEpoch = 0
            packetInNextSeq = 1
            packetInBuffer = [:]
        }
        gameStarted = false
        turnID = nil
        coinFirstID = nil
        view = .mine
        selectedShip = ships.isEmpty ? .carrier : nil
        if soloPlay {
            computerShips = randomFleet()
        }
        status = "New game. Choose the computer or a friend."
        newGameWizardStep = 0
        showNewGameWizard = true
        save()
    }

    func chooseComputerForNewGame() {
        showNewGameWizard = false
        awaitingFriendConnection = false
        friendSetup = false
        playComputer()
    }

    func chooseFriendForNewGame() {
        soloPlay = false
        awaitingFriendConnection = true
        friendSetup = false
        myShipsReady = false
        theirShipsReady = false
        newGameWizardStep = 1
        friendQRImage = nil
        status = "New game against a friend. Export your QR PNG, or import the image your friend sent."
        showMyQR()
        showOwnQR = false
        link.contacts { [weak self] list in self?.contacts = list }
        save()
    }

    /// Past friends: shortMessage contacts, without the built-in computer opponent or this app itself.
    var knownFriends: [(md5: String, name: String)] {
        let mine = link.identity.lowercased()
        return contacts
            .filter { c in
                let id = c.md5.lowercased()
                return !id.isEmpty && id != GameModel.builtInOpponentMD5 && id != mine
            }
            .sorted { friendDisplayName($0.md5).localizedCaseInsensitiveCompare(friendDisplayName($1.md5)) == .orderedAscending }
    }

    /// A past friend was picked in the new-game wizard: connect using the saved contact, no QR needed.
    func chooseKnownFriend(_ md5: String) {
        let md5 = md5.lowercased()
        guard shortMessageReady else {
            qrStatus = "shortMessage is not ready yet. Choosing a friend waits until it is ready."
            return
        }
        guard knownFriends.contains(where: { $0.md5.lowercased() == md5 }) else { return }
        qrStatus = ""
        friendConnected(md5, name: friendDisplayName(md5), tellThem: true)
    }

    func exportQRPNG() {
        guard let data = ownQRData else {
            qrStatus = "The QR is not ready yet."
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export QR PNG"
        panel.nameFieldStringValue = "Battleship Radar QR.png"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            qrStatus = "Exported \(url.lastPathComponent)."
        } catch {
            qrStatus = "Could not export the QR: \(error.localizedDescription)"
        }
    }

    func isSunk(_ ship: PlacedShip) -> Bool {
        ship.cells.allSatisfy { myMarks[key(row: $0.row, col: $0.col)] == .hit }
    }

    func sunkCell(row: Int, col: Int) -> Bool {
        guard let ship = ship(at: row, col: col) else { return false }
        return isSunk(ship)
    }

    /// Opponent fleet. In one-person play this is the computer fleet.
    /// Against the local CLI opponent, read its saved fleet so a sunk ship can be drawn.
    @Published var knownEnemyShips: [PlacedShip] = []

    func enemyFleet() -> [PlacedShip] {
        if soloPlay { return computerShips }
        return knownEnemyShips
    }

    func loadKnownEnemyShips() {
        guard !soloPlay else { return }
        guard opponentMD5?.lowercased() == GameModel.builtInOpponentMD5 else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".battleship-radar-opponent/game.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ships = obj["ships"] as? [[String: Any]] else { return }
        var fleet: [PlacedShip] = []
        for item in ships {
            guard let kindName = item["kind"] as? String,
                  let kind = ShipKind(rawValue: kindName),
                  let row = item["row"] as? Int,
                  let col = item["col"] as? Int else { continue }
            let horizontal = item["horizontal"] as? Bool ?? true
            fleet.append(PlacedShip(kind: kind, row: row, col: col, horizontal: horizontal))
        }
        knownEnemyShips = fleet
        refreshEnemySidebar()
        save()
    }

    func enemyShip(at row: Int, col: Int) -> PlacedShip? {
        enemyFleet().first { $0.cells.contains { $0.row == row && $0.col == col } }
    }

    func enemyShipSunk(_ ship: PlacedShip) -> Bool {
        ship.cells.allSatisfy { theirMarks[key(row: $0.row, col: $0.col)] == .hit }
    }

    func enemySunkCell(row: Int, col: Int) -> Bool {
        guard let ship = enemyShip(at: row, col: col) else { return false }
        return enemyShipSunk(ship)
    }

    func sunkEnemyShips() -> [PlacedShip] {
        enemyFleet().filter { enemyShipSunk($0) }
    }

    /// Tells the friend where each of my sunk ships is, so it can be drawn under the fires on their Their view.
    func sendMySunkShips(to md5: String, answering cell: (row: Int, col: Int)? = nil, forceLegacyRepeat: Bool = false) {
        guard !soloPlay, friendSetup, let gid = gameID, !md5.isEmpty else { return }
        for ship in ships {
            let hits = ship.cells.filter { myMarks[key(row: $0.row, col: $0.col)] == .hit }.count
            if hits == 0 { continue }
            let text: String
            if hits == ship.kind.length {
                text = "\(gid) SUNK \(ship.kind.rawValue.uppercased()) \(cellName(row: ship.row, col: ship.col)) \(ship.horizontal ? "H" : "V")"
            } else {
                // Only the kind, so the friend's right sidebar can show it as hit without revealing where it is.
                text = "\(gid) SHIPHIT \(ship.kind.rawValue.uppercased()) HIT"
            }
            if !sentShipReports.contains(text) {
                sentShipReports.insert(text)
                sendReliableGameText(to: md5, text: text) { _, _ in }
            } else if forceLegacyRepeat && !peerSupportsPackets(md5) {
                sendGameText(to: md5, text: text) { _, _ in }
            }
        }
    }

    /// Catch-up: resend my sunk ships now and then for older builds (protocol 3+ uses numbered packet recovery).
    func resendMySunkShipsIfNeeded() {
        guard !soloPlay, friendSetup, gameStarted, let opp = opponentMD5,
              opp.lowercased() != GameModel.builtInOpponentMD5 else { return }
        sendMySunkShips(to: opp, forceLegacyRepeat: true)
    }

    func recordEnemySunk(kindName: String, cellText: String, horizontal: Bool) {
        guard let kind = ShipKind(rawValue: kindName), let cell = parseCell(cellText) else { return }
        let ship = PlacedShip(kind: kind, row: cell.row, col: cell.col, horizontal: horizontal)
        guard ship.cells.allSatisfy({ $0.row < 10 && $0.col < 10 }) else { return }
        knownEnemyShips.removeAll { $0.kind == kind }
        knownEnemyShips.append(ship)
        // The report means every cell of that ship was hit.
        for c in ship.cells { theirMarks[key(row: c.row, col: c.col)] = .hit }
        enemyShips[kind.rawValue] = .sunk
        refreshEnemySidebar()
        DebugLog.log("SUNK report recorded kind=\(kind.rawValue) | \(debugState()) end=\(endMessage ?? "none")")
        save()
    }

    func refreshEnemySidebar() {
        if !soloPlay, opponentMD5?.lowercased() != GameModel.builtInOpponentMD5, knownEnemyShips.isEmpty { return }
        let fleet = enemyFleet()
        guard !fleet.isEmpty else { return }
        for ship in fleet {
            let hits = ship.cells.filter { theirMarks[key(row: $0.row, col: $0.col)] == .hit }.count
            if hits == ship.kind.length {
                enemyShips[ship.kind.rawValue] = .sunk
            } else if hits > 0 {
                enemyShips[ship.kind.rawValue] = .hit
            }
        }
    }

    func ship(at row: Int, col: Int) -> PlacedShip? {
        ships.first { $0.cells.contains { $0.row == row && $0.col == col } }
    }

    /// Returns nil if the ship fits there without overlapping another ship, else the reason.
    func problem(for candidate: PlacedShip) -> String? {
        let kind = candidate.kind
        for c in candidate.cells where c.row > 9 || c.col > 9 || c.row < 0 || c.col < 0 {
            return "\(kind.title) (\(kind.length)) does not fit from \(cellName(row: candidate.row, col: candidate.col)) \(candidate.horizontal ? "across" : "down")."
        }
        for c in candidate.cells {
            if let other = ship(at: c.row, col: c.col), other.kind != kind {
                return "\(kind.title) would overlap your \(other.kind.title) at \(cellName(row: c.row, col: c.col))."
            }
        }
        return nil
    }

    /// Drop from the sidebar or a move of a placed ship. row/col is the ship's first cell.
    @discardableResult
    func dropShip(_ kind: ShipKind, row: Int, col: Int, horizontal dropHorizontal: Bool) -> Bool {
        guard !shipsLocked else {
            status = "Your ships are ready, so they cannot be moved."
            return false
        }
        let candidate = PlacedShip(kind: kind, row: row, col: col, horizontal: dropHorizontal)
        if let why = problem(for: candidate) {
            status = "Cannot drop there: " + why
            return false
        }
        let moved = ships.contains { $0.kind == kind }
        ships.removeAll { $0.kind == kind }
        ships.append(candidate)
        let end = candidate.cells.last!
        status = "\(moved ? "Moved" : "Placed") \(kind.title) at \(cellName(row: row, col: col))–\(cellName(row: end.row, col: end.col)). Click it to rotate."
        selectedShip = ShipKind.allCases.first { k in !ships.contains { $0.kind == k } }
        save()
        return true
    }

    /// Clicking a placed ship rotates it around its first cell.
    func rotateShip(_ kind: ShipKind) {
        guard let ship = ships.first(where: { $0.kind == kind }) else { return }
        guard !shipsLocked else {
            status = "Your ships are ready, so the \(kind.title) cannot be rotated."
            return
        }
        var rotated = ship
        rotated.horizontal.toggle()
        if let why = problem(for: rotated) {
            status = "Cannot rotate the \(kind.title): " + why
            return
        }
        ships.removeAll { $0.kind == kind }
        ships.append(rotated)
        status = "Rotated the \(kind.title) to \(rotated.horizontal ? "across" : "down")."
        save()
    }

    /// Random placement, like the A key in the Linux text game: replaces the current
    /// placements with a legal random fleet of all five ships. Placement only; does not start the game.
    func placeRandomFleet() {
        guard !shipsLocked else {
            status = "Your ships are ready, so they are locked."
            return
        }
        for _ in 0..<1000 {
            var fleet: [PlacedShip] = []
            var occupied = Set<String>()
            var complete = true
            for kind in ShipKind.allCases {
                var placed = false
                for _ in 0..<500 {
                    let horizontal = Bool.random()
                    let row = Int.random(in: 0..<10)
                    let col = Int.random(in: 0..<10)
                    let candidate = PlacedShip(kind: kind, row: row, col: col, horizontal: horizontal)
                    let cells = candidate.cells
                    if cells.allSatisfy({ $0.row < 10 && $0.col < 10 && !occupied.contains(key(row: $0.row, col: $0.col)) }) {
                        for c in cells { occupied.insert(key(row: c.row, col: c.col)) }
                        fleet.append(candidate)
                        placed = true
                        break
                    }
                }
                if !placed { complete = false; break }
            }
            if complete {
                ships = fleet
                selectedShip = nil
                status = "Ships placed at random. Drag a ship to move it, or click it to rotate it."
                save()
                return
            }
        }
        status = "Could not place ships at random. Try again."
    }

    func startGame() {
        if friendSetup && !(myShipsReady && theirShipsReady) {
            shipsReady()
            return
        }
        if awaitingFriendConnection {
            status = "Waiting for your friend to connect before the game can start."
            return
        }
        let missing = ShipKind.allCases.filter { k in !ships.contains { $0.kind == k } }
        guard missing.isEmpty else {
            status = "Place all five ships before starting. Missing: " + missing.map { $0.title }.joined(separator: ", ") + "."
            return
        }
        gameStarted = true
        status = "Game started. Your ships are locked."
        if friendSetup && !soloPlay {
            beginFriendCoinToss()
            save()
            return
        }
        if let first = firstShooterID {
            turnID = first
            if isMyTurn {
                view = .theirs
                status = "Game started. Your ships are locked. You shoot first."
            } else {
                status = "Game started. Your ships are locked. The opponent shoots first."
            }
        }
        save()
        if soloPlay && !isMyTurn {
            computerFire()
        }
    }

    func placeShip(row: Int, col: Int) {
        guard !shipsLocked else { return }
        let name = cellName(row: row, col: col)
        guard let kind = selectedShip else {
            if let existing = ship(at: row, col: col) {
                status = "\(existing.kind.title) is at \(name). Pick a ship on the left to place or move one."
            } else {
                status = "Pick a ship on the left, then click a square."
            }
            return
        }
        let candidate = PlacedShip(kind: kind, row: row, col: col, horizontal: horizontal)
        for c in candidate.cells where c.row > 9 || c.col > 9 {
            status = "\(kind.title) (\(kind.length)) does not fit from \(name) \(horizontal ? "across" : "down"). Try Rotate or another square."
            return
        }
        for c in candidate.cells {
            if let other = ship(at: c.row, col: c.col), other.kind != kind {
                status = "\(kind.title) would overlap your \(other.kind.title) at \(cellName(row: c.row, col: c.col))."
                return
            }
        }
        ships.removeAll { $0.kind == kind }
        ships.append(candidate)
        let end = candidate.cells.last!
        status = "Placed \(kind.title) at \(name)–\(cellName(row: end.row, col: end.col))."
        selectedShip = ShipKind.allCases.first { k in !ships.contains { $0.kind == k } }
        save()
    }

    func removeShip(_ kind: ShipKind) {
        guard !shipsLocked else {
            status = "Your ships are ready, so they cannot be removed."
            return
        }
        ships.removeAll { $0.kind == kind }
        selectedShip = kind
        status = "Removed \(kind.title). Click a square to place it again."
        save()
    }

    func rotate() {
        horizontal.toggle()
        status = "Ships will be placed \(horizontal ? "across (horizontal)" : "down (vertical)")."
    }

    // MARK: Game message protocol
    //
    // Game id: the two players' shortMessage account ids (md5), lowercased, sorted
    // alphabetically, joined by a dash: "<smaller-id>-<larger-id>". Both players compute
    // the same id. With no opponent id there is no game id yet.
    //
    // Outgoing (what this app sends):
    //   "<gameid> SHOT C4"        I fire at C4 on their waters
    //   "<gameid> HIT C4"         my answer: your shot at C4 hit my ship
    //   "<gameid> MISS A9"        my answer: your shot at A9 missed
    // Incoming:
    //   "<gameid> SHOT C4"        opponent fired at my ships -> My view, then it is my turn
    //   "<gameid> HIT/MISS C4"    result of my shot -> Their view
    //   older "BATTLESHIP HIT C4", JSON {"game":...,"result":...,"cell":...} and plain
    //   "HIT C4" / "MISS A9" are still read as results of my shot, for compatibility.
    // A message whose game id is not this pair (or that names another game) is ignored.
    static let gameTag = "BATTLESHIP"

    /// "<smaller-id>-<larger-id>" from the two account ids, or nil without an opponent.
    static func gameID(myID: String, opponentID: String?) -> String? {
        let mine = myID.trimmingCharacters(in: .whitespaces).lowercased()
        guard let opp = opponentID?.trimmingCharacters(in: .whitespaces).lowercased(),
              !mine.isEmpty, !opp.isEmpty, mine != opp else { return nil }
        let pair = [mine, opp].sorted()
        return "\(pair[0])-\(pair[1])"
    }

    var gameID: String? { GameModel.gameID(myID: link.identity, opponentID: opponentMD5) }

    /// The alphabetically first id of the pair shoots first (same rule as the Linux game).
    var firstShooterID: String? { gameID?.split(separator: "-").first.map(String.init) }

    static func outgoingShot(gameID: String, cell: String) -> String {
        "\(gameID) SHOT \(cell.uppercased())"
    }

    static func outgoingResult(gameID: String, hit: Bool, cell: String) -> String {
        "\(gameID) \(hit ? "HIT" : "MISS") \(cell.uppercased())"
    }

    enum IncomingGameMessage: Equatable {
    /// The friend pressed New game: reset this game too. Token tells repeats apart.
    case newGame(game: String, token: String)
        /// Opponent fired at one of my squares.
        case incomingShot(game: String?, cell: String)
        /// Result of a shot I fired (cell may be nil if the reply omitted it).
        case result(game: String?, hit: Bool, cell: String?)
        case otherGame(String)
        /// Friend game handshake: CONNECT (I have your QR / let's play) or READY (my ships are set up).
        case handshake(game: String?, kind: String)
        /// Coin toss result: the account id that shoots first.
        case coin(game: String?, firstID: String)
        /// The defender reports one of its ships was sunk: kind, first cell, H or V.
        case sunkShip(game: String?, kind: String, cell: String, horizontal: Bool)
        /// The defender reports that one of its ships has been hit (but not sunk).
        case shipHit(game: String?, kind: String)
        case notAGameMessage
    }

    static func isGameID(_ token: String) -> Bool {
        let parts = token.lowercased().split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { $0.count == 32 && $0.allSatisfy { c in c.isHexDigit } }
    }

    /// "<game id> NAME <percent-encoded name>": the sender's own name. Case is kept.
    /// Older builds see this as not a game message and show it as "Message from ..." in the status line.
    static func parseNameMessage(_ text: String) -> (game: String, name: String)? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, isGameID(parts[0]), parts[1].uppercased() == "NAME" else { return nil }
        let name = cleanName(parts[2].removingPercentEncoding ?? parts[2])
        guard !name.isEmpty else { return nil }
        return (parts[0].lowercased(), name)
    }

    static func outgoingName(gameID: String, name: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        return "\(gameID) NAME \(encoded)"
    }

    /// Trim and limit a player's name; drop control characters.
    static func cleanName(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) })
        return String(filtered.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
    }

    /// "<game id> BEAT <turn|-> <coin|-> <ready 0|1> <started 0|1> <pending shot|-> <last answer|->"
    /// Periodic heartbeat. Older builds see it as not a game message.
    struct Heartbeat: Equatable {
        var game: String
        var turn: String?
        var coin: String?
        var ready: Bool
        var started: Bool
        var pending: String?
        var answer: String?
    }

    static func parseHeartbeat(_ text: String) -> Heartbeat? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().split(separator: " ").map(String.init)
        guard parts.count == 8, isGameID(parts[0]), parts[1] == "BEAT" else { return nil }
        func id(_ t: String) -> String? { t.count == 32 && t.allSatisfy { $0.isHexDigit } ? t.lowercased() : nil }
        func cell(_ t: String) -> String? { t == "-" ? nil : t }
        return Heartbeat(game: parts[0].lowercased(), turn: id(parts[2]), coin: id(parts[3]),
                         ready: parts[4] == "1", started: parts[5] == "1",
                         pending: cell(parts[6]), answer: cell(parts[7]))
    }

    /// Protocol version of this build. Sent as "<game id> PROTO <version>".
    /// Version 3 adds numbered packets (PKT), missing-packet requests (REQ), and sequence sync (SYNC).
    /// Older builds still receive plain messages when they have not advertised protocol 3+.
    static let protocolVersion = 3

    /// "<game id> PKT <epoch> <seq> <payload>"
    struct Packet: Equatable {
        var game: String
        var epoch: UInt64
        var seq: Int
        var payload: String
    }

    static func outgoingPacket(gameID: String, epoch: UInt64, seq: Int, payload: String) -> String {
        "\(gameID) PKT \(epoch) \(seq) \(payload)"
    }

    static func parsePacket(_ text: String) -> Packet? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 5, isGameID(parts[0]), parts[1].uppercased() == "PKT",
              let epoch = UInt64(parts[2]), epoch > 0,
              let seq = Int(parts[3]), seq > 0, !parts[4].isEmpty else { return nil }
        return Packet(game: parts[0].lowercased(), epoch: epoch, seq: seq, payload: parts[4])
    }

    /// "<game id> REQ <epoch> <seq1,seq2,...>"
    struct PacketRequest: Equatable {
        var game: String
        var epoch: UInt64
        var seqs: [Int]
    }

    static func outgoingPacketRequest(gameID: String, epoch: UInt64, seqs: [Int]) -> String {
        "\(gameID) REQ \(epoch) \(seqs.map(String.init).joined(separator: ","))"
    }

    static func parsePacketRequest(_ text: String) -> PacketRequest? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 4, isGameID(parts[0]), parts[1].uppercased() == "REQ",
              let epoch = UInt64(parts[2]), epoch > 0 else { return nil }
        let seqs = parts[3].split(separator: ",").compactMap { Int($0) }.filter { $0 > 0 }
        guard !seqs.isEmpty else { return nil }
        return PacketRequest(game: parts[0].lowercased(), epoch: epoch, seqs: seqs)
    }

    /// "<game id> SYNC <epoch> <lastSentSeq>"
    struct PacketSync: Equatable {
        var game: String
        var epoch: UInt64
        var lastSeq: Int
    }

    static func outgoingPacketSync(gameID: String, epoch: UInt64, lastSeq: Int) -> String {
        "\(gameID) SYNC \(epoch) \(lastSeq)"
    }

    static func parsePacketSync(_ text: String) -> PacketSync? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 4, isGameID(parts[0]), parts[1].uppercased() == "SYNC",
              let epoch = UInt64(parts[2]), epoch > 0,
              let lastSeq = Int(parts[3]), lastSeq >= 0 else { return nil }
        return PacketSync(game: parts[0].lowercased(), epoch: epoch, lastSeq: lastSeq)
    }

    /// "<game id> PROTO <version>"
    static func parseProto(_ text: String) -> (game: String, version: Int)? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().split(separator: " ").map(String.init)
        guard parts.count == 3, isGameID(parts[0]), parts[1] == "PROTO", let v = Int(parts[2]), v > 0 else { return nil }
        return (parts[0].lowercased(), v)
    }

    /// "<game id> NEWGAME <token>"
    static func parseNewGame(_ text: String) -> (game: String, token: String)? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().split(separator: " ").map(String.init)
        guard parts.count == 3, isGameID(parts[0]), parts[1] == "NEWGAME",
              !parts[2].isEmpty, parts[2].allSatisfy({ $0.isNumber }) else { return nil }
        return (parts[0].lowercased(), parts[2])
    }

    /// "<game id> CHAT <token> <percent-encoded text>": one chat line from the friend.
    /// Older builds see this as not a game message and only show it in the status line.
    static func parseChatMessage(_ text: String) -> (game: String, token: String, body: String)? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 4, isGameID(parts[0]), parts[1].uppercased() == "CHAT",
              parts[2].allSatisfy({ $0.isNumber }) else { return nil }
        let body = cleanChat(parts[3].removingPercentEncoding ?? parts[3])
        guard !body.isEmpty else { return nil }
        return (parts[0].lowercased(), parts[2], body)
    }

    static func outgoingChat(gameID: String, token: String, text: String) -> String {
        let encoded = text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
        return "\(gameID) CHAT \(token) \(encoded)"
    }

    /// Trim a chat line, drop control characters and newlines, limit length.
    static func cleanChat(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) })
        return String(filtered.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
    }

    static func parseGameMessage(_ text: String) -> IncomingGameMessage {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let game = (obj["game"] as? String)
            if let game, game.lowercased() != "battleship", !isGameID(game) {
                return .otherGame(game)
            }
            let tag = game.flatMap { isGameID($0) ? $0.lowercased() : nil }
            let kind = ((obj["type"] ?? obj["result"] ?? obj["shot"]) as? String)?.uppercased() ?? ""
            let cell = ((obj["cell"] ?? obj["square"] ?? obj["target"]) as? String)?.uppercased() ?? ""
            if kind == "SHOT" || kind == "FIRE" {
                guard !cell.isEmpty else { return .notAGameMessage }
                return .incomingShot(game: tag, cell: cell)
            }
            guard kind == "HIT" || kind == "MISS" else { return .notAGameMessage }
            return .result(game: tag, hit: kind == "HIT", cell: cell.isEmpty ? nil : cell)
        }
        var parts = trimmed.uppercased().split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        var tag: String?
        // "<game id> SUNK <kind> <cell> <H|V>". Older builds see this as not a game message and ignore it.
        if parts.count == 5 || parts.count == 4 {
            if parts.count >= 4 && parts[0] != "SUNK" && parts[0] != "SHIPHIT" {
                if isGameID(parts[0]) {
                    tag = parts[0].lowercased()
                } else if parts[0] != gameTag {
                    return .otherGame(parts[0])
                }
                parts.removeFirst()
            }
            if parts.count == 3, parts[0] == "SHIPHIT", parts[2] == "HIT" {
                return .shipHit(game: tag, kind: parts[1].lowercased())
            }
            if parts.count == 4, parts[0] == "SUNK", parts[3] == "H" || parts[3] == "V" {
                return .sunkShip(game: tag, kind: parts[1].lowercased(), cell: parts[2], horizontal: parts[3] == "H")
            }
            return .notAGameMessage
        }
        if parts.count == 3 {
            if isGameID(parts[0]) {
                tag = parts[0].lowercased()
            } else if parts[0] != gameTag {
                return .otherGame(parts[0])
            }
            parts.removeFirst()
        } else if parts.count == 2 && (isGameID(parts[0]) || parts[0] == gameTag) {
            if isGameID(parts[0]) { tag = parts[0].lowercased() }
            parts.removeFirst()
        }
        if parts.count == 1 {
            if parts[0] == "CONNECT" || parts[0] == "READY" { return .handshake(game: tag, kind: parts[0]) }
            if parts[0] == "HIT" { return .result(game: tag, hit: true, cell: nil) }
            if parts[0] == "MISS" { return .result(game: tag, hit: false, cell: nil) }
            return .notAGameMessage
        }
        guard parts.count == 2 else { return .notAGameMessage }
        switch parts[0] {
        case "SHOT", "FIRE": return .incomingShot(game: tag, cell: parts[1])
        case "HIT": return .result(game: tag, hit: true, cell: parts[1])
        case "MISS": return .result(game: tag, hit: false, cell: parts[1])
        case "FIRST": return .coin(game: tag, firstID: parts[1].lowercased())
        default: return .notAGameMessage
        }
    }

    /// Checks the game id on a message. Returns nil if it belongs to this game, else a reason.
    func gameMismatch(_ tag: String?) -> String? {
        guard let tag else { return nil } // untagged legacy message
        guard let mine = gameID else { return "no opponent is set yet, so there is no game id" }
        return tag == mine ? nil : "game id \(tag.prefix(8))…\(tag.suffix(8)) is not this pair"
    }

    /// Turn handling. Their view is where I fire, so when it becomes my turn show Their view.
    func beginTurnIfNeeded() {
        if friendSetup && !soloPlay {
            guard gameStarted else { return }
            if let coin = coinFirstID {
                if turnID == nil { turnID = coin; save() }
            } else if iTossTheCoin {
                beginFriendCoinToss()
            }
            return
        }
        guard gameStarted, turnID == nil, let first = firstShooterID else { return }
        turnID = first
        if isMyTurn { view = .theirs }
        save()
    }

    var iTossTheCoin: Bool {
        guard let gid = gameID else { return false }
        let ids = gid.split(separator: "-").map(String.init)
        return ids.first == link.identity.lowercased()
    }

    var waitingForCoinToss: Bool {
        friendSetup && !soloPlay && gameStarted && coinFirstID == nil
    }

    /// The lower account id flips the coin and tells the friend who shoots first.
    func beginFriendCoinToss() {
        guard friendSetup, !soloPlay, gameStarted else { return }
        if let coin = coinFirstID {
            applyCoin(coin, announce: iTossTheCoin)
            return
        }
        guard iTossTheCoin, let gid = gameID else {
            turnID = nil
            status = "Game started. Coin toss: waiting to see who shoots first."
            save()
            return
        }
        let ids = gid.split(separator: "-").map(String.init)
        guard ids.count == 2 else { return }
        let first = Bool.random() ? ids[0] : ids[1]
        applyCoin(first, announce: true)
    }

    func applyCoin(_ first: String, announce: Bool) {
        let first = first.lowercased()
        guard let gid = gameID else { return }
        let ids = Set(gid.split(separator: "-").map(String.init))
        guard ids.contains(first) else { return }
        if let existing = coinFirstID, existing != first {
            // Keep the toss that was already agreed.
            return
        }
        if coinFirstID == first, turnID != nil {
            // A repeated toss (resend or heartbeat). Keep the turn as it is now;
            // resetting it to the first shooter would make both sides wait.
            return
        }
        coinFirstID = first
        turnID = first
        DebugLog.log("COIN first=\(first.prefix(8)) announce=\(announce) myTurn=\(isMyTurn)")
        if isMyTurn {
            view = .theirs
            status = "Coin toss: you shoot first."
        } else {
            status = "Coin toss: your friend shoots first."
        }
        if announce, let opp = opponentMD5 {
            sendReliableGameText(to: opp, text: "\(gid) FIRST \(first)") { _, _ in }
        }
        save()
    }

    var isMyTurn: Bool {
        guard let turnID else { return false }
        return turnID == link.identity.lowercased()
    }

    /// True while the game is going and it is my turn to fire: "Your turn" blinks and beeps softly.
    var yourTurnReminder: Bool {
        gameStarted && turnID != nil && isMyTurn && endMessage == nil && !waitingForCoinToss
    }

    private var turnReminderWasOn = false
    private var lastTurnBeep = Date.distantPast
    /// Seconds between the soft reminder beeps while it stays my turn.
    private let turnBeepInterval: TimeInterval = 1

    /// Called from the periodic timer: beep once when the turn becomes mine,
    /// then softly every turnBeepInterval seconds while it stays mine.
    func updateTurnReminder() {
        let on = yourTurnReminder
        let now = Date()
        if on && !turnReminderWasOn {
            TurnBeep.shared.play()
            lastTurnBeep = now
        } else if on && now.timeIntervalSince(lastTurnBeep) >= turnBeepInterval {
            TurnBeep.shared.play()
            lastTurnBeep = now
        }
        turnReminderWasOn = on
    }

    var turnText: String {
        guard gameID != nil else { return "" }
        guard gameStarted else { return "" }
        guard turnID != nil else { return "" }
        return isMyTurn ? "Your turn" : "Their turn"
    }

    private func setTurn(mine: Bool) {
        guard let gid = gameID else { return }
        let ids = gid.split(separator: "-").map(String.init)
        let me = link.identity.lowercased()
        turnID = mine ? me : ids.first { $0 != me }
        DebugLog.log("TURN set mine=\(mine) turnID=\(turnID?.prefix(8) ?? "nil")")
        if mine { view = .theirs }
    }

    var friendSetupStatus: String {
        let who: String? = {
            guard let opp = opponentMD5?.lowercased(), opp != GameModel.builtInOpponentMD5 else { return nil }
            if let n = friendNames[opp], !n.isEmpty { return n }
            return nil
        }()
        let friend = who ?? "your friend"
        if myShipsReady && !theirShipsReady {
            return "Your ships are ready and locked. Waiting for \(friend) to finish setting up ships."
        }
        if theirShipsReady && !myShipsReady {
            return "\(who ?? "Your friend") is ready. Set up your ships, then press Ships ready."
        }
        return "\(who.map { "Connected to \($0)" } ?? "Friend connected"). Set up your ships, then press Ships ready. Play starts when you both are ready."
    }

    private func sendHandshake(_ kind: String, to md5: String, reliable: Bool = true) {
        guard let gid = GameModel.gameID(myID: link.identity, opponentID: md5) else {
            pendingHandshake.append((kind, md5))
            return
        }
        let target = md5.lowercased()
        let text = "\(gid) \(kind)"
        let key = target + ":" + kind
        if reliable && !sentReliableHandshakes.contains(key) {
            sentReliableHandshakes.insert(key)
            sendReliableGameText(to: target, text: text) { [weak self] ok, detail in
                guard let self, !ok else { return }
                self.qrStatus = "Could not send \(kind) to your friend: \(detail)"
            }
        } else {
            sendGameText(to: target, text: text) { [weak self] ok, detail in
                guard let self, !ok else { return }
                self.qrStatus = "Could not send \(kind) to your friend: \(detail)"
            }
        }
    }
    private var pendingHandshake: [(String, String)] = []

    /// Called once a second: send handshakes that waited for shortMessage to start,
    /// and repeat CONNECT while waiting, in case the friend was not listening yet.
    func handshakeTick() {
        if !pendingHandshake.isEmpty, !link.identity.isEmpty {
            let todo = pendingHandshake
            pendingHandshake = []
            for (kind, md5) in todo { sendHandshake(kind, to: md5) }
        }
        handshakeTicks += 1
        if showNewGameWizard, newGameWizardStep == 1, ownQR == nil, !loadingWizardQR,
           link.identityLoaded {
            loadingWizardQR = true
            link.ownQR { [weak self] data in
                guard let self else { return }
                self.loadingWizardQR = false
                if let data, let image = NSImage(data: data) {
                    self.ownQR = image
                    self.ownQRData = data
                }
            }
        }
        if handshakeTicks % 5 == 0, friendSetup, !gameStarted, !theirShipsReady, !myShipsReady,
           let opp = opponentMD5, opp != GameModel.builtInOpponentMD5, !peerSupportsPackets(opp) {
            sendHandshake("CONNECT", to: opp, reliable: false)
        }
        // Once I pressed Ships ready, keep repeating READY for older builds until the friend has shown
        // they are in the game (protocol 3+ peers recover READY through numbered packets + SYNC/REQ).
        if handshakeTicks % 5 == 0, friendSetup, !soloPlay, myShipsReady,
           !friendShowedInGame,
           let opp = opponentMD5, opp != GameModel.builtInOpponentMD5, !peerSupportsPackets(opp) {
            sendHandshake("READY", to: opp, reliable: false)
        }
        if handshakeTicks % 5 == 0, friendSetup, !soloPlay, gameStarted,
           let coin = coinFirstID, iTossTheCoin, myMarks.isEmpty, theirMarks.isEmpty,
           let opp = opponentMD5, let gid = gameID, !peerSupportsPackets(opp) {
            sendGameText(to: opp, text: "\(gid) FIRST \(coin)") { _, _ in }
        }
        if handshakeTicks % 50 == 0 { resendMySunkShipsIfNeeded() }
        if handshakeTicks % 10 == 0 { sendMyNameIfNeeded() }
        if handshakeTicks % 15 == 0 {
            sendHeartbeatIfNeeded()
            // Also correct locally, so a turn that drifted is fixed even if no heartbeat arrives.
            if pendingShotCell == nil { correctTurnFromShots() }
        }
        if !soloPlay, friendSetup || awaitingFriendConnection || gameStarted,
           let opp = opponentMD5?.lowercased(), opp != GameModel.builtInOpponentMD5,
           opp != link.identity.lowercased(), peerSupportsPackets(opp) {
            sendPacketSync(to: opp)
            if packetInPeerID == opp, let maxBuf = packetInBuffer.keys.max(), maxBuf >= packetInNextSeq {
                requestMissingPackets(from: opp, epoch: packetInEpoch, upTo: maxBuf - 1)
            }
        }
    }
    private var handshakeTicks = 0
    private var loadingWizardQR = false

    // MARK: heartbeat

    /// The last HIT/MISS answer I sent for a shot at my ships, like "MISSC4", so a friend who missed it can recover it.
    var lastAnswerSent: String?

    func heartbeatText() -> String? {
        guard let gid = gameID else { return nil }
        let turn = turnID ?? "-"
        let coin = coinFirstID ?? "-"
        let ready = (myShipsReady || gameStarted) ? "1" : "0"
        let started = gameStarted ? "1" : "0"
        let pending = pendingShotCell?.uppercased() ?? "-"
        let answer = lastAnswerSent ?? "-"
        return "\(gid) BEAT \(turn) \(coin) \(ready) \(started) \(pending) \(answer)"
    }

    func sendHeartbeatIfNeeded() {
        guard !soloPlay, friendSetup || awaitingFriendConnection || gameStarted,
              let opp = opponentMD5?.lowercased(), opp != GameModel.builtInOpponentMD5,
              opp != link.identity.lowercased(), let text = heartbeatText() else { return }
        sendGameText(to: opp, text: text) { _, _ in }
        sendProtoVersion(to: opp)
    }

    // MARK: protocol version

    /// The friend's protocol version, by friend id. Missing means that friend never sent one.
    @Published var friendProtoVersions: [String: Int] = [:]
    /// When this computer first heard from each friend in this run, to allow time for their PROTO to arrive.
    private var firstHeardFromFriend: [String: Date] = [:]
    private var lastProtoSent = Date.distantPast
    private var loggedProtoNotice: String? = nil

    func noteHeardFromFriend(_ senderID: String) {
        guard !senderID.isEmpty, firstHeardFromFriend[senderID] == nil else { return }
        firstHeardFromFriend[senderID] = Date()
    }

    /// Sends "<game id> PROTO <version>" at most every 10 seconds (or immediately when forced).
    func sendProtoVersion(to opp: String, force: Bool = false) {
        guard (force || Date().timeIntervalSince(lastProtoSent) >= 10),
              let gid = GameModel.gameID(myID: link.identity, opponentID: opp) else { return }
        lastProtoSent = Date()
        sendGameText(to: opp, text: "\(gid) PROTO \(GameModel.protocolVersion)") { _, _ in }
    }

    func receiveProto(version: Int, game: String, senderID: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased() else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == game else {
            DebugLog.log("PROTO ignored from \(senderID.prefix(8)): not this pair")
            return
        }
        noteHeardFromFriend(senderID)
        let changed = friendProtoVersions[senderID] != version
        if changed {
            friendProtoVersions[senderID] = version
            DebugLog.log("PROTO from \(senderID.prefix(8)): friend version \(version), mine \(GameModel.protocolVersion)\(version == GameModel.protocolVersion ? " (match)" : " (MISMATCH)")")
            save()
        }
        if version >= 3 {
            if changed || Date().timeIntervalSince(lastProtoSent) >= 2 {
                sendProtoVersion(to: senderID, force: true)
            }
            sendPacketSync(to: senderID, force: changed)
        }
    }

    /// Warning shown when the friend's protocol version differs, or the friend never sent one. Nil when they match.
    var protocolNotice: String? {
        guard !soloPlay, let opp = opponentMD5?.lowercased(), opp != GameModel.builtInOpponentMD5,
              friendSetup || awaitingFriendConnection || gameStarted else { return nil }
        let mine = GameModel.protocolVersion
        let who = friendDisplayName(opp)
        var notice: String? = nil
        if let theirs = friendProtoVersions[opp] {
            if theirs != mine { notice = "Protocol mismatch: this computer uses protocol \(mine), \(who) uses protocol \(theirs)." }
        } else if let first = firstHeardFromFriend[opp], Date().timeIntervalSince(first) > 20 {
            notice = "\(who) has not sent a protocol version, so they are using an older protocol than this computer (protocol \(mine))."
        }
        if notice != loggedProtoNotice {
            loggedProtoNotice = notice
            DebugLog.log("PROTO check: mine \(mine), friend \(opp.prefix(8)) \(friendProtoVersions[opp].map(String.init) ?? "none received"); \(notice ?? "versions match or still waiting")")
        }
        return notice
    }

    /// Whose turn it is, worked out from the coin toss and the shots recorded on this computer.
    /// One shot per turn: the first shooter has fired as many shots as they have received; the other has received one more.
    func expectedTurnFromShots() -> String? {
        guard friendSetup, !soloPlay, gameStarted, let coin = coinFirstID, let gid = gameID else { return nil }
        let me = link.identity.lowercased()
        guard let opp = gid.split(separator: "-").map(String.init).first(where: { $0 != me }) else { return nil }
        let fired = Set(shotsFiredCells).count
        let received = Set(shotsReceivedCells).count
        let mine: Bool
        if coin == me {
            mine = fired <= received
        } else {
            mine = received > fired
        }
        return mine ? me : opp
    }

    func receiveHeartbeat(_ beat: GameModel.Heartbeat, senderID: String) {
        guard !soloPlay, !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == beat.game else { return }
        let isCurrent = opponentMD5?.lowercased() == senderID
        guard isCurrent || awaitingFriendConnection else { return }
        if !isCurrent { return }

        // Readiness: the friend says they are ready (or already started).
        if (beat.ready || beat.started), !theirShipsReady, friendSetup || awaitingFriendConnection {
            if awaitingFriendConnection {
                friendConnected(senderID, name: friendDisplayName(senderID), tellThem: false)
            }
            theirShipsReady = true
            if !gameStarted { status = friendSetupStatus }
            beginFriendGameIfBothReady()
            save()
        }
        // The friend started, so both were ready.
        if beat.started, !gameStarted, friendSetup, myShipsReady {
            theirShipsReady = true
            beginFriendGameIfBothReady()
        }
        guard gameStarted else { return }

        // Coin toss missed: take the friend's toss.
        if coinFirstID == nil, let coin = beat.coin {
            applyCoin(coin, announce: false)
        }

        // My shot whose result never arrived: the friend's last answer may be that result.
        if let pending = pendingShotCell?.uppercased(), let answer = beat.answer,
           answer.hasPrefix("HIT") || answer.hasPrefix("MISS") {
            let hit = answer.hasPrefix("HIT")
            let cell = String(answer.dropFirst(hit ? 3 : 4))
            if cell == pending {
                applyMessage(senderID: senderID, sender: friendDisplayName(senderID), text: "\(beat.game) \(hit ? "HIT" : "MISS") \(cell)")
            }
        }

        // The friend's shot that never arrived here, or whose answer never reached the friend.
        if let pending = beat.pending, pendingShotCell == nil, let cell = parseCell(pending) {
            let k = key(row: cell.row, col: cell.col)
            if myMarks[k] == nil {
                applyMessage(senderID: senderID, sender: friendDisplayName(senderID), text: "\(beat.game) SHOT \(pending)")
            } else if let opp = opponentMD5, let gid = gameID {
                // Already answered: send the answer again in case it was lost.
                let hit = myMarks[k] == .hit
                sendGameText(to: opp, text: GameModel.outgoingResult(gameID: gid, hit: hit, cell: pending)) { _, _ in }
            }
        }

        // Neither side is waiting on a shot result: agree on the turn from the recorded shots.
        if pendingShotCell == nil, beat.pending == nil { correctTurnFromShots() }
    }

    func noteShotFired(_ k: String) {
        if friendSetup, !soloPlay, !shotsFiredCells.contains(k) { shotsFiredCells.append(k) }
    }

    func noteShotReceived(_ k: String) {
        if friendSetup, !soloPlay, !shotsReceivedCells.contains(k) { shotsReceivedCells.append(k) }
    }

    /// Put the turn where the coin toss and the recorded shots say it is.
    func correctTurnFromShots() {
        guard pendingShotCell == nil, let expected = expectedTurnFromShots(), turnID != expected else { return }
        let wasMine = isMyTurn
        turnID = expected
        if isMyTurn && !wasMine {
            view = .theirs
            status = "Your turn."
        } else if !isMyTurn && wasMine {
            status = "Their turn."
        }
        save()
        fireQueuedShotIfReady()
    }

    // MARK: player names

    /// Save this player's own name and tell the current friend, if any.
    func setMyName(_ raw: String) {
        let name = GameModel.cleanName(raw)
        myName = name
        UserDefaults.standard.set(name, forKey: "myPlayerName")
        sentNameTo = nil
        sendMyNameIfNeeded(force: true)
    }

    /// Friends are not named by typing: the name shown is the one the friend saved and sent.
    /// A local nickname is only a stand-in until that arrives, and one that is just this player's
    /// own name was almost certainly typed into the wrong field, so it is never used.
    func localNickname(for id: String) -> String? {
        guard let n = friendNicknames[id], !n.isEmpty else { return nil }
        let mine = GameModel.cleanName(myName)
        if !mine.isEmpty, n.caseInsensitiveCompare(mine) == .orderedSame { return nil }
        return n
    }

    /// The name to show for a friend: the name they saved and sent, else their contact name unless
    /// it is just the app name "Battleship Radar", else a short id.
    func friendDisplayName(_ md5: String) -> String {
        let id = md5.lowercased()
        if id == GameModel.builtInOpponentMD5 { return "CLI Opponent" }
        if let n = friendNames[id], !n.isEmpty { return n }
        // No typed nicknames: a friend's name comes over the protocol.
        let contact = contacts.first { $0.md5.lowercased() == id }?.name ?? ""
        if !contact.isEmpty && contact != "Battleship Radar" { return contact }
        return id.isEmpty ? "your friend" : "Friend " + String(id.prefix(6))
    }

    /// The friend whose name can be edited now: the opponent, if it is a real friend.
    var editableFriendID: String? {
        guard !soloPlay, let opp = opponentMD5?.lowercased(), !opp.isEmpty,
              opp != GameModel.builtInOpponentMD5, opp != link.identity.lowercased() else { return nil }
        return opp
    }

    /// Give the current friend a name on this computer (empty clears it).
    func setFriendNickname(_ raw: String) {
        guard let id = editableFriendID else { return }
        let name = GameModel.cleanName(raw)
        if name.isEmpty { friendNicknames.removeValue(forKey: id) } else { friendNicknames[id] = name }
        UserDefaults.standard.set(friendNicknames, forKey: "friendNicknames")
    }

    func loadFriendNameDraft() {
        guard let id = editableFriendID else { friendNameDraft = ""; return }
        if let n = friendNames[id], !n.isEmpty { friendNameDraft = n; return }
        friendNameDraft = localNickname(for: id) ?? ""
    }

    /// Name shown in status lines for a sender.
    func displaySender(senderID: String, fallback: String) -> String {
        let id = senderID.lowercased()
        if id == GameModel.builtInOpponentMD5 { return fallback }
        if let n = friendNames[id], !n.isEmpty { return n }
        // No typed nicknames: a friend's name comes over the protocol.
        if fallback == "Battleship Radar" { return friendDisplayName(id) }
        return fallback
    }

    private var sentNameTo: String?
    private var nameSends = 0

    /// Tell the current friend my name (a few times per connection, in case one is missed).
    func sendMyNameIfNeeded(force: Bool = false) {
        guard !soloPlay, !myName.isEmpty, let opp = opponentMD5?.lowercased(),
              opp != GameModel.builtInOpponentMD5, opp != link.identity.lowercased(), let gid = gameID else { return }
        // Also during a started game, so a name saved mid-game still reaches the friend.
        guard friendSetup || awaitingFriendConnection || gameStarted else { return }
        if sentNameTo != opp { sentNameTo = opp; nameSends = 0 }
        guard force || nameSends < 3 else { return }
        nameSends += 1
        let text = GameModel.outgoingName(gameID: gid, name: myName)
        if lastReliableNameSent?.peer != opp || lastReliableNameSent?.name != myName {
            lastReliableNameSent = (opp, myName)
            sendReliableGameText(to: opp, text: text) { _, _ in }
        } else if !peerSupportsPackets(opp) {
            sendGameText(to: opp, text: text) { _, _ in }
        }
    }

    private var answeredName: Set<String> = []

    /// A real friend is connected (not the built-in computer opponent), so chat can be sent.
    var canChat: Bool {
        guard !soloPlay, let opp = opponentMD5?.lowercased(), !opp.isEmpty else { return false }
        return opp != GameModel.builtInOpponentMD5 && opp != link.identity.lowercased() && gameID != nil
    }

    /// Forget the chat when a different friend becomes the opponent.
    func chatFriendChangedIfNeeded() {
        let opp = opponentMD5?.lowercased()
        if let c = chatFriend, let opp, c != opp {
            chatLines = []
            chatNote = ""
        }
        if let opp, !opp.isEmpty { chatFriend = opp }
    }

    /// Send one chat line to the friend over the same path as game messages (nearby, else relay).
    func sendChat(_ raw: String) {
        let body = GameModel.cleanChat(raw)
        guard !body.isEmpty else { return }
        guard canChat, let opp = opponentMD5?.lowercased(), let gid = gameID else {
            chatNote = "Connect a friend to chat."
            return
        }
        chatFriendChangedIfNeeded()
        let token = String(Int(Date().timeIntervalSince1970 * 1000)) + String(Int.random(in: 100...999))
        let line = ChatLine(id: "me:" + token, mine: true, who: "You", text: body)
        chatLines.append(line)
        chatNote = ""
        DebugLog.log("CHAT sending to \(opp.prefix(8)) token=\(token)")
        let willRetryViaPackets = peerSupportsPackets(opp)
        sendReliableGameText(to: opp, text: GameModel.outgoingChat(gameID: gid, token: token, text: body)) { [weak self] ok, detail in
            guard let self else { return }
            if !ok {
                self.chatNote = willRetryViaPackets ? "Queued — will resend when reconnected." : "Not delivered: \(detail)"
                DebugLog.log("CHAT send failed token=\(token): \(detail)")
            }
        }
    }

    func receiveChat(_ body: String, token: String, game: String, senderID: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == game else {
            DebugLog.log("CHAT ignored from \(senderID.prefix(8)): not this pair")
            return
        }
        if let opp = opponentMD5?.lowercased(), !opp.isEmpty, opp != senderID, opp != GameModel.builtInOpponentMD5 {
            DebugLog.log("CHAT ignored from \(senderID.prefix(8)): not the current friend")
            return
        }
        let key = senderID + ":" + token
        guard !seenChatTokens.contains(key) else { return }
        seenChatTokens.insert(key)
        chatFriend = senderID
        chatLines.append(ChatLine(id: key, mine: false, who: friendDisplayName(senderID), text: body))
        if chatLines.count > 300 { chatLines.removeFirst(chatLines.count - 300) }
        DebugLog.log("CHAT received from \(senderID.prefix(8)) token=\(token)")
        save()
    }

    func receiveFriendName(_ name: String, game: String, senderID: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == game else { return }
        // The game id is made from this computer's id and the sender's id, so a NAME that matches it
        // was addressed to this computer by that sender. Keep it whatever this computer is doing now:
        // playing the computer, waiting, or in the middle of a game.
        if friendNames[senderID] != name {
            friendNames[senderID] = name
            UserDefaults.standard.set(friendNames, forKey: "friendNames")
        }
        // A local nickname that is just my own name would hide the name they sent; drop it.
        if friendNicknames[senderID] != nil, localNickname(for: senderID) == nil {
            friendNicknames.removeValue(forKey: senderID)
            UserDefaults.standard.set(friendNicknames, forKey: "friendNicknames")
            if editableFriendID == senderID { loadFriendNameDraft() }
        }
        // Reply with my own name once per friend, so both sides learn each other's names.
        if !answeredName.contains(senderID), !myName.isEmpty {
            answeredName.insert(senderID)
            sendMyNameIfNeeded(force: true)
        }
    }

    /// A friend is connected: close the wizard and ask this player to set up ships.
    func friendConnected(_ md5: String, name: String, tellThem: Bool) {
        let md5 = md5.lowercased()
        guard !md5.isEmpty, md5 != link.identity.lowercased() else { return }
        soloPlay = false
        if opponentMD5?.lowercased() != md5 {
            opponentMD5 = md5
            UserDefaults.standard.set(md5, forKey: "opponentMD5")
            turnID = nil
        }
        awaitingFriendConnection = false
        showNewGameWizard = false
        if gameStarted && !friendSetup {
            // Nothing to set up.
        }
        friendSetup = true
        view = .mine
        if tellThem { sendHandshake("CONNECT", to: md5) }
        if myShipsReady { sendHandshake("READY", to: md5) }
        status = friendSetupStatus
        link.contacts { [weak self] list in self?.contacts = list }
        sendProtoVersion(to: md5, force: true)
        sendMyNameIfNeeded(force: true)
        beginFriendGameIfBothReady()
        save()
    }

    func handleHandshake(_ kind: String, game: String?, senderID: String, sender rawSender: String) {
        stopNewGameRepeats(from: senderID, why: kind)
        let sender = displaySender(senderID: senderID, fallback: rawSender)
        guard !senderID.isEmpty else { return }
        let isCurrentOpponent = opponentMD5?.lowercased() == senderID
        if awaitingFriendConnection {
            guard senderID != GameModel.builtInOpponentMD5 else { return }
            if let game, let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), game != mine {
                status = "Ignored a message for another game from \(sender)"
                return
            }
            // Reply with CONNECT only if they may not know me yet; CONNECT gets a CONNECT back once.
            friendConnected(senderID, name: sender, tellThem: false)
        } else if friendSetup && isCurrentOpponent {
            // Already connected.
        } else if !isCurrentOpponent {
            status = "Ignored a game message from \(sender), who is not the opponent"
            return
        } else if gameStarted {
            return
        } else {
            friendSetup = true
        }
        if kind == "CONNECT" {
            // Let the sender know I am here too (once per connection).
            if !answeredConnect.contains(senderID) {
                answeredConnect.insert(senderID)
                sendHandshake("CONNECT", to: senderID)
            }
            if myShipsReady { sendHandshake("READY", to: senderID) }
        } else if kind == "READY" {
            theirShipsReady = true
            DebugLog.log("READY theirs received; myReady=\(myShipsReady) gameStarted=\(gameStarted)")
            if !answeredConnect.contains(senderID) {
                answeredConnect.insert(senderID)
                sendHandshake("CONNECT", to: senderID)
            }
        }
        sendMyNameIfNeeded()
        if !gameStarted { status = friendSetupStatus }
        beginFriendGameIfBothReady()
        save()
    }
    private var answeredConnect: Set<String> = []

    /// True once the friend has sent something that only a started game produces.
    var friendShowedInGame: Bool {
        !myMarks.isEmpty || !theirMarks.isEmpty || pendingShotCell != nil
    }

    /// "Ships ready": this player's ships are set up and locked. Play starts when the friend is ready too.
    func shipsReady() {
        let missing = ShipKind.allCases.filter { k in !ships.contains { $0.kind == k } }
        guard missing.isEmpty else {
            status = "Place all five ships before saying ready. Missing: " + missing.map { $0.title }.joined(separator: ", ") + "."
            return
        }
        myShipsReady = true
        DebugLog.log("READY mine pressed; theirReady=\(theirShipsReady)")
        // Ships ready: show Their view straight away, even while waiting for the friend.
        view = .theirs
        showNewGameWizard = false
        if let opp = opponentMD5, !soloPlay { sendHandshake("READY", to: opp) }
        status = friendSetupStatus
        beginFriendGameIfBothReady()
        save()
    }

    func beginFriendGameIfBothReady() {
        guard friendSetup, !gameStarted, myShipsReady, theirShipsReady else { return }
        startGame()
    }

    func receivePacket(_ pkt: GameModel.Packet, senderID: String, sender: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == pkt.game else {
            DebugLog.log("PKT ignored from \(senderID.prefix(8)): not this pair")
            return
        }
        let isCurrent = opponentMD5?.lowercased() == senderID
        guard isCurrent || awaitingFriendConnection || opponentMD5 == nil || opponentMD5?.lowercased() == GameModel.builtInOpponentMD5 else {
            DebugLog.log("PKT ignored from \(senderID.prefix(8)): not the current opponent")
            return
        }
        if (friendProtoVersions[senderID] ?? 0) < GameModel.protocolVersion {
            friendProtoVersions[senderID] = GameModel.protocolVersion
            sendProtoVersion(to: senderID, force: true)
        }
        if packetInPeerID != senderID {
            packetInPeerID = senderID
            packetInEpoch = pkt.epoch
            packetInNextSeq = 1
            packetInBuffer = [:]
        } else if pkt.epoch < packetInEpoch {
            DebugLog.log("PKT stale ignored from \(senderID.prefix(8)) epoch=\(pkt.epoch) < \(packetInEpoch)")
            return
        } else if pkt.epoch > packetInEpoch {
            DebugLog.log("PKT new epoch from \(senderID.prefix(8)) \(packetInEpoch) -> \(pkt.epoch)")
            packetInEpoch = pkt.epoch
            packetInNextSeq = 1
            packetInBuffer = [:]
        }
        if pkt.seq < packetInNextSeq {
            DebugLog.log("PKT duplicate ignored from \(senderID.prefix(8)) epoch=\(pkt.epoch) seq=\(pkt.seq) < next=\(packetInNextSeq)")
            return
        }
        if pkt.seq == packetInNextSeq {
            packetInNextSeq += 1
            DebugLog.log("PKT deliver from=\(senderID.prefix(8)) epoch=\(pkt.epoch) seq=\(pkt.seq)")
            applyUnwrappedMessage(senderID: senderID, sender: sender, text: pkt.payload)
            while let buffered = packetInBuffer.removeValue(forKey: packetInNextSeq) {
                let s = packetInNextSeq
                packetInNextSeq += 1
                DebugLog.log("PKT drain buffered from=\(senderID.prefix(8)) epoch=\(pkt.epoch) seq=\(s)")
                applyUnwrappedMessage(senderID: senderID, sender: sender, text: buffered)
            }
            save()
            if let maxBuf = packetInBuffer.keys.max(), maxBuf >= packetInNextSeq {
                requestMissingPackets(from: senderID, epoch: packetInEpoch, upTo: maxBuf - 1, force: true)
            }
        } else {
            packetInBuffer[pkt.seq] = pkt.payload
            DebugLog.log("PKT buffered out-of-order from=\(senderID.prefix(8)) epoch=\(pkt.epoch) seq=\(pkt.seq) expected=\(packetInNextSeq)")
            save()
            requestMissingPackets(from: senderID, epoch: packetInEpoch, upTo: pkt.seq - 1)
        }
    }

    func receivePacketRequest(_ req: GameModel.PacketRequest, senderID: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == req.game else { return }
        if (friendProtoVersions[senderID] ?? 0) < GameModel.protocolVersion {
            friendProtoVersions[senderID] = GameModel.protocolVersion
            save()
        }
        guard packetOutPeerID == senderID, packetOutEpoch == req.epoch else {
            DebugLog.log("PKT REQ epoch mismatch from=\(senderID.prefix(8)) req=\(req.epoch) mine=\(packetOutEpoch)")
            sendPacketSync(to: senderID, force: true)
            return
        }
        for seq in req.seqs.prefix(20) {
            guard let payload = packetSent[seq] else {
                DebugLog.log("PKT REQ missing from history to=\(senderID.prefix(8)) epoch=\(req.epoch) seq=\(seq)")
                continue
            }
            DebugLog.log("PKT resend to=\(senderID.prefix(8)) epoch=\(req.epoch) seq=\(seq)")
            let wire = GameModel.outgoingPacket(gameID: req.game, epoch: packetOutEpoch, seq: seq, payload: payload)
            sendGameText(to: senderID, text: wire) { _, _ in }
        }
    }

    func receivePacketSync(_ sync: GameModel.PacketSync, senderID: String) {
        guard !senderID.isEmpty, senderID != link.identity.lowercased(),
              senderID != GameModel.builtInOpponentMD5 else { return }
        guard let mine = GameModel.gameID(myID: link.identity, opponentID: senderID), mine == sync.game else { return }
        let isCurrent = opponentMD5?.lowercased() == senderID
        guard isCurrent || awaitingFriendConnection else { return }
        if (friendProtoVersions[senderID] ?? 0) < GameModel.protocolVersion {
            friendProtoVersions[senderID] = GameModel.protocolVersion
            save()
        }
        guard sync.lastSeq > 0 else { return }
        if packetInPeerID != senderID || sync.epoch > packetInEpoch {
            packetInPeerID = senderID
            packetInEpoch = sync.epoch
            packetInNextSeq = 1
            packetInBuffer = [:]
            save()
        }
        if sync.epoch == packetInEpoch && sync.lastSeq >= packetInNextSeq {
            requestMissingPackets(from: senderID, epoch: packetInEpoch, upTo: sync.lastSeq)
        }
    }

    func applyMessage(senderID: String, sender: String, text: String) {
        let from = senderID.lowercased()
        noteHeardFromFriend(from)
        DebugLog.log("IN from=\(senderID.prefix(8)) text=\(text) solo=\(soloPlay) | \(debugState())")
        if let pkt = GameModel.parsePacket(text) {
            receivePacket(pkt, senderID: from, sender: sender)
            return
        }
        if let req = GameModel.parsePacketRequest(text) {
            receivePacketRequest(req, senderID: from)
            return
        }
        if let sync = GameModel.parsePacketSync(text) {
            receivePacketSync(sync, senderID: from)
            return
        }
        applyUnwrappedMessage(senderID: senderID, sender: sender, text: text)
    }

    func applyUnwrappedMessage(senderID: String, sender: String, text: String) {
        // A friend's NAME is only about who they are, so keep it even while playing the computer.
        if let named = GameModel.parseNameMessage(text) {
            receiveFriendName(named.name, game: named.game, senderID: senderID.lowercased())
            return
        }
        if let proto = GameModel.parseProto(text) {
            receiveProto(version: proto.version, game: proto.game, senderID: senderID.lowercased())
            return
        }
        if let reset = GameModel.parseNewGame(text) {
            receiveNewGame(game: reset.game, token: reset.token, senderID: senderID.lowercased())
            return
        }
        if let chat = GameModel.parseChatMessage(text) {
            receiveChat(chat.body, token: chat.token, game: chat.game, senderID: senderID.lowercased())
            return
        }
        if soloPlay { return }
        if let beat = GameModel.parseHeartbeat(text) {
            receiveHeartbeat(beat, senderID: senderID.lowercased())
            return
        }
        let sender = displaySender(senderID: senderID, fallback: sender)
        let parsed = GameModel.parseGameMessage(text)
        let tag: String?
        switch parsed {
        case .incomingShot(let g, _), .result(let g, _, _), .handshake(let g, _), .coin(let g, _), .sunkShip(let g, _, _, _), .shipHit(let g, _): tag = g
        case .newGame:
            return // handled above
        case .otherGame(let game):
            status = "Ignored a message for another game (\(game)) from \(sender)"
            return
        case .notAGameMessage:
            status = "Message from \(sender): \(text)"
            return
        }
        let from = senderID.lowercased()
        if case .handshake(let g, let kind) = parsed {
            // A CONNECT names the sender's pair, which differs from the current opponent's pair.
            handleHandshake(kind, game: g, senderID: from, sender: sender)
            return
        }
        if case .coin(_, let firstID) = parsed {
            if let why = gameMismatch(tag) {
                status = "Ignored a coin toss from \(sender): \(why)"
                return
            }
            if let opp = opponentMD5?.lowercased(), !from.isEmpty, from != opp { return }
            if !gameStarted, friendSetup, myShipsReady, theirShipsReady {
                startGame()
            }
            applyCoin(firstID, announce: false)
            return
        }
        if case .sunkShip(let g, let kindName, let cellText, let horizontal) = parsed {
            if let why = gameMismatch(g) {
                status = "Ignored a sunk-ship report from \(sender): \(why)"
                return
            }
            if let opp = opponentMD5?.lowercased(), !from.isEmpty, from != opp { return }
            recordEnemySunk(kindName: kindName, cellText: cellText, horizontal: horizontal)
            return
        }
        if case .shipHit(let g, let kindName) = parsed {
            if gameMismatch(g) != nil { return }
            if let opp = opponentMD5?.lowercased(), !from.isEmpty, from != opp { return }
            if let kind = ShipKind(rawValue: kindName), enemyShips[kind.rawValue] != .sunk {
                enemyShips[kind.rawValue] = .hit
                save()
            }
            return
        }
        if let why = gameMismatch(tag) {
            status = "Ignored a message from \(sender): \(why)"
            return
        }
        if let opp = opponentMD5?.lowercased(), !from.isEmpty, from != opp {
            // A friend who imported my QR and fired: accept them if I am waiting for a friend.
            if awaitingFriendConnection, case .incomingShot = parsed, from != GameModel.builtInOpponentMD5 {
                friendConnected(from, name: sender, tellThem: false)
            } else {
                status = "Ignored a game message from \(sender), who is not the opponent"
                return
            }
        }
        if friendSetup, !gameStarted, case .incomingShot = parsed {
            // The friend fired, so they are ready. Start if I am ready too.
            theirShipsReady = true
            if myShipsReady { beginFriendGameIfBothReady() }
        }
        switch parsed {
        case .incomingShot(_, let cellText):
            // A shot at my ships goes on My view, whichever view is showing.
            guard let cell = parseCell(cellText) else {
                status = "Message from \(sender): \(text)"
                return
            }
            let k = key(row: cell.row, col: cell.col)
            let name = cellName(row: cell.row, col: cell.col)
            let already = myMarks[k]
            // A shot at a square the friend already fired at is a repeat (resent after a lost answer). Answer it again, but it is not a new shot.
            let repeatedShot = friendSetup && !soloPlay && gameStarted && shotsReceivedCells.contains(k)
            if friendSetup, !soloPlay, gameStarted, isMyTurn, pendingShotCell == nil, already == nil {
                status = "Ignored an out-of-turn shot at \(name) from \(sender)."
                DebugLog.log("SHOT ignored out-of-turn \(name) | \(debugState())")
                return
            }
            let hit = already == .hit || (already == nil && ship(at: cell.row, col: cell.col) != nil)
            if already == nil {
                myMarks[k] = hit ? .hit : .miss
            }
            if !repeatedShot { noteShotReceived(k) }
            SoundPlayer.shared.play(.cannon)
            SoundPlayer.shared.impact(hit: hit, after: 0.35)
            if repeatedShot {
                DebugLog.log("SHOT repeat \(name) answered again, turn unchanged | \(debugState())")
            } else if friendSetup, !soloPlay, gameStarted, pendingShotCell != nil {
                // Crossed shots: my own shot is still waiting for its result. Decide the turn when that result is in.
                DebugLog.log("SHOT crossed \(name) while my shot \(pendingShotCell ?? "") is pending | \(debugState())")
            } else if friendSetup, !soloPlay, gameStarted, expectedTurnFromShots() != nil {
                if turnID != expectedTurnFromShots() { correctTurnFromShots() } else { fireQueuedShotIfReady() }
            } else {
                // The player who received and resolved a shot gets the next turn.
                setTurn(mine: true)
            }
            status = "\(sender) fired at \(name): \(hit ? "hit" : "miss"). \(isMyTurn ? "Your turn." : "Waiting for the result of my shot.")"
            save()
            if pendingShotCell == nil { fireQueuedShotIfReady() }
            lastAnswerSent = "\(hit ? "HIT" : "MISS")\(name)"
            // Reply with HIT or MISS over shortMessage.
            let replyTo = !senderID.isEmpty ? senderID.lowercased() : (opponentMD5?.lowercased() ?? "")
            if let gid = gameID, !replyTo.isEmpty {
                let replyText = GameModel.outgoingResult(gameID: gid, hit: hit, cell: name)
                if repeatedShot {
                    sendGameText(to: replyTo, text: replyText) { _, _ in }
                } else {
                    sendReliableGameText(to: replyTo, text: replyText) { [weak self] ok, detail in
                        guard let self, !ok else { return }
                        self.status = "\(sender) fired at \(name): \(hit ? "hit" : "miss") (reply failed: \(detail)). Your turn."
                    }
                }
                // Their view can only draw a sunk ship if it knows where that ship is.
                sendMySunkShips(to: replyTo)
            }
        case .result(_, let hit, let cellText):
            // A result of my shot goes on Their view (their waters).
            // Fall back to the remembered pending shot cell if the reply omitted the cell.
            let wasWaiting = pendingShotCell != nil
            if friendSetup, !soloPlay, gameStarted {
                // A result only counts for the shot that is waiting for it.
                guard let pending = pendingShotCell?.uppercased() else {
                    DebugLog.log("RESULT ignored: no shot waiting (\(cellText ?? "no cell")) | \(debugState())")
                    return
                }
                if let c = cellText?.uppercased(), c != pending {
                    DebugLog.log("RESULT ignored: \(c) does not answer my shot \(pending) | \(debugState())")
                    return
                }
            }
            let resolvedText = cellText ?? pendingShotCell ?? ""
            guard let cell = parseCell(resolvedText) else {
                status = "Message from \(sender): \(text)"
                return
            }
            let k = key(row: cell.row, col: cell.col)
            let name = cellName(row: cell.row, col: cell.col)
            theirMarks[k] = hit ? .hit : .miss
            SoundPlayer.shared.impact(hit: hit, after: 0)
            if cellText == nil || pendingShotCell?.uppercased() == name {
                pendingShotCell = nil
            }
            if wasWaiting {
                noteShotFired(k)
                if friendSetup, !soloPlay, expectedTurnFromShots() != nil {
                    // Whose turn it is follows from the coin toss and the shots each side completed,
                    // so crossed shots cannot leave both sides waiting.
                    setTurn(mine: false)
                    turnID = expectedTurnFromShots()
                    DebugLog.log("TURN from shots: fired=\(Set(shotsFiredCells).count) received=\(Set(shotsReceivedCells).count) turn=\(turnID?.prefix(8) ?? "nil") myTurn=\(isMyTurn)")
                    if isMyTurn { view = .theirs }
                } else {
                    // One shot per turn: after the result, the friend shoots.
                    setTurn(mine: false)
                }
            }
            status = "\(hit ? "Hit" : "Miss") at \(name) on their waters (from \(sender)). \(wasWaiting ? (isMyTurn ? "Your turn." : "Their turn.") : "")"
            loadKnownEnemyShips()
            refreshEnemySidebar()
            save()
            fireQueuedShotIfReady()
        default:
            return
        }
    }

    /// Use the existing CLI Opponent account for one-person play, without sending through the relay.
    func playComputer() {
        soloPlay = true
        awaitingFriendConnection = false
        friendSetup = false
        myShipsReady = false
        theirShipsReady = false
        opponentMD5 = GameModel.builtInOpponentMD5
        UserDefaults.standard.set(opponentMD5, forKey: "opponentMD5")
        if computerShips.isEmpty { computerShips = randomFleet() }
        myMarks = [:]
        theirMarks = [:]
        pendingShotCell = nil
        enemyShips = [:]
        if gameStarted {
            turnID = firstShooterID
            if isMyTurn {
                view = .theirs
                status = "One-person play against CLI Opponent. You shoot first."
            } else {
                status = "One-person play against CLI Opponent. The computer shoots first."
                save()
                computerFire()
                return
            }
        } else {
            status = "One-person play against CLI Opponent. Place your ships, then start the game."
        }
        save()
    }

    func resolveSoloShot(row: Int, col: Int, name: String) {
        SoundPlayer.shared.play(.cannon)
        if computerShips.isEmpty { computerShips = randomFleet() }
        let hit = computerShips.contains { ship in ship.cells.contains { $0.row == row && $0.col == col } }
        theirMarks[key(row: row, col: col)] = hit ? .hit : .miss
        SoundPlayer.shared.impact(hit: hit, after: 0.45)
        pendingShotCell = nil
        // The defender resolves the shot and gets the next turn.
        setTurn(mine: false)
        status = "\(hit ? "Hit" : "Miss") at \(name) on their waters."
        refreshEnemySidebar()
        save()
        computerFire()
    }

    func computerFire() {
        guard soloPlay, gameStarted, !isMyTurn else { return }
        guard let target = computerTarget() else { return }
        let hit = ship(at: target.row, col: target.col) != nil
        let name = cellName(row: target.row, col: target.col)
        myMarks[key(row: target.row, col: target.col)] = hit ? .hit : .miss
        SoundPlayer.shared.play(.cannon)
        SoundPlayer.shared.impact(hit: hit, after: 0.35)
        setTurn(mine: true)
        status = "CLI Opponent fired at \(name): \(hit ? "hit" : "miss"). Your turn."
        save()
        fireQueuedShotIfReady()
    }

    /// Send a shot that was clicked while it was not my turn.
    func fireQueuedShotIfReady() {
        guard let queued = queuedShotCell else { return }
        guard gameStarted, opponentMD5 != nil, isMyTurn, pendingShotCell == nil else { return }
        guard let cell = parseCell(queued) else {
            queuedShotCell = nil
            return
        }
        let k = key(row: cell.row, col: cell.col)
        if theirMarks[k] != nil {
            queuedShotCell = nil
            status = "Queued shot \(queued) was already fired. Pick another square."
            save()
            return
        }
        queuedShotCell = nil
        if soloPlay {
            resolveSoloShot(row: cell.row, col: cell.col, name: queued)
            return
        }
        guard let opp = opponentMD5, let gid = gameID else { return }
        SoundPlayer.shared.play(.cannon)
        let payload = GameModel.outgoingShot(gameID: gid, cell: queued)
        pendingShotCell = queued
        setTurn(mine: false)
        status = "Firing queued shot at \(queued)…"
        save()
        let willRetryViaPackets = peerSupportsPackets(opp)
        sendReliableGameText(to: opp, text: payload) { [weak self] ok, detail in
            guard let self else { return }
            if ok {
                self.status = "Fired queued shot at \(queued). Waiting for result — their turn."
            } else if willRetryViaPackets {
                self.status = "Queued shot at \(queued) waiting to resend when reconnected (\(detail))."
            } else {
                if self.pendingShotCell == queued {
                    self.pendingShotCell = nil
                }
                self.queuedShotCell = queued
                self.setTurn(mine: true)
                self.status = "Could not send queued shot at \(queued): \(detail)"
                self.save()
            }
        }
    }

    func computerTarget() -> (row: Int, col: Int)? {
        func inside(_ row: Int, _ col: Int) -> Bool {
            row >= 0 && row < 10 && col >= 0 && col < 10
        }
        func unshot(_ row: Int, _ col: Int) -> Bool {
            inside(row, col) && myMarks[key(row: row, col: col)] == nil
        }
        func isHit(_ row: Int, _ col: Int) -> Bool {
            inside(row, col) && myMarks[key(row: row, col: col)] == .hit
        }

        // Follow a line of two or more hits until both ends are splashes or the edge.
        var lineShots: [(row: Int, col: Int)] = []
        for row in 0..<10 {
            var col = 0
            while col < 10 {
                if !isHit(row, col) { col += 1; continue }
                let start = col
                while col < 10 && isHit(row, col) { col += 1 }
                let end = col - 1
                if end - start + 1 >= 2 {
                    if unshot(row, start - 1) { lineShots.append((row, start - 1)) }
                    if unshot(row, end + 1) { lineShots.append((row, end + 1)) }
                }
            }
        }
        for col in 0..<10 {
            var row = 0
            while row < 10 {
                if !isHit(row, col) { row += 1; continue }
                let start = row
                while row < 10 && isHit(row, col) { row += 1 }
                let end = row - 1
                if end - start + 1 >= 2 {
                    if unshot(start - 1, col) { lineShots.append((start - 1, col)) }
                    if unshot(end + 1, col) { lineShots.append((end + 1, col)) }
                }
            }
        }
        if let pick = lineShots.first { return pick }

        // A single hit: try the four neighbors until the line is known, then the ends are splashes.
        for row in 0..<10 {
            for col in 0..<10 where isHit(row, col) {
                let beside = isHit(row, col - 1) || isHit(row, col + 1) || isHit(row - 1, col) || isHit(row + 1, col)
                if beside { continue }
                for next in [(row, col - 1), (row, col + 1), (row - 1, col), (row + 1, col)] {
                    if unshot(next.0, next.1) { return next }
                }
            }
        }

        // Corners first.
        for corner in [(0, 0), (0, 9), (9, 0), (9, 9)] {
            if unshot(corner.0, corner.1) { return corner }
        }

        // Then a checkerboard.
        for row in 0..<10 {
            for col in 0..<10 where (row + col) % 2 == 0 && unshot(row, col) {
                return (row, col)
            }
        }

        for row in 0..<10 {
            for col in 0..<10 where unshot(row, col) {
                return (row, col)
            }
        }
        return nil
    }

    func randomFleet() -> [PlacedShip] {
        for _ in 0..<1000 {
            var fleet: [PlacedShip] = []
            var occupied = Set<String>()
            var complete = true
            for kind in ShipKind.allCases {
                var placed = false
                for _ in 0..<500 {
                    let horizontal = Bool.random()
                    let row = Int.random(in: 0..<10)
                    let col = Int.random(in: 0..<10)
                    let candidate = PlacedShip(kind: kind, row: row, col: col, horizontal: horizontal)
                    let cells = candidate.cells
                    if cells.allSatisfy({ $0.row < 10 && $0.col < 10 && !occupied.contains(key(row: $0.row, col: $0.col)) }) {
                        for c in cells { occupied.insert(key(row: c.row, col: c.col)) }
                        fleet.append(candidate)
                        placed = true
                        break
                    }
                }
                if !placed { complete = false; break }
            }
            if complete { return fleet }
        }
        return []
    }

    func cellName(row: Int, col: Int) -> String {
        let letter = Character(UnicodeScalar(65 + row)!)
        return "\(letter)\(col + 1)"
    }

    func parseCell(_ text: String) -> (row: Int, col: Int)? {
        let chars = Array(text)
        guard chars.count >= 2, let first = chars.first, first >= "A", first <= "J" else { return nil }
        guard let colNum = Int(String(chars.dropFirst())), (1...10).contains(colNum) else { return nil }
        return (Int(first.asciiValue! - 65), colNum - 1)
    }

    // MARK: shortMessage QR

    var opponentName: String? {
        guard let md5 = opponentMD5 else { return nil }
        if soloPlay { return "CLI Opponent" }
        if md5.lowercased() == GameModel.builtInOpponentMD5 { return "CLI Opponent" }
        return friendDisplayName(md5)
    }

    private var sharePicker: NSSharingServicePicker?

    /// Opens the macOS share sheet for this app's contact QR image.
    /// Nothing is sent; the user picks an app (for example iMessage) and sends it himself.
    func shareMyQR() {
        link.ownQR { [weak self] data in
            guard let self else { return }
            guard let data else {
                self.qrStatus = "Could not make this app's QR yet. Try again in a moment."
                return
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Battleship Radar QR.png")
            do { try data.write(to: url, options: .atomic) } catch {
                self.qrStatus = "Could not prepare the QR image: \(error.localizedDescription)"
                return
            }
            guard let content = NSApp.keyWindow?.contentView ?? NSApp.windows.first(where: { $0.isVisible })?.contentView else { return }
            let picker = NSSharingServicePicker(items: [url])
            self.sharePicker = picker
            let anchor = NSRect(x: content.bounds.maxX - 120, y: content.isFlipped ? content.bounds.minY + 8 : content.bounds.maxY - 40, width: 100, height: 28)
            picker.show(relativeTo: anchor, of: content, preferredEdge: .minY)
        }
    }

    @Published var ownQRData: Data?

    /// One button: shows this app's contact QR, with Share on the same view.
    func showMyQR() {
        showOwnQR = true
        qrStatus = ""
        link.ownQR { [weak self] data in
            guard let self else { return }
            if let data, let image = NSImage(data: data) {
                self.ownQR = image
                self.ownQRData = data
            } else {
                self.qrStatus = "Could not make this app's QR yet. Try again in a moment."
            }
        }
    }

    /// Share the QR image from the QR view through the macOS share sheet. Nothing is sent by the app.
    func shareShownQR() {
        guard let data = ownQRData else {
            qrStatus = "The QR is not ready yet."
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Battleship Radar QR.png")
        do { try data.write(to: url, options: .atomic) } catch {
            qrStatus = "Could not prepare the QR image: \(error.localizedDescription)"
            return
        }
        guard let content = NSApp.keyWindow?.contentView ?? NSApp.windows.first(where: { $0.isVisible })?.contentView else { return }
        let picker = NSSharingServicePicker(items: [url])
        sharePicker = picker
        picker.show(relativeTo: NSRect(x: content.bounds.midX - 50, y: content.bounds.midY - 14, width: 100, height: 28), of: content, preferredEdge: .minY)
    }

    func importQR() {
        guard shortMessageReady else {
            qrStatus = "shortMessage is not ready yet. Import waits until it is ready."
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Import the other person's shortMessage QR code"
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .gif, .bmp, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importQR(from: url)
    }

    func importQR(from url: URL) {
        guard shortMessageReady else {
            qrStatus = "shortMessage is not ready yet. Import waits until it is ready."
            return
        }
        guard let image = NSImage(contentsOf: url),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            qrStatus = "Could not open \(url.lastPathComponent) as an image."
            return
        }
        friendQRImage = image
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do {
            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        } catch {
            qrStatus = "QR scan failed: \(error.localizedDescription)"
            return
        }
        guard let payload = (request.results ?? []).compactMap({ $0.payloadStringValue }).first else {
            qrStatus = "No QR code found in \(url.lastPathComponent)."
            return
        }
        guard payload.contains("\"contact\"") || payload.contains("\"md5\"") else {
            qrStatus = "That QR code is not a shortMessage contact code."
            return
        }
        qrStatus = "Saving contact…"
        link.addContact(qrPayload: payload) { [weak self] ok, message, list in
            guard let self else { return }
            self.contacts = list
            if ok {
                let md5 = Self.md5(inPayload: payload)
                if let md5 {
                    self.opponentMD5 = md5
                    UserDefaults.standard.set(md5, forKey: "opponentMD5")
                    self.beginTurnIfNeeded()
                    if self.awaitingFriendConnection || (self.showNewGameWizard && self.newGameWizardStep == 1) {
                        self.friendConnected(md5, name: list.first { $0.md5 == md5 }?.name ?? "your friend", tellThem: true)
                    }
                }
                let name = list.first { $0.md5 == md5 }?.name ?? "contact"
                self.qrStatus = "Added \(name) from the QR code."
            } else {
                self.qrStatus = "Could not add contact: \(message)"
            }
        }
    }

    static func md5(inPayload payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let contact = (obj["contact"] as? [String: Any]) ?? obj
        return (contact["md5"] as? String)?.lowercased()
    }

    func chooseOpponent(_ md5: String) {
        soloPlay = false
        opponentMD5 = md5
        UserDefaults.standard.set(md5, forKey: "opponentMD5")
        turnID = nil
        beginTurnIfNeeded()
    }

}

struct LoopingVideo: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.play(url: url)
        return view
    }

    func updateNSView(_ nsView: PlayerView, context: Context) {}
}

final class PlayerView: NSView {
    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        playerLayer.player = player
        layer?.addSublayer(playerLayer)
        player.isMuted = true
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    func play(url: URL) {
        let item = AVPlayerItem(url: url)
        looper = AVPlayerLooper(player: player, templateItem: item)
        player.play()
    }
}

struct RadarBoard: View {
    @ObservedObject var model: GameModel
    let board: BoardSide
    let videoURL: URL
    let hitSprite: AnimatedSprite?
    let missSprite: AnimatedSprite?
    let shipImages: [ShipKind: NSImage]

    // Matches the rendered radar: 900px square, grid from 90 to 860.
    private let gridOrigin: CGFloat = 90.0 / 900.0
    private let gridSize: CGFloat = 770.0 / 900.0

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let origin = side * gridOrigin
            let grid = side * gridSize
            let cell = grid / 10
            ZStack(alignment: .topLeading) {
                LoopingVideo(url: videoURL)
                    .frame(width: side, height: side)
                ForEach(0..<10, id: \.self) { row in
                    ForEach(0..<10, id: \.self) { col in
                        cellView(row: row, col: col, cell: cell)
                            .frame(width: cell, height: cell)
                            .position(
                                x: origin + (CGFloat(col) + 0.5) * cell,
                                y: origin + (CGFloat(row) + 0.5) * cell
                            )
                    }
                }
                // Sunk opponent ships sit under the fire on Their view.
                if board == .theirs {
                    ForEach(model.sunkEnemyShips()) { ship in
                        placedShipView(ship, origin: origin, cell: cell)
                    }
                    ForEach(0..<10, id: \.self) { row in
                        ForEach(0..<10, id: \.self) { col in
                            markView(model.theirMarks[model.key(row: row, col: col)], cell: cell, revealShip: model.enemySunkCell(row: row, col: col))
                                .frame(width: cell, height: cell)
                                .position(
                                    x: origin + (CGFloat(col) + 0.5) * cell,
                                    y: origin + (CGFloat(row) + 0.5) * cell
                                )
                                .allowsHitTesting(false)
                        }
                    }
                    // Fired, but the hit or miss is not known yet.
                    if let pending = model.pendingShotCell, let spot = model.parseCell(pending),
                       model.theirMarks[model.key(row: spot.row, col: spot.col)] == nil {
                        YellowTarget()
                            .frame(width: cell * 0.78, height: cell * 0.78)
                            .position(
                                x: origin + (CGFloat(spot.col) + 0.5) * cell,
                                y: origin + (CGFloat(spot.row) + 0.5) * cell
                            )
                            .allowsHitTesting(false)
                    }
                }
                // Ships sit above the click cells so a click or drag on a ship reaches it.
                // Ships stay under the fire. A sunk ship is shown under the fire; before that,
                // the fire is left opaque enough that the ship under a hit is not the point.
                if board == .mine {
                    ForEach(model.ships) { ship in
                        placedShipView(ship, origin: origin, cell: cell)
                    }
                    // Shots against me, drawn over my ships.
                    ForEach(0..<10, id: \.self) { row in
                        ForEach(0..<10, id: \.self) { col in
                            markView(model.myMarks[model.key(row: row, col: col)], cell: cell, revealShip: model.sunkCell(row: row, col: col))
                                .frame(width: cell, height: cell)
                                .position(
                                    x: origin + (CGFloat(col) + 0.5) * cell,
                                    y: origin + (CGFloat(row) + 0.5) * cell
                                )
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .onDrop(of: [.text], delegate: ShipDropDelegate(model: model, board: board, side: side, origin: origin, cell: cell))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    @ViewBuilder
    private func placedShipView(_ ship: PlacedShip, origin: CGFloat, cell: CGFloat) -> some View {
        // Drawing only. Clicks and drags are handled by the grid cells underneath,
        // because .position and rotationEffect make a ship view's hit area unreliable.
        shipView(ship, origin: origin, cell: cell)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func shipView(_ ship: PlacedShip, origin: CGFloat, cell: CGFloat) -> some View {
        if let image = shipImages[ship.kind] {
            let len = CGFloat(ship.kind.length)
            let w = ship.horizontal ? len * cell : cell
            let h = ship.horizontal ? cell : len * cell
            let cx = origin + (CGFloat(ship.col) + (ship.horizontal ? len / 2 : 0.5)) * cell
            let cy = origin + (CGFloat(ship.row) + (ship.horizontal ? 0.5 : len / 2)) * cell
            Group {
                if ship.horizontal {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(width: w * 0.98, height: h * 0.9)
                } else {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(width: h * 0.98, height: w * 0.9)
                        .rotationEffect(.degrees(90))
                }
            }
            .frame(width: w, height: h)
            .position(x: cx, y: cy)
        }
    }

    private struct YellowTarget: View {
        var body: some View {
            GeometryReader { geo in
                let side = min(geo.size.width, geo.size.height)
                ZStack {
                    Circle()
                        .stroke(Color.yellow, lineWidth: max(2, side * 0.08))
                    Circle()
                        .stroke(Color.yellow, lineWidth: max(1.5, side * 0.06))
                        .padding(side * 0.22)
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: max(2, side * 0.06), height: side * 0.92)
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: side * 0.92, height: max(2, side * 0.06))
                }
                .frame(width: side, height: side)
            }
        }
    }

    @ViewBuilder
    private func markView(_ mark: Mark?, cell: CGFloat, revealShip: Bool = false) -> some View {
        if mark == .hit, let hitSprite {
            AnimatedSpriteView(sprite: hitSprite)
                .frame(width: cell * 0.94, height: cell * 0.94)
                .clipped()
                .opacity(revealShip ? 0.55 : 1)
        } else if mark == .miss, let missSprite {
            AnimatedSpriteView(sprite: missSprite)
                .frame(width: cell * 0.94, height: cell * 0.94)
                .clipped()
        }
    }

    @ViewBuilder
    private func cellView(row: Int, col: Int, cell: CGFloat) -> some View {
        ZStack {
            Color.white.opacity(0.001)
        }
        .contentShape(Rectangle())
        // On My view a click on a cell that a ship occupies rotates that ship.
        // The cell decides which ship, so the hit area is exactly the ship's cells,
        // even for a vertical ship whose rotated image keeps its horizontal layout box.
        .onTapGesture {
                if board != model.view {
                    model.switchView(board)
                } else {
                    model.place(row: row, col: col)
                }
            }
        .modifier(ShipCellDrag(model: model, board: board, row: row, col: col, shipImages: shipImages))
    }
}

/// Before the game starts, a placed ship can be dragged by any of its cells.
/// The picture that follows the pointer while a ship is dragged.
struct ShipDragPreview: View {
    let image: NSImage?
    let length: Int
    let horizontal: Bool

    var body: some View {
        let unit: CGFloat = 44
        let long = CGFloat(length) * unit
        Group {
            if let image {
                if horizontal {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(width: long, height: unit)
                } else {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(width: long, height: unit)
                        .rotationEffect(.degrees(90))
                        .frame(width: unit, height: long)
                }
            } else {
                Color.green.opacity(0.6)
                    .frame(width: horizontal ? long : unit, height: horizontal ? unit : long)
            }
        }
        .opacity(0.9)
    }
}

struct ShipCellDrag: ViewModifier {
    @ObservedObject var model: GameModel
    let board: BoardSide
    let row: Int
    let col: Int
    let shipImages: [ShipKind: NSImage]

    func body(content: Content) -> some View {
        if board == .mine, model.view == .mine, !model.shipsLocked, let ship = model.ship(at: row, col: col) {
            content.onDrag {
                // Remember which cell was grabbed so the drop keeps the grab point.
                NSItemProvider(object: "move:\(ship.kind.rawValue):\(row - ship.row):\(col - ship.col)" as NSString)
            } preview: {
                // The cell itself is transparent, so show the ship photo as the drag image.
                ShipDragPreview(image: shipImages[ship.kind], length: ship.kind.length, horizontal: ship.horizontal)
            }
        } else {
            content
        }
    }
}

/// Accepts a ship dragged from the left sidebar ("carrier") or a placed ship
/// dragged to a new spot ("move:carrier"). The drop point is the ship's center,
/// and the ship snaps to whole cells and stays on the board.
struct ShipDropDelegate: DropDelegate {
    let model: GameModel
    let board: BoardSide
    let side: CGFloat
    let origin: CGFloat
    let cell: CGFloat

    func validateDrop(info: DropInfo) -> Bool {
        board == .mine && model.view == .mine && !model.shipsLocked
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let location = info.location
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? NSString else { return }
            DispatchQueue.main.async { handle(String(text), at: location) }
        }
        return true
    }

    private func handle(_ text: String, at p: CGPoint) {
        let moving = text.hasPrefix("move:")
        let parts = text.split(separator: ":").map(String.init)
        let raw = moving && parts.count >= 2 ? parts[1] : text
        guard let kind = ShipKind(rawValue: raw) else { return }
        // Cell offset of the grab point inside the ship (0,0 for a new ship from the sidebar).
        let grabRow = moving && parts.count == 4 ? (Int(parts[2]) ?? 0) : nil
        let grabCol = moving && parts.count == 4 ? (Int(parts[3]) ?? 0) : nil
        guard model.view == .mine else { return }
        // Keep the placed ship's orientation when moving it; new ships use the sidebar rotation.
        let horizontal = moving
            ? (model.ships.first { $0.kind == kind }?.horizontal ?? model.horizontal)
            : model.horizontal
        let len = CGFloat(kind.length)
        var col: Int
        var row: Int
        if let grabRow, let grabCol {
            // The grabbed cell lands on the cell under the pointer.
            col = Int(((p.x - origin) / cell).rounded(.down)) - grabCol
            row = Int(((p.y - origin) / cell).rounded(.down)) - grabRow
        } else {
            col = Int(((p.x - origin) / cell - (horizontal ? len / 2 : 0.5)).rounded())
            row = Int(((p.y - origin) / cell - (horizontal ? 0.5 : len / 2)).rounded())
        }
        // Snap onto the board.
        if horizontal {
            col = min(max(col, 0), 10 - kind.length)
        } else {
            row = min(max(row, 0), 10 - kind.length)
        }
        col = min(max(col, 0), 9)
        row = min(max(row, 0), 9)
        model.dropShip(kind, row: row, col: col, horizontal: horizontal)
    }
}

struct ShipSidebar: View {
    @ObservedObject var model: GameModel
    let shipImages: [ShipKind: NSImage]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your ships")
                .font(.headline)
                .foregroundStyle(.green)
            Text(model.shipsLocked ? (model.gameStarted ? "Game started: ships are locked." : "Ships ready: ships are locked.") : "Drag a ship onto the board. Click a placed ship to rotate it.")
                .font(.caption)
                .foregroundStyle(.green.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(ShipKind.allCases) { kind in
                let placed = model.ships.contains { $0.kind == kind }
                let selected = model.selectedShip == kind
                Button {
                    model.selectedShip = kind
                    model.status = placed
                        ? "\(kind.title) is placed. Click a square to move it, or Remove."
                        : "Click a square to place the \(kind.title) (\(kind.length))."
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("\(kind.title) (\(kind.length))")
                                .font(.caption).bold()
                            Spacer()
                            Text(placed ? "placed" : "")
                                .font(.caption2)
                        }
                        if let img = shipImages[kind] {
                            Image(nsImage: img).resizable().scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 26, alignment: .leading)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(selected ? Color.green.opacity(0.28) : Color.green.opacity(0.07))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.green : Color.green.opacity(0.3), lineWidth: selected ? 2 : 1))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.green)
                .onDrag {
                    model.selectedShip = kind
                    return NSItemProvider(object: kind.rawValue as NSString)
                } preview: {
                    ShipDragPreview(image: shipImages[kind], length: kind.length, horizontal: model.horizontal)
                }
            }
            HStack(spacing: 6) {
                Button(model.horizontal ? "New ships: across" : "New ships: down") { model.rotate() }
                    .disabled(model.shipsLocked)
            }
            Button("Random") { model.placeRandomFleet() }
                .buttonStyle(GreenOutlineButton())
                .disabled(model.shipsLocked)
                .help("Place all five ships at random")
            Button("Remove selected") {
                if let k = model.selectedShip { model.removeShip(k) }
            }
.disabled(model.shipsLocked || model.selectedShip == nil || !model.ships.contains { $0.kind == model.selectedShip })
            if model.gameStarted {
                Text("Started. Ships locked.")
                    .font(.caption).bold()
                    .foregroundStyle(.orange)
            } else if model.friendSetup {
                if model.myShipsReady {
                    Text(model.theirShipsReady ? "Starting…" : "Ships locked. Waiting for friend.")
                        .font(.caption).bold()
                        .foregroundStyle(.orange)
                } else {
                    Button("Ships ready") { model.shipsReady() }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                }
            } else if model.awaitingFriendConnection {
                Text("Waiting for friend to connect.")
                    .font(.caption).bold()
                    .foregroundStyle(.orange)
            } else {
                Button("Start game") { model.startGame() }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(width: 180)
        .background(Color.black)
    }
}

/// Chat with the friend, under "Their ships hit" on the right side.
struct ChatPanel: View {
    @ObservedObject var model: GameModel
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().overlay(Color.green.opacity(0.4))
            Text("Chat")
                .font(.headline)
                .foregroundStyle(.green)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if model.chatLines.isEmpty {
                            Text(model.canChat ? "Type a message to your friend." : "Connect a friend to chat.")
                                .font(.caption2)
                                .foregroundStyle(.green.opacity(0.6))
                        }
                        ForEach(model.chatLines) { line in
                            Text((line.mine ? "You" : line.who) + ": " + line.text)
                                .font(.caption)
                                .foregroundStyle(line.mine ? Color.green : Color.cyan)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .onChange(of: model.chatLines.count) { _ in
                    if let last = model.chatLines.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.green.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.green.opacity(0.3), lineWidth: 1))
            if !model.chatNote.isEmpty {
                Text(model.chatNote)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
            HStack(spacing: 4) {
                TextField("Message", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .onSubmit { send() }
                Button("Send") { send() }
                    .controlSize(.small)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(!model.canChat)
        }
        .padding(6)
        .frame(width: 180)
        .background(Color.black)
        .onAppear { model.chatFriendChangedIfNeeded() }
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.sendChat(text)
        if model.canChat { draft = "" }
    }
}

struct EnemySidebar: View {
    @ObservedObject var model: GameModel
    let shipImages: [ShipKind: NSImage]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Their ships hit")
                .font(.headline)
                .foregroundStyle(.green)
            Text("Ships of theirs you have hit or sunk.")
                .font(.caption)
                .foregroundStyle(.green.opacity(0.8))
            ForEach(ShipKind.allCases) { kind in
                let state = model.enemyShips[kind.rawValue] ?? .unknown
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("\(kind.title) (\(kind.length))")
                            .font(.caption).bold()
                        Spacer()
                        Text(state == .sunk ? "Gone" : state.rawValue)
                            .font(.caption2)
                            .foregroundStyle(state == .unknown ? .green.opacity(0.7) : (state == .hit ? .orange : .red))
                    }
                    if let img = shipImages[kind] {
                        Image(nsImage: img).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 26, alignment: .leading)
                            .opacity(state == .unknown ? 0.45 : 1)
                            .saturation(state == .sunk ? 0.2 : 1)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.07))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.green.opacity(0.3), lineWidth: 1))
                .cornerRadius(6)
                .foregroundStyle(.green)
                .contextMenu {
                    Button("Not hit yet") { set(kind, .unknown) }
                    Button("Hit") { set(kind, .hit) }
                    Button("Sunk") { set(kind, .sunk) }
                }
            }
            Text("Right-click a ship to mark it hit or sunk when you know.")
                .font(.caption2)
                .foregroundStyle(.green.opacity(0.7))
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(width: 180)
        .background(Color.black)
    }

    private func set(_ kind: ShipKind, _ state: EnemyShipState) {
        model.enemyShips[kind.rawValue] = state
        model.save()
    }
}

/// Green text and green outline on black, readable in Light or Dark appearance.
struct GreenOutlineButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.green)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(configuration.isPressed ? Color.green.opacity(0.35) : Color(white: 0.08))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.green, lineWidth: 1.5))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}


private struct StartupModal: View {
    let lines: [String]
    let status: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.82)
            VStack(alignment: .leading, spacing: 12) {
                Text("Starting shortMessage")
                    .font(.largeTitle).bold()
                    .foregroundStyle(.green)
                Text("Import stays off until this is ready. Loading an existing identity, or creating a key on an M1, should be quick.")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(.green)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 16, design: .monospaced))
                                .foregroundStyle(.green)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 220)
                Text(status)
                    .font(.headline)
                    .foregroundStyle(.yellow)
            }
            .padding(28)
            .frame(maxWidth: 640)
            .background(Color(white: 0.08))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.green, lineWidth: 2))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(40)
        }
        .ignoresSafeArea()
    }
}

/// The "Your turn" / "Their turn" label. While it is your turn it blinks gently.
struct TurnLabel: View {
    let text: String
    let blink: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.6)) { context in
            let lit = !blink || Int(context.date.timeIntervalSinceReferenceDate / 0.6) % 2 == 0
            Text(text)
                .bold()
                .foregroundStyle(text == "Your turn" ? Color.green : Color.gray)
                .opacity(lit ? 1 : 0.25)
        }
        .fixedSize()
    }
}

struct ContentView: View {
    @StateObject private var model = GameModel()
    let videoURL: URL
    @ObservedObject var sprites: SpriteStore
    var hitSprite: AnimatedSprite? { sprites.hitSprite }
    var missSprite: AnimatedSprite? { sprites.missSprite }
    let shipImages: [ShipKind: NSImage]

    var body: some View {
        VStack(spacing: 6) {
            // Top: view switch, then shortMessage QR controls.
            HStack(spacing: 10) {
                // Two plain buttons instead of a segmented control: in Light appearance the
                // segmented control and standard buttons were drawn dark on the black background.
                HStack(spacing: 0) {
                    ForEach(BoardSide.allCases) { side in
                        Button { model.switchView(side) } label: {
                            Text(side.rawValue)
                                .font(.headline)
                                .foregroundStyle(model.view == side ? Color.black : Color.green)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 6)
                                .background(model.view == side ? Color.green : Color(white: 0.08))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(side.rawValue)
                        .accessibilityAddTraits(model.view == side ? .isSelected : [])
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.green, lineWidth: 2))

                Spacer()

                if let name = model.opponentName {
                    if model.contacts.count > 1 {
                        Menu {
                            ForEach(model.contacts, id: \.md5) { c in
                                Button(c.md5.lowercased() == GameModel.builtInOpponentMD5 ? "CLI Opponent" : model.friendDisplayName(c.md5)) { model.chooseOpponent(c.md5) }
                            }
                        } label: {
                            Text("Opponent: \(name)").foregroundStyle(.green)
                        }
                        .frame(maxWidth: 220)
                        .tint(.green)
                    } else {
                        Text("Opponent: \(name)").foregroundStyle(.green)
                    }
                } else {
                    Text("Opponent: none yet").foregroundStyle(.green.opacity(0.7))
                }
                if !model.turnText.isEmpty {
                    TurnLabel(text: model.turnText, blink: model.yourTurnReminder)
                }
                if model.gameStarted {
                    Text("Game started").foregroundStyle(.orange).bold()
                } else if model.friendSetup {
                    if model.myShipsReady {
                        Text(model.theirShipsReady ? "Starting…" : "Waiting for friend").foregroundStyle(.orange).bold()
                    } else {
                        Button("Ships ready") { model.shipsReady() }
                            .buttonStyle(GreenOutlineButton())
                    }
                } else if model.awaitingFriendConnection {
                    Text("Waiting for friend").foregroundStyle(.orange).bold()
                } else {
                    Button("Start game") { model.startGame() }
                        .buttonStyle(GreenOutlineButton())
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            HStack(spacing: 8) {
                Text(model.view == .mine ? "My view: your ships" : "Their view: their waters")
                    .foregroundStyle(.green)
                    .bold()
                // Always laid out, only hidden on My view, so this row keeps the same height.
                HStack(spacing: 8) {
                    if model.opponentMD5 == nil {
                        Text("Place").foregroundStyle(.green)
                        ForEach(PlaceMode.allCases) { mode in
                            Button(mode.rawValue) { model.mode = mode }
                                .buttonStyle(.borderedProminent)
                                .tint(model.mode == mode ? .green : .gray)
                                .controlSize(.small)
                        }
                    } else if !model.gameStarted {
                        Text("Start game on My view to fire")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if let pending = model.pendingShotCell {
                        Text("Waiting for result of \(pending)…")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    } else if model.isMyTurn {
                        Text("Click a square to fire")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Text("Waiting for opponent's shot…")
                            .font(.caption)
                            .foregroundStyle(.gray)
                    }
                }
                .opacity(model.view == .theirs ? 1 : 0)
                .disabled(model.view != .theirs)
                .allowsHitTesting(model.view == .theirs)
                .accessibilityHidden(model.view != .theirs)
                Spacer()
                if !model.qrStatus.isEmpty {
                    Text(model.qrStatus).foregroundStyle(.yellow).font(.caption).lineLimit(1)
                }
            }
            .frame(height: 26)
            .padding(.horizontal, 12)

            // Both sidebar spaces are reserved. The inactive board shrinks into the
            // sidebar that the current view is not using, so both views stay visible.
            GeometryReader { geo in
                let sidebar: CGFloat = 180
                let centerWidth = max(0, geo.size.width - sidebar * 2)
                let big = min(centerWidth - 12, geo.size.height - 12)
                let small = min(sidebar - 16, geo.size.height - 16)
                let mineActive = model.view == .mine
                // Chat sits at the bottom of the right column, under "Their ships hit".
                // On My view the small Their radar moves up into the space above the chat.
                let chatHeight = min(190, max(110, geo.size.height * 0.34))
                let rightFree = max(0, geo.size.height - chatHeight)
                let smallRight = min(sidebar - 16, rightFree - 8)
                ZStack(alignment: .topLeading) {
                    HStack(alignment: .top, spacing: 0) {
                        ZStack(alignment: .topLeading) {
                            Color.black
                            if model.view == .mine {
                                ShipSidebar(model: model, shipImages: shipImages)
                            }
                        }
                        .frame(width: sidebar)
                        Spacer(minLength: 0)
                        VStack(spacing: 0) {
                            ZStack(alignment: .topLeading) {
                                Color.black
                                if model.view == .theirs {
                                    ScrollView(.vertical, showsIndicators: false) {
                                        EnemySidebar(model: model, shipImages: shipImages)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .clipped()
                            ChatPanel(model: model)
                                .frame(height: chatHeight)
                        }
                        .frame(width: sidebar)
                    }
                    // Keep each radar at the large layout size and animate only its parent
                    // transform, so the video, grid, ships and marks move and shrink together.
                    radarParent(
                        board: .mine,
                        active: mineActive,
                        big: big,
                        small: small,
                        x: mineActive ? sidebar + centerWidth / 2 : sidebar / 2,
                        y: geo.size.height / 2
                    )
                    radarParent(
                        board: .theirs,
                        active: !mineActive,
                        big: big,
                        small: mineActive ? smallRight : small,
                        x: mineActive ? geo.size.width - sidebar / 2 : sidebar + centerWidth / 2,
                        y: mineActive ? rightFree / 2 : geo.size.height / 2
                    )
                }
                .animation(.easeInOut(duration: 0.45), value: model.view)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 1) {
                Text(model.status).foregroundStyle(.green).lineLimit(1)
                Text(model.linkStatus).foregroundStyle(.green.opacity(0.8)).font(.caption).lineLimit(1)
                if let notice = model.protocolNotice {
                    Text(notice).foregroundStyle(.yellow).font(.caption).bold().lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
        .background(Color.black)
        .overlay {
            if let message = model.endMessage {
                VStack(spacing: 18) {
                    Text(message)
                        .font(.system(size: 84, weight: .heavy))
                        .foregroundStyle(message == "You won" ? Color.green : Color.red)
                        .padding(.horizontal, 42)
                        .padding(.vertical, 24)
                        .background(Color.black.opacity(0.86))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(message == "You won" ? Color.green : Color.red, lineWidth: 5)
                        )
                    Text("New game")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 10)
                        .background(Color.green)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                        .onTapGesture { model.newGame() }
                }
            }
        }

        .overlay {
            if !model.shortMessageReady {
                StartupModal(lines: model.startupLog, status: model.linkStatus)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .battleshipNewGame)) { _ in
            model.newGame()
        }
        .onAppear {
            model.startLink()
            fitWindowToScreen()
            DispatchQueue.main.async {
                let gameWindows = NSApp.windows.filter { $0.title == "Battleship Radar" }
                for extra in gameWindows.dropFirst() {
                    extra.close()
                }
            }
            // Local testing only: BATTLESHIP_IMPORT_QR=/path/to/qr.png imports that QR on launch.
            if let path = ProcessInfo.processInfo.environment["BATTLESHIP_IMPORT_QR"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { model.importQR(from: URL(fileURLWithPath: path)) }
            }
            if ProcessInfo.processInfo.environment["BATTLESHIP_SHOW_QR"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { model.showMyQR() }
            }
        }
        .sheet(isPresented: $model.showNewGameWizard) {
            VStack(spacing: 16) {
                if model.newGameWizardStep == 0 {
                    Text("New game").font(.largeTitle).bold()
                    Text("Play the computer, or a friend.")
                    HStack(spacing: 16) {
                        Button("Play computer") { model.chooseComputerForNewGame() }
                            .keyboardShortcut(.defaultAction)
                        Button("Friend") { model.chooseFriendForNewGame() }
                    }
                } else {
                    Text("Play a friend").font(.largeTitle).bold()
                    HStack(spacing: 8) {
                        Text("Your name:").foregroundStyle(.green)
                        TextField("Name your friends will see", text: Binding(
                            get: { model.myName },
                            set: { model.setMyName($0) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                    }
                    .help("Your name is sent to your friend so they know who they are playing against.")
                    if model.knownFriends.isEmpty {
                        Text("No past friends yet. Use your QR or your friend's image below.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Menu("Past friends…") {
                            ForEach(model.knownFriends, id: \.md5) { c in
                                Button(model.friendDisplayName(c.md5)) { model.chooseKnownFriend(c.md5) }
                            }
                        }
                        .frame(maxWidth: 280)
                        .disabled(!model.shortMessageReady)
                    }
                    Text("Or connect a new friend:")
                        .font(.caption)
                    Text("Either way works: export your PNG for your friend, or import the image your friend sent.")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                    HStack(alignment: .top, spacing: 18) {
                        VStack(spacing: 8) {
                            Text("Your QR").font(.headline)
                            if let qr = model.ownQR {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 220, height: 220)
                            } else {
                                Text(model.qrStatus.isEmpty ? "Making the QR…" : model.qrStatus)
                                    .frame(width: 220, height: 220)
                            }
                            Button("Export PNG…") { model.exportQRPNG() }
                        }
                        VStack(spacing: 8) {
                            Text("Friend's image").font(.headline)
                            if let friend = model.friendQRImage {
                                Image(nsImage: friend)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 220, height: 220)
                            } else {
                                Text("No image imported yet.")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 220, height: 220)
                            }
                            Button("Import friend's image…") { model.importQR() }
                                .disabled(!model.shortMessageReady)
                        }
                    }
                    if !model.qrStatus.isEmpty {
                        Text(model.qrStatus).font(.caption)
                    }
                    Button("Done") { model.showNewGameWizard = false }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(minWidth: 420)
            .overlay {
                if !model.shortMessageReady {
                    StartupModal(lines: model.startupLog, status: model.linkStatus)
                }
            }
        }
        .sheet(isPresented: $model.showOwnQR) {
            VStack(spacing: 10) {
                Text("My shortMessage QR").font(.headline)
                Text("The other person scans or imports this to add Battleship Radar.")
                    .font(.caption)
                if let qr = model.ownQR {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 280, height: 280)
                }
                Text("Battleship Radar  \(model.link.identity)")
                    .font(.caption)
                    .textSelection(.enabled)
                HStack {
                    Button("Share…") { model.shareShownQR() }
                    Button("Close") { model.showOwnQR = false }
                        .keyboardShortcut(.defaultAction)
                }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
    }

    /// Keep the window inside the visible screen (menu bar and Dock excluded).

    private func radarParent(board: BoardSide, active: Bool, big: CGFloat, small: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        let scale = big > 0 ? (active ? 1 : small / big) : 1
        return RadarBoard(model: model, board: board, videoURL: videoURL, hitSprite: hitSprite, missSprite: missSprite, shipImages: shipImages)
            .frame(width: big, height: big)
            .compositingGroup()
            .scaleEffect(scale, anchor: .center)
            .position(x: x, y: y)
    }

    private func fitWindowToScreen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
                  let screen = window.screen ?? NSScreen.main else { return }
            let vis = screen.visibleFrame
            var frame = window.frame
            let maxH = min(vis.height - 8, 770)
            let maxW = vis.width - 8
            if frame.height > maxH { frame.size.height = maxH }
            if frame.width > maxW { frame.size.width = maxW }
            if frame.maxY > vis.maxY { frame.origin.y = vis.maxY - frame.height }
            if frame.minY < vis.minY { frame.origin.y = vis.minY }
            if frame.maxX > vis.maxX { frame.origin.x = vis.maxX - frame.width }
            if frame.minX < vis.minX { frame.origin.x = vis.minX }
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
    }
}


/// Pre-decoded frames from an animated WebP/GIF/PNG (via ImageIO) so every hit/miss cell
/// animates smoothly, crops out empty margins to fill one square, and stays strictly inside that square.
final class AnimatedSprite {
    let frames: [CGImage]
    let frameDuration: TimeInterval

    init(frames: [CGImage], frameDuration: TimeInterval) {
        self.frames = frames
        self.frameDuration = frameDuration
    }

    func tintedBlue() -> AnimatedSprite {
        let blueFrames = frames.map { AnimatedSprite.recolorBlue($0) ?? $0 }
        return AnimatedSprite(frames: blueFrames, frameDuration: frameDuration)
    }

    init?(url: URL, cropToContent: Bool = true, tintBlue: Bool = false) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return nil }
        // Frames of the animated WebP stay lazily tied to the file, and every later draw
        // (crop scan, blue recolor) decoded them again, ~14 s per pass on the main thread.
        // Decode each frame once into a plain bitmap, in parallel, so later draws are cheap.
        let decoded = UnsafeMutablePointer<CGImage?>.allocate(capacity: count)
        decoded.initialize(repeating: nil, count: count)
        DispatchQueue.concurrentPerform(iterations: count) { i in
            guard let own = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(own, i, nil) else { return }
            decoded[i] = AnimatedSprite.rasterize(cg)
        }
        var raw: [CGImage] = []
        raw.reserveCapacity(count)
        for i in 0..<count {
            if let cg = decoded[i] { raw.append(cg) }
        }
        decoded.deinitialize(count: count)
        decoded.deallocate()
        guard !raw.isEmpty else { return nil }

        let cropRect = cropToContent ? AnimatedSprite.contentCropRect(for: raw) : nil
        var processed: [CGImage] = []
        processed.reserveCapacity(raw.count)
        for cg in raw {
            let cropped = cropRect.flatMap { cg.cropping(to: $0) } ?? cg
            if tintBlue, let blue = AnimatedSprite.recolorBlue(cropped) {
                processed.append(blue)
            } else {
                processed.append(cropped)
            }
        }

        var delay: TimeInterval = 0.04
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any],
               let d = (webp[kCGImagePropertyWebPUnclampedDelayTime] ?? webp[kCGImagePropertyWebPDelayTime]) as? Double,
               d > 0 {
                delay = d
            } else if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any],
                      let d = (gif[kCGImagePropertyGIFUnclampedDelayTime] ?? gif[kCGImagePropertyGIFDelayTime]) as? Double,
                      d > 0 {
                delay = d
            }
        }
        self.frames = processed
        self.frameDuration = max(0.03, delay)
    }

    /// Computes a tight bounding box around the main visible content (0.5%-99.5% of visible pixels
    /// across sampled frames, with a small margin) so wide letterboxed animations fill a square cell.
    private static func contentCropRect(for frames: [CGImage]) -> CGRect? {
        guard let first = frames.first else { return nil }
        let w = first.width
        let h = first.height
        guard w > 8, h > 8 else { return nil }
        var colCounts = [Int](repeating: 0, count: w)
        var rowCounts = [Int](repeating: 0, count: h)
        var total = 0
        let step = max(1, frames.count / 24)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var buf = [UInt8](repeating: 0, count: w * h * 4)

        for idx in stride(from: 0, to: frames.count, by: step) {
            let cg = frames[idx]
            guard cg.width == w, cg.height == h else { continue }
            buf.withUnsafeMutableBytes { ptr in
                guard let ctx = CGContext(
                    data: ptr.baseAddress,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return }
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            for y in 0..<h {
                let rowOff = y * w * 4
                for x in 0..<w {
                    let off = rowOff + x * 4
                    let a = buf[off + 3]
                    if a > 48 && max(buf[off], max(buf[off + 1], buf[off + 2])) > 48 {
                        colCounts[x] += 1
                        rowCounts[y] += 1
                        total += 1
                    }
                }
            }
        }
        guard total > 100 else { return nil }
        let lo = Int(Double(total) * 0.005)
        let hi = Int(Double(total) * 0.995)

        func bounds(of counts: [Int]) -> (Int, Int) {
            var acc = 0
            var minI = 0
            var maxI = counts.count - 1
            var foundMin = false
            for i in 0..<counts.count {
                acc += counts[i]
                if !foundMin && acc >= lo {
                    minI = i
                    foundMin = true
                }
                if acc >= hi {
                    maxI = i
                    break
                }
            }
            return (minI, maxI)
        }

        let (x0, x1) = bounds(of: colCounts)
        let (y0, y1) = bounds(of: rowCounts)
        let pad = 6
        let rx0 = max(0, x0 - pad)
        let ry0 = max(0, y0 - pad)
        let rx1 = min(w - 1, x1 + pad)
        let ry1 = min(h - 1, y1 + pad)
        let rw = rx1 - rx0 + 1
        let rh = ry1 - ry0 + 1
        guard rw > 16, rh > 16 else { return nil }
        return CGRect(x: rx0, y: ry0, width: rw, height: rh)
    }

    /// Copies an image into a bitmap of its own, so drawing it later does not decode the file again.
    static func rasterize(_ cg: CGImage) -> CGImage {
        let w = cg.width, h = cg.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return cg }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    /// Recolors warm orange/red fire pixels into cool cyan/ocean-blue water splash pixels.
    private static func recolorBlue(_ cg: CGImage) -> CGImage? {
        let w = cg.width
        let h = cg.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        let count = w * h * 4
        var i = 0
        while i < count {
            let a = buf[i + 3]
            if a > 0 {
                let r = Double(buf[i])
                let g = Double(buf[i + 1])
                let b = Double(buf[i + 2])
                let af = Double(a)
                // Map warm fire (high R, medium G, low B) -> cool water blue/cyan (low R, bright G, strong B)
                let newR = min(af, b * 0.45 + g * 0.22)
                let newG = min(af, g * 0.85 + r * 0.35)
                let newB = min(af, r * 1.05 + g * 0.35)
                buf[i] = UInt8(max(0.0, min(255.0, newR)))
                buf[i + 1] = UInt8(max(0.0, min(255.0, newG)))
                buf[i + 2] = UInt8(max(0.0, min(255.0, newB)))
            }
            i += 4
        }
        return buf.withUnsafeMutableBytes { ptr -> CGImage? in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
    }
}

struct AnimatedSpriteView: View {
    let sprite: AnimatedSprite

    var body: some View {
        if sprite.frames.count <= 1 {
            Image(decorative: sprite.frames[0], scale: 1.0)
                .resizable()
                .scaledToFit()
        } else {
            TimelineView(.periodic(from: .now, by: sprite.frameDuration)) { context in
                let idx = Int(context.date.timeIntervalSinceReferenceDate / sprite.frameDuration) % sprite.frames.count
                Image(decorative: sprite.frames[idx], scale: 1.0)
                    .resizable()
                    .scaledToFit()
            }
        }
    }
}

/// Loads the hit and miss animations in the background, so the window and QR appear right away.
/// The processed frames are cached on disk (keyed by the fire.gif contents) and reused on later launches.
final class SpriteStore: ObservableObject {
    @Published var hitSprite: AnimatedSprite?
    @Published var missSprite: AnimatedSprite?

    init() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (hit, miss) = SpriteStore.load()
            DispatchQueue.main.async {
                self?.hitSprite = hit
                self?.missSprite = miss
            }
        }
    }

    private static var cacheRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BattleshipRadar/sprite-cache", isDirectory: true)
    }

    private static func writePNG(_ cg: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }

    private static func readPNG(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func load() -> (AnimatedSprite?, AnimatedSprite?) {
        let fireURL = Bundle.main.url(forResource: "fire", withExtension: "gif")
        var cacheDir: URL?
        if let fireURL, let data = try? Data(contentsOf: fireURL) {
            var hash: UInt64 = 0xcbf29ce484222325
            for b in data { hash = (hash ^ UInt64(b)) &* 0x100000001b3 }
            cacheDir = cacheRoot.appendingPathComponent(String(format: "fire-%016llx-v1", hash), isDirectory: true)
        }
        if let dir = cacheDir,
           let meta = NSDictionary(contentsOf: dir.appendingPathComponent("meta.plist")),
           let count = meta["count"] as? Int, let duration = meta["duration"] as? Double, count > 0 {
            var hit: [CGImage] = [], miss: [CGImage] = []
            for i in 0..<count {
                guard let h = readPNG(dir.appendingPathComponent("hit-\(i).png")),
                      let m = readPNG(dir.appendingPathComponent("miss-\(i).png")) else { break }
                hit.append(h); miss.append(m)
            }
            if hit.count == count {
                return (AnimatedSprite(frames: hit, frameDuration: duration), AnimatedSprite(frames: miss, frameDuration: duration))
            }
        }
        let hit = (fireURL ?? Bundle.main.url(forResource: "hit", withExtension: "png"))
            .flatMap { AnimatedSprite(url: $0, cropToContent: fireURL != nil, tintBlue: false) }
        let miss: AnimatedSprite?
        if fireURL != nil, let hit {
            miss = hit.tintedBlue()
        } else {
            miss = Bundle.main.url(forResource: "miss", withExtension: "png")
                .flatMap { AnimatedSprite(url: $0, cropToContent: false, tintBlue: false) }
        }
        if let dir = cacheDir, let hit, let miss, hit.frames.count == miss.frames.count {
            let fm = FileManager.default
            try? fm.removeItem(at: dir)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (i, cg) in hit.frames.enumerated() { writePNG(cg, to: dir.appendingPathComponent("hit-\(i).png")) }
            for (i, cg) in miss.frames.enumerated() { writePNG(cg, to: dir.appendingPathComponent("miss-\(i).png")) }
            (["count": hit.frames.count, "duration": hit.frameDuration] as NSDictionary)
                .write(to: dir.appendingPathComponent("meta.plist"), atomically: true)
        }
        return (hit, miss)
    }
}

/// Lets Cmd-Q always quit. AppKit refuses to quit while a sheet is attached to a window
/// ("App termination blocked by modal sheet"). When shortMessage lost the relay, the
/// "Starting shortMessage" overlay covered the New Game sheet, so its Done button could not be
/// reached and only Force Quit closed the app. Quit now closes any open sheet or modal panel first.
final class BattleshipAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let modal = sender.modalWindow {
            sender.abortModal()
            modal.orderOut(nil)
        }
        for window in sender.windows {
            while let sheet = window.attachedSheet {
                window.endSheet(sheet)
                sheet.orderOut(nil)
            }
        }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct BattleshipRadarApp: App {
    @NSApplicationDelegateAdaptor(BattleshipAppDelegate.self) private var appDelegate
    @StateObject private var sprites = SpriteStore()

    var body: some Scene {
        Window("Battleship Radar", id: "main") {
            ContentView(
                videoURL: Bundle.main.url(forResource: "battleship_radar", withExtension: "mp4")!,
                sprites: sprites,
                shipImages: Dictionary(uniqueKeysWithValues: ShipKind.allCases.compactMap { kind in
                    Bundle.main.url(forResource: kind.imageName, withExtension: "png")
                        .flatMap { NSImage(contentsOf: $0) }
                        .map { (kind, $0) }
                })
            )
            .frame(minWidth: 760, minHeight: 500)
        }
        .defaultSize(width: 1040, height: 730)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Game") {
                    NotificationCenter.default.post(name: .battleshipNewGame, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
        }
    }
}

extension Notification.Name {
    static let battleshipNewGame = Notification.Name("BattleshipRadarNewGame")
}
