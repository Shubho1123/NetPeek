import SwiftUI

/// NetPeek — a lightweight menu bar network monitor.
///
/// A menu-bar-only agent app (LSUIElement): no dock icon, no window. The
/// status item shows live rates; clicking it opens the dropdown. A standard
/// Settings scene provides the Preferences window (opened from the dropdown).
@main
struct NetPeekApp: App {
    @State private var model: AppModel

    init() {
        let settings = Settings()
        _model = State(initialValue: AppModel(settings: settings))
    }

    var body: some Scene {
        MenuBarExtra {
            DropdownView(model: model)
        } label: {
            MenuBarLabelView(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("NetPeek", id: DashboardWindow.id) {
            DashboardView(model: model)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1120, height: 720)

        // Fully qualified: our own `Settings` type would otherwise shadow
        // SwiftUI's Settings scene.
        SwiftUI.Settings {
            PreferencesView(settings: model.settings)
        }
    }
}
