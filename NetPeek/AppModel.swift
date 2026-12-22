import AppKit
import CoreWLAN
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

    /// A per-app row for the dashboard Applications table (session view).
    struct LiveApp: Identifiable {
        let id: pid_t
        let identity: AppIdentity
        let icon: NSImage?
        let rxRate: Double
        let txRate: Double
        let totalRxBytes: UInt64
        let totalTxBytes: UInt64
        let lastActivity: Date?
        var displayName: String { identity.displayName }
        var totalBytes: UInt64 { totalRxBytes &+ totalTxBytes }
        var totalRate: Double { rxRate + txRate }
    }

    private struct SessionEntry {
        var cumRx: UInt64 = 0
        var cumTx: UInt64 = 0
        var rxRate: Double = 0
        var txRate: Double = 0
        var pid: pid_t = 0
        var lastActivity: Date?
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

    // Dashboard-only live data (populated while the dashboard is open).
    private(set) var liveApps: [LiveApp] = []
    private(set) var liveConnections: [ConnectionDetail] = []
    private(set) var resolvedHosts: [String: String] = [:]
    private var sessionApps: [AppIdentity: SessionEntry] = [:]
    private var attemptedHosts: Set<String> = []
    private let hostResolver = HostResolver()

    let settings: Settings
    let historyController: HistoryController
    let limitMonitor: UsageLimitMonitor
    /// Speed Boost lives here, not in its screen, so a download carries on
    /// when the user switches tabs or closes the dashboard.
    let boost = BoostController()
    let devices = DevicesController()
    /// The built-in browser; created the first time it's opened.
    @ObservationIgnored lazy var browser: BrowserModel = {
        browserCreated = true
        return BrowserModel(boost: boost)
    }()
    @ObservationIgnored private var browserCreated = false
    /// Data Saver + Focus (warn / quit, no blocking).
    let appGuard: AppGuard

    /// Set by the dropdown's appear/disappear; switches sampling depth.
    var isDropdownOpen = false {
        didSet {
            guard isDropdownOpen != oldValue else { return }
            if isDropdownOpen { Task { await tick() } }  // populate immediately
        }
    }
    /// The currently-selected dashboard section (drives extra enrichment).
    var dashboardSection: DashboardSection?

    /// Set by the dashboard window when it needs live per-process data.
    var isDashboardLive = false {
        didSet {
            guard isDashboardLive != oldValue, !isDashboardLive else { return }
            // Free dashboard-only state when the window closes.
            if browserCreated { browser.unload() }
            liveApps = []
            liveConnections = []
            resolvedHosts = [:]
            attemptedHosts = []
            sessionApps = [:]
        }
    }

    private var needsLiveDetail: Bool { isDropdownOpen || isDashboardLive }

    private let monitor = FlowMonitor()
    private let resolver = ProcessInfoResolver()

    /// Display name for a process (used by the world map).
    func appName(pid: pid_t) -> String {
        resolver.identity(pid: pid, fallbackName: "pid \(pid)")?.displayName ?? "pid \(pid)"
    }
    /// The paired phone.
    let sync: SyncController
    private var pendingWiFi: UInt64 = 0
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
        self.limitMonitor = UsageLimitMonitor(settings: settings, history: historyController)
        self.appGuard = AppGuard(settings: settings)
        self.sync = SyncController(history: historyController)
    }

    // MARK: - Lifecycle

    func start() {
        guard samplingTask == nil else { return }
        samplingTask = Task { [weak self] in
            guard let self else { return }
            await self.historyController.start()
            self.limitMonitor.start()
            self.sync.start()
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
                appGuard.observe(snapshot.processes)
                lastGuardSampleTime = clock.now
                if isDashboardLive {
                    updateLiveApps(snapshot)
                    liveConnections = await monitor.connections()
                    resolveVisibleHosts()
                    // TCP state (via public libproc) is only shown on the
                    // Connections page — enrich just there to save work.
                    if dashboardSection == .connections {
                        await enrichConnectionsWithState()
                    }
                }
                buffer(snapshot.interfaceDeltas)
                await flushHistory(apps: appSamples(from: snapshot))
                lastAppSampleTime = clock.now
            } else if appSampleDue {
                // Idle but time to accrue per-app history: full sample, but
                // only the menu bar rate reaches the UI (no window open).
                let snapshot = try await monitor.sample()
                updateSystemRates(rx: snapshot.systemRxRate, tx: snapshot.systemTxRate)
                appGuard.observe(snapshot.processes)
                lastGuardSampleTime = clock.now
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
        if seconds(since: last) >= settings.historySamplingInterval { return true }
        // Data Saver / Focus need per-app data at least every 5 s.
        if appGuard.isActive {
            guard let g = lastGuardSampleTime else { return true }
            return seconds(since: g) >= 5
        }
        return false
    }
    private var lastGuardSampleTime: ContinuousClock.Instant?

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
        let wifi = CWWiFiClient.shared().interface()
        if let name = wifi?.interfaceName, let used = pendingInterface[name] { pendingWiFi &+= used.rx &+ used.tx }
        pendingInterface.removeAll(keepingCapacity: true)
        await historyController.accumulate(interfaces: interfaces, apps: apps)

        if let last = lastFlushTime, seconds(since: last) < flushInterval { return }
        lastFlushTime = clock.now
        await historyController.flush()
        // The name is only available when Location is allowed.
        if pendingWiFi > 0, let network = wifi?.ssid() {
            try? await historyController.store?.addWiFiUsage(ssid: network, bytes: pendingWiFi)
        }
        pendingWiFi = 0
    }

    /// Update the session per-app table from a full snapshot (dashboard only).
    private func updateLiveApps(_ snapshot: NetworkSnapshot) {
        let now = Date()
        var present: Set<AppIdentity> = []
        for usage in snapshot.processes {
            guard let identity = resolver.identity(pid: usage.pid, fallbackName: usage.name) else { continue }
            present.insert(identity)
            var entry = sessionApps[identity] ?? SessionEntry()
            entry.cumRx &+= usage.rxBytes
            entry.cumTx &+= usage.txBytes
            entry.rxRate = usage.rxRate
            entry.txRate = usage.txRate
            entry.pid = usage.pid
            if usage.rxBytes > 0 || usage.txBytes > 0 { entry.lastActivity = now }
            sessionApps[identity] = entry
        }
        // Zero the live rate of apps not active this tick (they stay listed
        // with their session totals, like Activity Monitor).
        for key in sessionApps.keys where !present.contains(key) {
            sessionApps[key]?.rxRate = 0
            sessionApps[key]?.txRate = 0
        }
        liveApps = sessionApps.map { identity, entry in
            LiveApp(
                id: entry.pid,
                identity: identity,
                icon: resolver.resolve(pid: entry.pid, fallbackName: identity.displayName).icon,
                rxRate: entry.rxRate, txRate: entry.txRate,
                totalRxBytes: entry.cumRx, totalTxBytes: entry.cumTx,
                lastActivity: entry.lastActivity)
        }
    }

    /// Fill in TCP state for the current connections by correlating with
    /// libproc socket info (public, reliable). Runs off the main actor.
    private func enrichConnectionsWithState() async {
        let connections = liveConnections
        let stateByID: [UInt64: String] = await Task.detached {
            var map: [UInt64: String] = [:]
            for (pid, group) in Dictionary(grouping: connections, by: \.pid) {
                guard let sockets = try? ConnectionEnumerator.connections(for: pid) else { continue }
                for connection in group where connection.transport == .tcp {
                    if let match = sockets.first(where: {
                        $0.transport == .tcp
                            && $0.localPort == connection.localPort
                            && $0.remotePort == connection.remotePort
                    }), let raw = match.tcpState, let name = ConnectionEnumerator.tcpStateName(raw) {
                        map[connection.id] = name
                    }
                }
            }
            return map
        }.value
        guard !stateByID.isEmpty else { return }
        liveConnections = liveConnections.map { $0.enriched(tcpState: stateByID[$0.id]) }
    }

    /// Kick off reverse-DNS for connection peers not yet attempted. Each IP is
    /// resolved at most once (negatives included), so this spawns no work on
    /// steady state.
    private func resolveVisibleHosts() {
        for connection in liveConnections where !attemptedHosts.contains(connection.remoteAddress) {
            let ip = connection.remoteAddress
            attemptedHosts.insert(ip)
            Task { [weak self] in
                guard let self, let name = await self.hostResolver.hostname(for: ip) else { return }
                self.resolvedHosts[ip] = name
            }
        }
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
