import Foundation
import Observation
import ServiceManagement
import NetPeekCore

/// User preferences, persisted to `UserDefaults`. `@Observable` so the menu
/// bar, dropdown, and formatting react live when a preference changes.
///
/// Kept in the app layer (not NetPeekCore) — it's UI/UX policy, not
/// networking. NetPeekCore stays UI-independent.
@MainActor
@Observable
final class Settings {

    enum Units: String, CaseIterable, Identifiable {
        case bytes      // B/s, KB/s, MB/s, GB/s
        case bits       // bit/s, Kbit/s, Mbit/s, Gbit/s
        case megabits   // always Mbps
        var id: String { rawValue }
        var label: String {
            switch self {
            case .bytes: "Bytes/s"
            case .bits: "Bits/s"
            case .megabits: "Mbps"
            }
        }
    }

    enum MenuBarMode: String, CaseIterable, Identifiable {
        case compact    // "↓12.4  ↑142"
        case detailed   // "↓12.4 MB/s  ↑142 KB/s"
        var id: String { rawValue }
        var label: String { self == .compact ? "Compact" : "Detailed" }
    }

    enum Retention: Int, CaseIterable, Identifiable {
        case day = 1
        case week = 7
        case month = 30
        case quarter = 90
        case year = 365
        case forever = 36_500
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .day: "24 hours"
            case .week: "7 days"
            case .month: "30 days"
            case .quarter: "90 days"
            case .year: "1 year"
            case .forever: "Forever"
            }
        }
    }

    /// Allowed menu bar update intervals in seconds.
    static let intervalOptions: [Double] = [0.5, 1, 2, 5]

    /// Allowed idle per-app history sampling cadences (seconds). Changing
    /// this needs no schema or recorder change — the recorder works on byte
    /// deltas regardless of cadence. Lower = better short-flow accuracy at a
    /// small CPU cost. Exposed under Advanced.
    static let historyCadenceOptions: [Double] = [10, 5, 2]

    var units: Units {
        didSet { defaults.set(units.rawValue, forKey: Keys.units) }
    }
    var menuBarMode: MenuBarMode {
        didSet { defaults.set(menuBarMode.rawValue, forKey: Keys.menuBarMode) }
    }
    var updateInterval: Double {
        didSet { defaults.set(updateInterval, forKey: Keys.updateInterval) }
    }
    var showInactiveApps: Bool {
        didSet { defaults.set(showInactiveApps, forKey: Keys.showInactiveApps) }
    }
    var retention: Retention {
        didSet { defaults.set(retention.rawValue, forKey: Keys.retention) }
    }
    /// Idle per-app history sampling cadence in seconds (Advanced).
    var historySamplingInterval: Double {
        didSet { defaults.set(historySamplingInterval, forKey: Keys.historyCadence) }
    }

    /// Data-plan limit with notifications at 80% and 100%.
    var limitEnabled: Bool {
        didSet { defaults.set(limitEnabled, forKey: Keys.limitEnabled) }
    }
    /// Limit in gigabytes (decimal, like ISPs bill).
    var limitGB: Double {
        didSet { defaults.set(limitGB, forKey: Keys.limitGB) }
    }
    /// Percent of the limit that triggers the first alert.
    var limitWarnPercent: Int {
        didSet { defaults.set(limitWarnPercent, forKey: Keys.limitWarnPercent) }
    }
    /// What the plan costs per period (0 = not set), for cost per GB.
    var planPrice: Double {
        didSet { defaults.set(planPrice, forKey: Keys.planPrice) }
    }
    var planCurrency: String {
        didSet { defaults.set(planCurrency, forKey: Keys.planCurrency) }
    }
    var limitPeriod: UsageLimit.Period {
        didSet { defaults.set(limitPeriod.rawValue, forKey: Keys.limitPeriod) }
    }
    /// Monthly: day of month (1–28). Weekly: weekday (1 = Sunday).
    var limitResetDay: Int {
        didSet { defaults.set(limitResetDay, forKey: Keys.limitResetDay) }
    }
    var usageLimit: UsageLimit? {
        guard limitEnabled, limitGB > 0 else { return nil }
        return UsageLimit(limitBytes: UInt64(limitGB * 1_000_000_000),
                          period: limitPeriod, resetDay: limitResetDay,
                          warnAt: Double(limitWarnPercent) / 100)
    }

    /// Per-app data limits (alert when an app passes its limit in a period).
    struct AppLimit: Codable, Hashable, Identifiable {
        var executable: String
        var name: String
        var limitGB: Double
        var id: String { executable }
        var limitBytes: UInt64 { UInt64(limitGB * 1_000_000_000) }
    }
    var appLimits: [AppLimit] {
        didSet { defaults.set(try? JSONEncoder().encode(appLimits), forKey: Keys.appLimits) }
    }

    /// Data Saver: warn about apps using lots of data in the background.
    var dataSaverEnabled: Bool {
        didSet { defaults.set(dataSaverEnabled, forKey: Keys.dataSaverEnabled) }
    }
    /// Background usage (MB per minute) that triggers a Data Saver warning.
    var dataSaverThresholdMB: Int {
        didSet { defaults.set(dataSaverThresholdMB, forKey: Keys.dataSaverThresholdMB) }
    }
    /// Focus: only the allowed apps should use the internet.
    var focusEnabled: Bool {
        didSet { defaults.set(focusEnabled, forKey: Keys.focusEnabled) }
    }
    /// Bundle IDs allowed to use the internet during Focus.
    var focusAllowed: [String] {
        didSet { defaults.set(focusAllowed, forKey: Keys.focusAllowed) }
    }
    /// Focus: quit other apps automatically instead of just warning.
    var focusAutoQuit: Bool {
        didSet { defaults.set(focusAutoQuit, forKey: Keys.focusAutoQuit) }
    }

    /// Check the release feed periodically.
    var checkForUpdates: Bool {
        didSet { defaults.set(checkForUpdates, forKey: Keys.checkForUpdates) }
    }
    /// Install patch (bug-fix) releases without asking. Bigger releases
    /// always ask via a notification.
    var autoInstallPatches: Bool {
        didSet { defaults.set(autoInstallPatches, forKey: Keys.autoInstallPatches) }
    }

    /// Reflects the real Login Items registration; toggling calls SMAppService.
    var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.units = Units(rawValue: defaults.string(forKey: Keys.units) ?? "") ?? .bytes
        self.menuBarMode = MenuBarMode(rawValue: defaults.string(forKey: Keys.menuBarMode) ?? "") ?? .detailed
        let storedInterval = defaults.object(forKey: Keys.updateInterval) as? Double
        self.updateInterval = Self.intervalOptions.contains(storedInterval ?? 0) ? storedInterval! : 1
        self.showInactiveApps = defaults.object(forKey: Keys.showInactiveApps) as? Bool ?? false
        self.retention = Retention(rawValue: defaults.integer(forKey: Keys.retention)) ?? .year
        self.limitEnabled = defaults.bool(forKey: Keys.limitEnabled)
        self.limitGB = defaults.object(forKey: Keys.limitGB) as? Double ?? 100
        self.limitWarnPercent = min(95, max(50, defaults.object(forKey: Keys.limitWarnPercent) as? Int ?? 80))
        self.planPrice = defaults.double(forKey: Keys.planPrice)
        self.planCurrency = defaults.string(forKey: Keys.planCurrency) ?? Locale.current.currencySymbol ?? "$"
        self.limitPeriod = UsageLimit.Period(rawValue: defaults.string(forKey: Keys.limitPeriod) ?? "") ?? .monthly
        self.limitResetDay = defaults.object(forKey: Keys.limitResetDay) as? Int ?? 1
        let storedCadence = defaults.object(forKey: Keys.historyCadence) as? Double
        self.historySamplingInterval = Self.historyCadenceOptions.contains(storedCadence ?? 0) ? storedCadence! : 10
        self.appLimits = (defaults.data(forKey: Keys.appLimits))
            .flatMap { try? JSONDecoder().decode([AppLimit].self, from: $0) } ?? []
        self.dataSaverEnabled = defaults.bool(forKey: Keys.dataSaverEnabled)
        self.dataSaverThresholdMB = defaults.object(forKey: Keys.dataSaverThresholdMB) as? Int ?? 20
        self.focusEnabled = defaults.bool(forKey: Keys.focusEnabled)
        self.focusAllowed = defaults.stringArray(forKey: Keys.focusAllowed) ?? []
        self.focusAutoQuit = defaults.bool(forKey: Keys.focusAutoQuit)
        self.checkForUpdates = defaults.object(forKey: Keys.checkForUpdates) as? Bool ?? true
        self.autoInstallPatches = defaults.object(forKey: Keys.autoInstallPatches) as? Bool ?? true
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            }
        } catch {
            // Revert the toggle to the real state if the system rejected it.
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private enum Keys {
        static let units = "units"
        static let menuBarMode = "menuBarMode"
        static let updateInterval = "updateInterval"
        static let showInactiveApps = "showInactiveApps"
        static let retention = "retentionDays"
        static let historyCadence = "historySamplingInterval"
        static let checkForUpdates = "checkForUpdates"
        static let limitEnabled = "limitEnabled"
        static let appLimits = "appLimits"
        static let dataSaverEnabled = "dataSaverEnabled"
        static let dataSaverThresholdMB = "dataSaverThresholdMB"
        static let focusEnabled = "focusEnabled"
        static let focusAllowed = "focusAllowed"
        static let focusAutoQuit = "focusAutoQuit"
        static let limitGB = "limitGB"
        static let limitWarnPercent = "limitWarnPercent"
        static let planPrice = "planPrice"
        static let planCurrency = "planCurrency"
        static let limitPeriod = "limitPeriod"
        static let limitResetDay = "limitResetDay"
        static let autoInstallPatches = "autoInstallPatches"
    }
}
