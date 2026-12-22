import Darwin

/// Pure aggregation: turns two cumulative-count snapshots into per-process
/// byte rates. No I/O, no state — trivially unit-testable, and the single
/// place rate math lives so `FlowMonitor` stays about socket plumbing.
public enum FlowAggregator {

    /// Cumulative byte counters for one flow (as reported by ntstat).
    public struct CountSample: Sendable, Hashable {
        public let rx: UInt64
        public let tx: UInt64
        public init(rx: UInt64, tx: UInt64) {
            self.rx = rx
            self.tx = tx
        }
    }

    /// 127.0.0.0/8, ::1, and IPv4-mapped loopback.
    static func isLoopback(_ address: String) -> Bool {
        address.hasPrefix("127.") || address == "::1" || address.hasPrefix("::ffff:127.")
    }

    /// Compute per-process rates from the delta between two count snapshots.
    ///
    /// - previous/current: srcref → cumulative counts, one tick apart.
    /// - descriptors: srcref → owning process (from SRC_DESC).
    /// - elapsed: seconds between the snapshots.
    ///
    /// Flows present only in `current` (new since last tick) contribute
    /// nothing yet — a rate needs two points. A counter that decreased
    /// (flow object reused, srcref recycled) is treated as a reset and
    /// contributes 0 rather than a spurious spike. Flows without a
    /// descriptor are grouped under pid 0 / "" so their bytes still count
    /// toward totals even before attribution arrives.
    public static func processes(
        previous: [UInt64: CountSample],
        current: [UInt64: CountSample],
        descriptors: [UInt64: FlowDescriptor],
        elapsed: Double,
        includeLoopback: Bool = false
    ) -> [ProcessUsage] {
        guard elapsed > 0 else { return [] }

        struct ByteCounts {
            var rxBytes: UInt64 = 0
            var txBytes: UInt64 = 0
        }
        struct Accumulator {
            var name: String
            var rxBytes: UInt64 = 0
            var txBytes: UInt64 = 0
            var flowCount: Int = 0
            var hosts: [String: ByteCounts] = [:]
        }
        var byPid: [pid_t: Accumulator] = [:]

        for (srcRef, now) in current {
            guard let before = previous[srcRef] else { continue }
            let rxDelta = now.rx >= before.rx ? now.rx - before.rx : 0
            let txDelta = now.tx >= before.tx ? now.tx - before.tx : 0

            let descriptor = descriptors[srcRef]
            // Apps talking to themselves inside this Mac isn't internet use.
            if !includeLoopback, let remote = descriptor?.remoteAddress, isLoopback(remote) { continue }
            let pid = descriptor?.pid ?? 0
            let name = descriptor?.processName ?? ""

            var acc = byPid[pid] ?? Accumulator(name: name)
            acc.rxBytes += rxDelta
            acc.txBytes += txDelta
            acc.flowCount += 1
            // Keep the first non-empty name we see for this pid.
            if acc.name.isEmpty, !name.isEmpty { acc.name = name }
            // Per-host rollup, when the flow has a known remote peer.
            if let host = descriptor?.remoteAddress {
                var hostCounts = acc.hosts[host] ?? ByteCounts()
                hostCounts.rxBytes += rxDelta
                hostCounts.txBytes += txDelta
                acc.hosts[host] = hostCounts
            }
            byPid[pid] = acc
        }

        let usages = byPid.map { pid, acc in
            let hosts = acc.hosts.map { host, counts in
                HostUsage(
                    host: host,
                    rxRate: Double(counts.rxBytes) / elapsed,
                    txRate: Double(counts.txBytes) / elapsed)
            }
            .sorted { $0.totalRate != $1.totalRate ? $0.totalRate > $1.totalRate : $0.host < $1.host }

            return ProcessUsage(
                pid: pid,
                name: acc.name,
                rxRate: Double(acc.rxBytes) / elapsed,
                txRate: Double(acc.txBytes) / elapsed,
                rxBytes: acc.rxBytes,
                txBytes: acc.txBytes,
                flowCount: acc.flowCount,
                hosts: hosts)
        }
        // Stable order: total rate desc, then pid for deterministic ties.
        return usages.sorted {
            $0.totalRate != $1.totalRate ? $0.totalRate > $1.totalRate : $0.pid < $1.pid
        }
    }
}
