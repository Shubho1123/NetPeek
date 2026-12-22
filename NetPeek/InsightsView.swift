import Charts
import NetPeekCore
import SwiftUI

/// Patterns in this Mac's usage: the week so far, a half-year heatmap, the
/// daily rhythm, records, and which Wi-Fi networks used the most.
struct InsightsView: View {
    let store: HistoryStore?

    @State private var days: [UsageBucket] = []
    @State private var hours: [UsageBucket] = []
    @State private var networks: [(ssid: String, bytes: UInt64)] = []
    @State private var loaded = false

    private var cal: Calendar { .current }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                if days.isEmpty {
                    if loaded {
                        ContentUnavailableView("Nothing to Show Yet", systemImage: "sparkles",
                                               description: Text("Insights appear after NetPeek has recorded some usage."))
                            .frame(maxWidth: .infinity, minHeight: 300)
                    }
                } else {
                    recap
                    Card(title: "Last 6 months", subtitle: "Stronger color means more data") { Heatmap(days: days) }
                    Card(title: "Your day", subtitle: "Average per hour, last 30 days") { RhythmChart(hours: hours) }
                    records
                    wifi
                }
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task { await load() }
    }

    // MARK: - Weekly recap

    private var recap: some View {
        let today = cal.startOfDay(for: .now)
        let weekAgo = cal.date(byAdding: .day, value: -6, to: today)!
        let before = cal.date(byAdding: .day, value: -13, to: today)!
        let week = days.filter { $0.start >= weekAgo }
        let total = sum(week), previous = sum(days.filter { $0.start >= before && $0.start < weekAgo })
        let quiet = week.filter { $0.start < today }.min { $0.totalBytes < $1.totalBytes }
        let busy = week.max { $0.totalBytes < $1.totalBytes }
        return HStack(spacing: Theme.Space.m) {
            DashboardStatCard(title: "Last 7 days", value: RateFormatting.bytes(total), subtitle: change(total, previous), symbol: "calendar")
            DashboardStatCard(title: "Busiest day", value: busy.map { $0.start.formatted(.dateTime.weekday(.wide)) } ?? "—",
                              subtitle: busy.map { RateFormatting.bytes($0.totalBytes) }, symbol: "flame")
            DashboardStatCard(title: "Quietest day", value: quiet.map { $0.start.formatted(.dateTime.weekday(.wide)) } ?? "—",
                              subtitle: quiet.map { RateFormatting.bytes($0.totalBytes) }, symbol: "moon")
        }
    }

    private func change(_ now: UInt64, _ before: UInt64) -> String? {
        guard before > 0 else { return nil }
        let ratio = Double(now) / Double(before)
        if ratio >= 3 { return "\(ratio.formatted(.number.precision(.fractionLength(0)))) times the week before" }
        let percent = abs(ratio - 1).formatted(.percent.precision(.fractionLength(0)))
        return "\(percent) \(ratio >= 1 ? "more" : "less") than the week before"
    }

    // MARK: - Records

    private var records: some View {
        let day = days.max { $0.totalBytes < $1.totalBytes }
        let hour = hours.max { $0.totalBytes < $1.totalBytes }
        let weeks = Dictionary(grouping: days) { cal.dateInterval(of: .weekOfYear, for: $0.start)!.start }.mapValues(sum)
        let week = weeks.max { $0.value < $1.value }
        return Card(title: "Records", subtitle: nil) {
            Grid(alignment: .leading, horizontalSpacing: Theme.Space.xl, verticalSpacing: Theme.Space.s) {
                record("Biggest day, last 6 months", day.map { ($0.totalBytes, $0.start.formatted(date: .abbreviated, time: .omitted)) })
                record("Biggest week, last 6 months", week.map { ($0.value, "Week of \($0.key.formatted(date: .abbreviated, time: .omitted))") })
                record("Biggest hour, last 30 days", hour.map { ($0.totalBytes, $0.start.formatted(date: .abbreviated, time: .shortened)) })
            }
        }
    }

    private func record(_ title: String, _ value: (UInt64, String)?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value.map { RateFormatting.bytes($0.0) } ?? "—").monospacedDigit().fontWeight(.medium)
            Text(value?.1 ?? "").foregroundStyle(.secondary)
        }
        .font(Theme.Typo.body)
    }

    // MARK: - Wi-Fi networks

    private var wifi: some View {
        Card(title: "Data by Wi-Fi network", subtitle: "Last 30 days, approximate") {
            if networks.isEmpty {
                Text("macOS only tells NetPeek a network's name when Location is allowed. Turn it on in System Settings, under Privacy & Security, then Location Services. NetPeek counts from then on.")
                    .font(Theme.Typo.label).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: Theme.Space.s) {
                    ForEach(networks.prefix(8), id: \.ssid) { item in
                        HStack {
                            Label(item.ssid, systemImage: "wifi").lineLimit(1)
                            Spacer()
                            Text(RateFormatting.bytes(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(Theme.Typo.body)
                    }
                }
            }
        }
    }

    private func sum(_ buckets: [UsageBucket]) -> UInt64 { buckets.reduce(0) { $0 &+ $1.totalBytes } }

    private func load() async {
        guard let store else { return }
        let today = cal.startOfDay(for: .now)
        let month = cal.date(byAdding: .day, value: -29, to: today)!
        let half = cal.date(byAdding: .day, value: -26 * 7, to: today)!
        days = (try? await store.usage(from: half, to: .now, by: .day)) ?? []
        hours = (try? await store.usage(from: month, to: .now, by: .hour)) ?? []
        networks = (try? await store.wifiUsage(from: month, to: .now)) ?? []
        loaded = true
    }
}

/// 26 weeks of days, one square each; hover for the amount.
private struct Heatmap: View {
    let days: [UsageBucket]
    @State private var hovered: Date?

    var body: some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: .now)
        let thisWeek = cal.dateInterval(of: .weekOfYear, for: today)!.start
        let first = cal.date(byAdding: .weekOfYear, value: -25, to: thisWeek)!
        let values = Dictionary(days.map { ($0.start, $0.totalBytes) }, uniquingKeysWith: &+)
        let sorted = values.values.sorted()
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(alignment: .top, spacing: 4) {
                ForEach(0..<26, id: \.self) { week in
                    VStack(spacing: 4) {
                        ForEach(0..<7, id: \.self) { weekday in
                            let day = cal.date(byAdding: .day, value: week * 7 + weekday, to: first)!
                            RoundedRectangle(cornerRadius: 3)
                                .fill(color(values[day], in: sorted))
                                .opacity(day > today ? 0 : 1)
                                .overlay { if hovered == day { RoundedRectangle(cornerRadius: 3).stroke(.primary, lineWidth: 1) } }
                                .aspectRatio(1, contentMode: .fit)
                                .onHover { inside in
                                    if inside, day <= today { hovered = day } else if hovered == day { hovered = nil }
                                }
                                .accessibilityLabel("\(day.formatted(date: .abbreviated, time: .omitted)): \(RateFormatting.bytes(values[day] ?? 0))")
                        }
                    }
                }
            }
            .frame(maxWidth: 760)
            Text(hovered.map { "\($0.formatted(date: .complete, time: .omitted)): \(values[$0].map(RateFormatting.bytes) ?? "nothing recorded")" }
                 ?? "Point at a day to see how much you used.")
                .font(Theme.Typo.label).foregroundStyle(.secondary)
        }
    }

    /// Shaded by rank, so one huge day doesn't wash out the rest.
    private func color(_ bytes: UInt64?, in sorted: [UInt64]) -> Color {
        guard let bytes, bytes > 0, let rank = sorted.lastIndex(where: { $0 <= bytes }) else { return .secondary.opacity(0.12) }
        return Theme.download.opacity(0.2 + 0.8 * Double(rank + 1) / Double(sorted.count))
    }
}

