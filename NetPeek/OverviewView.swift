import SwiftUI

/// The dashboard's at-a-glance screen.
///
/// Hierarchy: live speed + live chart (hero) → today / data plan /
/// connections (supporting) → peaks, interface, NetPeek's own footprint
/// (details, small).
struct OverviewView: View {
    @Bindable var model: AppModel

    @State private var todayRx: UInt64 = 0
    @State private var todayTx: UInt64 = 0

    private var units: Settings.Units { model.settings.units }
    private var limit: UsageLimitMonitor { model.limitMonitor }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                hero
                supporting
                details
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task { await refreshLoop() }
    }

    // MARK: - Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HeroRates(rx: model.systemRxRate, tx: model.systemTxRate, units: units)
            SparklineView(history: model.history, height: 180)
            Text("Last 60 seconds")
                .font(Theme.Typo.caption)
                .foregroundStyle(.tertiary)
        }
        .surface(padding: Theme.Space.xl)
    }

    // MARK: - Supporting

    private var supporting: some View {
        HStack(spacing: Theme.Space.m) {
            DashboardStatCard(
                title: "Today",
                value: RateFormatting.bytes(todayRx &+ todayTx),
                subtitle: "↓ \(RateFormatting.bytes(todayRx))   ↑ \(RateFormatting.bytes(todayTx))",
                symbol: "calendar")
            if let plan = limit.limit {
                DashboardStatCard(
                    title: "Data Plan",
                    value: limit.fractionUsed.formatted(.percent.precision(.fractionLength(0))),
                    subtitle: "\(RateFormatting.bytes(limit.usedBytes)) of \(RateFormatting.bytes(plan.limitBytes))",
                    symbol: "gauge.with.dots.needle.33percent",
                    tint: Theme.planTint(limit.fractionUsed))
            }
            DashboardStatCard(
                title: "Connections",
                value: "\(model.activeConnectionCount)",
                subtitle: "Open right now",
                symbol: "point.3.connected.trianglepath.dotted")
        }
    }

    // MARK: - Details

    private var details: some View {
        HStack(spacing: Theme.Space.xl) {
            detail("Peak download", RateFormatting.rate(model.peakRxRate, units: units))
            detail("Peak upload", RateFormatting.rate(model.peakTxRate, units: units))
            detail("Network", model.activeInterface ?? "—")
            Spacer()
            detail("NetPeek uses", "\(RateFormatting.memory(model.ramBytes)) · \(String(format: "%.1f%% CPU", model.cpuPercent))")
        }
        .padding(.horizontal, Theme.Space.xs)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Theme.Typo.caption).foregroundStyle(.tertiary)
            Text(value).font(Theme.Typo.body).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    // MARK: - Data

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
