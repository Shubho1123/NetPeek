import SwiftUI
import Charts
import NetPeekCore

/// The History section: pick a range (today, 7 days, 30 days, all time, or
/// custom dates) and see totals, a usage chart, your data-plan progress, and
/// the apps that used the most data in that range.
struct HistoryView: View {
    @Bindable var model: AppModel
    let limitMonitor: UsageLimitMonitor

    enum Range: String, CaseIterable, Identifiable {
        case today = "Today"
        case week = "7 Days"
        case month = "30 Days"
        case all = "All Time"
        case custom = "Custom"
        var id: String { rawValue }
    }

    @State private var range: Range = .week
    @State private var customStart = Calendar.current.date(byAdding: .day, value: -7, to: .now)!
    @State private var customEnd = Date.now
    @State private var buckets: [UsageBucket] = []
    @State private var totalRx: UInt64 = 0
    @State private var totalTx: UInt64 = 0
    @State private var topApps: [AppUsage] = []
    @State private var earliest: Date?
    @State private var bounds: (from: Date, to: Date) = (.now, .now)
    @State private var showingReport = false
    @State private var detail: AppIdentity?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                summaryRow
                if limitMonitor.limit != nil { LimitCard(monitor: limitMonitor, settings: model.settings) }
                chartCard
                appsCard
            }
            .padding(24)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .sheet(item: $detail) { app in
            if let store = model.historyController.store { AppDetailSheet(store: store, app: app) }
        }
        .task(id: queryKey) { await refreshLoop() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Picker("Range", selection: $range) {
                ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)

            if range == .custom {
                DatePicker("From", selection: $customStart, in: ...customEnd, displayedComponents: .date)
                    .labelsHidden()
                Text("to").foregroundStyle(.secondary)
                DatePicker("To", selection: $customEnd, in: customStart...Date.now, displayedComponents: .date)
                    .labelsHidden()
            }
            Spacer()
            Text(rangeCaption)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button {
                showingReport = true
            } label: {
                Label("Monthly Report", systemImage: "doc.text.magnifyingglass")
            }
            .disabled(model.historyController.store == nil)
        }
        .sheet(isPresented: $showingReport) {
            if let store = model.historyController.store { MonthlyReportView(store: store) }
        }
    }

    private var rangeCaption: String {
        let f = Date.FormatStyle(date: .abbreviated, time: .omitted)
        if range == .today { return bounds.to.formatted(f) }
        return "\(bounds.from.formatted(f)) – \(bounds.to.formatted(f))"
    }

    // MARK: - Summary

    private var summaryRow: some View {
        HStack(spacing: 12) {
            DashboardStatCard(title: "Downloaded", value: RateFormatting.bytes(totalRx),
                              symbol: Theme.downloadSymbol, tint: Theme.download)
            DashboardStatCard(title: "Uploaded", value: RateFormatting.bytes(totalTx),
                              symbol: Theme.uploadSymbol, tint: Theme.upload)
            DashboardStatCard(title: "Total", value: RateFormatting.bytes(totalRx &+ totalTx),
                              symbol: "sum", tint: .teal)
            DashboardStatCard(title: "Daily Average", value: RateFormatting.bytes(dailyAverage),
                              symbol: "calendar", tint: .purple)
        }
    }

    private var dailyAverage: UInt64 {
        let days = max(1, Int(ceil(bounds.to.timeIntervalSince(bounds.from) / 86_400)))
        return (totalRx &+ totalTx) / UInt64(days)
    }

    // MARK: - Chart

    private var chartCard: some View {
        Card(title: "Usage", subtitle: bucketCaption) {
            if buckets.isEmpty {
                ContentUnavailableView(
                    "No Data for This Range",
                    systemImage: "chart.bar.xaxis",
                    description: Text("NetPeek records usage while it runs. Pick another range or check back later."))
                    .frame(height: 260)
            } else {
                chart.frame(height: 260)
            }
        }
    }

    private var chart: some View {
        Chart(buckets, id: \.start) { bucket in
            BarMark(x: .value("Time", bucket.start, unit: chartUnit),
                    y: .value("Bytes", Double(bucket.rxBytes)))
                .foregroundStyle(by: .value("Series", "Download"))
            BarMark(x: .value("Time", bucket.start, unit: chartUnit),
                    y: .value("Bytes", Double(bucket.txBytes)))
                .foregroundStyle(by: .value("Series", "Upload"))
        }
        .chartForegroundStyleScale(["Download": Theme.download, "Upload": Theme.upload])
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = value.as(Double.self) { Text(RateFormatting.bytes(UInt64(max(0, bytes)))) }
                }
            }
        }
        .chartLegend(position: .top, alignment: .trailing)
    }

    /// Bucket size for the span shown, keeping ~24–200 bars on screen.
    private var chartUnit: Calendar.Component {
        switch bounds.to.timeIntervalSince(bounds.from) / 86_400 {
        case ..<2: .hour
        case ..<120: .day
        default: .weekOfYear
        }
    }

    private var bucketCaption: String {
        switch chartUnit {
        case .hour: "Per hour"
        case .day: "Per day"
        default: "Per week"
        }
    }

    // MARK: - Apps

    private var appsCard: some View {
        Card(title: "Top Apps", subtitle: nil) {
            if topApps.isEmpty {
                Text("No app usage recorded in this range.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                let maxBytes = max(1, topApps.first?.totalBytes ?? 1)
                VStack(spacing: 10) {
                    ForEach(topApps, id: \.identity) { app in
                        HStack(spacing: 12) {
                            AppIconView(identity: app.identity)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(app.identity.displayName).lineLimit(1)
                                    Spacer()
                                    Text(RateFormatting.bytes(app.totalBytes))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .font(.callout)
                                ProgressView(value: Double(app.totalBytes) / Double(maxBytes))
                                    .progressViewStyle(.linear)
                                    .tint(Theme.download)
                            }
                            AppLimitButton(settings: model.settings, identity: app.identity)
                            Button { detail = app.identity } label: { Image(systemName: "chart.bar") }
                                .buttonStyle(.borderless)
                                .help("See this app's last 30 days")
                                .accessibilityLabel("Details for \(app.identity.displayName)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Data

    private var queryKey: String {
        "\(range.rawValue)|\(customStart.timeIntervalSince1970)|\(customEnd.timeIntervalSince1970)"
    }

    private func refreshLoop() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(30))
        }
    }

    private func refresh() async {
        guard let store = model.historyController.store else { return }
        let cal = Calendar.current
        let now = Date()
        if earliest == nil { earliest = try? await store.earliestSample() }

        let from: Date, to: Date
        switch range {
        case .today: (from, to) = (cal.startOfDay(for: now), now)
        case .week: (from, to) = (cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now))!, now)
        case .month: (from, to) = (cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now))!, now)
        case .all: (from, to) = (cal.startOfDay(for: earliest ?? now), now)
        case .custom:
            from = cal.startOfDay(for: customStart)
            to = min(now, cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: customEnd))!.addingTimeInterval(-1))
        }
        bounds = (from, to)

        async let series = store.usage(from: from, to: to, by: chartUnit)
        async let totals = store.totalUsage(from: from, to: to)
        async let apps = store.appUsage(from: from, to: to, limit: 8)
        buckets = (try? await series) ?? []
        if let t = try? await totals { totalRx = t.rxBytes; totalTx = t.txBytes }
        topApps = (try? await apps) ?? []
    }
}

