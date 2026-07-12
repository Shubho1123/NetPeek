import SwiftUI
import AppKit

/// The menu bar dropdown: live totals, a throughput sparkline, the top
/// network-using apps (expandable to their hosts), and a self-stats footer.
/// Appearing/disappearing toggles the model's sampling depth so the
/// expensive per-process query runs only while this is on screen.
struct DropdownView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var units: Settings.Units { model.settings.units }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            header
            totals
            SparklineView(history: model.history)
            Divider()
            topApps
            Divider()
            statsFooter
            footer
            Divider()
            CreatorFooter(creatorName: "Subha", url: URL(string: "https://netpeek.netlify.app")!)
        }
        .padding(Theme.Space.l)
        .frame(width: Theme.dropdownWidth)
        .onAppear { model.isDropdownOpen = true }
        .onDisappear { model.isDropdownOpen = false }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: "network")
                .foregroundStyle(Theme.download)
            Text("NetPeek")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            if let status = model.statusMessage {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button {
                openWindow(id: DashboardWindow.id)
                DashboardWindow.didOpen()
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Open Dashboard")

            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Preferences")
        }
    }

    // MARK: - Totals

    private var totals: some View {
        HStack(spacing: Theme.Space.m) {
            RateStat(title: "Download", value: model.systemRxRate, units: units,
                     symbol: Theme.downloadSymbol, color: Theme.download)
            RateStat(title: "Upload", value: model.systemTxRate, units: units,
                     symbol: Theme.uploadSymbol, color: Theme.upload)
        }
    }

    // MARK: - Top apps

    private var topApps: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Top Apps")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            if model.topProcesses.isEmpty {
                emptyState
            } else {
                ForEach(model.topProcesses) { process in
                    ProcessRowView(process: process, units: units)
                }
            }
        }
    }

    private var emptyState: some View {
        Text(model.settings.showInactiveApps
             ? "Measuring network activity…"
             : "No apps above 1 KB/s. Enable “Show inactive apps” in Preferences to see all.")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, Theme.Space.s)
    }

    // MARK: - Stats footer

    private var statsFooter: some View {
        HStack(spacing: 0) {
            statCell("RAM", RateFormatting.memory(model.ramBytes))
            statCell("CPU", String(format: "%.1f%%", model.cpuPercent))
            statCell("PEAK ↓", RateFormatting.rate(model.peakRxRate, units: units))
            statCell("PEAK ↑", RateFormatting.rate(model.peakTxRate, units: units))
        }
        .padding(.vertical, Theme.Space.s)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func statCell(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Text("NetPeek \(appVersion)")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button("Quit") { model.quit() }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }
}

/// A large, colored current-rate readout for the Download / Upload totals.
private struct RateStat: View {
    let title: String
    let value: Double
    let units: Settings.Units
    let symbol: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .bold))
                Text(title.uppercased())
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(color)

            Text(RateFormatting.rate(value, units: units))
                .font(.system(size: 17, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.m)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.corner))
    }
}
