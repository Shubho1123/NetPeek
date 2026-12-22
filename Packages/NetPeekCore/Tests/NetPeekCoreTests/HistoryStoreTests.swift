import Testing
import Foundation
@testable import NetPeekCore

@Suite("HistoryStore (SQLite)")
struct HistoryStoreTests {

    private func makeStore() throws -> HistoryStore {
        try HistoryStore(path: ":memory:")
    }

    private func app(_ name: String) -> AppIdentity {
        AppIdentity(executable: "/Applications/\(name).app/Contents/MacOS/\(name)",
                    bundleID: "com.example.\(name)", displayName: name)
    }

    @Test("fresh database is migrated to the latest schema version")
    func migratesOnOpen() async throws {
        let store = try makeStore()
        #expect(try await store.schemaVersion() == 3)
    }

    @Test("records and reads back per-interface system usage")
    func recordsSystemUsage() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let bucket = TimeBucket.index(for: base)

        try await store.record(
            bucket: bucket,
            interfaces: [
                InterfaceUsageSample(interface: "en0", rxBytes: 1000, txBytes: 200),
                InterfaceUsageSample(interface: "en1", rxBytes: 500, txBytes: 50),
            ],
            apps: [])

        let buckets = try await store.systemUsage(from: base.addingTimeInterval(-60),
                                                  to: base.addingTimeInterval(60))
        #expect(buckets.count == 1)
        #expect(buckets.first?.rxBytes == 1500)  // summed across interfaces
        #expect(buckets.first?.txBytes == 250)

