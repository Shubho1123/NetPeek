import Darwin
import Foundation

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
    private var transports: [UInt64: TransportProtocol] = [:]
    private var firstSeen: [UInt64: Date] = [:]
    private var latestConnections: [ConnectionDetail] = []
    private var lastFullSampleTime: ContinuousClock.Instant?
    private var started = false

    private let includeLoopback: Bool

    /// `includeLoopback` counts traffic that never leaves this Mac (tests).
    public init(includeLoopback: Bool = false) { self.includeLoopback = includeLoopback }

    public var isRunning: Bool { started }

    /// Connect and subscribe to all flow providers. Idempotent.
    public func start() throws {
        guard !started else { return }
        try client.connect()
        var anyAccepted = false
        for provider in NTStatProvider.allCases {
            let context = try client.subscribeAllSources(provider: provider)
            let (events, response) = try client.collect(
                untilResponseTo: context, deadlineSeconds: Self.responseDeadline)
            // Capture pre-existing flows' transport from their SRC_ADDED.
            for case let .srcAdded(srcRef, prov) in events {
                transports[srcRef] = Self.transport(for: prov)
            }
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
        transports.removeAll()
        firstSeen.removeAll()
        latestConnections.removeAll()
        lastFullSampleTime = nil
    }

    /// The live connections observed in the last `sample()`, optionally
    /// filtered to one process. Cheap: returns cached data (no I/O).
    public func connections(for pid: pid_t? = nil) -> [ConnectionDetail] {
        guard let pid else { return latestConnections }
        return latestConnections.filter { $0.pid == pid }
    }

    private static func transport(for provider: UInt32) -> TransportProtocol {
        // Providers: 2/3 = TCP kernel/userland, 4/5 = UDP kernel/userland.
        (provider == NTStatProvider.udpKernel.rawValue
         || provider == NTStatProvider.udpUserland.rawValue) ? .udp : .tcp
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
            case let .srcAdded(srcRef, provider):
                if transports[srcRef] == nil { transports[srcRef] = Self.transport(for: provider) }
                if descriptors[srcRef] == nil { pendingDescriptors.insert(srcRef) }
            case let .srcRemoved(srcRef):
                // Its last counts can be in this same read and still need an
                // owner; pruning drops the descriptor on the next sample.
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
                current: currentCounts.filter { descriptors[$0.key] != nil },
                descriptors: descriptors,
                elapsed: elapsed,
                includeLoopback: includeLoopback)
            latestConnections = buildConnections(current: currentCounts, elapsed: elapsed)
        } else {
            processes = []
            latestConnections = buildConnections(current: currentCounts, elapsed: nil)
        }

        // A flow whose owner isn't known yet keeps its old baseline, so its
        // bytes are counted under the right app once the owner arrives.
        previousCounts = currentCounts.reduce(into: [:]) { result, flow in
            result[flow.key] = descriptors[flow.key] == nil ? (previousCounts[flow.key] ?? flow.value) : flow.value
        }
        lastFullSampleTime = now
        pruneDescriptors(liveSources: currentCounts.keys)
        transports = transports.filter { currentCounts[$0.key] != nil }
        firstSeen = firstSeen.filter { currentCounts[$0.key] != nil }

        return NetworkSnapshot(
            timestamp: now,
            systemRxRate: systemRx,
            systemTxRate: systemTx,
            processes: processes,
            interfaceDeltas: interfaceResult.deltas)
    }

    // MARK: - Private

    /// Assemble live `ConnectionDetail`s from the current counts + descriptors.
    /// Only flows with a known remote peer are real connections. Rates need a
    /// prior sample and a fresh interval; `elapsed == nil` yields zero rates.
    private func buildConnections(
        current: [UInt64: FlowAggregator.CountSample], elapsed: Double?
    ) -> [ConnectionDetail] {
        var result: [ConnectionDetail] = []
        result.reserveCapacity(current.count)
        let now = Date()
        for (srcRef, counts) in current {
            guard let descriptor = descriptors[srcRef],
                  let remote = descriptor.remoteAddress else { continue }
            let opened = firstSeen[srcRef] ?? now
            if firstSeen[srcRef] == nil { firstSeen[srcRef] = opened }
            var rxRate = 0.0
            var txRate = 0.0
            if let elapsed, elapsed > 0, let before = previousCounts[srcRef] {
                let rxDelta = counts.rx >= before.rx ? counts.rx - before.rx : 0
                let txDelta = counts.tx >= before.tx ? counts.tx - before.tx : 0
                rxRate = Double(rxDelta) / elapsed
                txRate = Double(txDelta) / elapsed
            }
            result.append(ConnectionDetail(
                id: srcRef,
                pid: descriptor.pid,
                transport: transports[srcRef] ?? .tcp,
                localPort: descriptor.localPort ?? 0,
                remoteAddress: remote,
                remotePort: descriptor.remotePort ?? 0,
                rxBytes: counts.rx,
                txBytes: counts.tx,
                rxRate: rxRate,
                txRate: txRate,
                openedAt: opened))
        }
        return result
    }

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