/// Average use for each hour of the day.
struct RhythmChart: View {
    let hours: [UsageBucket]

    var body: some View {
        let cal = Calendar.current
        let dayCount = max(1, Set(hours.map { cal.startOfDay(for: $0.start) }).count)
        let sums = Dictionary(hours.map { (cal.component(.hour, from: $0.start), $0.totalBytes) }, uniquingKeysWith: &+)
        Chart(0..<24, id: \.self) { hour in
            RectangleMark(xStart: .value("Hour", Double(hour) - 0.36), xEnd: .value("Hour", Double(hour) + 0.36),
                          yStart: .value("Bytes", 0.0), yEnd: .value("Bytes", Double((sums[hour] ?? 0) / UInt64(dayCount))))
                .foregroundStyle(Theme.download)
                .cornerRadius(3)
                .accessibilityLabel("\(hour):00")
        }
        .chartXScale(domain: -1...24)
        .chartXAxis {
            AxisMarks(values: [0, 6, 12, 18, 23]) { v in
                AxisValueLabel { if let h = v.as(Int.self) { Text(cal.date(bySettingHour: h, minute: 0, second: 0, of: .now)!, format: .dateTime.hour()) } }
            }
        }
        .chartYAxis {
            AxisMarks { v in
                AxisGridLine()
                AxisValueLabel { if let b = v.as(Double.self) { Text(RateFormatting.bytes(UInt64(max(0, b)))) } }
            }
        }
        .frame(height: 160)
    }
}

