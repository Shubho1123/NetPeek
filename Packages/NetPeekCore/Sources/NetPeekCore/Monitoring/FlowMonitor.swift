import Darwin

/// Orchestrates live network sampling: owns the ntstat client and the
/// per-tick request/response protocol, and produces `NetworkSnapshot`s.
///
/// An `actor` so its mutable state and the (non-Sendable) `NTStatClient` are
/// isolated. It performs short blocking socket reads, but only ever off the
/// main actor and only until the kernel's fast SUCCESS ack, so it never
/// janks the UI (design §4, §7).
///
/// Budget shaping (design §7): flow enumeration (the costly part) runs only
/// when the caller asks for a full `sample()` — i.e. when the dropdown is
/// visible. While the dropdown is closed the caller uses `sampleSystemRate()`
/// (one `sysctl`), keeping idle CPU and wakeups minimal.
public actor FlowMonitor {

    /// A gap longer than this between full samples re-establishes the
    /// per-flow baseline instead of attributing a delta spread over the gap.
    /// Must exceed the app's idle per-app history cadence (~10 s), so normal
    /// continuous sampling always yields valid deltas; only a pathological
    /// gap (app suspended) re-baselines.
    private static let staleGapSeconds: Double = 30.0
    private static let responseDeadline: Double = 3.0

    private let client = NTStatClient()
    private var interfaceMeter = InterfaceRateMeter()
    private let clock = ContinuousClock()

    private var descriptors: [UInt64: FlowDescriptor] = [:]
    private var pendingDescriptors: Set<UInt64> = []
    private var previousCounts: [UInt64: FlowAggregator.CountSample] = [:]
    private var lastFullSampleTime: ContinuousClock.Instant?
    private var started = false

    public init() {}

    public var isRunning: Bool { started }

    /// Connect and subscribe to all flow providers. Idempotent.
    public func start() throws {
        guard !started else { return }
        try client.connect()
        var anyAccepted = false
        for provider in NTStatProvider.allCases {
            let context = try client.subscribeAllSources(provider: provider)
            let (_, response) = try client.collect(
                untilResponseTo: context, deadlineSeconds: Self.responseDeadline)
            if case .success = response { anyAccepted = true }
        }
        guard anyAccepted else {
            client.close()
            throw SyscallError("ntstat ADD_ALL_SRCS: no provider accepted", code: ENOTSUP)
        }
        started = true
    }

    public func stop() {
        client.close()
        started = false
        descriptors.removeAll()
        pendingDescriptors.removeAll()
        previousCounts.removeAll()
        lastFullSampleTime = nil
    }

    /// Cheap: system-wide rate + per-interface byte deltas (one `sysctl`),
    /// no flow enumeration. Use while the per-process breakdown isn't shown;
    /// the deltas still feed history.
    public func sampleSystemRate() throws -> InterfaceRateMeter.Result {
        try interfaceMeter.sample()
    }

    /// Full snapshot: system-wide rate, per-process breakdown, and
    /// per-interface byte deltas (for history).
    public func sample() throws -> NetworkSnapshot {
        let now = clock.now
        let interfaceResult = try interfaceMeter.sample()
        let systemRx = interfaceResult.rxRate
        let systemTx = interfaceResult.txRate

        // Query all counts; the same read stream carries interleaved
        // SRC_ADDED / SRC_REMOVED broadcasts, which we fold in here.
        let countsContext = try client.queryCounts()
        let (events, _) = try client.collect(
            untilResponseTo: countsContext, deadlineSeconds: Self.responseDeadline)

        var currentCounts: [UInt64: FlowAggregator.CountSample] = [:]
        currentCounts.reserveCapacity(previousCounts.count + 16)
        for event in events {
            switch event {
            case let .counts(srcRef, rx, tx):
                currentCounts[srcRef] = .init(rx: rx, tx: tx)
                if descriptors[srcRef] == nil { pendingDescriptors.insert(srcRef) }
            case let .srcAdded(srcRef, _):
                if descriptors[srcRef] == nil { pendingDescriptors.insert(srcRef) }
            case let .srcRemoved(srcRef):
                descriptors[srcRef] = nil
                pendingDescriptors.remove(srcRef)
            default:
                break
            }
        }

        try fetchPendingDescriptors()

        // Re-baseline after a gap (or first call): a rate needs two adjacent
        // points, not a delta spread over an idle stretch.
        let elapsed = lastFullSampleTime.map { seconds(from: $0, to: now) }
        let processes: [ProcessUsage]
        if let elapsed, elapsed > 0, elapsed <= Self.staleGapSeconds {
            processes = FlowAggregator.processes(
                previous: previousCounts,
                current: currentCounts,
                descriptors: descriptors,
                elapsed: elapsed)
        } else {
            processes = []
        }

        previousCounts = currentCounts
        lastFullSampleTime = now
        pruneDescriptors(liveSources: currentCounts.keys)

        return NetworkSnapshot(
            timestamp: now,
            systemRxRate: systemRx,
            systemTxRate: systemTx,
            processes: processes,
            interfaceDeltas: interfaceResult.deltas)
    }

    // MARK: - Private

    private func fetchPendingDescriptors() throws {
        guard !pendingDescriptors.isEmpty else { return }
        let context = try client.requestDescription(srcRef: NTStatClient.srcRefAll)
        let (events, _) = try client.collect(
            untilResponseTo: context, deadlineSeconds: Self.responseDeadline)
        for case let .sourceDescription(srcRef, payload) in events {
            if let descriptor = NTStatClient.parseDescriptor(payload) {
                descriptors[srcRef] = descriptor
                pendingDescriptors.remove(srcRef)
            }
        }
        // Flows still pending have no descriptor yet (no data has flowed);
        // they retry next tick. Bound the set so it can't grow without limit.
        if pendingDescriptors.count > 8192 { pendingDescriptors.removeAll() }
    }

    private func pruneDescriptors<S: Sequence>(liveSources: S) where S.Element == UInt64 {
        let live = Set(liveSources)
        descriptors = descriptors.filter { live.contains($0.key) }
        pendingDescriptors.formIntersection(live)
    }

    private func seconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: end).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
