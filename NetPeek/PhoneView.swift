import Charts
import NetPeekCore
import SwiftUI

/// The paired phone's usage, plan and top apps, plus pairing and sync options.
struct PhoneView: View {
    @Bindable var sync: SyncController
    let store: HistoryStore?

    enum Range: String, CaseIterable, Identifiable {
        case today = "Today", week = "7 Days", month = "30 Days"
        var id: String { rawValue }
        var days: Int { switch self { case .today: 1; case .week: 7; case .month: 30 } }
    }
    @State private var range = Range.week
    @State private var buckets: [HistoryStore.PhoneBucket] = []
    @State private var apps: [HistoryStore.PhoneApp] = []
    @State private var plan: PhonePlan?
    @State private var confirmingUnpair = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                if let phone = sync.phone, sync.pairing == nil {
                    header(phone)
                    if buckets.isEmpty && apps.isEmpty { waiting } else { usage }
                    options
                } else {
                    pairingCard
                }
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task(id: "\(range.rawValue)|\(sync.revision)") { await load() }
        .task {
            while !Task.isCancelled {
                await sync.refresh()
                try? await Task.sleep(for: .seconds(61))
            }
        }
        .onDisappear { sync.cancelPairing() }
    }

    // MARK: - Pairing

    private var pairingCard: some View {
        Card(title: "See your phone's data use here", subtitle: nil) {
            HStack(alignment: .top, spacing: Theme.Space.xl) {
                if let pairing = sync.pairing {
                    Image(nsImage: pairing.code)
                        .interpolation(.none).resizable()
                        .frame(width: 240, height: 240)
                        .padding(Theme.Space.m)
                        .background(.white, in: RoundedRectangle(cornerRadius: Theme.corner))
                        .accessibilityLabel("QR code for pairing your phone")
                }
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    step(1, "Open Flux on your Android phone.")
                    step(2, "Go to Settings, then Mac, then Scan.")
                    step(3, sync.pairing == nil ? "Scan the code NetPeek shows you." : "Scan this code.")
                    Text(sync.away && sync.awayIsAvailable
                         ? "They sync on the same Wi-Fi, and over the internet when you're away. Only your two devices can read the data. You can turn away sync off here at any time."
                         : "They sync when both are on the same Wi-Fi. Only your two devices can read the data.")
                        .font(Theme.Typo.label).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let problem = sync.problem { Text(problem).font(Theme.Typo.label).foregroundStyle(.orange) }
                    if let pairing = sync.pairing {
                        HStack {
                            Button("Cancel") { sync.cancelPairing() }
                            Text("Code ends in \(Text(pairing.expires, style: .timer))")
                                .font(Theme.Typo.label).monospacedDigit().foregroundStyle(.secondary)
                        }
                    } else {
                        Button { sync.beginPairing() } label: { Label("Pair a Phone", systemImage: "qrcode") }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: 420, alignment: .leading)
            }
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "\(number).circle.fill").foregroundStyle(Theme.download) }
    }

    private var waiting: some View {
        ContentUnavailableView("Waiting for Your Phone", systemImage: "iphone.radiowaves.left.and.right",
                               description: Text("Open Flux on your phone. Its data use will appear here after the first sync."))
            .frame(maxWidth: .infinity, minHeight: 220)
    }

    // MARK: - Usage

    private func header(_ phone: PairedPhone) -> some View {
        HStack(spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(phone.name).font(Theme.Typo.metric)
                HStack(spacing: 4) {
                    if sync.isChecking { ProgressView().controlSize(.mini) }
                    if let last = sync.lastSync {
                        Text("Synced \(last, format: .relative(presentation: .named))\(sync.lastRoute.map { " \($0 == .direct ? "on the" : "")\($0 == .direct ? " " : "")\($0.rawValue)" } ?? "")")
                    } else {
                        Text("Not synced yet")
                    }
                }
                .font(Theme.Typo.label).foregroundStyle(.secondary)
                if let problem = sync.problem { Text(problem).font(Theme.Typo.label).foregroundStyle(.orange) }
            }
            Spacer()
            Picker("Range", selection: $range) { ForEach(Range.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(width: 260)
        }
    }

    @ViewBuilder private var usage: some View {
        HStack(spacing: Theme.Space.m) {
            DashboardStatCard(title: "Mobile data", value: RateFormatting.bytes(sum("mobile")),
                              symbol: "antenna.radiowaves.left.and.right", tint: Theme.upload)
            DashboardStatCard(title: "Wi-Fi", value: RateFormatting.bytes(sum(nil) - sum("mobile")),
                              symbol: "wifi", tint: Theme.download)
            DashboardStatCard(title: "Total", value: RateFormatting.bytes(sum(nil)), symbol: "sum")
        }
        if let plan, plan.type != "none", let quota = plan.quota, quota > 0 { planCard(plan, quota: quota) }
        Card(title: "Phone usage", subtitle: range == .today ? "Per hour" : "Per day") {
            Chart(buckets, id: \.self) { bucket in
                BarMark(x: .value("Time", bucket.start, unit: range == .today ? .hour : .day),
                        y: .value("Bytes", Double(bucket.bytes)))
                    .foregroundStyle(by: .value("Network", bucket.network == "mobile" ? "Mobile data" : "Wi-Fi"))
            }
            .chartForegroundStyleScale(["Mobile data": Theme.upload, "Wi-Fi": Theme.download])
            .chartYAxis {
                AxisMarks { v in
                    AxisGridLine()
                    AxisValueLabel { if let b = v.as(Double.self) { Text(RateFormatting.bytes(UInt64(max(0, b)))) } }
                }
            }
            .chartLegend(position: .top, alignment: .trailing)
            .frame(height: 220)
        }
        Card(title: "Top apps on your phone", subtitle: nil) {
            if apps.isEmpty { Text("No app usage in this range.").foregroundStyle(.secondary) }
            let most = Double(max(1, apps.first?.total ?? 1))
            VStack(spacing: 10) {
                ForEach(apps) { app in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(app.name).lineLimit(1)
                            Spacer()
                            if app.mobile > 0 {
                                Text("\(RateFormatting.bytes(app.mobile)) mobile").font(Theme.Typo.caption).foregroundStyle(.tertiary)
                            }
                            Text(RateFormatting.bytes(app.total)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        ProgressView(value: Double(app.total) / most).tint(Theme.download)
                    }
                }
            }
        }
    }

    private func planCard(_ plan: PhonePlan, quota: Int64) -> some View {
        let ended = plan.end.map { Date(ms: $0) <= .now } ?? false
        let used = ended ? 0 : max(0, plan.used ?? 0)
        let f = Double(used) / Double(quota)
        return Card(title: "Phone data plan", subtitle: "As of \(Date(ms: plan.asOf).formatted(.relative(presentation: .named)))") {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if ended {
                    Text("A new plan period has started. Waiting for your phone's next update.").foregroundStyle(.secondary)
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(RateFormatting.bytes(UInt64(max(0, quota - used)))) left").font(Theme.Typo.metric)
                        Text("of \(RateFormatting.bytes(UInt64(quota)))").foregroundStyle(.secondary)
                        Spacer()
                        if let end = plan.end { Text("Resets \(Date(ms: end).formatted(.relative(presentation: .named)))").font(Theme.Typo.label).foregroundStyle(.secondary) }
                    }
                    ProgressView(value: min(f, 1)).tint(Theme.planTint(f))
                }
                if let pack = plan.packEnds {
                    Text("Recharge ends \(Date(ms: pack).formatted(date: .abbreviated, time: .omitted))").font(Theme.Typo.label).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var options: some View {
        Card(title: "Sync", subtitle: nil) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                Toggle(isOn: $sync.away) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sync when away from home")
                        Text(sync.awayIsAvailable
                             ? "Uses an online mailbox that can't read your data. Turning it off empties the mailbox."
                             : "Not available yet. Your devices still sync on the same Wi-Fi.")
                            .font(Theme.Typo.label).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .disabled(!sync.awayIsAvailable)
                HStack {
                    Text("Mobile data your Mac uses through your phone's hotspot is already in the phone's numbers.")
                        .font(Theme.Typo.label).foregroundStyle(.secondary)
                    Spacer()
                    Button("Unpair…", role: .destructive) { confirmingUnpair = true }
                }
            }
        }
        .confirmationDialog("Unpair this phone?", isPresented: $confirmingUnpair) {
            Button("Unpair and Keep History") { Task { await sync.unpair(deleteHistory: false) } }
            Button("Unpair and Delete History", role: .destructive) { Task { await sync.unpair(deleteHistory: true) } }
        } message: { Text("To sync again you'll need to scan a new code.") }
    }

    // MARK: - Data

    private func sum(_ network: String?) -> UInt64 {
        buckets.filter { network == nil || $0.network == network }.reduce(0) { $0 &+ $1.bytes }
    }

    private func load() async {
        guard let store else { return }
        let today = Calendar.current.startOfDay(for: .now)
        let from = Calendar.current.date(byAdding: .day, value: 1 - range.days, to: today)!
        let to = Date.now.addingTimeInterval(3600)
        buckets = (try? await store.phoneUsage(from: from, to: to, by: range == .today ? .hour : .day)) ?? []
        apps = (try? await store.phoneApps(from: from, to: to)) ?? []
        plan = await store.phonePlan()
    }
}
