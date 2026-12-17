import SwiftUI

/// "Data Saver & Focus" screen. Both modes warn about (or quit) apps — they
/// can't block an app's internet; that needs Apple's Network Extension.
struct GuardView: View {
    let model: AppModel
    @State private var runningApps: [(bundleID: String, name: String)] = []

    var body: some View {
        @Bindable var settings = model.settings
        let appGuard = model.appGuard
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                Text("These modes watch which apps use the internet and warn you, or quit them for you. They can't block an app's internet on their own.")
                    .font(Theme.Typo.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Card(title: "Data Saver", subtitle: "For hotspots and limited plans") {
                    Toggle("Warn me when an app uses a lot of data in the background", isOn: $settings.dataSaverEnabled)
                    HStack {
                        Text("Warn above")
                        Stepper(value: $settings.dataSaverThresholdMB, in: 5...500, step: 5) {
                            Text("\(settings.dataSaverThresholdMB) MB per minute").monospacedDigit()
                        }
                    }
                    .disabled(!settings.dataSaverEnabled)
                    HStack(alignment: .firstTextBaseline) {
                        Text("macOS can also hold back updates and syncing on a network: turn on Low Data Mode in Wi-Fi settings.")
                            .font(Theme.Typo.label).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Open Wi-Fi Settings") { appGuard.openLowDataModeSettings() }
                    }
                }

                Card(title: "Focus", subtitle: "Internet for chosen apps only") {
                    Toggle("Warn me when other apps use the internet", isOn: $settings.focusEnabled)
                    Toggle("Quit those apps automatically", isOn: $settings.focusAutoQuit)
                        .disabled(!settings.focusEnabled)
                    Text("Allowed apps").font(Theme.Typo.label).foregroundStyle(.secondary)
                    if runningApps.isEmpty {
                        Text("No open apps.").foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(runningApps, id: \.bundleID) { app in
                            Toggle(app.name, isOn: Binding(
                                get: { settings.focusAllowed.contains(app.bundleID) },
                                set: { on in
                                    settings.focusAllowed.removeAll { $0 == app.bundleID }
                                    if on { settings.focusAllowed.append(app.bundleID) }
                                }))
                                .toggleStyle(.checkbox)
                        }
                    }
                    Text("Apple's own system services are always allowed.")
                        .font(Theme.Typo.caption).foregroundStyle(.tertiary)
                }

                Card(title: "Using data now", subtitle: appGuard.isActive ? "Last minute" : "Turn on a mode above") {
                    if appGuard.offenders.isEmpty {
                        Text(appGuard.isActive ? "No apps over the line right now." : "Nothing is being watched.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(appGuard.offenders) { o in
                        HStack {
                            Text(o.name).font(Theme.Typo.body.weight(.medium))
                            Spacer()
                            Text(RateFormatting.bytes(o.bytesLastMinute)).monospacedDigit().foregroundStyle(.secondary)
                            Button("Quit") { appGuard.quit(bundleID: o.bundleID) }
                        }
                    }
                }
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task {
            while !Task.isCancelled {
                runningApps = AppGuard.runningApps()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
