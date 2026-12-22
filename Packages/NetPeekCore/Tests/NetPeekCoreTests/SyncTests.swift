import CryptoKit
import Foundation
import Testing
@testable import NetPeekCore

private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
private let testKey = Data((0..<32).map { UInt8($0) })

/// Two ends of an in-memory connection.
private actor Pipe {
    private var frames: [Data] = []
    private var waiting: CheckedContinuation<Data, any Error>?
    private var closed = false
    func put(_ d: Data) { if let w = waiting { waiting = nil; w.resume(returning: d) } else { frames.append(d) } }
    func take() async throws -> Data {
        if !frames.isEmpty { return frames.removeFirst() }
        if closed { throw CancellationError() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }
    func end() { closed = true; waiting?.resume(throwing: CancellationError()); waiting = nil }
}
private struct End: FrameLink {
    let inbox: Pipe, outbox: Pipe
    func read() async throws -> Data { try await inbox.take() }
    func write(_ f: Data) async throws { await outbox.put(f) }
    func close() { Task { await outbox.end() } }
}

/// A stand-in for Flux: the phone's half of the protocol.
private struct FakePhone {
    let link: End, id: String
    func open(_ mode: String, _ secret: Data) async throws -> (send: SyncCrypto.Lane, receive: SyncCrypto.Lane) {
        let hello = Data(#"{"v":1,"mode":"\#(mode)","id":"\#(id)","nonce":"\#(SyncCrypto.randomBytes(16).base64EncodedString())"}"#.utf8)
        try await link.write(hello)
        let l = SyncCrypto.lanes(secret: secret, phoneHello: hello, macHello: try await link.read())
        return (l.fromPhone, l.toPhone)
    }
}

@Suite("Phone sync")
struct SyncTests {
    private var india: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Kolkata")!; return c }
    private let now = Date(ms: 1_797_784_000_000)   // 21:56 in India

    private func usage(from: Int64 = 1_797_780_600_000, rx: Int64 = 1000) -> SyncUsage {
        SyncUsage(from: from, to: from + 3_600_000, apps: [.init(id: "com.example.a", name: "A")],
                  totals: [.init(start: from, end: from + 3_600_000, network: "mobile", rx: rx, tx: 10)],
                  rows: [.init(start: from, end: from + 3_600_000, app: 0, network: "mobile", rx: rx, tx: 10, foreground: 5)])
    }
    private func host(_ phone: PairedPhone?, secret: Data? = nil) -> PhoneSession.Host {
        .init(macID: "mac", macName: "Test Mac", phone: phone, pairingSecret: secret, away: true, mailbox: "https://example.com")
    }

    @Test("direct link matches the published test values")
    func vectors() throws {
        let phone = Data(#"{"v":1,"mode":"sync","id":"phone-test","nonce":"AAAAAAAAAAAAAAAAAAAAAA=="}"#.utf8)
        let mac = Data(#"{"v":1,"id":"mac-test","nonce":"AQEBAQEBAQEBAQEBAQEBAQ=="}"#.utf8)
        var lanes = SyncCrypto.lanes(secret: testKey, phoneHello: phone, macHello: mac)
        #expect(hex(try lanes.fromPhone.seal(Data(#"{"t":"done"}"#.utf8))) == "8cfa36679f4c142df0dba32e46ce39a2064caef345ae9bdeae20c056")
    }

    @Test("mailbox matches the published test values")
    func mailboxVectors() throws {
        let box = Mailbox(address: "https://example.com", key: testKey)!
        #expect(box.token == "gPNilvQ3DfwlSVyptZe9r7RK1g_d9l0BYLNWjyIDfJU")
        let sealed = try box.seal(Data(#"{"v":1,"sent":1797784000000,"messages":[{"t":"state","have":0,"away":true}]}"#.utf8),
                                  for: .phone, nonce: .init(data: Data(repeating: 2, count: 12)))
        #expect(hex(sealed).hasPrefix("02020202020202020202020253a07a110b20b3e5"))
        #expect(hex(sealed).hasSuffix("4510b9baad1bad6"))
        #expect(Mailbox(address: "http://example.com", key: testKey) == nil)
    }

    @Test("messages survive a round trip and unknown ones are ignored")
    func messages() throws {
        for m: SyncMessage in [.usage(usage()), .state(have: 5, away: false), .done, .ok,
                               .paired(name: "Mac", key: testKey, mailbox: "https://x.y")] {
            #expect(try SyncMessage(json: m.json()) == m)
        }
        #expect(try SyncMessage(json: Data(#"{"t":"later","x":1}"#.utf8)) == .unknown)
        #expect(try SyncMessage(json: Data(#"{"t":"state","have":1}"#.utf8)) == .state(have: 1, away: true))
    }

    @Test("receiving the same range twice replaces it")
    func replaces() async throws {
        let store = try HistoryStore(path: ":memory:")
        try await store.replacePhoneUsage(usage(), now: now)
        try await store.replacePhoneUsage(usage(rx: 3000), now: now)
        let apps = try await store.phoneApps(from: Date(ms: 0), to: now)
        #expect(apps.count == 1 && apps[0].mobile == 3010 && apps[0].foreground == 5)
        #expect(await store.phoneHave() == 1_797_784_200_000)
        #expect(try await store.totalUsage(from: Date(ms: 0), to: now).rxBytes == 0)   // never mixed with the Mac's
        try await store.clearPhone()
        #expect(await store.phoneHave() == 0)
    }

    @Test("bad data from a phone is refused and changes nothing")
    func rejects() async throws {
        let store = try HistoryStore(path: ":memory:")
        try await store.replacePhoneUsage(usage(), now: now)
        var outside = usage(); outside.rows[0].start -= 1
        var negative = usage(); negative.totals[0].rx = -1
        var badApp = usage(); badApp.rows[0].app = 7
        let future = usage(from: now.ms + 40 * 86_400_000)
        for bad in [outside, negative, badApp, future] {
            await #expect(throws: (any Error).self) { try await store.replacePhoneUsage(bad, now: now) }
        }
        #expect(try await store.phoneApps(from: Date(ms: 0), to: now).first?.mobile == 1010)
    }

    @Test("hours and days start on the local clock in half-hour time zones")
    func localTime() async throws {
        let store = try HistoryStore(path: ":memory:")
        // 21:05 and 22:05 in India, then 00:10 the next day.
        for ms: Int64 in [1_797_780_900_000, 1_797_784_500_000, 1_797_792_000_000] {
            try await store.record(bucket: ms / 60_000, interfaces: [.init(interface: "en0", rxBytes: 100, txBytes: 1)], apps: [])
        }
        let end = Date(ms: 1_797_800_000_000)
        let hours = try await store.usage(from: Date(ms: 1_797_700_000_000), to: end, by: .hour, calendar: india)
        #expect(hours.map(\.start.ms) == [1_797_780_600_000, 1_797_784_200_000, 1_797_791_400_000])
        let days = try await store.usage(from: Date(ms: 1_797_700_000_000), to: end, by: .day, calendar: india)
        #expect(days.map(\.rxBytes) == [200, 100])
        #expect(days.map(\.start.ms) == [1_797_705_000_000, 1_797_791_400_000])
    }

    @Test("shared Mac usage hides paths, merges a bundle's programs and skips VPN")
    func sharing() async throws {
        let store = try HistoryStore(path: ":memory:")
        try await store.setSyncValue("apps_since", "0")
        let minute = 1_797_780_900_000 / 60_000 as Int64
        try await store.record(bucket: minute, interfaces: [
            .init(interface: "en0", rxBytes: 900, txBytes: 9), .init(interface: "utun3", rxBytes: 500, txBytes: 5),
        ], apps: [
            .init(identity: .init(executable: "/Users/someone/bin/tool", displayName: "/Users/someone/bin/tool"), rxBytes: 1, txBytes: 1),
            .init(identity: .init(executable: "/A/one", bundleID: "com.a", displayName: "A"), rxBytes: 10, txBytes: 0),
            .init(identity: .init(executable: "/A/two", bundleID: "com.a", displayName: "A"), rxBytes: 20, txBytes: 0),
        ])
        let chunks = try await store.usageToShare(have: 0, now: now, calendar: india)
        #expect(chunks.allSatisfy { $0.isValid(now: now) })
        #expect(zip(chunks, chunks.dropFirst()).allSatisfy { $0.to == $1.from })   // no gaps
        let last = chunks.last!
        #expect(last.totals.map(\.rx) == [900])
        #expect(Set(last.apps.map(\.id)) == ["mac:tool", "com.a"])
        #expect(last.rows.contains { $0.rx == 30 })
        #expect(!String(decoding: try SyncMessage.usage(last).json(), as: UTF8.self).contains("someone"))
        let next = try await store.usageToShare(have: last.to, now: now, calendar: india)
        #expect(next.count == 1 && next[0].from == 1_797_777_000_000)              // two-hour overlap only
    }

    @Test("pair, then sync both ways")
    func session() async throws {
        let store = try HistoryStore(path: ":memory:")
        try await store.record(bucket: now.ms / 60_000 - 1, interfaces: [.init(interface: "en0", rxBytes: 77, txBytes: 0)], apps: [])
        let secret = SyncCrypto.randomBytes(32)

        var (a, b) = (Pipe(), Pipe())
        let mac = End(inbox: a, outbox: b)
        var phone = FakePhone(link: End(inbox: b, outbox: a), id: "p1")
        async let pairing = PhoneSession.run(mac, host: host(nil, secret: secret), store: store, now: now)
        var (send, receive) = try await phone.open("pair", secret)
        try await phone.link.write(send.seal(SyncMessage.pair(id: "p1", name: "Pixel").json()))
        guard case .paired(_, let key, let mailbox) = try SyncMessage(json: receive.open(try await phone.link.read())) else { Issue.record("no key"); return }
        #expect(mailbox == "https://example.com" && key != secret)
        try await phone.link.write(send.seal(SyncMessage.ok.json()))
        guard case .paired(let saved) = try await pairing else { Issue.record("not paired"); return }
        #expect(saved == PairedPhone(id: "p1", name: "Pixel", key: key))

        (a, b) = (Pipe(), Pipe())
        let mac2 = End(inbox: a, outbox: b); phone = FakePhone(link: End(inbox: b, outbox: a), id: "p1")
        async let syncing = PhoneSession.run(mac2, host: host(saved), store: store, now: now)
        (send, receive) = try await phone.open("sync", key)
        for m: SyncMessage in [.state(have: 0, away: true), .usage(usage()), .done] { try await phone.link.write(send.seal(m.json())) }
        var got: [SyncMessage] = []
        while got.last != .done { got.append(try SyncMessage(json: receive.open(try await phone.link.read()))) }
        try await phone.link.write(send.seal(SyncMessage.ok.json()))
        let outcome = try await syncing
        #expect(outcome == .synced(phoneHave: 0, away: true))
        #expect(got.contains { if case .usage(let u) = $0 { u.totals.contains { $0.rx == 77 } } else { false } })
        #expect(try await store.phoneApps(from: Date(ms: 0), to: now).first?.mobile == 1010)
    }

    @Test("strangers, wrong keys and closed pairing are refused")
    func refuses() async throws {
        let store = try HistoryStore(path: ":memory:")
        let known = PairedPhone(id: "p1", name: "P", key: testKey)
        for (id, mode, secret) in [("p2", "sync", testKey), ("p1", "pair", testKey), ("p1", "sync", Data(count: 32))] {
            let (a, b) = (Pipe(), Pipe())
            let mac = End(inbox: a, outbox: b), phone = FakePhone(link: End(inbox: b, outbox: a), id: id)
            let hosting = host(known)
            let result = Task { try await PhoneSession.run(mac, host: hosting, store: store, now: now) }
            if var lanes = try? await phone.open(mode, secret) {
                try? await phone.link.write(lanes.send.seal(SyncMessage.state(have: 0, away: true).json()))
            }
            await #expect(throws: (any Error).self) { _ = try await result.value }
        }
        #expect(await store.phoneHave() == 0)
    }

    @Test("an old letter from the mailbox is ignored")
    func replayedLetter() async throws {
        let store = try HistoryStore(path: ":memory:")
        let letter = Mailbox.Letter(sent: now.ms, messages: [.state(have: 9, away: true), .usage(usage())])
        #expect(try await store.accept(letter, now: now)?.phoneHave == 9)
        #expect(try await store.accept(letter, now: now) == nil)
    }

    @Test("a full box keeps the oldest usage and stays under the limit")
    func boxLimit() throws {
        let big = (0..<20).map { i -> SyncMessage in
            var u = usage(); u.apps = (0..<900).map { .init(id: "com.example.\(i).\($0)", name: String(repeating: "x", count: 60)) }
            return .usage(u)
        }
        let data = try Mailbox.encode(sent: 1, [.state(have: 0, away: true)] + big + [.state(have: 1, away: true)])
        #expect(data.count < Mailbox.sizeLimit - 28 && data.count > 700_000)
        #expect(String(decoding: data, as: UTF8.self).contains("com.example.0.0"))
        #expect(!String(decoding: data, as: UTF8.self).contains("com.example.19.0"))
        #expect(try JSONSerialization.jsonObject(with: data) is [String: Any])
    }

    @Test("traffic inside this Mac isn't counted")
    func loopback() {
        #expect(FlowAggregator.isLoopback("127.0.0.1") && FlowAggregator.isLoopback("::1"))
        #expect(!FlowAggregator.isLoopback("192.168.1.2") && !FlowAggregator.isLoopback("1270::1"))
    }

    /// Needs `node mailbox/local.mjs`; set MAILBOX_URL to run it.
    @Test("save, read and empty a real mailbox", .enabled(if: ProcessInfo.processInfo.environment["MAILBOX_URL"] != nil))
    func realMailbox() async throws {
        let url = ProcessInfo.processInfo.environment["MAILBOX_URL"]!
        let box = Mailbox(address: url, key: SyncCrypto.randomBytes(32))!
        #expect(try await box.read(.phone) == nil)
        try await box.save([.state(have: 3, away: true), .usage(usage())], sent: 10, to: .phone)
        try await box.save([.state(have: 4, away: true), .usage(usage())], sent: 11, to: .phone)
        let letter = try await box.read(.phone)
        #expect(letter?.sent == 11 && letter?.messages == [.state(have: 4, away: true), .usage(usage())])
        #expect(try await box.read(.mac) == nil)
        #expect(try await Mailbox(address: url, key: SyncCrypto.randomBytes(32))!.read(.phone) == nil)
        try await box.empty()
        #expect(try await box.read(.phone) == nil)
    }
}
