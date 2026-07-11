import Darwin

/// Converts `InterfaceSampler`'s cumulative counters into rates *and* the
/// per-interface byte deltas history recording needs, by remembering the
/// previous per-interface reading. Not thread-safe by itself; owned by a
/// single actor (`FlowMonitor`). One `sysctl` per `sample()` — negligible
/// against the CPU/wakeup budgets (design §7). Loopback is excluded.
public struct InterfaceRateMeter {

    /// Result of one sampling: summed rate (menu bar) + per-interface byte
    /// deltas this interval (history).
    public struct Result: Sendable {
        public let rxRate: Double
        public let txRate: Double
        public let deltas: [InterfaceUsageSample]
    }

    private var previous: [String: (rx: UInt64, tx: UInt64)] = [:]
    private var lastSampleTime: ContinuousClock.Instant?
    private let clock = ContinuousClock()

    public init() {}

    /// Rates and per-interface deltas since the previous call. The first call
    /// establishes a baseline and returns zeros. Counter resets yield 0 for
    /// that interface rather than a spike.
    public mutating func sample() throws -> Result {
        let interfaces = try InterfaceSampler.snapshot().filter { !$0.isLoopback }
        let now = clock.now

        var deltas: [InterfaceUsageSample] = []
        var totalRx: UInt64 = 0
        var totalTx: UInt64 = 0
        for iface in interfaces {
            let prev = previous[iface.name]
            let rxDelta = prev.map { iface.rxBytes >= $0.rx ? iface.rxBytes - $0.rx : 0 } ?? 0
            let txDelta = prev.map { iface.txBytes >= $0.tx ? iface.txBytes - $0.tx : 0 } ?? 0
            if rxDelta > 0 || txDelta > 0 {
                deltas.append(InterfaceUsageSample(
                    interface: iface.name, rxBytes: rxDelta, txBytes: txDelta))
            }
            totalRx &+= rxDelta
            totalTx &+= txDelta
        }

        previous.removeAll(keepingCapacity: true)
        for iface in interfaces { previous[iface.name] = (iface.rxBytes, iface.txBytes) }

        let elapsed = lastSampleTime.map { elapsedSeconds(from: $0, to: now) }
        lastSampleTime = now
        guard let elapsed, elapsed > 0 else {
            return Result(rxRate: 0, txRate: 0, deltas: [])
        }
        return Result(
            rxRate: Double(totalRx) / elapsed,
            txRate: Double(totalTx) / elapsed,
            deltas: deltas)
    }

    private func elapsedSeconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: end).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
