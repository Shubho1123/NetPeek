import AppKit
import CoreImage.CIFilterBuiltins
import Darwin
import NetPeekCore
import Network
import Observation

/// Keeps this Mac and one paired phone (running Flux) in step: directly when
/// both are on the same Wi-Fi, through a locked online mailbox otherwise.
@MainActor
@Observable
final class SyncController {
    /// Where the mailbox lives. nil until it's online; the phone learns the
    /// address from the QR code. `defaults write` "mailboxAddress" to test.
    private static let onlineMailbox: String? = nil

    enum Route: String { case direct = "same Wi-Fi", away = "over the internet" }

    struct Pairing { let secret: Data; let expires: Date; let code: NSImage; let link: String }

    private(set) var phone: PairedPhone?
    private(set) var pairing: Pairing?
    private(set) var lastSync: Date? { didSet { UserDefaults.standard.set(lastSync, forKey: "phoneLastSync") } }
    private(set) var lastRoute: Route?
    private(set) var isChecking = false
    private(set) var problem: String?
    /// Goes up whenever new phone data lands, so pages can reload.
    private(set) var revision = 0

    /// "Sync when away from home", on unless switched off.
    var away: Bool {
        didSet {
            guard away != oldValue else { return }
            UserDefaults.standard.set(away, forKey: "syncAway")
            if away { Task { await syncAway() } } else if let box = mailbox(ignoringSwitch: true) { Task { try? await box.empty() } }
        }
    }
    var awayIsAvailable: Bool { mailboxAddress != nil }

    @ObservationIgnored private let history: HistoryController
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var port: UInt16 = 0
    @ObservationIgnored private var sessionRunning = false
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var pairingTask: Task<Void, Never>?
    @ObservationIgnored private var lastDirect: Date?
    @ObservationIgnored private var lastRead: Date?
    @ObservationIgnored private var phoneAllowsAway = true
    @ObservationIgnored private var macID = UUID().uuidString.lowercased()
    @ObservationIgnored private var started = false

    init(history: HistoryController) {
        self.history = history
        away = UserDefaults.standard.object(forKey: "syncAway") as? Bool ?? true
        lastSync = UserDefaults.standard.object(forKey: "phoneLastSync") as? Date
    }

    func start() {
        guard !started else { return }
        started = true
        load()
        guard phone != nil else { return }
        listen()
        startLoop()
    }

    // MARK: - Saved pairing (private file; the Keychain would ask again after
    // each update because the app isn't signed with a paid Apple account)

    private struct Saved: Codable { var macID: String; var phone: PairedPhone? }

