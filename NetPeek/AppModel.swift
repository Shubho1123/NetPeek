import AppKit
import Observation
import NetPeekCore

/// Drives the UI: owns the `FlowMonitor`, runs the sampling loop, and
/// publishes glanceable state to the menu bar and dropdown.
///
/// Budget-aware (design §7): while the dropdown is closed only the cheap
/// system-wide rate is sampled (one `sysctl`); the full per-process
/// enumeration runs only while the dropdown is open. The loop uses
/// `Task.sleep`, so there are no RunLoop timers and no work between ticks.
@MainActor
@Observable
final class AppModel {

    struct DisplayProcess: Identifiable {
        let id: pid_t
        let name: String
        let icon: NSImage?
        let rxRate: Double
        let txRate: Double
        let hosts: [HostUsage]
        var totalRate: Double { rxRate + txRate }
    }

    struct RatePoint: Sendable {
        let rx: Double
        let tx: Double
        var total: Double { rx + tx }
    }

    /// Rate below which an app is considered inactive and hidden by default.
    static let inactiveThreshold: Double = 1_000  // 1 KB/s

    // Published state
    private(set) var systemRxRate: Double = 0
    private(set) var systemTxRate: Double = 0
    private(set) var peakRxRate: Double = 0
    private(set) var peakTxRate: Double = 0
    private(set) var topProcesses: [DisplayProcess] = []
    private(set) var history: [RatePoint] = []
    private(set) var ramBytes: UInt64 = 0
    private(set) var cpuPercent: Double = 0
    private(set) var statusMessage: String?

    let settings: Settings

    /// Set by the dropdown's appear/disappear; switches sampling depth.
    var isDropdownOpen = false {
        didSet {
            guard isDropdownOpen != oldValue else { return }
            if isDropdownOpen { Task { await tick() } }  // populate immediately
        }
    }

    private let monitor = FlowMonitor()
    private let resolver = ProcessInfoResolver()
    private let historyLimit = 60
    private let topProcessLimit = 8
    private var samplingTask: Task<Void, Never>?

    // Self-CPU derivation state.
    private var lastCPUNanoseconds: UInt64?
    private var lastCPUSampleTime: ContinuousClock.Instant?
    private let clock = ContinuousClock()

    init(settings: Settings) {
        self.settings = settings
    }

    // MARK: - Lifecycle

    func start() {
        guard samplingTask == nil else { return }
        samplingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.monitor.start()
            } catch {
                self.statusMessage = "Monitoring unavailable"
                return
            }
            self.statusMessage = nil
            while !Task.isCancelled {
                await self.tick()
                let seconds = self.settings.updateInterval
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    func stop() {
        samplingTask?.cancel()
        samplingTask = nil
        Task { await monitor.stop() }
    }

    // MARK: - Sampling

    private func tick() async {
        do {
            if isDropdownOpen {
                // Self-stats feed the footer, only visible while open.
                sampleSelfStats()
                let snapshot = try await monitor.sample()
                apply(snapshot)
            } else {
                let (rx, tx) = try await monitor.sampleSystemRate()
                applySystemRate(rx: rx, tx: tx)
            }
        } catch {
            statusMessage = "Sampling error"
        }
    }

    private func applySystemRate(rx: Double, tx: Double) {
        updateSystemRates(rx: rx, tx: tx)
    }

    private func apply(_ snapshot: NetworkSnapshot) {
        updateSystemRates(rx: snapshot.systemRxRate, tx: snapshot.systemTxRate)

        let threshold = settings.showInactiveApps ? 0 : Self.inactiveThreshold
        let active = snapshot.processes
            .filter { $0.totalRate > threshold }
            .prefix(topProcessLimit)
        topProcesses = active.map { usage in
            let resolved = resolver.resolve(pid: usage.pid, fallbackName: usage.name)
            return DisplayProcess(
                id: usage.pid,
                name: resolved.displayName,
                icon: resolved.icon,
                rxRate: usage.rxRate,
                txRate: usage.txRate,
                hosts: usage.hosts)
        }
        resolver.prune(livePids: Set(snapshot.processes.map(\.pid)))
    }

    private func updateSystemRates(rx: Double, tx: Double) {
        // Assign only on change: @Observable notifies on every set, so an
        // unconditional write would redraw the menu bar each tick even when
        // idle (rates pinned at 0). Guarding keeps a quiet app truly quiet.
        if systemRxRate != rx { systemRxRate = rx }
        if systemTxRate != tx { systemTxRate = tx }
        if rx > peakRxRate { peakRxRate = rx }
        if tx > peakTxRate { peakTxRate = tx }
        appendHistory(rx: rx, tx: tx)
    }

    private func appendHistory(rx: Double, tx: Double) {
        history.append(RatePoint(rx: rx, tx: tx))
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
    }

    private func sampleSelfStats() {
        guard let sample = SelfStats.sample() else { return }
        ramBytes = sample.footprintBytes
        let now = clock.now
        if let lastNanos = lastCPUNanoseconds, let lastTime = lastCPUSampleTime {
            let deltaCPU = Double(sample.cpuNanoseconds &- lastNanos) / 1_000_000_000
            let components = lastTime.duration(to: now).components
            let elapsed = Double(components.seconds) + Double(components.attoseconds) / 1e18
            if elapsed > 0 { cpuPercent = max(0, deltaCPU / elapsed * 100) }
        }
        lastCPUNanoseconds = sample.cpuNanoseconds
        lastCPUSampleTime = now
    }
}
