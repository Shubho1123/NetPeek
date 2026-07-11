import SwiftUI

/// The dashboard's at-a-glance screen: live rates, peaks, today's usage,
/// active interface/connections, and a live throughput chart. Live values
/// come from `AppModel`; today's totals are queried from history.
struct OverviewView: View {
    @Bindable var model: AppModel

    @State private var todayRx: UInt64 = 0
    @State private var todayTx: UInt64 = 0

    private var units: Settings.Units { model.settings.units }

    private let columns = [GridItem(.adaptive(minimum: 210), spacing: 14)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                LazyVGrid(columns: columns, spacing: 14) {
                    DashboardStatCard(
                        title: "Current Download",
                        value: RateFormatting.rate(model.systemRxRate, units: units),
                        symbol: Theme.downloadSymbol, tint: Theme.download)
                    DashboardStatCard(
                        title: "Current Upload",
                        value: RateFormatting.rate(model.systemTxRate, units: units),
                        symbol: Theme.uploadSymbol, tint: Theme.upload)
                    DashboardStatCard(
                        title: "Peak Download",
                        value: RateFormatting.rate(model.peakRxRate, units: units),
                        symbol: "arrow.down.to.line", tint: Theme.download)
                    DashboardStatCard(
                        title: "Peak Upload",
                        value: RateFormatting.rate(model.peakTxRate, units: units),
                        symbol: "arrow.up.to.line", tint: Theme.upload)
                    DashboardStatCard(
                        title: "Today ↓",
                        value: RateFormatting.memory(todayRx),
                        subtitle: "↑ \(RateFormatting.memory(todayTx))",
                        symbol: "calendar", tint: .teal)
                    DashboardStatCard(
                        title: "Active Interface",
                        value: model.activeInterface ?? "—",
                        subtitle: "Primary network link",
                        symbol: "wifi", tint: .indigo)
                    DashboardStatCard(
                        title: "Active Connections",
                        value: "\(model.activeConnectionCount)",
                        subtitle: "Live flows",
                        symbol: "point.3.filled.connected.trianglepath.dotted", tint: .purple)
                    DashboardStatCard(
                        title: "NetPeek Memory",
                        value: RateFormatting.memory(model.ramBytes),
                        subtitle: String(format: "CPU %.1f%%", model.cpuPercent),
                        symbol: "cpu", tint: .green)
                }

                chartCard
            }
            .padding(20)
        }
        .background(.background)
        .task { await refreshLoop() }
    }

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live Throughput")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                legendDot(Theme.download, "Download")
                legendDot(Theme.upload, "Upload")
            }
            SparklineView(history: model.history, height: 160)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func refreshLoop() async {
        while !Task.isCancelled {
            await refreshToday()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func refreshToday() async {
        guard let store = model.historyController.store else { return }
        let startOfDay = Calendar.current.startOfDay(for: Date())
        if let total = try? await store.totalUsage(from: startOfDay, to: Date()) {
            todayRx = total.rxBytes
            todayTx = total.txBytes
        }
    }
}
