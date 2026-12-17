import Charts
import NetPeekCore
import SwiftUI
import UserNotifications

/// A one-page summary of a calendar month: total, change vs. the month
/// before, daily pattern, busiest day, and the apps that used the most.
struct MonthlyReportView: View {
    let store: HistoryStore
    @Environment(\.dismiss) private var dismiss

    @State private var monthOffset = -1          // 0 = this month, -1 = last month
    @State private var total: UInt64 = 0
    @State private var previous: UInt64 = 0
    @State private var days: [UsageBucket] = []
    @State private var apps: [AppUsage] = []

    private var cal: Calendar { .current }
    private var monthStart: Date {
        let thisMonth = cal.date(from: cal.dateComponents([.year, .month], from: .now))!
        return cal.date(byAdding: .month, value: monthOffset, to: thisMonth)!
    }
    private var monthEnd: Date {
        min(.now, cal.date(byAdding: .month, value: 1, to: monthStart)!.addingTimeInterval(-1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack {
                Button { monthOffset -= 1 } label: { Image(systemName: "chevron.left") }
                Text(monthStart.formatted(.dateTime.month(.wide).year()))
                    .font(.system(size: 20, weight: .semibold))
                    .frame(minWidth: 180)
                Button { monthOffset += 1 } label: { Image(systemName: "chevron.right") }
                    .disabled(monthOffset >= 0)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.borderless)

            HStack(spacing: Theme.Space.m) {
                DashboardStatCard(title: "Total", value: RateFormatting.bytes(total),
                                  subtitle: changeText, symbol: "sum")
                DashboardStatCard(title: "Daily average", value: RateFormatting.bytes(dailyAverage),
                                  symbol: "calendar")
                DashboardStatCard(title: "Busiest day", value: busiest.map { RateFormatting.bytes($0.totalBytes) } ?? "—",
                                  subtitle: busiest.map { $0.start.formatted(.dateTime.weekday(.wide).day()) },
                                  symbol: "flame")
            }

            Card(title: "Every day", subtitle: nil) {
                Chart(days, id: \.start) { day in
                    BarMark(x: .value("Day", day.start, unit: .day),
                            y: .value("Bytes", Double(day.totalBytes)))
                        .foregroundStyle(Theme.download.gradient)
                }
                .chartYAxis {
                    AxisMarks { v in
                        AxisGridLine()
                        AxisValueLabel { if let b = v.as(Double.self) { Text(RateFormatting.bytes(UInt64(max(0, b)))) } }
                    }
                }
                .frame(height: 160)
            }

            Card(title: "Top apps", subtitle: nil) {
                VStack(spacing: Theme.Space.s) {
                    ForEach(apps, id: \.identity) { app in
                        HStack {
                            AppIconView(identity: app.identity)
                            Text(app.identity.displayName).lineLimit(1)
                            Spacer()
                            Text(RateFormatting.bytes(app.totalBytes)).monospacedDigit().foregroundStyle(.secondary)
                            Text(share(app)).monospacedDigit().foregroundStyle(.tertiary).frame(width: 44, alignment: .trailing)
                        }
                        .font(Theme.Typo.body)
                    }
                    if apps.isEmpty { Text("No app data for this month.").foregroundStyle(.secondary) }
                }
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 640)
        .task(id: monthOffset) { await load() }
    }

    private var dailyAverage: UInt64 {
        let n = max(1, cal.dateComponents([.day], from: monthStart, to: monthEnd).day! + 1)
        return total / UInt64(n)
    }

    private var busiest: UsageBucket? { days.max { $0.totalBytes < $1.totalBytes } }

    private var changeText: String? {
        guard previous > 0 else { return nil }
        let change = (Double(total) - Double(previous)) / Double(previous)
        let pct = abs(change).formatted(.percent.precision(.fractionLength(0)))
        return change >= 0 ? "\(pct) more than the month before" : "\(pct) less than the month before"
    }

    private func share(_ app: AppUsage) -> String {
        total == 0 ? "" : (Double(app.totalBytes) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
    }

    private func load() async {
        let prevStart = cal.date(byAdding: .month, value: -1, to: monthStart)!
        let t = try? await store.totalUsage(from: monthStart, to: monthEnd)
        let p = try? await store.totalUsage(from: prevStart, to: monthStart.addingTimeInterval(-1))
        total = (t?.rxBytes ?? 0) &+ (t?.txBytes ?? 0)
        previous = (p?.rxBytes ?? 0) &+ (p?.txBytes ?? 0)
        days = (try? await store.systemUsage(from: monthStart, to: monthEnd, bucketMinutes: 1440)) ?? []
        apps = (try? await store.appUsage(from: monthStart, to: monthEnd, limit: 6)) ?? []
    }

    /// Once a month, tell the user last month's report is ready.
    @MainActor static func notifyIfNewMonth() {
        let cal = Calendar.current
        let key = "reportNotified"
        let thisMonth = Date.now.formatted(.iso8601.year().month())
        let defaults = UserDefaults.standard
        guard let last = defaults.string(forKey: key) else {
            defaults.set(thisMonth, forKey: key)   // first run: nothing to report yet
            return
        }
        guard last != thisMonth else { return }
        defaults.set(thisMonth, forKey: key)
        let lastMonth = cal.date(byAdding: .month, value: -1, to: .now)!
        let content = UNMutableNotificationContent()
        content.title = "Your \(lastMonth.formatted(.dateTime.month(.wide))) report is ready"
        content.body = "See how much data you used and which apps used the most — open History in NetPeek."
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(UNNotificationRequest(identifier: "report-\(thisMonth)", content: content, trigger: nil))
        }
    }
}
