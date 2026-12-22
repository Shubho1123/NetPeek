import Network
import NetPeekCore
import Observation
import SwiftUI
import SystemConfiguration
import WebKit

/// Speed Boost: finds the Mac's internet connections and works through the
/// download queue, one file at a time over all of them. Owns the history too.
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

    /// A download only the web page itself can make (built in the page, or
    /// the answer to a form), so the browser fetches it directly.
    struct PageDownload: Identifiable {
        let id = UUID()
        let name: String
        let progress: Progress
        let cancel: @MainActor () -> Void
    }

    /// How long finished downloads stay in the history.
    enum Retention: Int, CaseIterable, Identifiable {
        case forever = 0, day = 1, week = 7, month = 30
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .forever: "Until I clear it"
            case .day: "24 hours"
            case .week: "7 days"
            case .month: "30 days"
            }
        }
    }

    private(set) var links: [Link] = []
    /// Connections the user switched off; remembered between launches.
    private var disabled = Set(UserDefaults.standard.stringArray(forKey: "boostDisabledLinks") ?? [])
    var urlText = ""
    private(set) var list = DownloadList()
    /// Live numbers of the running download.
    private(set) var progress: MultiLinkDownloader.Progress?
    private(set) var pageDownloads: [PageDownload] = []
    /// A one-line problem to show (couldn't delete a file, …).
    var notice: String?
    /// Where new downloads are saved; remembered between launches.
    private(set) var folder = BoostController.savedFolder()
    var retention = Retention(rawValue: UserDefaults.standard.integer(forKey: "downloadHistoryDays")) ?? .forever {
        didSet {
            UserDefaults.standard.set(retention.rawValue, forKey: "downloadHistoryDays")
            expireHistory()
        }
    }

    private static let support = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("NetPeek", isDirectory: true)
    private let store = PartialStore(directory: support.appendingPathComponent("Downloads", isDirectory: true))
    private let listFile = support.appendingPathComponent("downloads.json")
    @ObservationIgnored private var running: (id: UUID, downloader: MultiLinkDownloader)?
    /// Sites whose links work only once, so the browser downloads from them.
    @ObservationIgnored private(set) var browserOnlyHosts: Set<String> = []
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var watcher: Task<Void, Never>?

    init() {
        if let data = try? Data(contentsOf: listFile) {
            if let saved = try? JSONDecoder().decode(DownloadList.self, from: data) {
                list = saved
            } else {
                // Unreadable (from a newer version, say): keep it, start clean.
                try? FileManager.default.moveItem(at: listFile, to: listFile.appendingPathExtension("old"))
            }
        }
        let store = store
        list.restore(partials: store.all()) { store.isRecent($0) }
        for item in list.pending where item.state == .failed && Self.isLimited(item) {
            Task { await limited(item.id) }
        }
        save()
        expireHistory()
        Task { [weak self] in
            while let self {
                self.expireHistory()
                try? await Task.sleep(for: .seconds(1800))
            }
        }
        advance()
    }

    var isBusy: Bool { list.current != nil || list.next != nil || !pageDownloads.isEmpty }

    // MARK: - Connections

    func refreshLinks() async {
        let found = await NetworkLinks.current()
        let names = Self.displayNames()
        links = found.map { iface in
            Link(id: iface.name, name: names[iface.name] ?? iface.name,
                 symbol: Self.symbol(for: iface.type), interface: iface)
        }
    }

    var activeLinks: [Link] { links.filter { !disabled.contains($0.id) } }
    func isEnabled(_ link: Link) -> Bool { !disabled.contains(link.id) }

    func setEnabled(_ link: Link, _ on: Bool) {
        if on { disabled.remove(link.id) } else { disabled.insert(link.id) }
        UserDefaults.standard.set(Array(disabled), forKey: "boostDisabledLinks")
    }

    func linkName(_ id: String) -> String { links.first { $0.id == id }?.name ?? id }

    // MARK: - Queue

    /// The links in the text field (several can be pasted at once).
    var typedLinks: [URL] {
        urlText.split(whereSeparator: \.isWhitespace).compactMap { Self.parse(String($0)) }
    }

    func addTyped() {
        let urls = typedLinks
        guard !urls.isEmpty else { return }
        for url in urls { add(url) }
        urlText = ""
    }

    /// Puts a link in the queue; it starts when its turn comes.
    func add(_ url: URL, name: String? = nil, referrer: String? = nil, page: URL? = nil) {
        let id = list.add(url, folder: folder)
        if list[id]?.name == nil { list[id]?.name = name }
        if let referrer { list[id]?.referrer = referrer; list[id]?.page = page }
        save()
        advance()
    }

    /// Stops a download, keeping what arrived.
    func pause(_ id: UUID) {
        list[id]?.state = .paused
        save()
        stopIfRunning(id)
    }

    func resume(_ id: UUID) {
        list[id]?.state = .waiting
        list[id]?.error = nil
        list[id]?.move(to: folder)
        save()
        advance()
    }

    /// Runs this one now; the one it replaces goes back in line.
    func startNow(_ id: UUID) {
        if let current = list.current, current.id != id {
            list[current.id]?.state = .waiting
            list.moveToFront(current.id)
            stopIfRunning(current.id)
        }
        list[id]?.state = .waiting
        list[id]?.error = nil
        list.moveToFront(id)
        save()
        advance()
    }

    /// Drops an unfinished download and the part already on disk.
    func remove(_ id: UUID) {
        guard let item = list[id] else { return }
        list[id] = nil
        save()
        // A running one is cleaned up once it has stopped writing.
        if running?.id == id { stopIfRunning(id) } else { store.discard(link: item.link) }
    }

    private func stopIfRunning(_ id: UUID) {
        guard let running, running.id == id else { return }
        Task { await running.downloader.cancel() }
    }

    /// Starts the next waiting download when nothing is running.
    private func advance() {
        guard running == nil, watcher == nil, list.next != nil else { return }
        watcher = Task {
            // Offline: keep the queue as it is and look again shortly.
            await refreshLinks()
            while activeLinks.isEmpty, list.next != nil {
                try? await Task.sleep(for: .seconds(3))
                await refreshLinks()
            }
            watcher = nil
            if let next = list.next { await run(next) }
        }
    }

    private func run(_ item: DownloadItem) async {
        guard running == nil else { return }
        let id = item.id
        let start = Date()
        let downloader = MultiLinkDownloader(
            links: activeLinks.map(\.interface),
            headers: Self.headers(for: item)
        ) { p in
            Task { @MainActor [weak self] in self?.update(id, base: item, start: start, p) }
        }
        running = (id, downloader)
        progress = nil
        list[id]?.state = .downloading
        save()

        // Keep the Mac awake and NetPeek at full speed until it's done.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Speed Boost download")
        do {
            let file = try await downloader.download(item.link, into: item.folder, resuming: store)
            Self.quarantine(file)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? UInt64
            settle(id, base: item, start: start)
            list[id]?.state = .finished
            list[id]?.file = file
            list[id]?.name = file.lastPathComponent
            list[id]?.finishedAt = Date()
            if let size { list[id]?.totalBytes = size; list[id]?.receivedBytes = size }
        } catch {
            settle(id, base: item, start: start)
            if list[id] == nil {
                store.discard(link: item.link)                  // removed meanwhile
            } else if list[id]?.state == .downloading {
                await refreshLinks()
                if links.isEmpty {
                    list[id]?.state = .waiting                  // offline: try again later
                } else if item.referrer != nil, let host = item.link.host, !DownloadLink.isGoogle(item.link), Self.refused(error) {
                    // It worked for the page but not again: a one-time link.
                    browserOnlyHosts.insert(host)
                    list[id]?.state = .failed
                    list[id]?.error = "This site gives each link out only once. Press Open in Browser and click download again; NetPeek will let the page download it directly."
                } else {
                    list[id]?.state = .failed
                    list[id]?.error = (error as? MultiLinkDownloader.Failure)?.description
                        ?? "The download was interrupted. Press Try again to continue."
                    if error as? MultiLinkDownloader.Failure == .driveLimit { await limited(id) }
                }
            }
        }
        ProcessInfo.processInfo.endActivity(activity)
        running = nil
        progress = nil
        save()
        expireHistory()
        advance()
    }

    static let signInMessage = "Google gives this busy file only to people who are signed in, which is why it works in your usual browser. Sign in to Google here once and it carries on by itself."

    private static func isLimited(_ item: DownloadItem) -> Bool {
        item.error == signInMessage || item.error == MultiLinkDownloader.Failure.driveLimit.description
    }

    /// Google refused a busy file: signing in is what helps, if they aren't.
    private func limited(_ id: UUID) async {
        let signedIn = await BrowserModel.signedInToGoogle()
        guard list[id]?.state == .failed else { return }
        list[id]?.error = signedIn ? MultiLinkDownloader.Failure.driveLimit.description : Self.signInMessage
        save()
        retryLater(id)
    }

    /// Carries on with files that were only waiting for a sign-in.
    func googlePageOpened() {
        guard list.pending.contains(where: { $0.state == .failed && $0.error == Self.signInMessage }) else { return }
        Task {
            guard await BrowserModel.signedInToGoogle() else { return }
            for item in list.pending where item.state == .failed && item.error == Self.signInMessage { resume(item.id) }
        }
    }

    /// Google lifts its limit by itself; look again in 10 minutes.
    private func retryLater(_ id: UUID) {
        let message = list[id]?.error
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard let self, self.list[id]?.state == .failed, self.list[id]?.error == message else { return }
            self.list[id]?.state = .waiting
            self.list[id]?.error = nil
            self.save()
            self.advance()
        }
    }

    private func update(_ id: UUID, base: DownloadItem, start: Date, _ p: MultiLinkDownloader.Progress) {
        guard running?.id == id, list[id] != nil else { return }
        progress = p
        if let name = p.name { list[id]?.name = name }
        list[id]?.totalBytes = p.totalBytes
        list[id]?.receivedBytes = p.receivedBytes
        list[id]?.activeBytes = base.activeBytes + p.links.reduce(0) { $0 + $1.bytes }
        list[id]?.activeSeconds = base.activeSeconds + Date().timeIntervalSince(start)
        if Date().timeIntervalSince(lastSave) > 5 { save() }
    }

    /// Final time spent, for "took …".
    private func settle(_ id: UUID, base: DownloadItem, start: Date) {
        list[id]?.activeSeconds = base.activeSeconds + Date().timeIntervalSince(start)
        if let p = progress { list[id]?.activeBytes = base.activeBytes + p.links.reduce(0) { $0 + $1.bytes } }
    }

    // MARK: - Downloads the browser makes itself

    func pageDownloadBegan(name: String, progress: Progress, cancel: @escaping @MainActor () -> Void) -> UUID {
        let download = PageDownload(name: name, progress: progress, cancel: cancel)
        pageDownloads.append(download)
        return download.id
    }

    /// `file` is nil when it failed or was cancelled.
    func pageDownloadEnded(_ id: UUID, link: URL, file: URL?, started: Date) {
        pageDownloads.removeAll { $0.id == id }
        guard let file else { return }
        Self.quarantine(file)
        var item = DownloadItem(link: link, folder: file.deletingLastPathComponent(), name: file.lastPathComponent)
        item.state = .finished
        item.file = file
        item.finishedAt = Date()
        item.activeSeconds = Date().timeIntervalSince(started)
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? UInt64 ?? 0
        item.totalBytes = size
        item.receivedBytes = size
        item.activeBytes = size
        list.append(item)
        save()
    }

    // MARK: - History

    func open(_ item: DownloadItem) {
        if let file = item.file, !NSWorkspace.shared.open(file) { notice = "“\(item.title)” couldn't be opened." }
    }

    func showInFolder(_ item: DownloadItem) {
        if let file = item.file { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    /// Moves the downloaded file to the Trash and drops it from the history.
    func deleteFile(_ item: DownloadItem) {
        guard let file = item.file else { return }
        do {
            try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            forget(item)
        } catch {
            notice = "“\(item.title)” couldn't be moved to the Trash. \(error.localizedDescription)"
        }
    }

    /// Removes the entry only; the file stays.
    func forget(_ item: DownloadItem) {
        list[item.id] = nil
        save()
    }

    func clearHistory() {
        list.clearHistory()
        save()
    }

    private func expireHistory() {
        guard retention != .forever else { return }
        let before = list
        list.clearHistory(olderThan: Double(retention.rawValue) * 86_400)
        if list != before { save() }
    }

    private func save() {
        lastSave = Date()
        try? FileManager.default.createDirectory(at: Self.support, withIntermediateDirectories: true)
        try? JSONEncoder().encode(list).write(to: listFile, options: .atomic)
    }

    // MARK: - Download location

    private static let folderKey = "boostDownloadFolder"
    static let defaultFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

    private static func savedFolder() -> URL {
        UserDefaults.standard.string(forKey: folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultFolder
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        panel.message = "Choose where Speed Boost saves downloads"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        UserDefaults.standard.set(url.path, forKey: Self.folderKey)
    }

    func resetFolder() {
        folder = Self.defaultFolder
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
    }

    // MARK: - Helpers

    /// Requests look like the browser's own, so sites the user signed in to
    /// there hand over the file. Each cookie goes only to its own site.
    private static func headers(for item: DownloadItem) -> @Sendable (URL) async -> [String: String] {
        let referrer = item.referrer
        let browserUsed = UserDefaults.standard.bool(forKey: BrowserModel.usedKey)
        return { url in
            var headers: [String: String] = [:]
            if browserUsed, let cookies = await BrowserModel.cookieHeader(for: url) { headers["Cookie"] = cookies }
            if referrer != nil || headers["Cookie"] != nil { headers["User-Agent"] = await BrowserModel.userAgent }
            if let referrer, !referrer.isEmpty, !(referrer.hasPrefix("https:") && url.scheme == "http") {
                headers["Referer"] = referrer
            }
            return headers
        }
    }

    /// Marks a file as coming from the internet, so macOS checks apps in it
    /// before they first run, as with any browser.
    private static func quarantine(_ file: URL) {
        var file = file
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "NetPeek",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        try? file.setResourceValues(values)
    }

    private static func refused(_ error: Error) -> Bool {
        switch error as? MultiLinkDownloader.Failure {
        case .badResponse(let code): (400..<500).contains(code)
        case .webPage, .driveNotAccessible: true
        default: false
        }
    }

    private static func parse(_ text: String) -> URL? {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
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