        let en0 = try await store.systemUsage(from: base.addingTimeInterval(-60),
                                              to: base.addingTimeInterval(60), interface: "en0")
        #expect(en0.first?.rxBytes == 1000)
    }

    @Test("re-recording the same bucket accumulates additively")
    func accumulatesOnConflict() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let bucket = TimeBucket.index(for: base)
        let iface = InterfaceUsageSample(interface: "en0", rxBytes: 100, txBytes: 10)
        try await store.record(bucket: bucket, interfaces: [iface], apps: [])
        try await store.record(bucket: bucket, interfaces: [iface], apps: [])

        let total = try await store.totalUsage(from: base.addingTimeInterval(-60),
                                               to: base.addingTimeInterval(60))
        #expect(total.rxBytes == 200)
        #expect(total.txBytes == 20)
    }

    @Test("per-app usage and history, with app upsert by executable")
    func recordsAppUsage() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let safari = app("Safari")
        let mail = app("Mail")

        // Two minutes of Safari, one of Mail.
        try await store.record(bucket: TimeBucket.index(for: base), interfaces: [],
                               apps: [AppUsageSample(identity: safari, rxBytes: 3000, txBytes: 100)])
        try await store.record(bucket: TimeBucket.index(for: base.addingTimeInterval(60)), interfaces: [],
                               apps: [AppUsageSample(identity: safari, rxBytes: 1000, txBytes: 50),
                                      AppUsageSample(identity: mail, rxBytes: 200, txBytes: 500)])

        let usage = try await store.appUsage(from: base.addingTimeInterval(-60),
                                             to: base.addingTimeInterval(120))
        #expect(usage.count == 2)
        // Safari has more total (4150) than Mail (700) → sorted first.
        #expect(usage.first?.identity.displayName == "Safari")
        #expect(usage.first?.rxBytes == 4000)
        #expect(usage.first?.txBytes == 150)

        let safariHistory = try await store.appHistory(
            executable: safari.executable,
            from: base.addingTimeInterval(-60), to: base.addingTimeInterval(120))
        #expect(safariHistory.count == 2)
        #expect(safariHistory.map(\.rxBytes) == [3000, 1000])
    }

    @Test("zero-byte samples are not stored")
    func skipsZeroSamples() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.record(
            bucket: TimeBucket.index(for: base),
            interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 0, txBytes: 0)],
            apps: [AppUsageSample(identity: app("Idle"), rxBytes: 0, txBytes: 0)])
        let total = try await store.totalUsage(from: base.addingTimeInterval(-60),
                                               to: base.addingTimeInterval(60))
        #expect(total.rxBytes == 0)
        #expect(try await store.appUsage(from: base.addingTimeInterval(-60),
                                         to: base.addingTimeInterval(60)).isEmpty)
    }

    @Test("prune deletes old buckets and orphaned apps")
    func prunesOldData() async throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-3 * 86_400)   // 3 days ago
        try await store.record(bucket: TimeBucket.index(for: old), interfaces: [],
                               apps: [AppUsageSample(identity: app("Old"), rxBytes: 100, txBytes: 100)])
        try await store.record(bucket: TimeBucket.index(for: now), interfaces: [],
                               apps: [AppUsageSample(identity: app("New"), rxBytes: 100, txBytes: 100)])

        try await store.prune(before: now.addingTimeInterval(-86_400))  // keep last day

        let remaining = try await store.appUsage(from: old.addingTimeInterval(-86_400),
                                                 to: now.addingTimeInterval(86_400))
        #expect(remaining.count == 1)
        #expect(remaining.first?.identity.displayName == "New")
    }

    @Test("bucketMinutes rolls minute buckets up without losing or double-counting bytes")
    func rollsUpBuckets() async throws {
        let store = try makeStore()
        // Anchor to a bucket-aligned time so the 3 recorded minutes land in a
        // single 60-minute rollup group, not split across two.
        let base = TimeBucket.start(of: TimeBucket.index(for: Date(timeIntervalSince1970: 1_800_000_000)))

        for minuteOffset in 0..<3 {
            try await store.record(
                bucket: TimeBucket.index(for: base.addingTimeInterval(Double(minuteOffset) * 60)),
                interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 100, txBytes: 10)],
                apps: [])
        }

        // Default (bucketMinutes: 1) still returns one row per minute —
        // unchanged behavior for the existing 24h view.
        let perMinute = try await store.systemUsage(
            from: base.addingTimeInterval(-1), to: base.addingTimeInterval(180))
        #expect(perMinute.count == 3)

        // Rolled up to a 60-minute bucket, the same 3 minutes collapse into
        // one row with the bytes summed — this is what the 7-day/30-day
        // History chart now uses instead of pulling every minute individually.
        let hourly = try await store.systemUsage(
            from: base.addingTimeInterval(-1), to: base.addingTimeInterval(180), bucketMinutes: 60)
        #expect(hourly.count == 1)
        #expect(hourly.first?.rxBytes == 300)
        #expect(hourly.first?.txBytes == 30)
    }

    @Test("history beyond 24 hours survives and is queryable — regression for the '24h reset' bug")
    func historyOutlivesOneDayWhenRetentionIsLonger() async throws {
        let store = try makeStore()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fiveDaysAgo = now.addingTimeInterval(-5 * 86_400)

        try await store.record(bucket: TimeBucket.index(for: fiveDaysAgo),
                               interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 500, txBytes: 50)],
                               apps: [])
        try await store.record(bucket: TimeBucket.index(for: now),
                               interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 700, txBytes: 70)],
                               apps: [])

        // Pruning to a 30-day retention (HistoryController's real cutoff math)
        // must not touch data that's only 5 days old.
        try await store.prune(before: now.addingTimeInterval(-30 * 86_400))

        // A 30-day-wide query (what a "Last 30 Days" chart window asks for)
        // must see BOTH samples — the bug this regresses was the query window
        // being hardcoded to 24h regardless of what was actually stored.
        let monthly = try await store.systemUsage(
            from: now.addingTimeInterval(-30 * 86_400), to: now.addingTimeInterval(60),
            bucketMinutes: 24 * 60)
        let total = monthly.reduce(0) { $0 + $1.rxBytes }
        #expect(total == 1200)

        // A 24h-wide query correctly still sees only today's sample.
        let daily = try await store.systemUsage(
            from: now.addingTimeInterval(-86_400), to: now.addingTimeInterval(60))
        #expect(daily.reduce(0) { $0 + $1.rxBytes } == 700)
    }

    @Test("distinct interfaces are listed")
    func listsInterfaces() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.record(bucket: TimeBucket.index(for: base), interfaces: [
            InterfaceUsageSample(interface: "en0", rxBytes: 1, txBytes: 1),
            InterfaceUsageSample(interface: "utun3", rxBytes: 1, txBytes: 1),
        ], apps: [])
        #expect(try await store.interfaces() == ["en0", "utun3"])
    }
}
