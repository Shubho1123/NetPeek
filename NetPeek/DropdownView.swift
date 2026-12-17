import SwiftUI
import AppKit

/// The menu bar dropdown.
///
/// Hierarchy: live speed (hero) + 60-second graph → data plan (only if set)
/// → top apps → a quiet footer. Peaks and NetPeek's own RAM/CPU live in the
/// dashboard, not here. Appearing/disappearing toggles the model's sampling
/// depth so the per-process query runs only while this is on screen.
struct DropdownView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var showingSettings = false

    private var units: Settings.Units { model.settings.units }

    var body: some View {
        Group {
            if showingSettings { settingsPage } else { mainPage }
        }
        .frame(width: Theme.dropdownWidth)
        .onAppear { model.isDropdownOpen = true }
        .onDisappear { model.isDropdownOpen = false; showingSettings = false }
    }

    // MARK: - Settings page (in place, no separate window)

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.s) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { showingSettings = false }
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                Spacer()
                Text("Settings").font(Theme.Typo.title)
                Spacer()
                Color.clear.frame(width: 50, height: 1)
            }
            .padding(Theme.Space.l)
            Divider()
            SettingsForm(settings: model.settings)
                .frame(height: 460)
        }
        .transition(.move(edge: .trailing))
    }

    private var mainPage: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            header
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HeroRates(rx: model.systemRxRate, tx: model.systemTxRate, units: units, compact: true)
                SparklineView(history: model.history, height: 56)
            }
            if model.limitMonitor.limit != nil { planBar }
            if model.appGuard.isActive { guardStatus }
            topApps
            footer
        }
        .padding(Theme.Space.l)
        .transition(.move(edge: .leading))
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: Theme.Space.s) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 20, height: 20)
            Text("NetPeek").font(Theme.Typo.title)
            if let status = model.statusMessage {
                Text(status)
                    .font(Theme.Typo.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                withAnimation(.snappy(duration: 0.2)) { showingSettings = true }
            } label: {
                Image(systemName: "gearshape").font(.system(size: 13))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Settings")
        }
    }

    // MARK: - Data Saver / Focus

    private var guardStatus: some View {
        let s = model.settings
        let label = [s.dataSaverEnabled ? "Data Saver" : nil, s.focusEnabled ? "Focus" : nil]
            .compactMap { $0 }.joined(separator: " + ")
        let n = model.appGuard.offenders.count
        return HStack(spacing: 6) {
            Image(systemName: "leaf.fill").foregroundStyle(.green)
            Text("\(label) on").font(Theme.Typo.label)
            Spacer()
            Text(n == 0 ? "All quiet" : "\(n) app\(n == 1 ? "" : "s") over the line")
                .font(Theme.Typo.caption)
                .foregroundStyle(n == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        }
    }

    // MARK: - Data plan

    private var planBar: some View {
        let monitor = model.limitMonitor
        let f = monitor.fractionUsed
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                MetricLabel(text: "Data plan", symbol: "gauge.with.dots.needle.33percent", tint: Theme.planTint(f))
                Spacer()
                Text("\(RateFormatting.bytes(monitor.usedBytes)) of \(RateFormatting.bytes(monitor.limit?.limitBytes ?? 0))")
                    .font(Theme.Typo.label)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: min(f, 1)).tint(Theme.planTint(f))
        }
    }

    // MARK: - Top apps

    private var topApps: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text("Using the network").font(Theme.Typo.label).foregroundStyle(.secondary)
            if model.topProcesses.isEmpty {
                Text(model.settings.showInactiveApps
                     ? "Measuring network activity…"
                     : "Nothing is using the network right now.")
                    .font(Theme.Typo.body)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, Theme.Space.m)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.topProcesses.prefix(6)) { process in
                        ProcessRowView(process: process, units: units)
                    }
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Open Dashboard") {
                openWindow(id: DashboardWindow.id)
                DashboardWindow.didOpen()
            }
            .buttonStyle(.borderless)
            Spacer()
            Button("Quit") { model.quit() }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .font(Theme.Typo.label)
        .padding(.top, Theme.Space.xs)
        .overlay(alignment: .top) { Divider().offset(y: -Theme.Space.s) }
    }
}
