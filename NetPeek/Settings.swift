import Foundation
import Observation
import ServiceManagement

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
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .day: "24 hours"
            case .week: "7 days"
            case .month: "30 days"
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
        self.retention = Retention(rawValue: defaults.integer(forKey: Keys.retention)) ?? .day
        let storedCadence = defaults.object(forKey: Keys.historyCadence) as? Double
        self.historySamplingInterval = Self.historyCadenceOptions.contains(storedCadence ?? 0) ? storedCadence! : 10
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
    }
}