    private static func file() throws -> URL {
        try HistoryController.databaseURL().deletingLastPathComponent().appendingPathComponent("phone.json")
    }
    private func load() {
        guard let url = try? Self.file(), let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        macID = saved.macID
        phone = saved.phone
    }
    private func save() throws {
        let url = try Self.file()
        let data = try JSONEncoder().encode(Saved(macID: macID, phone: phone))
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        try data.write(to: url)      // in place, so the file stays private
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Pairing

    func beginPairing() {
        cancelPairing()
        problem = nil
        let secret = SyncCrypto.randomBytes(32)
        let expires = Date.now.addingTimeInterval(300)
        pairingTask = Task { [weak self] in
            guard let self else { return }
            listen()
            for _ in 0..<20 where port == 0 { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            guard port != 0 else {
                problem = "NetPeek couldn't open a connection for your phone. Try again."
                return
            }
            var parts = URLComponents()
            parts.scheme = "netpeek"; parts.host = "pair"
            parts.queryItems = [
                .init(name: "v", value: "1"), .init(name: "id", value: macID),
                .init(name: "s", value: secret.base64URL), .init(name: "p", value: "\(port)"),
                .init(name: "h", value: Self.localAddresses().joined(separator: ",")),
            ]
            if away, let mailboxAddress { parts.queryItems?.append(.init(name: "m", value: mailboxAddress)) }
            guard let link = parts.string, let code = Self.qrCode(link) else { return }
            pairing = Pairing(secret: secret, expires: expires, code: code, link: link)

            // Also watch the mailbox, in case the phone can't reach this Mac.
            let box = away ? mailboxAddress.flatMap { Mailbox(address: $0, key: secret) } : nil
            while !Task.isCancelled, pairing != nil, Date.now < expires {
                if let box, let letter = try? await box.read(.phone), pairing != nil, !Task.isCancelled,
                   let phone = Self.newPhone(in: letter) {
                    let answer = SyncMessage.paired(name: Self.macName, key: phone.key, mailbox: mailboxAddress)
                    if (try? await box.save([answer], sent: Date.now.ms, to: .mac)) != nil { await finishPairing(phone) }
                    return
                }
                try? await Task.sleep(for: .seconds(3))
            }
            if !Task.isCancelled { cancelPairing() }
        }
    }

    private static func newPhone(in letter: Mailbox.Letter) -> PairedPhone? {
        for case .pair(let id, let name) in letter.messages { return PairedPhone.new(id: id, name: name) }
        return nil
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
        if phone == nil { stopListening() }
    }

    private func finishPairing(_ new: PairedPhone) async {
        if let old = mailbox(ignoringSwitch: true) { try? await old.empty() }
        try? await history.store?.clearPhone()
        phone = new
        lastSync = nil
        lastDirect = nil
        phoneAllowsAway = true
        pairing = nil
        do { try save() } catch { problem = "The pairing couldn't be saved. You may need to pair again after a restart." }
        revision += 1
        startLoop()
    }

    func unpair(deleteHistory: Bool) async {
        if let box = mailbox(ignoringSwitch: true) { try? await box.empty() }
        phone = nil
        try? save()
        loop?.cancel(); loop = nil
        stopListening()
        if deleteHistory { try? await history.store?.clearPhone(); lastSync = nil }
        revision += 1
    }

    // MARK: - Same Wi-Fi

    private func listen(anyPort: Bool = false) {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters, on: anyPort ? .any : 48210) else {
            if !anyPort { listen(anyPort: true) }
            return
        }
        listener.service = .init(name: "NetPeek-\(macID.prefix(8))", type: "_netpeek._tcp",
                                 txtRecord: NWTXTRecord(["v": "1", "id": macID]))
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor in
                guard let self, let listener, listener === self.listener else { return }
                switch state {
                case .ready: self.port = listener.port?.rawValue ?? 0
                case .failed:
                    // Usually the port is taken: use any free one instead.
                    self.stopListening()
                    if !anyPort { self.listen(anyPort: true) }
                default: break
                }
            }
        }
        self.listener = listener
        listener.start(queue: .global(qos: .utility))
    }

    private func stopListening() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    private func accept(_ connection: NWConnection) {
        guard !sessionRunning, SocketLink.isLocal(connection.endpoint), let store = history.store else { connection.cancel(); return }
        sessionRunning = true
        connection.start(queue: .global(qos: .utility))
        let host = PhoneSession.Host(macID: macID, macName: Self.macName, phone: phone,
                                     pairingSecret: pairing.flatMap { $0.expires > .now ? $0.secret : nil },
                                     away: away, mailbox: mailboxAddress)
        Task {
            defer { sessionRunning = false }
            await history.flush()
            guard let outcome = try? await PhoneSession.run(SocketLink(connection), host: host, store: store) else { return }
            switch outcome {
            case .paired(let phone):
                pairingTask?.cancel()
                await finishPairing(phone)
            case .synced(let have, let phoneAway):
                phoneAllowsAway = phoneAway
                try? await store.setSyncValue("phone_have", "\(have)")
                lastDirect = .now
                landed(.direct)
            }
        }
    }

    private func landed(_ route: Route) {
        lastSync = .now
        lastRoute = route
        problem = nil
        revision += 1
    }

    // MARK: - Away from home

    private var mailboxAddress: String? {
        UserDefaults.standard.string(forKey: "mailboxAddress") ?? Self.onlineMailbox
    }
    private func mailbox(ignoringSwitch: Bool = false) -> Mailbox? {
        guard ignoringSwitch || away, let phone, let mailboxAddress else { return nil }
        return Mailbox(address: mailboxAddress, key: phone.key)
    }

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while !Task.isCancelled {
                await self?.syncAway()
                try? await Task.sleep(for: .seconds(30 * 60))
            }
        }
    }

    /// Read the phone's box, then leave ours. Skipped after a recent direct sync.
    private func syncAway() async {
        guard let store = history.store, let phone, let box = mailbox() else { return }
        if let lastDirect, Date.now.timeIntervalSince(lastDirect) < 15 * 60 { return }
        await readMailbox()
        guard phoneAllowsAway, away, self.phone == phone else { return }
        do {
            await history.flush()
            let have = try await store.syncValue("phone_have").flatMap(Int64.init) ?? 0
            let sent = max(Date.now.ms, (try await store.syncValue("letter_sent").flatMap(Int64.init) ?? 0) + 1)
            let messages = [SyncMessage.state(have: await store.phoneHave(), away: true)]
                + (try await store.usageToShare(have: have)).map(SyncMessage.usage)
            try await box.save(messages, sent: sent, to: .mac)
            try await store.setSyncValue("letter_sent", "\(sent)")
        } catch {
            problem = "Couldn't reach the online mailbox. NetPeek will try again."
        }
    }

    private func readMailbox() async {
        guard let store = history.store, let phone, let box = mailbox(), !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        lastRead = .now
        do {
            guard let letter = try await box.read(.phone), self.phone == phone,
                  let news = try await store.accept(letter) else { problem = nil; return }
            phoneAllowsAway = news.away
            try await store.setSyncValue("phone_have", "\(news.phoneHave)")
            landed(.away)
        } catch is URLError {
            problem = "Couldn't reach the online mailbox. NetPeek will try again."
        } catch {
            problem = "Your phone's last update couldn't be read."
        }
    }

    /// The Phone page is open: get the latest, at most once a minute.
    func refresh() async {
        if let lastRead, Date.now.timeIntervalSince(lastRead) < 60 { return }
        if let lastDirect, Date.now.timeIntervalSince(lastDirect) < 60 { return }
        await readMailbox()
    }

    // MARK: - Helpers

    private static var macName: String { Host.current().localizedName ?? "Mac" }

    private static func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var result: [String] = []
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  Int32(item.pointee.ifa_flags) & IFF_UP != 0,
                  String(cString: item.pointee.ifa_name).hasPrefix("en") else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
            if !ip.hasPrefix("169.254") { result.append(ip) }
        }
        return result
    }

    private static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)),
              let bitmap = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: bitmap, size: image.extent.size)
    }
}
