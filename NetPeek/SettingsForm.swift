import SwiftUI

/// The grouped settings form, shared by the Preferences window and the
/// dashboard's Settings section so both stay in sync.
struct SettingsForm: View {
    @Bindable var settings: Settings

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: $settings.launchAtLogin)
                Picker("Update interval", selection: $settings.updateInterval) {
                    ForEach(Settings.intervalOptions, id: \.self) { seconds in
                        Text(secondsLabel(seconds)).tag(seconds)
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

            Section {
                Picker("History sampling", selection: $settings.historySamplingInterval) {
                    ForEach(Settings.historyCadenceOptions, id: \.self) { seconds in
                        Text(secondsLabel(seconds)).tag(seconds)
                    }
                }
            } header: {
                Text("Advanced")
            } footer: {
                Text("Faster sampling improves per-app accuracy for short connections, at a small CPU cost.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func secondsLabel(_ seconds: Double) -> String {
        seconds == seconds.rounded()
            ? "\(Int(seconds)) s"
            : String(format: "%.1f s", seconds)
    }
}
