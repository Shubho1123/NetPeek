import AppKit
import Observation
import NetPeekCore

/// Drives the UI and history recording: owns the `FlowMonitor` and the
/// `HistoryController`, runs one always-on sampling loop, and publishes
/// glanceable state to the menu bar and dropdown.
///
/// Cadence (design §5): the menu bar rate + per-interface history accrue on
/// every tick (cheap `sysctl`). The per-process path runs every tick while a
/// detailed view is visible (live UI), otherwise every ~10 s (history only) —
/// so per-app history accrues even with no window open, without paying the
/// full cost at idle. Each delta-tracker advances exactly once per tick.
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
    private(set) var activeConnectionCount: Int = 0
    private(set) var activeInterface: String?
    private(set) var statusMessage: String?

    let settings: Settings
    let historyController: HistoryController

    /// Set by the dropdown's appear/disappear; switches sampling depth.
    var isDropdownOpen = false {
        didSet {
            guard isDropdownOpen != oldValue else { return }
            if isDropdownOpen { Task { await tick() } }  // populate immediately
        }
    }
    /// Set by the dashboard window when it needs live per-process data.
    var isDashboardLive = false

    private var needsLiveDetail: Bool { isDropdownOpen || isDashboardLive }

    private let monitor = FlowMonitor()
    private let resolver = ProcessInfoResolver()
    private let historyLimit = 60
    private let topProcessLimit = 8
    private let flushInterval: Double = 30      // durability flush cadence
    private var samplingTask: Task<Void, Never>?

    private let clock = ContinuousClock()
    private var lastAppSampleTime: ContinuousClock.Instant?
    private var lastFlushTime: ContinuousClock.Instant?
    // Interface deltas accrue here each tick and are handed to the recorder
    // only on the app-sample cadence, so the idle path avoids a per-second
    // actor hop (minute-bucket totals are unaffected).
    private var pendingInterface: [String: (rx: UInt64, tx: UInt64)] = [:]
    // Self-CPU derivation state.
    private var lastCPUNanoseconds: UInt64?
    private var lastCPUSampleTime: ContinuousClock.Instant?

    init(settings: Settings) {
        self.settings = settings
        self.historyController = HistoryController(settings: settings)
    }

    // MARK: - Lifecycle

    func start() {
        guard samplingTask == nil else { return }
        samplingTask = Task { [weak self] in
            guard let self else { return }
            await self.historyController.start()
            do {
                try await self.monitor.start()
            } catch {
                self.statusMessage = "Monitoring unavailable"
                return
            }
            self.statusMessage = nil
            while !Task.isCancelled {
                await self.tick()
                try? await Task.sleep(for: .seconds(self.settings.updateInterval))
            }
        }
    }

    func stop() {
        samplingTask?.cancel()
        samplingTask = nil
        Task { await monitor.stop() }
    }

    /// Flush history, then terminate.
    func quit() {
        Task {
            await historyController.flush()
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Sampling

    private func tick() async {
        do {
            if needsLiveDetail {
                sampleSelfStats()
                let snapshot = try await monitor.sample()
                apply(snapshot)
                buffer(snapshot.interfaceDeltas)
                await flushHistory(apps: appSamples(from: snapshot))
                lastAppSampleTime = clock.now
            } else if appSampleDue {
                // Idle but time to accrue per-app history: full sample, but
                // only the menu bar rate reaches the UI (no window open).
                let snapshot = try await monitor.sample()
                updateSystemRates(rx: snapshot.systemRxRate, tx: snapshot.systemTxRate)
                buffer(snapshot.interfaceDeltas)
                await flushHistory(apps: appSamples(from: snapshot))
                lastAppSampleTime = clock.now
            } else {
                let result = try await monitor.sampleSystemRate()
                updateSystemRates(rx: result.rxRate, tx: result.txRate)
                buffer(result.deltas)   // accrue locally; no actor hop this tick
            }
        } catch {
            statusMessage = "Sampling error"
        }
    }

    private var appSampleDue: Bool {
        guard let last = lastAppSampleTime else { return true }
        return seconds(since: last) >= settings.historySamplingInterval
    }

    private func buffer(_ deltas: [InterfaceUsageSample]) {
        for delta in deltas {
            pendingInterface[delta.interface, default: (0, 0)].rx &+= delta.rxBytes
            pendingInterface[delta.interface, default: (0, 0)].tx &+= delta.txBytes
        }
        // Track the busiest interface this tick as the "active" one.
        if let busiest = deltas.max(by: { $0.rxBytes + $0.txBytes < $1.rxBytes + $1.txBytes }),
           busiest.rxBytes + busiest.txBytes > 0, activeInterface != busiest.interface {
            activeInterface = busiest.interface
        }
    }

    /// Hand buffered interface deltas + this sample's app deltas to the
    /// recorder, then occasionally flush the in-progress bucket to disk.
    private func flushHistory(apps: [AppUsageSample]) async {
        let interfaces = pendingInterface.map {
            InterfaceUsageSample(interface: $0.key, rxBytes: $0.value.rx, txBytes: $0.value.tx)
        }
        pendingInterface.removeAll(keepingCapacity: true)
        await historyController.accumulate(interfaces: interfaces, apps: apps)

        if let last = lastFlushTime, seconds(since: last) < flushInterval { return }
        lastFlushTime = clock.now
        await historyController.flush()
    }

    private func appSamples(from snapshot: NetworkSnapshot) -> [AppUsageSample] {
        var apps: [AppUsageSample] = []
        apps.reserveCapacity(snapshot.processes.count)
        for usage in snapshot.processes where usage.rxBytes > 0 || usage.txBytes > 0 {
            if let identity = resolver.identity(pid: usage.pid, fallbackName: usage.name) {
                apps.append(AppUsageSample(
                    identity: identity, rxBytes: usage.rxBytes, txBytes: usage.txBytes))
            }
        }
        return apps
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
        activeConnectionCount = snapshot.processes.reduce(0) { $0 + $1.flowCount }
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
            let elapsed = seconds(since: lastTime, to: now)
            if elapsed > 0 { cpuPercent = max(0, deltaCPU / elapsed * 100) }
        }
        lastCPUNanoseconds = sample.cpuNanoseconds
        lastCPUSampleTime = now
    }

    private func seconds(since start: ContinuousClock.Instant,
                         to end: ContinuousClock.Instant? = nil) -> Double {
        let components = start.duration(to: end ?? clock.now).components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
