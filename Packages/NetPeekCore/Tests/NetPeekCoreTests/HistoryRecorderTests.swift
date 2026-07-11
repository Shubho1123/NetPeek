import Testing
import Foundation
@testable import NetPeekCore

@Suite("HistoryRecorder (accrual → store)")
struct HistoryRecorderTests {

    private func app(_ name: String) -> AppIdentity {
        AppIdentity(executable: "/bin/\(name)", displayName: name)
    }

    @Test("accrues within a minute and flushes on rollover")
    func accruesAndFlushes() async throws {
        let store = try HistoryStore(path: ":memory:")
        let recorder = HistoryRecorder(store: store)

        // Two samples in minute A, one in minute B.
        let a0 = Date(timeIntervalSince1970: 1_800_000_000)     // start of a minute
        let a1 = a0.addingTimeInterval(10)
        let b0 = a0.addingTimeInterval(60)

        await recorder.accumulate(
            interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 100, txBytes: 10)],
            apps: [AppUsageSample(identity: app("curl"), rxBytes: 100, txBytes: 10)], at: a0)
        await recorder.accumulate(
            interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 50, txBytes: 5)],
            apps: [AppUsageSample(identity: app("curl"), rxBytes: 50, txBytes: 5)], at: a1)
        // Crossing into minute B flushes minute A.
        await recorder.accumulate(
            interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 7, txBytes: 1)],
            apps: [], at: b0)

        let bucketA = try await store.systemUsage(from: a0.addingTimeInterval(-1),
                                                  to: a0.addingTimeInterval(1))
        #expect(bucketA.first?.rxBytes == 150)   // 100 + 50 accrued in minute A
        #expect(bucketA.first?.txBytes == 15)

        let appA = try await store.appHistory(executable: app("curl").executable,
                                              from: a0.addingTimeInterval(-1), to: a0.addingTimeInterval(1))
        #expect(appA.first?.rxBytes == 150)
    }

    @Test("flushPending persists the in-progress bucket without dropping it")
    func flushPendingPersists() async throws {
        let store = try HistoryStore(path: ":memory:")
        let recorder = HistoryRecorder(store: store)
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        await recorder.accumulate(
            interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 100, txBytes: 0)],
            apps: [], at: t)
        await recorder.flushPending()

        // Persisted immediately.
        var total = try await store.totalUsage(from: t.addingTimeInterval(-1), to: t.addingTimeInterval(1))
        #expect(total.rxBytes == 100)

        // Further accrual in the same minute stays correct (additive).
        await recorder.accumulate(
            interfaces: [InterfaceUsageSample(interface: "en0", rxBytes: 25, txBytes: 0)],
            apps: [], at: t.addingTimeInterval(5))
        await recorder.flushPending()
        total = try await store.totalUsage(from: t.addingTimeInterval(-1), to: t.addingTimeInterval(1))
        #expect(total.rxBytes == 125)
    }
}
