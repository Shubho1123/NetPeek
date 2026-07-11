import Darwin

/// Converts `InterfaceSampler`'s cumulative counters into rates by
/// remembering the previous reading. Not thread-safe by itself; owned by a
/// single actor (`FlowMonitor`). One `sysctl` per `sample()` — negligible
/// against the CPU/wakeup budgets (design §7).
public struct InterfaceRateMeter {
    private var previous: (rx: UInt64, tx: UInt64)?
    private var lastSampleTime: ContinuousClock.Instant?
    private let clock = ContinuousClock()

    public init() {}

    /// Bytes/sec since the previous call. The first call establishes a
    /// baseline and returns (0, 0). Counter resets (e.g. interface change)
    /// yield 0 for that tick rather than a spike.
    public mutating func sample() throws -> (rxRate: Double, txRate: Double) {
        let totals = try InterfaceSampler.totals()
        let now = clock.now
        defer {
            previous = (rx: totals.rxBytes, tx: totals.txBytes)
            lastSampleTime = now
        }
        guard let previous, let lastSampleTime else { return (0, 0) }
        let elapsed = Double(lastSampleTime.duration(to: now).components.seconds)
            + Double(lastSampleTime.duration(to: now).components.attoseconds) / 1e18
        guard elapsed > 0 else { return (0, 0) }

        let rxDelta = totals.rxBytes >= previous.rx ? totals.rxBytes - previous.rx : 0
        let txDelta = totals.txBytes >= previous.tx ? totals.txBytes - previous.tx : 0
        return (Double(rxDelta) / elapsed, Double(txDelta) / elapsed)
    }
}
