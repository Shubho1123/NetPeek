import CryptoKit
import Foundation

/// The online mailbox for syncing away from home. It holds one locked box per
/// device and never has the key; see docs/SYNC-PLAN.md.
public struct Mailbox: Sendable {
    public enum Slot: String, Sendable { case phone, mac }
    public struct Letter: Sendable { public var sent: Int64; public var messages: [SyncMessage] }
    public enum Failure: Error, Equatable { case http(Int) }

    static let sizeLimit = 1 << 20
    static let usageLimit = 900_000

    let address: URL
    let token: String
    private let key: Data
    private let session: URLSession

    public init?(address: String, key: Data, session: URLSession = .shared) {
        guard let url = URL(string: address), let host = url.host(),
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost"].contains(host)) else { return nil }
        self.address = url
        self.key = key
        self.session = session
        token = SyncCrypto.derive(key, salt: Data(), info: "netpeek-flux/1 mailbox-token").withUnsafeBytes { Data($0) }.base64URL
    }

    private func lock(_ slot: Slot) -> SymmetricKey {
        SyncCrypto.derive(key, salt: Data(), info: "netpeek-flux/1 mailbox \(slot.rawValue)")
    }

    func seal(_ plain: Data, for slot: Slot, nonce: AES.GCM.Nonce = .init()) throws -> Data {
        try AES.GCM.seal(plain, using: lock(slot), nonce: nonce).combined!
    }

    static func encode(sent: Int64, _ messages: [SyncMessage]) throws -> Data {
        var body = Data("{\"v\":1,\"sent\":\(sent),\"messages\":[".utf8)
        var usage = 0
        var first = true
        for message in messages {
            let json = try message.json()
            if case .usage = message {
                // Oldest first; whatever doesn't fit goes next time.
                guard usage >= 0, usage + json.count <= usageLimit else { usage = -1; continue }
                usage += json.count
            }
            if !first { body.append(UInt8(ascii: ",")) }
            first = false
            body.append(json)
        }
        body.append(Data("]}".utf8))
        return body
    }

    public func save(_ messages: [SyncMessage], sent: Int64, to slot: Slot) async throws {
        let body = try seal(Self.encode(sent: sent, messages), for: slot)
        guard body.count <= Self.sizeLimit else { throw SyncCrypto.Failure.tooLarge }
        _ = try await request("PUT", "v1/\(slot.rawValue)", body: body)
    }

    /// The other device's box, or nil when it's empty.
    public func read(_ slot: Slot) async throws -> Letter? {
        guard let data = try await request("GET", "v1/\(slot.rawValue)") else { return nil }
        guard data.count <= Self.sizeLimit else { throw SyncCrypto.Failure.tooLarge }
        let plain = try AES.GCM.open(.init(combined: data), using: lock(slot))
        guard let object = try JSONSerialization.jsonObject(with: plain) as? [String: Any],
              object["v"] as? Int == 1, let sent = (object["sent"] as? NSNumber)?.int64Value,
              let messages = object["messages"] as? [[String: Any]] else { throw SyncCrypto.Failure.badMessage }
        return Letter(sent: sent, messages: try messages.map {
            try SyncMessage(json: JSONSerialization.data(withJSONObject: $0))
        })
    }

    public func empty() async throws { _ = try await request("DELETE", "v1") }

    private func request(_ method: String, _ path: String, body: Data? = nil) async throws -> Data? {
        var request = URLRequest(url: address.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        if body != nil { request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404, method == "GET" { return nil }
        guard (200..<300).contains(status) else { throw Failure.http(status) }
        return data
    }
}

extension HistoryStore {
    /// Applies the phone's letter. Returns nil if it's one we've already seen
    /// (or an old one replayed), otherwise what the phone has and its switch.
    public func accept(_ letter: Mailbox.Letter, now: Date = Date()) throws -> (phoneHave: Int64, away: Bool)? {
        let last = try syncValue("letter_seen").flatMap(Int64.init) ?? 0
        guard letter.sent > last, letter.sent < now.ms + 24 * 3_600_000 else { return nil }
        var result: (phoneHave: Int64, away: Bool) = (0, true)
        for message in letter.messages {
            switch message {
            case .state(let have, let away): result = (have, away)
            case .usage(let usage): try replacePhoneUsage(usage, now: now)
            case .plan(let plan): try setPhonePlan(plan)
            default: break
            }
        }
        try setSyncValue("letter_seen", String(letter.sent))
        return result
    }
}
