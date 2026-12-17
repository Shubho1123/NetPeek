import SwiftUI
import NetPeekCore

/// The Applications section: a native, multi-column-sortable table of apps
/// with live download/upload/total/last-activity, searchable and filterable,
/// each row expandable to its live connections (host, IP, port, protocol,
/// speed, bytes). Uses `DisclosureTableRow` for a Little Snitch–style outline.
struct ApplicationsView: View {
    @Bindable var model: AppModel

    @State private var search = ""
    @State private var activeOnly = false
    @State private var sortOrder = [KeyPathComparator(\AppNode.totalBytes, order: .reverse)]
    /// Today's saved usage per app (from history), keyed by executable.
    @State private var today: [String: AppUsage] = [:]

    private var units: Settings.Units { model.settings.units }

    var body: some View {
        Table(of: AppNode.self, sortOrder: $sortOrder) {
            TableColumn("Name") { node in nameCell(node) }
                .width(min: 220, ideal: 300)

            TableColumn("Download", value: \.rxRate) { node in
                rateCell(node.rxRate, color: Theme.download)
            }
            .width(min: 90, ideal: 110)

            TableColumn("Upload", value: \.txRate) { node in
                rateCell(node.txRate, color: Theme.upload)
            }
            .width(min: 90, ideal: 110)

            TableColumn("Today", value: \.totalBytes) { node in
                Text(node.totalBytes > 0 ? RateFormatting.bytes(node.totalBytes) : "—")
                    .font(.system(size: 12)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 100)

            TableColumn("Last Activity", value: \.sortActivity) { node in
                activityCell(node)
            }
            .width(min: 90, ideal: 120)
        } rows: {
            ForEach(nodes) { app in
                if let children = app.children, !children.isEmpty {
                    DisclosureTableRow(app) {
                        ForEach(children) { TableRow($0) }
                    }
                } else {
                    TableRow(app)
                }
            }
        }
        .tableStyle(.inset)
        .searchable(text: $search, placement: .toolbar, prompt: "Search apps")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $activeOnly) {
                    Label("Active only", systemImage: "line.3.horizontal.decrease.circle")
                }
                .toggleStyle(.button)
                .help("Show only apps with current traffic")
            }
        }
        .task {
            while !Task.isCancelled {
                await loadToday()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .overlay {
            if nodes.isEmpty {
                ContentUnavailableView(
                    "No Network Activity",
                    systemImage: "app.dashed",
                    description: Text("Apps appear here as they use the network."))
            }
        }
    }

    // MARK: - Cells

    private func nameCell(_ node: AppNode) -> some View {
        HStack(spacing: 8) {
            switch node.kind {
            case .app:
                appIcon(node.icon)
                    .frame(width: 18, height: 18)
                Text(node.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
            case .connection:
                Image(systemName: "globe")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                    if let subtitle = node.subtitle {
                        Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .help(node.tooltip)
    }

    @ViewBuilder
    private func appIcon(_ icon: NSImage?) -> some View {
        if let icon {
            Image(nsImage: icon).resizable().interpolation(.medium)
        } else {
            Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
        }
    }

    private func rateCell(_ value: Double, color: Color) -> some View {
        Text(value > 0 ? RateFormatting.rate(value, units: units) : "—")
            .font(.system(size: 12)).monospacedDigit()
            .foregroundStyle(value > 0 ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
    }

    @ViewBuilder
    private func activityCell(_ node: AppNode) -> some View {
        if node.kind == .connection {
            Text(node.protocolLabel ?? "")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(.quaternary, in: Capsule())
        } else if let last = node.lastActivity {
            Text(last, format: .relative(presentation: .numeric))
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        } else {
            Text("—").foregroundStyle(.tertiary)
        }
    }

    // MARK: - Data

    private var nodes: [AppNode] {
        let connectionsByPid = Dictionary(grouping: model.liveConnections, by: \.pid)
        var apps = model.liveApps.compactMap { app -> AppNode? in
            if activeOnly && app.totalRate == 0 { return nil }
            if !search.isEmpty && !app.displayName.localizedCaseInsensitiveContains(search) { return nil }

            let children = (connectionsByPid[app.id] ?? [])
                .sorted { $0.totalRate > $1.totalRate }
                .map { conn -> AppNode in
                    let host = model.resolvedHosts[conn.remoteAddress] ?? conn.remoteAddress
                    return AppNode(
                        id: "c\(conn.id)", kind: .connection,
                        name: host,
                        subtitle: "\(conn.remoteAddress):\(conn.remotePort) · \(conn.transport.rawValue.uppercased())",
                        icon: nil,
                        protocolLabel: conn.transport.rawValue.uppercased(),
                        rxRate: conn.rxRate, txRate: conn.txRate,
                        totalBytes: conn.rxBytes &+ conn.txBytes,
                        lastActivity: nil,
                                tooltip: "Received \(RateFormatting.bytes(conn.rxBytes)) · Sent \(RateFormatting.bytes(conn.txBytes))",
                        children: nil)
                }
            let saved = today[app.identity.executable]?.totalBytes ?? 0
            return AppNode(
                id: "a\(app.id)", kind: .app,
                name: app.displayName, subtitle: nil, icon: app.icon,
                protocolLabel: nil,
                rxRate: app.rxRate, txRate: app.txRate,
                totalBytes: max(saved, app.totalBytes), lastActivity: app.lastActivity,
                tooltip: app.identity.executable,
                children: children.isEmpty ? nil : children)
        }
        // Apps that used data earlier today but aren't running now.
        if !activeOnly {
            let live = Set(model.liveApps.map(\.identity.executable))
            for usage in today.values where !live.contains(usage.identity.executable) {
                if !search.isEmpty && !usage.identity.displayName.localizedCaseInsensitiveContains(search) { continue }
                apps.append(AppNode(
                    id: "h\(usage.identity.executable)", kind: .app,
                    name: usage.identity.displayName, subtitle: nil,
                    icon: AppIconView.icon(for: usage.identity),
                    protocolLabel: nil, rxRate: 0, txRate: 0,
                    totalBytes: usage.totalBytes, lastActivity: nil,
                    tooltip: usage.identity.executable, children: nil))
            }
        }
        apps.sort(using: sortOrder)
        return apps
    }

    private func loadToday() async {
        guard let store = model.historyController.store else { return }
        let start = Calendar.current.startOfDay(for: .now)
        guard let usage = try? await store.appUsage(from: start, to: .now, limit: 200) else { return }
        today = Dictionary(usage.map { ($0.identity.executable, $0) }, uniquingKeysWith: { a, _ in a })
    }
}

/// Unified node for the apps outline: an app, or one of its connections.
struct AppNode: Identifiable {
    enum Kind { case app, connection }
    let id: String
    let kind: Kind
    let name: String
    let subtitle: String?
    let icon: NSImage?
    let protocolLabel: String?
    let rxRate: Double
    let txRate: Double
    let totalBytes: UInt64
    let lastActivity: Date?
    var tooltip: String = ""
    var children: [AppNode]?

    var totalRate: Double { rxRate + txRate }
    var sortActivity: Double { lastActivity?.timeIntervalSince1970 ?? 0 }
}
