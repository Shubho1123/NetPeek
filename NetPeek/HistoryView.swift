import SwiftUI
import Charts
import NetPeekCore

/// The History section (beta scope): today's usage and a 24-hour throughput
/// chart from the SQLite history. Weekly/monthly analytics come later.
struct HistoryView: View {
    @Bindable var model: AppModel

    @State private var buckets: [UsageBucket] = []
    @State private var todayRx: UInt64 = 0
    @State private var todayTx: UInt64 = 0

    private var units: Settings.Units { model.settings.units }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            todayRow
            chartCard
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(.background)
        .task { await refreshLoop() }
    }

    private var todayRow: some View {
        HStack(spacing: 14) {
            DashboardStatCard(
                title: "Downloaded Today", value: RateFormatting.memory(todayRx),
                symbol: Theme.downloadSymbol, tint: Theme.download)
            DashboardStatCard(
                title: "Uploaded Today", value: RateFormatting.memory(todayTx),
                symbol: Theme.uploadSymbol, tint: Theme.upload)
            DashboardStatCard(
                title: "Total Today", value: RateFormatting.memory(todayRx &+ todayTx),
                symbol: "sum", tint: .teal)
        }
    }

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Last 24 Hours").font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            if buckets.isEmpty {
                ContentUnavailableView(
                    "Collecting History",
                    systemImage: "chart.xyaxis.line",
                    description: Text("Usage over time appears here as NetPeek records it."))
                    .frame(height: 260)
            } else {
                chart.frame(height: 260)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
    }

    private var chart: some View {
        Chart(chartPoints) { point in
            AreaMark(
                x: .value("Time", point.time),
                y: .value("Bytes", point.bytes))
            .foregroundStyle(by: .value("Series", point.series))
            .interpolationMethod(.catmullRom)
            .opacity(0.7)
        }
        .chartForegroundStyleScale([
            "Download": Theme.download,
            "Upload": Theme.upload,
        ])
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = value.as(Double.self) {
                        Text(RateFormatting.memory(UInt64(max(0, bytes))))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .hour, count: 4)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour())
            }
        }
        .chartLegend(position: .top, alignment: .trailing)
    }

    private struct ChartPoint: Identifiable {
        let id = UUID()
        let time: Date
        let bytes: Double
        let series: String
    }

    private var chartPoints: [ChartPoint] {
        buckets.flatMap { bucket in
            [
                ChartPoint(time: bucket.start, bytes: Double(bucket.rxBytes), series: "Download"),
                ChartPoint(time: bucket.start, bytes: Double(bucket.txBytes), series: "Upload"),
            ]
        }
    }

    private func refreshLoop() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(15))
        }
    }

    private func refresh() async {
        guard let store = model.historyController.store else { return }
        let now = Date()
        let dayAgo = now.addingTimeInterval(-24 * 3600)
        if let history = try? await store.systemUsage(from: dayAgo, to: now) {
            buckets = history
        }
        let startOfDay = Calendar.current.startOfDay(for: now)
        if let total = try? await store.totalUsage(from: startOfDay, to: now) {
            todayRx = total.rxBytes
            todayTx = total.txBytes
        }
    }
}
