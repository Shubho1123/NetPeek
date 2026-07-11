import SwiftUI

/// The Preferences window (opened via the dropdown's gear / `SettingsLink`).
/// Wraps the shared `SettingsForm` at a fixed window size.
struct PreferencesView: View {
    @Bindable var settings: Settings

    var body: some View {
        SettingsForm(settings: settings)
            .frame(width: 400, height: 400)
    }
}
