import Foundation

/// Thin Swift wrapper around the C shortMessage library copied from
/// Dropbox/dev/shortMessage/lib/c (commit 29f732f).
final class ShortMessageLink {
    private var client: OpaquePointer?
    private let stateLock = NSLock()
    private var _status = "shortMessage not started"
    /// Latest status line. Written by the startup/poll thread, read by the main thread.
    private(set) var status: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _status }
        set { stateLock.lock(); _status = newValue; stateLock.unlock() }
    }
    private var _identityLoaded = false
    /// True once this computer's identity is loaded. Stays true afterwards: a later relay
    /// error (for example "cannot connect") does not make shortMessage "not started" again.
    /// Before, the app treated any relay error as "starting", which put the
    /// "Starting shortMessage" overlay back over the game.
    var identityLoaded: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _identityLoaded
    }
    private var _relayProblem: String? = nil
    /// Last relay error while polling, or nil while the long poll works.
    var relayProblem: String? {
        stateLock.lock(); defer { stateLock.unlock() }; return _relayProblem
    }
    private var _pollStats = (started: 0, finished: 0, lastStart: Date.distantPast, lastEnd: Date.distantPast)
    /// Long-poll counters, for tests and the debug log.
    var pollStats: (started: Int, finished: Int, lastStart: Date, lastEnd: Date) {
        stateLock.lock(); defer { stateLock.unlock() }; return _pollStats
    }
    /// Seconds the relay holds each long poll (the relay default).
    static let longPollSeconds = 25.0
    private let logLock = NSLock()
    private var logLines: [String] = ["Waiting to start shortMessage."]
    var startupLog: [String] {
        logLock.lock()
        defer { logLock.unlock() }
        return logLines
    }
    private func note(_ line: String) {
        logLock.lock()
        logLines.append(line)
        logLock.unlock()
        status = line
    }
    private(set) var identity = ""
    private let queue = DispatchQueue(label: "battleship.shortmessage")
    private var listening = false

    static var identityDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BattleshipRadar/shortmessage", isDirectory: true)
    }

    /// The permanent shortMessage account for this app (created Dec 19 2026).
    static let expectedMD5 = "23b8e66c04d4474916c875e16b526ed6"

    static var backupDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BattleshipRadar/shortmessage-backup", isDirectory: true)
    }

    /// Reads only the public "md5" field of an identity.json. Never logs key material.
    static func identityMD5(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let md5 = obj["md5"] as? String else { return nil }
        return md5
    }

    /// Makes sure dir/identity.json is the permanent identity before sm_register runs.
    /// Returns nil when it is safe to call sm_register (which then reuses the file),
    /// or a reason to refuse when the permanent identity cannot be found.
    static func preserveIdentity(dir: URL) -> String? {
        let fm = FileManager.default
        let live = dir.appendingPathComponent("identity.json")
        let backup = backupDir.appendingPathComponent("identity.json")
        if fm.fileExists(atPath: live.path) {
            // Keep whatever account this computer already has. Another computer, such as
            // a son's Mac, has its own identity and must still be able to start shortMessage.
            if identityMD5(at: live) != nil { return nil }
            return "identity.json is unreadable; left unchanged"
        }
        // No live identity. Restore this app's saved account only when the backup is that account.
        // Otherwise let shortMessage create an identity for this computer.
        guard fm.fileExists(atPath: backup.path), identityMD5(at: backup) == expectedMD5 else {
            return nil
        }
        do {
            try fm.copyItem(at: backup, to: live)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: live.path)
        } catch {
            return "could not restore identity.json from backup; no new key was made"
        }
        return identityMD5(at: live) == expectedMD5 ? nil : "restored identity did not match; not used"
    }

    /// Keeps the backup in step with the live identity (only ever the permanent one).
    static func refreshBackup(dir: URL) {
        let fm = FileManager.default
        let live = dir.appendingPathComponent("identity.json")
        let backup = backupDir.appendingPathComponent("identity.json")
        guard identityMD5(at: live) == expectedMD5 else { return }
        if fm.fileExists(atPath: backup.path), identityMD5(at: backup) == expectedMD5 { return }
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: backup.path) { return } // never overwrite an existing backup
        try? fm.copyItem(at: live, to: backup)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
    }

    func start(onMessage: @escaping (_ senderMD5: String, _ senderName: String, _ text: String) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            let dir = ShortMessageLink.identityDir
            self.note("Starting shortMessage.")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let live = dir.appendingPathComponent("identity.json")
            if FileManager.default.fileExists(atPath: live.path) {
                self.note("Found this computer's identity. Loading it.")
            } else {
                self.note("No identity file yet. Checking for a backup, otherwise creating a key.")
            }
            // Keep the account (QR) identity forever: restore it from the backup if the
            // live file is gone, and never let the library generate a replacement key.
            if let problem = ShortMessageLink.preserveIdentity(dir: dir) {
                self.note("shortMessage identity kept: \(problem)")
                return
            }
            var created: Int32 = 0
            var handle: OpaquePointer?
            self.note("Opening shortMessage. Creating a key only if this computer has none.")
            let startedAt = Date()
            let rc = dir.path.withCString { path in
                "Battleship Radar".withCString { name in
                    sm_register(path, name, 1, &handle, &created)
                }
            }
            guard rc == 0, let handle else {
                self.note("shortMessage could not start (\(rc))")
                return
            }
            self.client = handle
            let md5 = String(cString: sm_md5(handle))
            // On the computer that owns the saved account, refuse a newly created or different key.
            // Another computer may use its own identity, or create one if it has none.
            let backupMD5 = ShortMessageLink.identityMD5(at: ShortMessageLink.backupDir.appendingPathComponent("identity.json"))
            let ownsSavedAccount = md5 == ShortMessageLink.expectedMD5 || backupMD5 == ShortMessageLink.expectedMD5
            if ownsSavedAccount && (created == 1 || md5 != ShortMessageLink.expectedMD5) {
                sm_close(handle)
                self.client = nil
                self.note("shortMessage identity changed unexpectedly; not used")
                return
            }
            ShortMessageLink.refreshBackup(dir: dir)
            let elapsed = Date().timeIntervalSince(startedAt)
            let ready = created == 1
                ? String(format: "shortMessage ready, new identity %@. Key created in %.2f seconds.", String(md5.prefix(8)), elapsed)
                : String(format: "shortMessage ready, identity %@. Loaded in %.2f seconds.", String(md5.prefix(8)), elapsed)
            self.note(ready)
            self.stateLock.lock()
            self._identityLoaded = true
            self.stateLock.unlock()
            DispatchQueue.main.async {
                self.identity = md5
            }
            self.listen(handle, onMessage: onMessage)
        }
    }

    private func listen(_ handle: OpaquePointer, onMessage: @escaping (String, String, String) -> Void) {
        listening = true
        var failures = 0
        var announcedProblem: String? = nil
        while listening {
            var messages: UnsafeMutablePointer<sm_message>?
            var count: Int = 0
            // Keep a long poll open: the relay holds the request up to 25 s and answers as soon
            // as a message arrives, then the next long poll starts straight away.
            stateLock.lock(); _pollStats.started += 1; _pollStats.lastStart = Date(); stateLock.unlock()
            let rc = sm_poll(handle, ShortMessageLink.longPollSeconds, &messages, &count)
            stateLock.lock(); _pollStats.finished += 1; _pollStats.lastEnd = Date(); stateLock.unlock()
            if rc != 0 {
                let err = String(cString: sm_last_error(handle))
                failures += 1
                stateLock.lock(); _relayProblem = err; stateLock.unlock()
                // Keep the "shortMessage ready" status: the identity is loaded and nearby
                // (Bonjour) delivery still works. Report the relay problem once, not on every retry.
                if announcedProblem != err {
                    announcedProblem = err
                    note("shortMessage relay problem: \(err). Retrying; nearby delivery still works.")
                }
                // Retry soon at first, then back off to 10 s while the relay stays unreachable.
                Thread.sleep(forTimeInterval: min(10, Double(failures)))
                continue
            }
            if failures > 0 {
                failures = 0
                announcedProblem = nil
                stateLock.lock(); _relayProblem = nil; stateLock.unlock()
                note("shortMessage relay reachable again. Long poll open.")
            }
            if let messages, count > 0 {
                for i in 0..<count {
                    let msg = messages[i]
                    let sender = msg.sender_name != nil ? String(cString: msg.sender_name) : ""
                    let senderID = msg.sender != nil ? String(cString: msg.sender) : ""
                    let text = msg.text != nil ? String(cString: msg.text) : ""
                    onMessage(senderID, sender, text)
                }
                sm_messages_free(messages, count)
            }
        }
    }

    // Contact and send calls run on their own thread. The long poll does not hold the
    // library lock while it waits on the network, so sends are not delayed by it.
    private let contactQueue = DispatchQueue(label: "battleship.shortmessage.contacts")

    // sm_qr_png_bytes does not use the client lock, so the QR is built on its own queue.
    // The contacts queue can be stuck behind sm_contacts waiting for the lock that the
    // 25 s long poll holds, which made the QR buttons appear to do nothing.
    private let qrQueue = DispatchQueue(label: "battleship.shortmessage.qr")

    /// This app's own contact QR PNG, cached on disk and keyed by the identity md5.
    /// The cached PNG is reused on every call and across launches while the identity is unchanged;
    /// it is made again only when the identity md5 changes.
    func ownQR(completion: @escaping (Data?) -> Void) {
        qrQueue.async { [weak self] in
            guard let self, let c = self.client else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let md5 = String(cString: sm_md5(c)).lowercased()
            let cacheDir = ShortMessageLink.identityDir.deletingLastPathComponent()
                .appendingPathComponent("qr-cache", isDirectory: true)
            let cacheURL = cacheDir.appendingPathComponent("own-qr-\(md5).png")
            if !md5.isEmpty, let cached = try? Data(contentsOf: cacheURL), cached.count > 8,
               cached.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) {
                DispatchQueue.main.async { completion(cached) }
                return
            }
            var bytes: UnsafeMutablePointer<UInt8>?
            var len: Int = 0
            let rc = sm_qr_png_bytes(c, &bytes, &len)
            var data: Data?
            if rc == 0, let bytes {
                data = Data(bytes: bytes, count: len)
                sm_bytes_free(bytes)
            }
            if let data, !md5.isEmpty {
                try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                try? data.write(to: cacheURL, options: .atomic)
            }
            DispatchQueue.main.async { completion(data) }
        }
    }

    /// Save a contact from a decoded contact-QR payload string. Nothing is sent.
    func addContact(qrPayload: String, completion: @escaping (Bool, String, [(md5: String, name: String)]) -> Void) {
        contactQueue.async { [weak self] in
            guard let self, let c = self.client else {
                DispatchQueue.main.async { completion(false, "shortMessage is not ready yet", []) }
                return
            }
            let rc = qrPayload.withCString { sm_add_contact_qr(c, $0) }
            let ok = rc == 0
            let message = ok ? "" : String(cString: sm_last_error(c))
            let list = ShortMessageLink.readContacts(c)
            DispatchQueue.main.async { completion(ok, message, list) }
        }
    }

    /// Send a 1:1 text message to a known contact md5 via sm_send_text.
    func sendText(to md5: String, text: String, completion: @escaping (Bool, String) -> Void) {
        contactQueue.async { [weak self] in
            guard let self, let c = self.client else {
                DispatchQueue.main.async { completion(false, "shortMessage is not ready yet") }
                return
            }
            var midOut: UnsafeMutablePointer<CChar>?
            let rc = md5.withCString { toPtr in
                text.withCString { textPtr in
                    sm_send_text(c, toPtr, textPtr, &midOut)
                }
            }
            let ok = rc == 0
            let mid = midOut != nil ? String(cString: midOut!) : ""
            if let midOut { sm_string_free(midOut) }
            let detail = ok ? mid : String(cString: sm_last_error(c))
            DispatchQueue.main.async { completion(ok, detail) }
        }
    }

    func contacts(completion: @escaping ([(md5: String, name: String)]) -> Void) {
        contactQueue.async { [weak self] in
            guard let self, let c = self.client else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let list = ShortMessageLink.readContacts(c)
            DispatchQueue.main.async { completion(list) }
        }
    }

    private static func readContacts(_ c: OpaquePointer) -> [(md5: String, name: String)] {
        var list: UnsafeMutablePointer<sm_contact>?
        var count: Int = 0
        guard sm_contacts(c, &list, &count) == 0, let list else { return [] }
        var result: [(md5: String, name: String)] = []
        for i in 0..<count {
            let md5 = list[i].md5 != nil ? String(cString: list[i].md5) : ""
            let name = list[i].name != nil ? String(cString: list[i].name) : ""
            result.append((md5, name))
        }
        sm_contacts_free(list, count)
        return result
    }
}
