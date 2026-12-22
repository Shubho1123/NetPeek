import Foundation

/// One entry in the download queue or history.
public struct DownloadItem: Codable, Sendable, Identifiable, Equatable {
    public enum State: String, Codable, Sendable { case waiting, downloading, paused, failed, finished }

    public let id: UUID
    public let link: URL
    public private(set) var folder: URL
    public var name: String?
    /// The site it was clicked on, for downloads from NetPeek's browser.
    public var referrer: String?
    /// The page it was clicked on, to go back there if it fails.
    public var page: URL?
    public var state: State = .waiting
    public var error: String?
    public var file: URL?
    public var totalBytes: UInt64 = 0
    public var receivedBytes: UInt64 = 0
    /// Time spent and bytes moved while actually downloading (not paused).
    public var activeSeconds: Double = 0
    public var activeBytes: UInt64 = 0
    public var finishedAt: Date?

    public init(id: UUID = UUID(), link: URL, folder: URL, name: String? = nil) {
        self.id = id; self.link = link; self.folder = folder; self.name = name
    }

    /// Save somewhere else, unless part of the file is already on disk.
    public mutating func move(to folder: URL) {
        if receivedBytes == 0 { self.folder = folder }
    }

    public var title: String {
        if let name { return name }
        let last = link.lastPathComponent
        return last.isEmpty || last == "/" ? link.host ?? link.absoluteString : last
    }
    public var fraction: Double { totalBytes == 0 ? 0 : min(1, Double(receivedBytes) / Double(totalBytes)) }
    /// Average speed over the time it was downloading; nil if too short to say.
    public var averageBytesPerSecond: Double? {
        activeSeconds >= 1 && activeBytes > 0 ? Double(activeBytes) / activeSeconds : nil
    }
}

/// The queue and history, in the order added. One download runs at a time
/// (it already uses every connection); the first waiting one goes next.
public struct DownloadList: Codable, Sendable, Equatable {
    public private(set) var items: [DownloadItem] = []

    public init() {}

    public subscript(id: UUID) -> DownloadItem? {
        get { items.first { $0.id == id } }
        set {
            guard let i = items.firstIndex(where: { $0.id == id }) else { return }
            if let newValue { items[i] = newValue } else { items.remove(at: i) }
        }
    }

    public var current: DownloadItem? { items.first { $0.state == .downloading } }
    public var next: DownloadItem? { items.first { $0.state == .waiting } }
    public var waitingCount: Int { items.count { $0.state == .waiting } }
    /// Everything not finished, running one first.
    public var pending: [DownloadItem] {
        items.filter { $0.state == .downloading } + items.filter { $0.state != .downloading && $0.state != .finished }
    }
    /// Newest first.
    public var history: [DownloadItem] {
        items.filter { $0.state == .finished }.sorted { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) }
    }

    /// Queue a link. The same unfinished link isn't added twice: a stopped one
    /// goes back in line instead. Returns the entry's id.
    @discardableResult
    public mutating func add(_ link: URL, folder: URL) -> UUID {
        let key = PartialDownload.key(for: link)
        if let i = items.firstIndex(where: { $0.state != .finished && PartialDownload.key(for: $0.link) == key }) {
            if items[i].state != .downloading { items[i].state = .waiting; items[i].error = nil; items[i].move(to: folder) }
            return items[i].id
        }
        let item = DownloadItem(link: link, folder: folder)
        items.append(item)
        return item.id
    }

    public mutating func append(_ item: DownloadItem) { items.append(item) }

    /// Put a waiting download at the front of the line.
    public mutating func moveToFront(_ id: UUID) {
        guard let from = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: from)
        items.insert(item, at: items.firstIndex { $0.state == .waiting } ?? items.endIndex)
    }

    /// After a relaunch: what was running carries on, and unfinished files
    /// with no entry get one (waiting if they were being written just before).
    public mutating func restore(partials: [PartialDownload], savedWithin recent: (PartialDownload) -> Bool) {
        for i in items.indices where items[i].state == .downloading { items[i].state = .waiting }
        for partial in partials {
            if let i = items.firstIndex(where: { $0.state != .finished && PartialDownload.key(for: $0.link) == partial.id }) {
                items[i].receivedBytes = partial.receivedBytes
                items[i].totalBytes = partial.totalBytes
                items[i].name = partial.name
            } else {
                var item = DownloadItem(link: partial.link, folder: partial.file.deletingLastPathComponent(), name: partial.name)
                item.receivedBytes = partial.receivedBytes
                item.totalBytes = partial.totalBytes
                item.state = recent(partial) ? .waiting : .paused
                items.append(item)
            }
        }
    }

    /// Forget finished downloads (never the files themselves).
    public mutating func clearHistory(olderThan age: TimeInterval? = nil, now: Date = Date()) {
        items.removeAll { item in
            guard item.state == .finished else { return false }
            guard let age else { return true }
            return now.timeIntervalSince(item.finishedAt ?? now) > age
        }
    }
}
