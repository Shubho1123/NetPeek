import SwiftUI

/// The Preferences window (opened via the dropdown's gear / `SettingsLink`).
/// A standard grouped macOS settings form bound to the shared `Settings`.
struct PreferencesView: View {
    @Bindable var settings: Settings

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: $settings.launchAtLogin)

                Picker("Update interval", selection: $settings.updateInterval) {
                    ForEach(Settings.intervalOptions, id: \.self) { seconds in
                        Text(intervalLabel(seconds)).tag(seconds)
                    }
                }
            }

            Section("Display") {
                Picker("Units", selection: $settings.units) {
                    ForEach(Settings.Units.allCases) { unit in
                        Text(unit.label).tag(unit)
                    }
                }
                Picker("Menu bar", selection: $settings.menuBarMode) {
                    ForEach(Settings.MenuBarMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Toggle("Show inactive apps", isOn: $settings.showInactiveApps)
            }

            Section("History") {
                Picker("Keep history for", selection: $settings.retention) {
                    ForEach(Settings.Retention.allCases) { retention in
                        Text(retention.label).tag(retention)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 380, height: 320)
    }

    private func intervalLabel(_ seconds: Double) -> String {
        seconds == seconds.rounded()
            ? "\(Int(seconds)) s"
            : String(format: "%.1f s", seconds)
    }
}