/// One app: 30 days of bars, its stats, and when it's used.
struct AppDetailSheet: View {
    let store: HistoryStore
    let app: AppIdentity
    @Environment(\.dismiss) private var dismiss
    @State private var hours: [UsageBucket] = []

    var body: some View {
        let cal = Calendar.current
        let days = Dictionary(grouping: hours) { cal.startOfDay(for: $0.start) }
            .map { UsageBucket(start: $0.key, rxBytes: $0.value.reduce(0) { $0 &+ $1.rxBytes }, txBytes: $0.value.reduce(0) { $0 &+ $1.txBytes }) }
            .sorted { $0.start < $1.start }
        let total = days.reduce(0) { $0 &+ $1.totalBytes }
        let busiest = days.max { $0.totalBytes < $1.totalBytes }
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack(spacing: Theme.Space.m) {
                AppIconView(identity: app)
                Text(app.displayName).font(.system(size: 20, weight: .semibold)).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack(spacing: Theme.Space.m) {
                DashboardStatCard(title: "Last 30 days", value: RateFormatting.bytes(total),
                                  subtitle: "↓ \(RateFormatting.bytes(days.reduce(0) { $0 &+ $1.rxBytes }))", symbol: "sum")
                DashboardStatCard(title: "On a day it's used", value: RateFormatting.bytes(total / UInt64(max(1, days.count))),
                                  subtitle: "\(days.count) of 30 days", symbol: "calendar")
                DashboardStatCard(title: "Busiest day", value: busiest.map { RateFormatting.bytes($0.totalBytes) } ?? "—",
                                  subtitle: busiest?.start.formatted(date: .abbreviated, time: .omitted), symbol: "flame")
            }
            Card(title: "Every day", subtitle: nil) {
                Chart(days, id: \.start) { day in
                    BarMark(x: .value("Day", day.start, unit: .day), y: .value("Bytes", Double(day.rxBytes)))
                        .foregroundStyle(by: .value("Series", "Download"))
                    BarMark(x: .value("Day", day.start, unit: .day), y: .value("Bytes", Double(day.txBytes)))
                        .foregroundStyle(by: .value("Series", "Upload"))
                }
                .chartForegroundStyleScale(["Download": Theme.download, "Upload": Theme.upload])
                .chartXScale(domain: cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: .now))!...cal.dateInterval(of: .day, for: .now)!.end)
                .chartYAxis {
                    AxisMarks { v in
                        AxisGridLine()
                        AxisValueLabel { if let b = v.as(Double.self) { Text(RateFormatting.bytes(UInt64(max(0, b)))) } }
                    }
                }
                .frame(height: 150)
            }
            Card(title: "When it's used", subtitle: "Average per hour") { RhythmChart(hours: hours) }
        }
        .padding(Theme.Space.xl)
        .frame(width: 640)
        .task {
            let from = Calendar.current.date(byAdding: .day, value: -29, to: Calendar.current.startOfDay(for: .now))!
            hours = (try? await store.usage(of: app, from: from, to: .now, by: .hour)) ?? []
        }
    }
}
