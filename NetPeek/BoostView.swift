import Network
import NetPeekCore
import Observation
import SwiftUI
import SystemConfiguration

/// Drives the Speed Boost screen: finds the Mac's internet connections and
/// runs multi-link downloads into ~/Downloads.
@MainActor
@Observable
final class BoostController {

    struct Link: Identifiable, Equatable {
        let id: String          // BSD name, e.g. en0
        let name: String        // "Wi-Fi", "Ethernet", "iPhone USB"
        let symbol: String
        let interface: NWInterface
        static func == (a: Link, b: Link) -> Bool { a.id == b.id }
    }

    enum Phase: Equatable {
        case idle
        case downloading
        case finished(URL)
        case failed(String)
    }

    private(set) var links: [Link] = []
    var enabled: Set<String> = []
    var urlText = ""
    private(set) var phase: Phase = .idle
    private(set) var progress: MultiLinkDownloader.Progress?
    private var downloader: MultiLinkDownloader?
    private var task: Task<Void, Never>?

    func refreshLinks() async {
        let found = await NetworkLinks.current()
        let names = Self.displayNames()
        let new = found.map { iface in
            Link(id: iface.name,
                 name: names[iface.name] ?? iface.name,
                 symbol: Self.symbol(for: iface.type),
                 interface: iface)
        }
        // New links start enabled; keep the user's choices for known ones.
        for link in new where !links.contains(link) { enabled.insert(link.id) }
        links = new
    }

    var activeLinks: [Link] { links.filter { enabled.contains($0.id) } }

    var canStart: Bool {
        phase != .downloading && !activeLinks.isEmpty && Self.parse(urlText) != nil
    }

    func start() {
        guard let url = Self.parse(urlText) else { return }
        let chosen = activeLinks
        let destination = Self.destination(for: url)
        phase = .downloading
        progress = nil
        let downloader = MultiLinkDownloader(links: chosen.map(\.interface)) { p in
            Task { @MainActor [weak self] in self?.progress = p }
        }
        self.downloader = downloader
        task = Task {
            do {
                try await downloader.download(url, to: destination)
                phase = .finished(destination)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                phase = .failed((error as? MultiLinkDownloader.Failure)?.description
                                ?? "The download failed. Check the link and try again.")
            }
        }
    }

    func cancel() {
        Task { await downloader?.cancel() }
    }

    func linkName(_ id: String) -> String {
        links.first { $0.id == id }?.name ?? id
    }

    // MARK: - Helpers

    private static func parse(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }

    private static func destination(for url: URL) -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let base = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? "download" : url.lastPathComponent
        var candidate = downloads.appendingPathComponent(base)
        var n = 2
        let stem = (base as NSString).deletingPathExtension
        let ext = (base as NSString).pathExtension
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = downloads.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    /// BSD name → the name shown in System Settings ("Wi-Fi", "iPhone USB").
    private static func displayNames() -> [String: String] {
        var result: [String: String] = [:]
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return result }
        for iface in all {
            if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
               let name = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                result[bsd] = name
            }
        }
        return result
    }

    private static func symbol(for type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: "wifi"
        case .wiredEthernet: "cable.connector"
        case .cellular: "iphone"
        default: "network"
        }
    }
}

/// The Speed Boost screen.
struct BoostView: View {
    @State private var boost = BoostController()
    let units: Settings.Units

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                intro
                linksCard
                downloadCard
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task {
            while !Task.isCancelled {
                await boost.refreshLinks()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Download faster with every connection")
                .font(.system(size: 20, weight: .semibold))
            Text("Connect more than one network (for example Wi-Fi and Ethernet, or Wi-Fi and your iPhone over USB). NetPeek splits a download into parts and fetches them over all of them at once.")
                .font(Theme.Typo.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Links

    private var linksCard: some View {
        Card(title: "Your connections", subtitle: "\(boost.activeLinks.count) in use") {
            if boost.links.isEmpty {
                Text("No internet connections found.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: Theme.Space.s) {
                    ForEach(boost.links) { link in
                        HStack(spacing: Theme.Space.m) {
                            Image(systemName: link.symbol)
                                .frame(width: 22)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(link.name).font(Theme.Typo.body)
                                Text(link.id).font(Theme.Typo.caption).foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Toggle("Use", isOn: Binding(
                                get: { boost.enabled.contains(link.id) },
                                set: { on in
                                    if on { boost.enabled.insert(link.id) } else { boost.enabled.remove(link.id) }
                                }))
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .disabled(boost.phase == .downloading)
                        }
                    }
                }
                if boost.links.count == 1 {
                    Label("Connect a second network to get the speed boost.", systemImage: "info.circle")
                        .font(Theme.Typo.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Download

    private var downloadCard: some View {
        Card(title: "Boosted download", subtitle: "Saved to Downloads") {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HStack {
                    TextField("Paste a download link (https://…)", text: $boost.urlText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { if boost.canStart { boost.start() } }
                        .disabled(boost.phase == .downloading)
                    if boost.phase == .downloading {
                        Button("Cancel") { boost.cancel() }
                    } else {
                        Button("Download") { boost.start() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!boost.canStart)
                    }
                }
                status
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if let p = boost.progress, boost.phase == .downloading || p.receivedBytes > 0 {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(alignment: .firstTextBaseline) {
                    Text(RateFormatting.rate(p.bytesPerSecond, units: units))
                        .font(Theme.Typo.metric)
                    Text("combined").font(Theme.Typo.label).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(RateFormatting.bytes(p.receivedBytes)) of \(RateFormatting.bytes(p.totalBytes))")
                        .font(Theme.Typo.label).monospacedDigit().foregroundStyle(.secondary)
                }
                ProgressView(value: p.fraction)
                ForEach(p.links) { link in
                    HStack {
                        Text(boost.linkName(link.id)).font(Theme.Typo.label)
                        if link.failed {
                            Text("stopped").font(Theme.Typo.caption).foregroundStyle(.orange)
                        }
                        Spacer()
                        Text(RateFormatting.rate(link.bytesPerSecond, units: units))
                            .font(Theme.Typo.label).monospacedDigit().foregroundStyle(.secondary)
                        Text(share(link, of: p))
                            .font(Theme.Typo.caption).monospacedDigit().foregroundStyle(.tertiary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
        }
        switch boost.phase {
        case .finished(let file):
            HStack {
                Label("Downloaded \(file.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
            .font(Theme.Typo.body)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.Typo.body)
                .foregroundStyle(.orange)
        default:
            EmptyView()
        }
    }

    private func share(_ link: MultiLinkDownloader.LinkProgress, of p: MultiLinkDownloader.Progress) -> String {
        guard p.receivedBytes > 0 else { return "" }
        return (Double(link.bytes) / Double(p.receivedBytes)).formatted(.percent.precision(.fractionLength(0)))
    }
}
