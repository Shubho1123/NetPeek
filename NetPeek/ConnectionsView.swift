import SwiftUI
import NetPeekCore

/// The Connections section: a live inspector table of every active flow —
/// app, host, IP, port, protocol, state, up/down rate, total, and duration.
/// Rows are keyed by the kernel flow id, so live updates diff smoothly
/// without the table flashing or reordering jarringly.
struct ConnectionsView: View {
    @Bindable var model: AppModel

    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\ConnectionRow.totalRate, order: .reverse)]
    // Advances every second so the Duration column ticks up smoothly.
    @State private var now = Date()
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var units: Settings.Units { model.settings.units }

    var body: some View {
        Table(rows, sortOrder: $sortOrder) {
            TableColumn("App", value: \.appName) { row in
                HStack(spacing: 7) {
                    appIcon(row.appIcon).frame(width: 16, height: 16)
                    Text(row.appName).font(.system(size: 12)).lineLimit(1)
                }
            }
            .width(min: 130, ideal: 170)

            TableColumn("Host", value: \.host) { row in
                Text(row.host).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(row.host == row.ip ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            }
            .width(min: 140, ideal: 200)

            TableColumn("IP", value: \.ip) { row in
                Text(row.ip).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .width(min: 100, ideal: 130)

            TableColumn("Port", value: \.port) { row in
                Text("\(row.port)").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 46, ideal: 56)

            TableColumn("Proto", value: \.proto) { row in
                Text(row.proto).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            .width(min: 46, ideal: 54)

            TableColumn("State", value: \.state) { row in
                Text(row.state).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 100)

            TableColumn("Download", value: \.rxRate) { row in
                rateText(row.rxRate, color: Theme.download)
            }
            .width(min: 80, ideal: 96)

            TableColumn("Upload", value: \.txRate) { row in
                rateText(row.txRate, color: Theme.upload)
            }
            .width(min: 80, ideal: 96)

            TableColumn("Total", value: \.totalBytes) { row in
                Text(RateFormatting.memory(row.totalBytes)).font(.system(size: 11))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 84)

            TableColumn("Duration", value: \.sortDuration) { row in
                Text(durationText(row.openedAt)).font(.system(size: 11))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 84)
        }
        .tableStyle(.inset)
        .searchable(text: $search, placement: .toolbar, prompt: "Search connections")
        .onReceive(ticker) { now = $0 }
        .onAppear { model.dashboardSection = .connections }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(
                    "No Active Connections",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("Live network connections appear here."))
            }
        }
    }

    // MARK: - Cells

    @ViewBuilder
    private func appIcon(_ icon: NSImage?) -> some View {
        if let icon {
            Image(nsImage: icon).resizable().interpolation(.medium)
        } else {
            Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
        }
    }

    private func rateText(_ value: Double, color: Color) -> some View {
        Text(value > 0 ? RateFormatting.rate(value, units: units) : "—")
            .font(.system(size: 11)).monospacedDigit()
            .foregroundStyle(value > 0 ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
    }

    private func durationText(_ openedAt: Date?) -> String {
        guard let openedAt else { return "—" }
        let seconds = max(0, Int(now.timeIntervalSince(openedAt)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }

    // MARK: - Data

    private var rows: [ConnectionRow] {
        let appsByPid = Dictionary(model.liveApps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var result = model.liveConnections.map { connection -> ConnectionRow in
            let app = appsByPid[connection.pid]
            let host = model.resolvedHosts[connection.remoteAddress] ?? connection.remoteAddress
            return ConnectionRow(
                id: connection.id,
                appName: app?.displayName ?? "PID \(connection.pid)",
                appIcon: app?.icon,
                host: host,
                ip: connection.remoteAddress,
                port: connection.remotePort,
                proto: connection.transport.rawValue.uppercased(),
                state: connection.tcpState ?? "—",
                rxRate: connection.rxRate,
                txRate: connection.txRate,
                totalBytes: connection.totalBytes,
                openedAt: connection.openedAt)
        }
        if !search.isEmpty {
            result = result.filter {
                $0.appName.localizedCaseInsensitiveContains(search)
                    || $0.host.localizedCaseInsensitiveContains(search)
                    || $0.ip.contains(search)
            }
        }
        result.sort(using: sortOrder)
        return result
    }
}

struct ConnectionRow: Identifiable {
    let id: UInt64
    let appName: String
    let appIcon: NSImage?
    let host: String
    let ip: String
    let port: UInt16
    let proto: String
    let state: String
    let rxRate: Double
    let txRate: Double
    let totalBytes: UInt64
    let openedAt: Date?

    var totalRate: Double { rxRate + txRate }
    var sortDuration: Double { openedAt?.timeIntervalSince1970 ?? .greatestFiniteMagnitude }
}
