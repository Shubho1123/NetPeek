import SwiftUI

/// NetPeek — a lightweight menu bar network monitor.
///
/// A menu-bar-only agent app (LSUIElement): no dock icon, no window. The
/// status item shows live rates; clicking it opens the dropdown. A standard
/// Settings scene provides the Preferences window (opened from the dropdown).
@main
struct NetPeekApp: App {
    @State private var model: AppModel
    @State private var updater: UpdateController

    init() {
        let settings = Settings()
        let model = AppModel(settings: settings)
        let updater = UpdateController(settings: settings) { [weak model] in
            guard let model else { return true }
            return !model.isDropdownOpen && !model.isDashboardLive
                && !model.boost.isBusy
        }
        updater.onQuitApp = { [weak model] bundleID in model?.appGuard.quit(bundleID: bundleID) }
        updater.start()
        _model = State(initialValue: model)
        _updater = State(initialValue: updater)
    }

    var body: some Scene {
        MenuBarExtra {
            DropdownView(model: model)
                .environment(updater)
        } label: {
            MenuBarLabelView(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("NetPeek", id: DashboardWindow.id) {
            DashboardView(model: model)
                .environment(updater)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1120, height: 720)

        // Fully qualified: our own `Settings` type would otherwise shadow
        // SwiftUI's Settings scene.
        SwiftUI.Settings {
            PreferencesView(settings: model.settings)
                .environment(updater)
        }
    }
}
