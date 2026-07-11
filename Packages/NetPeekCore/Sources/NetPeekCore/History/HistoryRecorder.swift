import Foundation

/// Accrues per-interface and per-app byte deltas into the current minute
/// bucket and flushes completed buckets to `HistoryStore`. UI-independent and
/// visibility-independent: the app feeds it deltas on every sampling tick
/// (interface deltas always; app deltas at whatever cadence the app samples
/// them), so history accrues even when no window is open.
///
/// Buckets store byte totals, so accrual is exact regardless of the caller's
/// sampling cadence; a delta that straddles a minute boundary is attributed
/// to the bucket of the sample that observed it (negligible at minute grain).
public actor HistoryRecorder {

    private struct Counts { var rx: UInt64 = 0; var tx: UInt64 = 0 }

    private let store: HistoryStore
    private var currentBucket: Int64?
    private var interfaceAcc: [String: Counts] = [:]
    private var appAcc: [AppIdentity: Counts] = [:]

    public init(store: HistoryStore) {
        self.store = store
    }

    /// Add a sampling interval's deltas. Rolls over and flushes the previous
    /// bucket when `date` crosses a minute boundary.
    public func accumulate(
        interfaces: [InterfaceUsageSample],
        apps: [AppUsageSample],
        at date: Date = Date()
    ) async {
        let bucket = TimeBucket.index(for: date)
        if let current = currentBucket, current != bucket {
            await flush(bucket: current)
        }
        currentBucket = bucket
        for sample in interfaces {
            interfaceAcc[sample.interface, default: Counts()].rx &+= sample.rxBytes
            interfaceAcc[sample.interface, default: Counts()].tx &+= sample.txBytes
        }
        for sample in apps {
            appAcc[sample.identity, default: Counts()].rx &+= sample.rxBytes
            appAcc[sample.identity, default: Counts()].tx &+= sample.txBytes
        }
    }

    /// Persist the in-progress bucket now (e.g. on quit). Keeps the bucket
    /// open so further accrual in the same minute still lands correctly.
    public func flushPending() async {
        guard let current = currentBucket else { return }
        await flush(bucket: current, keepOpen: true)
    }

    private func flush(bucket: Int64, keepOpen: Bool = false) async {
        guard !interfaceAcc.isEmpty || !appAcc.isEmpty else { return }
        let interfaces = interfaceAcc.map {
            InterfaceUsageSample(interface: $0.key, rxBytes: $0.value.rx, txBytes: $0.value.tx)
        }
        let apps = appAcc.map {
            AppUsageSample(identity: $0.key, rxBytes: $0.value.rx, txBytes: $0.value.tx)
        }
        try? await store.record(bucket: bucket, interfaces: interfaces, apps: apps)
        interfaceAcc.removeAll(keepingCapacity: true)
        appAcc.removeAll(keepingCapacity: true)
        // After a keep-open flush, later accrual re-inserts into this same
        // bucket; record() is additive so the persisted total stays correct.
    }
}
