import NetPeekCore
import SwiftUI

/// The Diagnostics screen: health score + speed test, Wi-Fi signal, and a
/// step-by-step "where is the problem?" check for the internet or one site.
struct DiagnosticsView: View {
    let store: HistoryStore?
    @State private var diag = DiagnosticsController()
    @State private var tests: [SpeedTestRecord] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                HStack(alignment: .top, spacing: Theme.Space.m) {
                    healthCard
                    wifiCard
                }
                if !tests.isEmpty { testsCard }
                checkCard
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task { await loadTests() }
        .task {
            while !Task.isCancelled {
                diag.refreshWiFi()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Health + speed

    private var healthCard: some View {
        Card(title: "Network health", subtitle: diag.speedPhase) {
            HStack(alignment: .center, spacing: Theme.Space.xl) {
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 8)
                    Circle()
                        .trim(from: 0, to: Double(diag.healthScore ?? 0) / 100)
                        .stroke(scoreColor, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(diag.healthScore.map(String.init) ?? "—")
                        .font(Theme.Typo.heroCompact)
                }
                .frame(width: 96, height: 96)
                .animation(.snappy, value: diag.healthScore)

                Grid(alignment: .leading, horizontalSpacing: Theme.Space.l, verticalSpacing: 6) {
                    metric("Download", diag.speed.downloadMbps.map { String(format: "%.0f Mbps", $0) })
                    metric("Upload", diag.speed.uploadMbps.map { String(format: "%.0f Mbps", $0) })
                    metric("Delay", diag.speed.latencyMs.map { String(format: "%.0f ms", $0) })
                    metric("Jitter", diag.speed.jitterMs.map { String(format: "%.0f ms", $0) })
                }
            }
            Button {
                Task { await runTest() }
            } label: {
                Label(diag.speedPhase == nil ? "Run Speed Test" : "Testing…", systemImage: "speedometer")
            }
            .buttonStyle(.borderedProminent)
            .disabled(diag.speedPhase != nil)
        }
    }

    private var scoreColor: Color {
        switch diag.healthScore ?? 0 {
        case 80...: .green
        case 50...: .orange
        default: .red
        }
    }

    private func metric(_ label: String, _ value: String?) -> some View {
        GridRow {
            Text(label).font(Theme.Typo.label).foregroundStyle(.secondary)
            Text(value ?? "—").font(Theme.Typo.body.monospacedDigit())
        }
    }

    // MARK: - Wi-Fi

    private var wifiCard: some View {
        Card(title: "Wi-Fi signal", subtitle: diag.wifi?.networkName) {
            if let w = diag.wifi {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(w.quality.label).font(Theme.Typo.metric)
                        Text("\(w.rssi) dBm").font(Theme.Typo.label).foregroundStyle(.secondary)
                    }
                    ProgressView(value: w.quality.score).tint(w.quality.score >= 0.75 ? .green : w.quality.score >= 0.5 ? .orange : .red)
                    Grid(alignment: .leading, horizontalSpacing: Theme.Space.l, verticalSpacing: 4) {
                        metric("Noise margin", "\(w.snr) dB")
                        metric("Link speed", String(format: "%.0f Mbps", w.txRateMbps))
                        metric("Channel", "\(w.channel) · \(w.band)")
                    }
                    if w.quality.score <= 0.5 {
                        Text("Move closer to the router, or use the 5 GHz network if you have one.")
                            .font(Theme.Typo.caption).foregroundStyle(.orange)
                    }
                }
            } else {
                Text("Not using Wi-Fi right now.").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 340)
    }

    // MARK: - Past speed tests

    private var testsCard: some View {
        Card(title: "Past speed tests", subtitle: "Last \(tests.count)") {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                ForEach(tests.prefix(6)) { test in
                    HStack {
                        Text(test.time, format: .dateTime.day().month().hour().minute()).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                        Text(test.network).lineLimit(1)
                        Spacer()
                        Text("↓ \(mbps(test.downloadMbps))").frame(width: 100, alignment: .trailing)
                        Text("↑ \(mbps(test.uploadMbps))").frame(width: 100, alignment: .trailing)
                        Text(test.latencyMs.map { String(format: "%.0f ms", $0) } ?? "—").foregroundStyle(.secondary).frame(width: 60, alignment: .trailing)
                    }
                    .font(Theme.Typo.body.monospacedDigit())
                }
            }
        }
    }

    private func mbps(_ value: Double?) -> String { value.map { String(format: "%.0f Mbps", $0) } ?? "—" }

    private func loadTests() async { tests = (try? await store?.speedTests()) ?? [] }

    private func runTest() async {
        await diag.runSpeedTest()
        guard diag.speed.downloadMbps != nil || diag.speed.uploadMbps != nil else { return }
        try? await store?.addSpeedTest(.init(
            time: .now, network: diag.wifi.map { $0.networkName ?? "Wi-Fi" } ?? "Not Wi-Fi",
            downloadMbps: diag.speed.downloadMbps, uploadMbps: diag.speed.uploadMbps,
            latencyMs: diag.speed.latencyMs, jitterMs: diag.speed.jitterMs))
        await loadTests()
    }

    // MARK: - Problem check

    private var checkCard: some View {
        Card(title: "Find the problem", subtitle: "Checks each step from this Mac to the site") {
            HStack {
                TextField("Website or service that isn't working (optional), e.g. netflix.com", text: $diag.target)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await diag.diagnose() } }
                Button("Check") { Task { await diag.diagnose() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(diag.isDiagnosing)
            }
            if !diag.steps.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(diag.steps) { step in
                        HStack(alignment: .top, spacing: Theme.Space.m) {
                            icon(step.state).frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.title).font(Theme.Typo.body.weight(.medium))
                                if let detail = detail(step.state) {
                                    Text(detail).font(Theme.Typo.label).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
                .padding(.top, Theme.Space.s)
            }
        }
    }

    @ViewBuilder
    private func icon(_ state: DiagnosticsController.StepState) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private func detail(_ state: DiagnosticsController.StepState) -> String? {
        switch state {
        case .ok(let s), .warning(let s), .failed(let s): s
        default: nil
        }
    }
}