// MARK: - Pieces

/// Data-plan progress: used vs. limit, with reset date.
struct LimitCard: View {
    let monitor: UsageLimitMonitor
    var settings: Settings?

    var body: some View {
        if let limit = monitor.limit {
            let f = monitor.fractionUsed
            let tint = Theme.planTint(f)
            Card(title: "Data Plan", subtitle: monitor.nextReset.map {
                "Resets \($0.formatted(date: .abbreviated, time: .omitted))"
            }) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(RateFormatting.bytes(monitor.usedBytes))
                            .font(.system(.title2, design: .rounded).weight(.semibold))
                            .monospacedDigit()
                        Text("of \(RateFormatting.bytes(limit.limitBytes))")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(f, format: .percent.precision(.fractionLength(0)))
                            .font(.headline)
                            .foregroundStyle(tint)
                    }
                    ProgressView(value: min(f, 1)).tint(tint)
                    if let settings, settings.planPrice > 0, monitor.usedBytes >= 1_000_000_000 {
                        let perGB = settings.planPrice / (Double(monitor.usedBytes) / 1e9)
                        Text("So far that's \(settings.planCurrency)\(perGB.formatted(.number.precision(.fractionLength(0...2)))) per GB.")
                            .font(Theme.Typo.caption).foregroundStyle(.secondary)
                    }
                    if let forecast = monitor.forecast {
                        Text(forecastText(forecast, limit: limit))
                            .font(Theme.Typo.caption)
                            .foregroundStyle(forecast.limitReachedAt == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    }
                }
            }
        }
    }
}

