import SwiftUI
import AVFoundation
import AppKit
import Vision
import UniformTypeIdentifiers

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
    @Published var enemyShips: [String: EnemyShipState] = [:]
    @Published var status = "My view: pick a ship on the left, then click a square to place it."
    @Published var linkStatus = "shortMessage starting…"
    @Published var contacts: [(md5: String, name: String)] = []
    @Published var opponentMD5: String? = UserDefaults.standard.string(forKey: "opponentMD5")
    @Published var qrStatus = ""
    @Published var ownQR: NSImage?
    @Published var showOwnQR = false
    let link = ShortMessageLink()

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
        }
        selectedShip = ShipKind.allCases.first { k in !ships.contains { $0.kind == k } }
    }

    func save() {
        let saved = Saved(ships: ships, myMarks: myMarks, theirMarks: theirMarks, enemyShips: enemyShips, gameStarted: gameStarted, turnID: turnID)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: saveURL, options: .atomic)
        }
    }

    func startLink() {
        link.start { [weak self] senderID, sender, text in
            DispatchQueue.main.async {
                self?.applyMessage(senderID: senderID, sender: sender, text: text)
            }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.linkStatus != self.link.status {
                self.linkStatus = self.link.status
            }
            self.beginTurnIfNeeded()
            if !self.link.status.hasPrefix("shortMessage ready") { return }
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
            status = "Their view: their waters. Choose Hit, Miss or Clear, then click a square."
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
            switch mode {
            case .hit:
                theirMarks[k] = .hit
                status = "Hit at \(name) on their waters"
            case .miss:
                theirMarks[k] = .miss
                status = "Miss at \(name) on their waters"
            case .clear:
                theirMarks[k] = nil
                status = "Cleared \(name) on their waters"
            }
            // After I fire, the opponent resolves the shot and gets the next turn.
            if mode != .clear, turnID != nil, isMyTurn {
                setTurn(mine: false)
                status += ". Their turn."
            }
            save()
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
        guard !gameStarted else {
            status = "The game has started, so ships cannot be moved."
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
        guard !gameStarted else {
            status = "The game has started, so the \(kind.title) cannot be rotated."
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
        guard !gameStarted else {
            status = "The game has started, so ships are locked."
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
        let missing = ShipKind.allCases.filter { k in !ships.contains { $0.kind == k } }
        guard missing.isEmpty else {
            status = "Place all five ships before starting. Missing: " + missing.map { $0.title }.joined(separator: ", ") + "."
            return
        }
        gameStarted = true
        status = "Game started. Your ships are locked."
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
    }

    func placeShip(row: Int, col: Int) {
        guard !gameStarted else { return }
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
        /// Opponent fired at one of my squares.
        case incomingShot(game: String?, cell: String)
        /// Result of a shot I fired.
        case result(game: String?, hit: Bool, cell: String)
        case otherGame(String)
        case notAGameMessage
    }

    static func isGameID(_ token: String) -> Bool {
        let parts = token.lowercased().split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { $0.count == 32 && $0.allSatisfy { c in c.isHexDigit } }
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
            let cell = ((obj["cell"] ?? obj["square"]) as? String)?.uppercased() ?? ""
            guard !cell.isEmpty else { return .notAGameMessage }
            if kind == "SHOT" || kind == "FIRE" { return .incomingShot(game: tag, cell: cell) }
            guard kind == "HIT" || kind == "MISS" else { return .notAGameMessage }
            return .result(game: tag, hit: kind == "HIT", cell: cell)
        }
        var parts = trimmed.uppercased().split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        var tag: String?
        if parts.count == 3 {
            if isGameID(parts[0]) {
                tag = parts[0].lowercased()
            } else if parts[0] != gameTag {
                return .otherGame(parts[0])
            }
            parts.removeFirst()
        }
        guard parts.count == 2 else { return .notAGameMessage }
        switch parts[0] {
        case "SHOT", "FIRE": return .incomingShot(game: tag, cell: parts[1])
        case "HIT": return .result(game: tag, hit: true, cell: parts[1])
        case "MISS": return .result(game: tag, hit: false, cell: parts[1])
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
        guard gameStarted, turnID == nil, let first = firstShooterID else { return }
        turnID = first
        if isMyTurn { view = .theirs }
        save()
    }

    var isMyTurn: Bool {
        guard let turnID else { return false }
        return turnID == link.identity.lowercased()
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
        if mine { view = .theirs }
    }

    func applyMessage(senderID: String, sender: String, text: String) {
        let parsed = GameModel.parseGameMessage(text)
        let tag: String?
        switch parsed {
        case .incomingShot(let g, _), .result(let g, _, _): tag = g
        case .otherGame(let game):
            status = "Ignored a message for another game (\(game)) from \(sender)"
            return
        case .notAGameMessage:
            status = "Message from \(sender): \(text)"
            return
        }
        if let why = gameMismatch(tag) {
            status = "Ignored a message from \(sender): \(why)"
            return
        }
        if let opp = opponentMD5?.lowercased(), !senderID.isEmpty, senderID.lowercased() != opp {
            status = "Ignored a game message from \(sender), who is not the opponent"
            return
        }
        switch parsed {
        case .incomingShot(_, let cellText):
            // A shot at my ships goes on My view, whichever view is showing.
            guard let cell = parseCell(cellText) else {
                status = "Message from \(sender): \(text)"
                return
            }
            let k = key(row: cell.row, col: cell.col)
            let hit = ship(at: cell.row, col: cell.col) != nil
            myMarks[k] = hit ? .hit : .miss
            // The player who received and resolved a shot gets the next turn.
            setTurn(mine: true)
            status = "\(sender) fired at \(cellName(row: cell.row, col: cell.col)): \(hit ? "hit" : "miss"). Your turn."
            save()
        case .result(_, let hit, let cellText):
            // A result of my shot goes on Their view (their waters).
            guard let cell = parseCell(cellText) else {
                status = "Message from \(sender): \(text)"
                return
            }
            let k = key(row: cell.row, col: cell.col)
            theirMarks[k] = hit ? .hit : .miss
            status = "\(hit ? "Hit" : "Miss") at \(cellName(row: cell.row, col: cell.col)) on their waters (from \(sender))"
            save()
        default:
            return
        }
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
        return contacts.first { $0.md5 == md5 }?.name ?? md5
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
        guard let image = NSImage(contentsOf: url),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            qrStatus = "Could not open \(url.lastPathComponent) as an image."
            return
        }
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
    let videoURL: URL
    let hitImage: NSImage?
    let missImage: NSImage?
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
                // Ships sit above the click cells so a click or drag on a ship reaches it.
                if model.view == .mine {
                    ForEach(model.ships) { ship in
                        placedShipView(ship, origin: origin, cell: cell)
                    }
                    // Shots against me, drawn over my ships.
                    ForEach(0..<10, id: \.self) { row in
                        ForEach(0..<10, id: \.self) { col in
                            markView(model.myMarks[model.key(row: row, col: col)], cell: cell)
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
            .onDrop(of: [.text], delegate: ShipDropDelegate(model: model, side: side, origin: origin, cell: cell))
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

    @ViewBuilder
    private func markView(_ mark: Mark?, cell: CGFloat) -> some View {
        if mark == .hit, let hitImage {
            AnimatedImage(image: hitImage).padding(cell * 0.12)
        } else if mark == .miss, let missImage {
            Image(nsImage: missImage).resizable().scaledToFit().padding(cell * 0.12)
        }
    }

    @ViewBuilder
    private func cellView(row: Int, col: Int, cell: CGFloat) -> some View {
        let mark = model.view == .theirs ? model.theirMarks[model.key(row: row, col: col)] : nil
        ZStack {
            Color.white.opacity(0.001)
            markView(mark, cell: cell)
        }
        .contentShape(Rectangle())
        // On My view a click on a cell that a ship occupies rotates that ship.
        // The cell decides which ship, so the hit area is exactly the ship's cells,
        // even for a vertical ship whose rotated image keeps its horizontal layout box.
        .onTapGesture { model.place(row: row, col: col) }
        .modifier(ShipCellDrag(model: model, row: row, col: col, shipImages: shipImages))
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
    let row: Int
    let col: Int
    let shipImages: [ShipKind: NSImage]

    func body(content: Content) -> some View {
        if model.view == .mine, !model.gameStarted, let ship = model.ship(at: row, col: col) {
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
    let side: CGFloat
    let origin: CGFloat
    let cell: CGFloat

    func validateDrop(info: DropInfo) -> Bool {
        model.view == .mine && !model.gameStarted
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
            Text(model.gameStarted ? "Game started: ships are locked." : "Drag a ship onto the board. Click a placed ship to rotate it.")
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
                    .disabled(model.gameStarted)
            }
            Button("Random") { model.placeRandomFleet() }
                .buttonStyle(GreenOutlineButton())
                .disabled(model.gameStarted)
                .help("Place all five ships at random")
            Button("Remove selected") {
                if let k = model.selectedShip { model.removeShip(k) }
            }
            .disabled(model.gameStarted || model.selectedShip == nil || !model.ships.contains { $0.kind == model.selectedShip })
            if model.gameStarted {
                Text("Started. Ships locked.")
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
                        Text(state.rawValue)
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

struct ContentView: View {
    @StateObject private var model = GameModel()
    let videoURL: URL
    let hitImage: NSImage?
    let missImage: NSImage?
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
                        Menu("Opponent: \(name)") {
                            ForEach(model.contacts, id: \.md5) { c in
                                Button(c.name.isEmpty ? c.md5 : c.name) { model.chooseOpponent(c.md5) }
                            }
                        }
                        .frame(maxWidth: 220)
                    } else {
                        Text("Opponent: \(name)").foregroundStyle(.green)
                    }
                } else {
                    Text("Opponent: none yet").foregroundStyle(.green.opacity(0.7))
                }
                if !model.turnText.isEmpty {
                    Text(model.turnText)
                        .bold()
                        .foregroundStyle(model.isMyTurn ? Color.green : Color.gray)
                }
                if model.gameStarted {
                    Text("Game started").foregroundStyle(.orange).bold()
                } else {
                    Button("Start game") { model.startGame() }
                        .buttonStyle(GreenOutlineButton())
                }
                Button("Import QR…") { model.importQR() }
                    .buttonStyle(GreenOutlineButton())
                Button("My QR") { model.showMyQR() }
                    .buttonStyle(GreenOutlineButton())
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            HStack(spacing: 8) {
                Text(model.view == .mine ? "My view: your ships" : "Their view: their waters")
                    .foregroundStyle(.green)
                    .bold()
                // Always laid out, only hidden on My view, so this row keeps the same height.
                HStack(spacing: 8) {
                    Text("Place").foregroundStyle(.green)
                    ForEach(PlaceMode.allCases) { mode in
                        Button(mode.rawValue) { model.mode = mode }
                            .buttonStyle(.borderedProminent)
                            .tint(model.mode == mode ? .green : .gray)
                            .controlSize(.small)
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

            // Both sidebar spaces are reserved in both views, so the radar stays put when switching.
            HStack(alignment: .top, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    Color.black
                    if model.view == .mine {
                        ShipSidebar(model: model, shipImages: shipImages)
                    }
                }
                .frame(width: 180)
                RadarBoard(model: model, videoURL: videoURL, hitImage: hitImage, missImage: missImage, shipImages: shipImages)
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ZStack(alignment: .topLeading) {
                    Color.black
                    if model.view == .theirs {
                        EnemySidebar(model: model, shipImages: shipImages)
                    }
                }
                .frame(width: 180)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 1) {
                Text(model.status).foregroundStyle(.green).lineLimit(1)
                Text(model.linkStatus).foregroundStyle(.green.opacity(0.8)).font(.caption).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
        .background(Color.black)
        .onAppear {
            model.startLink()
            fitWindowToScreen()
            // Local testing only: BATTLESHIP_IMPORT_QR=/path/to/qr.png imports that QR on launch.
            if let path = ProcessInfo.processInfo.environment["BATTLESHIP_IMPORT_QR"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { model.importQR(from: URL(fileURLWithPath: path)) }
            }
            if ProcessInfo.processInfo.environment["BATTLESHIP_SHOW_QR"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { model.showMyQR() }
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


/// Plays an animated image, such as the fire hit icon. SwiftUI Image shows only the first frame.
struct AnimatedImage: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.image = image
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
        view.animates = true
    }
}

@main
struct BattleshipRadarApp: App {
    var body: some Scene {
        WindowGroup("Battleship Radar") {
            ContentView(
                videoURL: Bundle.main.url(forResource: "battleship_radar", withExtension: "mp4")!,
                hitImage: (Bundle.main.url(forResource: "fire", withExtension: "gif")
                    ?? Bundle.main.url(forResource: "hit", withExtension: "png")).flatMap { NSImage(contentsOf: $0) },
                missImage: Bundle.main.url(forResource: "miss", withExtension: "png").flatMap { NSImage(contentsOf: $0) },
                shipImages: Dictionary(uniqueKeysWithValues: ShipKind.allCases.compactMap { kind in
                    Bundle.main.url(forResource: kind.imageName, withExtension: "png")
                        .flatMap { NSImage(contentsOf: $0) }
                        .map { (kind, $0) }
                })
            )
            .frame(minWidth: 760, minHeight: 500)
        }
        .defaultSize(width: 1040, height: 730)
    }
}
