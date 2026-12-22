import Foundation
import Network

/// The phone this Mac is paired with. Saved in a private file, never logged.
public struct PairedPhone: Codable, Sendable, Equatable {
    public var id, name: String
    public var key: Data
    public init(id: String, name: String, key: Data) { self.id = id; self.name = name; self.key = key }
}

/// Moves whole frames; a plain protocol so sessions can be tested in memory.
public protocol FrameLink: Sendable {
    func read() async throws -> Data
    func write(_ frame: Data) async throws
    func close()
}

/// The Mac's half of one direct connection from the phone.
public struct PhoneSession: Sendable {
    public struct Host: Sendable {
        public var macID, macName: String
        public var phone: PairedPhone?
        public var pairingSecret: Data?
        public var away: Bool
        public var mailbox: String?
        public init(macID: String, macName: String, phone: PairedPhone?, pairingSecret: Data?, away: Bool, mailbox: String?) {
            self.macID = macID; self.macName = macName; self.phone = phone
            self.pairingSecret = pairingSecret; self.away = away; self.mailbox = mailbox
        }
    }
    public enum Outcome: Sendable, Equatable {
        case paired(PairedPhone)
        case synced(phoneHave: Int64, away: Bool)
    }

    private struct Hello: Codable { var v: Int; var mode: String?; var id: String; var nonce: String }

    public static func run(_ link: any FrameLink, host: Host, store: HistoryStore, now: Date = Date()) async throws -> Outcome {
        defer { link.close() }
        let phoneHello = try await link.read()
        guard phoneHello.count < 4096, let hello = try? JSONDecoder().decode(Hello.self, from: phoneHello),
              hello.v == 1, let nonce = Data(base64Encoded: hello.nonce), nonce.count == 16 else { throw SyncCrypto.Failure.badMessage }

        let pairing = hello.mode == "pair"
        guard let secret = pairing ? host.pairingSecret : (hello.id == host.phone?.id ? host.phone?.key : nil)
        else { throw SyncCrypto.Failure.unknownPhone }

        let macHello = try JSONEncoder().encode(Hello(v: 1, id: host.macID, nonce: SyncCrypto.randomBytes(16).base64EncodedString()))
        try await link.write(macHello)
        var (fromPhone, toPhone) = SyncCrypto.lanes(secret: secret, phoneHello: phoneHello, macHello: macHello)

        func next() async throws -> SyncMessage { try SyncMessage(json: fromPhone.open(try await link.read())) }
        func send(_ message: SyncMessage) async throws { try await link.write(toPhone.seal(message.json())) }

        if pairing {
            guard case .pair(let id, let name) = try await next(), let phone = PairedPhone.new(id: id, name: name) else {
                throw SyncCrypto.Failure.badMessage
            }
            try await send(.paired(name: host.macName, key: phone.key, mailbox: host.away ? host.mailbox : nil))
            guard case .ok = try await next() else { throw SyncCrypto.Failure.badMessage }
            return .paired(phone)
        }

        // Opening the first message proves the phone holds the key.
        guard case .state(let have, let away) = try await next() else { throw SyncCrypto.Failure.badMessage }
        try await send(.state(have: store.phoneHave(), away: host.away))
        receiving: while true {
            switch try await next() {
            case .usage(let usage): try await store.replacePhoneUsage(usage, now: now)
            case .plan(let plan): try await store.setPhonePlan(plan)
            case .done: break receiving
            default: break
            }
        }
        for usage in try await store.usageToShare(have: have, now: now) { try await send(.usage(usage)) }
        try await send(.done)
        guard case .ok = try await next() else { throw SyncCrypto.Failure.badMessage }
        return .synced(phoneHave: have, away: away)
    }
}

extension PairedPhone {
    /// A newly paired phone gets its own fresh key; the QR secret is dropped.
    public static func new(id: String, name: String) -> PairedPhone? {
        guard (1...128).contains(id.count) else { return nil }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)
        return PairedPhone(id: id, name: clean.isEmpty ? "Phone" : String(clean), key: SyncCrypto.randomBytes(32))
    }
}

/// Length-prefixed frames over TCP, giving up after 10 silent seconds.
public final class SocketLink: FrameLink {
    static let limit = 4 << 20
    private let connection: NWConnection
    public init(_ connection: NWConnection) { self.connection = connection }

    public func read() async throws -> Data {
        let size = try await receive(4).reduce(0) { $0 << 8 | Int($1) }
        guard size > 0, size <= Self.limit else { throw SyncCrypto.Failure.tooLarge }
        return try await receive(size)
    }

    private func receive(_ count: Int) async throws -> Data {
        let timeout = Task { [connection] in
            try await Task.sleep(for: .seconds(10))
            connection.cancel()
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { done.resume(returning: data) }
                else { done.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
            }
        }
    }

    public func write(_ frame: Data) async throws {
        guard frame.count <= Self.limit else { throw SyncCrypto.Failure.tooLarge }
        let timeout = Task { [connection] in
            try await Task.sleep(for: .seconds(30))
            connection.cancel()
        }
        defer { timeout.cancel() }
        let size = withUnsafeBytes(of: UInt32(frame.count).bigEndian) { Data($0) }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(content: size + frame, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    public func close() {
        // Let the last frame leave before the connection ends.
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }

    /// Only devices on this network may connect, never the open internet.
    public static func isLocal(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return isPrivate(Array(a.rawValue))
        case .ipv6(let a):
            if let v4 = a.asIPv4 { return isPrivate(Array(v4.rawValue)) }
            let b = Array(a.rawValue)
            return a.isLoopback || a.isLinkLocal || b[0] & 0xfe == 0xfc
        default: return false
        }
    }
    private static func isPrivate(_ b: [UInt8]) -> Bool {
        b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }
}
