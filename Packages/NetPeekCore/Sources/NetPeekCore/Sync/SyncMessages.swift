import Foundation

/// Messages exchanged with the phone (docs/SYNC-PLAN.md, "Messages").
/// Times are Unix milliseconds; amounts are bytes.
public struct SyncUsage: Codable, Sendable, Equatable {
    public struct App: Codable, Sendable, Equatable { public var id: String; public var name: String }

    /// `[start, end, network, rx, tx]`
    public struct Total: Codable, Sendable, Equatable {
        public var start, end: Int64
        public var network: String
        public var rx, tx: Int64

        public init(start: Int64, end: Int64, network: String, rx: Int64, tx: Int64) {
            self.start = start; self.end = end; self.network = network; self.rx = rx; self.tx = tx
        }
        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            start = try c.decode(Int64.self); end = try c.decode(Int64.self); network = try c.decode(String.self)
            rx = try c.decode(Int64.self); tx = try c.decode(Int64.self)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(start); try c.encode(end); try c.encode(network); try c.encode(rx); try c.encode(tx)
        }
    }

    /// `[start, end, app index, network, rx, tx, foreground or null]`
    public struct Row: Codable, Sendable, Equatable {
        public var start, end: Int64
        public var app: Int
        public var network: String
        public var rx, tx: Int64
        public var foreground: Int64?

        public init(start: Int64, end: Int64, app: Int, network: String, rx: Int64, tx: Int64, foreground: Int64?) {
            self.start = start; self.end = end; self.app = app; self.network = network
            self.rx = rx; self.tx = tx; self.foreground = foreground
        }
        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            start = try c.decode(Int64.self); end = try c.decode(Int64.self); app = try c.decode(Int.self)
            network = try c.decode(String.self); rx = try c.decode(Int64.self); tx = try c.decode(Int64.self)
            foreground = c.isAtEnd ? nil : try c.decodeIfPresent(Int64.self)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(start); try c.encode(end); try c.encode(app); try c.encode(network)
            try c.encode(rx); try c.encode(tx)
            if let foreground { try c.encode(foreground) } else { try c.encodeNil() }
        }
    }

    public var from, to: Int64
    public var apps: [App]
    public var totals: [Total]
    public var rows: [Row]

    public init(from: Int64, to: Int64, apps: [App], totals: [Total], rows: [Row]) {
        self.from = from; self.to = to; self.apps = apps; self.totals = totals; self.rows = rows
    }

    private static let networks: Set<String> = ["mobile", "wifi", "wired", "any"]

    /// Data from another device is checked before it reaches the database.
    func isValid(now: Date) -> Bool {
        let latest = now.ms + 26 * 3_600_000
        func ok(_ start: Int64, _ end: Int64, _ network: String, _ a: Int64, _ b: Int64) -> Bool {
            start >= from && end <= to && start < end && end - start <= 26 * 3_600_000
                && Self.networks.contains(network)
                && (0...(1 << 50)).contains(a) && (0...(1 << 50)).contains(b)
        }
        return from > 0 && from < to && to <= latest
            && apps.allSatisfy { !$0.id.isEmpty && $0.id.count <= 256 && $0.name.count <= 256 }
            && totals.allSatisfy { ok($0.start, $0.end, $0.network, $0.rx, $0.tx) }
            && rows.allSatisfy {
                ok($0.start, $0.end, $0.network, $0.rx, $0.tx) && apps.indices.contains($0.app)
                    && ($0.foreground.map { $0 >= 0 } ?? true)
            }
    }
}

/// The phone's mobile plan, worked out by Flux and shown read-only.
public struct PhonePlan: Codable, Sendable, Equatable {
    public var type: String
    public var quota, used: Int64?
    public var start, end: Int64?
    public var warnPercent: Int?
    public var packEnds: Int64?
    public var asOf: Int64
}

public enum SyncMessage: Sendable, Equatable {
    case state(have: Int64, away: Bool)
    case usage(SyncUsage)
    case plan(PhonePlan)
    case pair(id: String, name: String)
    case paired(name: String, key: Data, mailbox: String?)
    case done, ok
    case unknown

    private struct Wire: Codable {
        var t: String
        var have: Int64?
        var away: Bool?
        var id, name, key, mailbox: String?
    }

    public init(json: Data) throws {
        let decoder = JSONDecoder()
        let w = try decoder.decode(Wire.self, from: json)
        switch w.t {
        case "state": self = .state(have: max(0, w.have ?? 0), away: w.away ?? true)
        case "usage": self = .usage(try decoder.decode(SyncUsage.self, from: json))
        case "plan": self = .plan(try decoder.decode(PhonePlan.self, from: json))
        case "pair": self = .pair(id: w.id ?? "", name: w.name ?? "")
        case "paired":
            guard let key = Data(base64Encoded: w.key ?? ""), key.count == 32 else { throw SyncCrypto.Failure.badMessage }
            self = .paired(name: w.name ?? "", key: key, mailbox: w.mailbox)
        case "done": self = .done
        case "ok": self = .ok
        default: self = .unknown
        }
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        struct Tagged<Body: Encodable>: Encodable {
            let t: String, body: Body
            enum Key: CodingKey { case t }
            func encode(to e: Encoder) throws {
                try body.encode(to: e)
                var c = e.container(keyedBy: Key.self)
                try c.encode(t, forKey: .t)
            }
        }
        switch self {
        case .state(let have, let away): return try encoder.encode(Wire(t: "state", have: have, away: away))
        case .usage(let u): return try encoder.encode(Tagged(t: "usage", body: u))
        case .plan(let p): return try encoder.encode(Tagged(t: "plan", body: p))
        case .pair(let id, let name): return try encoder.encode(Wire(t: "pair", id: id, name: name))
        case .paired(let name, let key, let mailbox):
            return try encoder.encode(Wire(t: "paired", name: name, key: key.base64EncodedString(), mailbox: mailbox))
        case .done: return try encoder.encode(Wire(t: "done"))
        case .ok: return try encoder.encode(Wire(t: "ok"))
        case .unknown: throw SyncCrypto.Failure.badMessage
        }
    }
}

extension Date {
    public var ms: Int64 { Int64((timeIntervalSince1970 * 1000).rounded(.down)) }
    public init(ms: Int64) { self.init(timeIntervalSince1970: Double(ms) / 1000) }
}
