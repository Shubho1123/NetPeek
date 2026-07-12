import SwiftUI

/// Sidebar sections of the dashboard window.
enum DashboardSection: String, CaseIterable, Identifiable {
    case overview
    case applications
    case connections
    case history
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .applications: "Applications"
        case .connections: "Connections"
        case .history: "History"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .applications: "app.badge"
        case .connections: "point.3.filled.connected.trianglepath.dotted"
        case .history: "chart.xyaxis.line"
        case .settings: "gearshape"
        }
    }
}

/// Identifier + activation-policy helpers for the dashboard window. Opening
/// it makes NetPeek a regular app (Dock icon, Cmd-Tab); closing returns it to
/// a menu bar agent.
enum DashboardWindow {
    static let id = "dashboard"

    @MainActor static func didOpen() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    @MainActor static func didClose() {
        // Revert to agent only if no other regular windows remain.
        let hasVisibleWindow = NSApplication.shared.windows.contains {
            $0.isVisible && $0.canBecomeMain
        }
        if !hasVisibleWindow {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }
}
