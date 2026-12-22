import SwiftUI

/// Sidebar sections of the dashboard window.
enum DashboardSection: String, CaseIterable, Identifiable {
    case overview
    case applications
    case connections
    case history
    case insights
    case phone
    case boost
    case browser
    case guardian
    case diagnostics
    case devices
    case worldMap
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .applications: "Applications"
        case .connections: "Connections"
        case .history: "History"
        case .insights: "Insights"
        case .phone: "Phone"
        case .boost: "Speed Boost"
        case .browser: "Browser"
        case .guardian: "Data Saver & Focus"
        case .diagnostics: "Diagnostics"
        case .devices: "Devices"
        case .worldMap: "World Map"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .applications: "app.badge"
        case .connections: "point.3.filled.connected.trianglepath.dotted"
        case .history: "chart.xyaxis.line"
        case .insights: "sparkles"
        case .phone: "iphone"
        case .boost: "bolt.horizontal.circle"
        case .browser: "safari"
        case .guardian: "leaf"
        case .diagnostics: "stethoscope"
        case .devices: "wifi.router"
        case .worldMap: "globe.americas"
        case .settings: "gearshape"
        }
    }
}

/// Identifier + activation-policy helpers for the dashboard window. Opening
/// it makes NetPeek a regular app (Dock icon, Cmd-Tab); closing returns it to
/// a menu bar agent.
enum DashboardWindow {
    static let id = "dashboard"
    @MainActor private static var observing = false

    @MainActor static func didOpen() {
        NSApplication.shared.setActivationPolicy(.regular)
        // Bring back a dashboard the user minimized earlier.
        for window in NSApplication.shared.windows where window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        observeWindows()
    }

    @MainActor static func didClose() {
        updatePolicy(excluding: nil)
    }

    /// Leave the Dock as soon as no dashboard window is on screen: closed
    /// or minimized both count as "gone".
    @MainActor private static func updatePolicy(excluding closing: NSWindow?) {
        let hasVisibleWindow = NSApplication.shared.windows.contains {
            $0 !== closing && $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain
        }
        if !hasVisibleWindow {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }

    @MainActor private static func observeWindows() {
        guard !observing else { return }
        observing = true
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { updatePolicy(excluding: window) }
        }
        center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { updatePolicy(excluding: nil) }
        }
    }
}
