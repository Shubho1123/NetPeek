import SwiftUI
import NetPeekCore

/// The grouped settings form, shared by the Preferences window and the
/// dashboard's Settings section so both stay in sync.
struct SettingsForm: View {
    @Bindable var settings: Settings
    var history: HistoryController?
    @Environment(UpdateController.self) private var updater: UpdateController?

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

            if let updater {
                UpdatesSection(settings: settings, updater: updater)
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

            DataPlanSection(settings: settings)

            Section("History") {
                Picker("Keep history for", selection: $settings.retention) {
                    ForEach(Settings.Retention.allCases) { retention in
                        Text(retention.label).tag(retention)
                    }
                }
            }

            if let history { DataToolsSection(history: history) }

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

/// "Updates" group: toggles, status, and Check / Install buttons.
private struct UpdatesSection: View {
    @Bindable var settings: Settings
    let updater: UpdateController

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $settings.checkForUpdates)
            Toggle("Install bug-fix updates automatically", isOn: $settings.autoInstallPatches)
                .disabled(!settings.checkForUpdates)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Version \(updater.currentVersion.description)")
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if case .available = updater.state {
                    Button("Install & Restart") { Task { await updater.installPending() } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Check Now") { Task { await updater.check(userInitiated: true) } }
                        .disabled(isBusy)
                }
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("Bug-fix updates install in the background and restart NetPeek when it isn't in use. For bigger updates you get a notification.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var isBusy: Bool {
        switch updater.state {
        case .checking, .downloading: true
        default: false
        }
    }

    private var statusText: String {
        switch updater.state {
        case .idle: "Not checked yet"
        case .checking: "Checking…"
        case .upToDate: "Up to date"
        case .available(let v): "Version \(v) is available"
        case .downloading(let v): "Downloading \(v)…"
        case .readyToRestart(let v): "\(v) will install when NetPeek isn't in use"
        case .unsupportedSystem(let v): "\(v) needs a newer macOS"
        case .failed(let m): m
        }
    }
}

/// "Data Plan" group: an optional usage limit with 80% / 100% alerts.
private struct DataPlanSection: View {
    @Bindable var settings: Settings

    var body: some View {
        Section {
            Toggle("Alert me when I near my data limit", isOn: $settings.limitEnabled)
            if settings.limitEnabled {
                LabeledContent("Limit") {
                    HStack(spacing: 6) {
                        TextField("Limit", value: $settings.limitGB, format: .number.precision(.fractionLength(0...1)))
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                            .labelsHidden()
                        Text("GB").foregroundStyle(.secondary)
                    }
                }
                Picker("Resets", selection: $settings.limitPeriod) {
                    Text("Every day").tag(UsageLimit.Period.daily)
                    Text("Every week").tag(UsageLimit.Period.weekly)
                    Text("Every month").tag(UsageLimit.Period.monthly)
                }
                Picker("First alert at", selection: $settings.limitWarnPercent) {
                    ForEach(Array(stride(from: 50, through: 95, by: 5)), id: \.self) { Text("\($0)%").tag($0) }
                }
                LabeledContent("Price (optional)") {
                    HStack(spacing: 6) {
                        TextField("Currency", text: $settings.planCurrency).frame(width: 36).labelsHidden()
                        TextField("Price", value: $settings.planPrice, format: .number.precision(.fractionLength(0...2)))
                            .multilineTextAlignment(.trailing).frame(width: 80).labelsHidden()
                    }
                }
                if settings.limitPeriod == .monthly {
                    Picker("On day", selection: $settings.limitResetDay) {
                        ForEach(1...28, id: \.self) { Text("\($0)").tag($0) }
                    }
                } else if settings.limitPeriod == .weekly {
                    Picker("On", selection: $settings.limitResetDay) {
                        ForEach(1...7, id: \.self) { day in
                            Text(Calendar.current.weekdaySymbols[day - 1]).tag(day)
                        }
                    }
                }
            }
            if !settings.appLimits.isEmpty {
                ForEach(settings.appLimits) { app in
                    LabeledContent(app.name) {
                        HStack {
                            Text("\(app.limitGB.formatted()) GB").foregroundStyle(.secondary)
                            Button {
                                settings.appLimits.removeAll { $0.id == app.id }
                            } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Remove this app's limit")
                        }
                    }
                }
            }
        } header: {
            Text("Data Plan")
        } footer: {
            Text("You'll get a notification at your first alert level and at 100% of your limit in each period. Set limits for single apps from History → Top Apps.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