private func forecastText(_ f: UsageLimit.Forecast, limit: UsageLimit) -> String {
    if let when = f.limitReachedAt {
        if when <= .now { return "You're over your limit for this period." }
        return "At this pace you'll hit your limit on \(when.formatted(.dateTime.month(.abbreviated).day()))."
    }
    return "At this pace you'll use about \(RateFormatting.bytes(f.projectedBytes)) this period — under your limit."
}

/// A titled content card: one surface style used across the dashboard.
struct Card<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(Theme.Typo.title)
                Spacer()
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            content
        }
        .surface()
    }
}

/// App icon by bundle id or executable path, with a generic fallback.
struct AppIconView: View {
    let identity: AppIdentity

    var body: some View {
        Image(nsImage: Self.icon(for: identity))
            .resizable()
            .frame(width: 24, height: 24)
    }

    static func icon(for identity: AppIdentity) -> NSImage {
        if identity == ProcessInfoResolver.systemIdentity {
            return NSImage(named: NSImage.computerName) ?? NSWorkspace.shared.icon(for: .unixExecutable)
        }
        let ws = NSWorkspace.shared
        if let id = identity.bundleID, let url = ws.urlForApplication(withBundleIdentifier: id) {
            return ws.icon(forFile: url.path)
        }
        if let range = identity.executable.range(of: ".app/") {
            return ws.icon(forFile: String(identity.executable[..<range.lowerBound]) + ".app")
        }
        return ws.icon(for: .unixExecutable)
    }
}

/// "Limit" button on an app row: set, change, or remove that app's data limit.
struct AppLimitButton: View {
    @Bindable var settings: Settings
    let identity: AppIdentity
    @State private var editing = false
    @State private var gb: Double = 5

    private var existing: Settings.AppLimit? {
        settings.appLimits.first { $0.executable == identity.executable }
    }

    var body: some View {
        Button {
            gb = existing?.limitGB ?? 5
            editing = true
        } label: {
            if let existing {
                Label("\(existing.limitGB.formatted()) GB", systemImage: "gauge.with.dots.needle.33percent")
            } else {
                Label("Set limit", systemImage: "plus.circle")
            }
        }
        .buttonStyle(.borderless)
        .font(Theme.Typo.caption)
        .foregroundStyle(.secondary)
        .help("Get a notification when this app passes a data limit")
        .popover(isPresented: $editing, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                Text("Data limit for \(identity.displayName)").font(Theme.Typo.title)
                HStack {
                    TextField("GB", value: $gb, format: .number.precision(.fractionLength(0...1)))
                        .frame(width: 80)
                    Text("GB per plan period").foregroundStyle(.secondary)
                }
                HStack {
                    if existing != nil {
                        Button("Remove", role: .destructive) {
                            settings.appLimits.removeAll { $0.executable == identity.executable }
                            editing = false
                        }
                    }
                    Spacer()
                    Button("Save") {
                        settings.appLimits.removeAll { $0.executable == identity.executable }
                        if gb > 0 {
                            settings.appLimits.append(.init(
                                executable: identity.executable, name: identity.displayName, limitGB: gb))
                        }
                        editing = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(Theme.Space.l)
            .frame(width: 280)
        }
    }
}

extension AppIdentity: @retroactive Identifiable {
    public var id: String { executable }
}
