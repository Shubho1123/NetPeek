import Foundation
import Network
import os

/// Downloads one file over several network links at once (Wi-Fi + Ethernet +
/// iPhone USB, …) so a single download can use their combined speed.
///
/// How: the file is split into chunks fetched with HTTP `Range` requests.
/// Each link runs several workers that take the next unclaimed chunk, so a
/// faster link naturally does more of the work and the link stays busy while
/// any one request waits for the server to answer (Google Drive takes over
/// half a second each time). When no chunks are left, an idle worker takes
/// over half of the largest one still in flight, so a slow link can't hold up
/// the end. Every connection is pinned to its link with
/// `NWParameters.requiredInterface`. What a failed request didn't deliver goes
/// back in the queue for any link, and a link that drops keeps being retried.
/// Servers without range support fall back to a single ordinary download.
public actor MultiLinkDownloader {

    public struct LinkProgress: Sendable, Identifiable, Equatable {
        public let id: String            // interface name, e.g. "en0"
        public var bytes: UInt64 = 0
        public var bytesPerSecond: Double = 0
        /// Not delivering right now; still being retried.
        public var failed = false
    }

    public struct Progress: Sendable, Equatable {
        public var totalBytes: UInt64
        public var receivedBytes: UInt64
        public var links: [LinkProgress]
        /// The file's name, once the server has told us.
        public var name: String?
        /// Estimated from the recent average speed; nil until it's meaningful.
        public var secondsRemaining: Double?
        public var fraction: Double { totalBytes == 0 ? 0 : Double(receivedBytes) / Double(totalBytes) }
        public var bytesPerSecond: Double { links.reduce(0) { $0 + $1.bytesPerSecond } }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noLinks
        case unsupportedURL
        case badResponse(Int)
        case allLinksFailed
        case cancelled
        case driveNotAccessible
        /// Google hands out each file only so often; it lifts by itself.
        case driveLimit
        /// The link shows a page (with a download button, say), not a file.
        case webPage
        case cannotWrite
        case notEnoughSpace(needed: UInt64, free: UInt64)

        public var description: String {
            switch self {
            case .noLinks: "No network connections are available."
            case .unsupportedURL: "Only http and https links can be downloaded."
            case .badResponse(let code): "The server answered with error \(code).\([401, 403, 404, 410].contains(code) ? " The link may have expired or need you to sign in: open the site in NetPeek's Browser and click download there." : "")"
            case .allLinksFailed: "The download failed on every connection."
            case .cancelled: "The download was cancelled."
            case .webPage: "This link opens a web page, not a file. Open it in the Browser and click download there."
            case .driveNotAccessible: "Google Drive didn't give NetPeek the file. Either sign in to Drive in NetPeek's Browser and download it there, or set sharing to “Anyone with the link” and copy the link of the file itself (not a folder or a Google Doc). If it's already shared, Drive may be limiting downloads; try again later."
            case .driveLimit: "Google Drive is limiting this file right now because it was downloaded too much. NetPeek keeps what it has and tries again every 10 minutes. It can take up to 24 hours; to skip the wait, make a copy in your own Drive and download that."
            case .cannotWrite: "Can't save to the chosen folder. It may be full or disconnected; pick another download location."
            case .notEnoughSpace(let needed, let free):
                "Not enough space: this file is \(needed.formatted(.byteCount(style: .file))), but the chosen drive has only \(free.formatted(.byteCount(style: .file))) free. Press Change to pick another folder, then Try again."
            }
        }
    }

    public static let chunkSize: UInt64 = 8 * 1024 * 1024
    static let connectionsPerLink = 4
    private static let log = Logger(subsystem: "com.netpeek.NetPeek", category: "download")
    /// Smallest in-flight remainder worth splitting with an idle worker.
    private static let minSplit: UInt64 = 1024 * 1024

    private var links: [NWInterface]
    private var progress: Progress
    private var queue: [ClosedRange<UInt64>] = []
    /// What each worker still has to fetch.
    private var active: [Int: ClosedRange<UInt64>] = [:]
    private var linkFailures: [Int]
    private var lastArrival = Date()
    /// The server last answered a piece with a web page instead.
    private var gotPage = false
    private var onGoogle = false
    private let giveUpAfter: TimeInterval
    private let headers: @Sendable (URL) async -> [String: String]
    private var cancelled = false
    private var transfer: Task<Void, Error>?
    private var saveCheckpoint: (() -> Void)?
    private let onProgress: @Sendable (Progress) -> Void

    /// `giveUpAfter`: seconds without a single byte on any link before the
    /// download fails.
    public init(links: [NWInterface], giveUpAfter: TimeInterval = 60,
                headers: @escaping @Sendable (URL) async -> [String: String] = { _ in [:] },
                onProgress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.links = links
        self.giveUpAfter = giveUpAfter
        self.headers = headers
        self.linkFailures = links.map { _ in 0 }
        self.onProgress = onProgress
        self.progress = Progress(totalBytes: 0, receivedBytes: 0,
                                 links: links.map { LinkProgress(id: $0.name) })
    }

    public func cancel() {
        cancelled = true
        transfer?.cancel()
    }

    /// Downloads `url` into `folder`, named by the server, and returns the
    /// new file. Never overwrites. If this file was partly downloaded before,
    /// only the missing bytes are fetched (and it finishes where it began).
    /// A stopped download stays on disk as "name.netpeekdownload" to resume;
    /// servers that can't resume leave nothing behind.
    public func download(_ url: URL, into folder: URL, resuming store: PartialStore) async throws -> URL {
        let probe = try await probe(url)
        if cancelled { throw Failure.cancelled }
        let id = PartialDownload.key(for: url)
        let resumable = probe.acceptsRanges && (probe.length ?? 0) > 0
        let old = store.load(id)
        let name = DownloadLink.fileName(contentDisposition: probe.contentDisposition, url: probe.finalURL)
        progress.name = name
        let partial: PartialDownload
        if resumable, let old, old.matches(length: probe.length, validator: probe.validator) {
            partial = old
        } else if resumable, probe.validator != nil,
                  let same = store.all().first(where: { $0.name == name && $0.matches(length: probe.length, validator: probe.validator) }) {
            // Same file through a different link (many sites make a new,
            // expiring link for every click): carry on with it.
            partial = PartialDownload(id: id, link: url, name: name, file: same.file, totalBytes: same.totalBytes,
                                      validator: same.validator, missing: same.missing)
            try? store.save(partial)
            store.forget(same.id)
        } else {
            let length = probe.length ?? 0
            partial = PartialDownload(
                id: id, link: url, name: name,
                file: DownloadLink.freeDestination(for: "\(name).\(PartialStore.suffix)", in: folder),
                totalBytes: length, validator: probe.validator,
                missing: length > 0 ? [[0, length - 1]] : [])
            try Self.create(partial.file, size: resumable ? length : 0)
            // The server's file changed, so the old bytes are no use.
            if let old { try? FileManager.default.removeItem(at: old.file) }
            if resumable { try? store.save(partial) }
        }
        do {
            try await fetch(probe, to: partial.file, missing: partial.missing) { [partial] missing in
                var now = partial
                now.missing = missing
                try? store.save(now)
            }
        } catch {
            if !resumable { try? FileManager.default.removeItem(at: partial.file) }
            throw error
        }
        let destination = DownloadLink.freeDestination(for: partial.name, in: partial.file.deletingLastPathComponent())
        do { try FileManager.default.moveItem(at: partial.file, to: destination) }
        catch { throw Failure.cannotWrite }
        store.forget(id)
        return destination
    }

    /// Downloads `url` to `destination`. Returns the final progress.
    @discardableResult
    public func download(_ url: URL, to destination: URL) async throws -> Progress {
        let probe = try await probe(url)
        let length = probe.acceptsRanges ? probe.length ?? 0 : 0
        try Self.create(destination, size: length)
        return try await fetch(probe, to: destination, missing: length > 0 ? [[0, length - 1]] : []) { _ in }
    }

    /// Size, range support and file name (follows redirects), on the first
    /// link that works.
    private func probe(_ pasted: URL) async throws -> HTTPRangeClient.Probe {
        let direct = DownloadLink.direct(pasted)
        // Google sometimes refuses a file once and gives it a moment later.
        if DownloadLink.isGoogle(direct) {
            // A link from a signed-in Drive page carries a pass ("at"): use it first.
            let hasPass = URLComponents(url: pasted, resolvingAgainstBaseURL: true)?.queryItems?.contains { $0.name == "at" } == true
            for address in hasPass ? [pasted, direct] : [direct, pasted] {
                do { return try await probe(address: address) }
                catch let failure as Failure where !cancelled && [.driveNotAccessible, .driveLimit].contains(failure) { try await Task.sleep(for: .seconds(1)) }
            }
        }
        return try await probe(address: direct)
    }

    private func probe(address url: URL, confirming: Bool = false) async throws -> HTTPRangeClient.Probe {
        guard !links.isEmpty else { throw Failure.noLinks }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw Failure.unsupportedURL
        }

        let isGoogle = DownloadLink.isGoogle(url)
        do {
            var attempt = 0
            var found: HTTPRangeClient.Probe?
            while found == nil {
                do {
                    found = try await HTTPRangeClient.probe(url, via: links[attempt % links.count], headers: self.headers)
                } catch let error as Failure {
                    throw error                        // the server said no
                } catch {
                    attempt += 1
                    if cancelled || attempt >= max(3, links.count * 2) { throw error }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            guard let probe = found else { throw Failure.allLinksFailed }
            // Google answers with a web page (sign-in, preview, quota) when it
            // won't hand over the file. Don't save that page as the file.
            if isGoogle, probe.contentDisposition == nil,
               probe.contentType?.lowercased().hasPrefix("text/html") == true {
                let page = await HTTPRangeClient.page(probe.finalURL, via: links[0], headers: headers)
                // "Can't scan this file for viruses. Download anyway": press it.
                if !confirming, let onward = DownloadLink.confirmation(in: page) {
                    return try await self.probe(address: onward, confirming: true)
                }
                Self.log.notice("Google answered with a page: \(DownloadLink.pageTitle(page), privacy: .public) (\(probe.finalURL.host ?? "", privacy: .public))")
                throw page.localizedCaseInsensitiveContains("quota") ? Failure.driveLimit : .driveNotAccessible
            }
            if probe.contentDisposition == nil,
               probe.contentType?.lowercased().hasPrefix("text/html") == true,
               !["html", "htm"].contains(probe.finalURL.pathExtension.lowercased()) {
                throw Failure.webPage
            }
            return probe
        } catch Failure.badResponse(let code) where isGoogle && [401, 403, 404].contains(code) {
            Self.log.notice("Google answered \(code) (confirming: \(confirming))")
            throw Failure.driveNotAccessible
        }
    }

    /// A new file at its full size (so a full disk fails now, not at 90%).
    static func create(_ file: URL, size: UInt64) throws {
        let free = (try? file.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(UInt64.init)
        if let free, size > free { throw Failure.notEnoughSpace(needed: size, free: free) }
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: file) else { throw Failure.cannotWrite }
        defer { try? handle.close() }
        do { try handle.truncate(atOffset: size) } catch {
            try? FileManager.default.removeItem(at: file)
            throw Failure.cannotWrite
        }
    }

    /// `checkpoint` is told, every few seconds and at the end, which bytes are
    /// still missing — only after everything else is safely on disk.
    @discardableResult
    private func fetch(
        _ probe: HTTPRangeClient.Probe, to destination: URL, missing: [[UInt64]],
        checkpoint: @escaping @Sendable ([[UInt64]]) -> Void
    ) async throws -> Progress {
        guard let handle = try? FileHandle(forWritingTo: destination) else { throw Failure.cannotWrite }
        defer { try? handle.close() }
        if cancelled { throw Failure.cancelled }

        let ranged = probe.acceptsRanges && (probe.length ?? 0) > 0
        progress.totalBytes = probe.length ?? 0
        if ranged {
            // Every piece costs a new connection, which starts slowly, so big
            // files use bigger pieces. (Not huge: writing far ahead in a file
            // is slow on external drives.)
            let workers = UInt64(links.count * Self.connectionsPerLink)
            // Google counts requests against a file's limit, so ask it less often.
            let most = Self.chunkSize * (DownloadLink.isGoogle(probe.finalURL) ? 32 : 8)
            let piece = min(max(progress.totalBytes / (workers * 2), Self.chunkSize), most)
            queue = missing.flatMap { range in
                stride(from: range[0], through: range[1], by: Int(piece)).map {
                    $0...min($0 + piece - 1, range[1])
                }
            }
            progress.receivedBytes = progress.totalBytes - queue.reduce(0) { $0 + UInt64($1.count) }
            saveCheckpoint = { [unowned self] in
                let ranges = (self.queue + self.active.values).sorted { $0.lowerBound < $1.lowerBound }
                guard (try? handle.synchronize()) != nil else { return }
                checkpoint(ranges.map { [$0.lowerBound, $0.upperBound] })
            }
        }
        defer {
            saveCheckpoint?()
            saveCheckpoint = nil
        }
        lastArrival = Date()
        gotPage = false
        onGoogle = DownloadLink.isGoogle(probe.finalURL)
        onProgress(progress)
        let task = Task {
            if ranged { try await self.fetchRanges(probe.finalURL, into: handle) }
            else { try await self.fetchWhole(probe.finalURL, into: handle) }
        }
        transfer = task
        let result = await task.result
        if cancelled { throw Failure.cancelled }
        try result.get()
        for i in progress.links.indices { progress.links[i].bytesPerSecond = 0 }
        progress.secondsRemaining = nil
        onProgress(progress)
        guard !ranged || progress.receivedBytes == progress.totalBytes else { throw Failure.allLinksFailed }
        return progress
    }

    /// No range support: one plain download on the first link.
    private func fetchWhole(_ url: URL, into handle: FileHandle) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await self.monitor() }
            let link = links[0]
            group.addTask {
                try await HTTPRangeClient.fetch(url, range: nil, via: link, headers: self.headers) { data in
                    try await self.append(data, to: handle)
                    return true
                }
                return true
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func append(_ data: Data, to handle: FileHandle) throws {
        try Self.write(data, at: progress.receivedBytes, to: handle)
        record(link: 0, bytes: UInt64(data.count))
    }

    private func fetchRanges(_ url: URL, into handle: FileHandle) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await self.monitor() }
            // One worker per link first, then the second round, … so every
            // link gets a share even of a small file.
            let workers = links.count * Self.connectionsPerLink
            for id in 0..<workers {
                let link = id % links.count
                group.addTask { try await self.worker(id, link: link, url: url, handle: handle); return true }
            }
            var running = workers
            while running > 0, try await group.next() != nil { running -= 1 }
            group.cancelAll()                      // stops the monitor
        }
    }

    // MARK: - Workers

    private func worker(_ id: Int, link: Int, url: URL, handle: FileHandle) async throws {
        while true {
            try Task.checkCancellation()
            guard let range = claim(id, link: link) else {
                if queue.isEmpty && active.isEmpty { return }
                // Others are still finishing; their work may come back.
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            var gotPageHere = false
            do {
                try await HTTPRangeClient.fetch(url, range: range, via: links[link], headers: self.headers) { data in
                    try await self.accept(data, worker: id, link: link, handle: handle)
                }
            } catch let failure as Failure {
                throw failure                      // can't write: no point retrying
            } catch HTTPRangeClient.ClientError.webPage {
                try Task.checkCancellation()
                gotPage = true
                gotPageHere = true
            } catch {
                try Task.checkCancellation()
            }
            guard let rest = active.removeValue(forKey: id) else { continue }   // all delivered
            queue.insert(rest, at: 0)
            linkFailures[link] += 1
            if linkFailures[link] >= 3 { progress.links[link].failed = true }
            try await Task.sleep(for: .milliseconds(gotPageHere ? 8000 : min(5000, 300 * linkFailures[link])))
            await refresh(link)
        }
    }

    /// The next chunk, or half of the biggest one still in flight.
    private func claim(_ id: Int, link: Int) -> ClosedRange<UInt64>? {
        if !queue.isEmpty {
            let range = queue.removeFirst()
            active[id] = range
            return range
        }
        guard !progress.links[link].failed,
              let (victim, range) = active.max(by: { $0.value.count < $1.value.count }),
              UInt64(range.count) >= 2 * Self.minSplit else { return nil }
        let middle = range.lowerBound + UInt64(range.count) / 2
        active[victim] = range.lowerBound...(middle - 1)
        active[id] = middle...range.upperBound
        return active[id]
    }

    /// Store arriving bytes. Returns false once this worker's range is done
    /// (which can be early, if another worker took over the second half).
    private func accept(_ data: Data, worker id: Int, link: Int, handle: FileHandle) throws -> Bool {
        guard let range = active[id] else { return false }
        let piece = data.prefix(range.count)
        try Self.write(piece, at: range.lowerBound, to: handle)
        record(link: link, bytes: UInt64(piece.count))
        linkFailures[link] = 0
        gotPage = false
        progress.links[link].failed = false
        let next = range.lowerBound + UInt64(piece.count)
        active[id] = next > range.upperBound ? nil : next...range.upperBound
        return active[id] != nil
    }

    private static func write(_ data: Data, at offset: UInt64, to handle: FileHandle) throws {
        do {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
        } catch {
            throw Failure.cannotWrite
        }
    }

    /// A replugged phone or rejoined Wi-Fi is a new interface object with the
    /// same name; pick it up so the link can carry on.
    private func refresh(_ link: Int) async {
        let name = links[link].name
        if let fresh = await NetworkLinks.current().first(where: { $0.name == name }) { links[link] = fresh }
    }

    private func record(link: Int, bytes: UInt64) {
        progress.links[link].bytes += bytes
        progress.receivedBytes += bytes
        lastArrival = Date()
    }

    /// Publishes progress twice a second and gives up when nothing arrives.
    private func monitor() async throws -> Bool {
        var last = (date: Date(), bytes: progress.links.map(\.bytes))
        var lastSave = Date()
        var elapsed = 0.0, average = 0.0
        while true {
            try await Task.sleep(for: .milliseconds(500))
            let now = Date()
            let dt = now.timeIntervalSince(last.date)
            for i in progress.links.indices {
                let delta = Double(progress.links[i].bytes - last.bytes[i])
                // Light smoothing so the numbers don't flicker.
                progress.links[i].bytesPerSecond = 0.7 * progress.links[i].bytesPerSecond + 0.3 * delta / dt
            }
            // For the time left: a plain average at first, then one over
            // roughly the last 15 s, so it's steady but follows real changes.
            let arrived = zip(progress.links, last.bytes).reduce(0.0) { $0 + Double($1.0.bytes - $1.1) }
            elapsed += dt
            average += (arrived / dt - average) * max(dt / 15, dt / elapsed)
            progress.secondsRemaining = elapsed >= 2 && average > 0 && progress.totalBytes > 0
                ? Double(progress.totalBytes - min(progress.receivedBytes, progress.totalBytes)) / average : nil
            last = (now, progress.links.map(\.bytes))
            onProgress(progress)
            if now.timeIntervalSince(lastSave) >= 5 { saveCheckpoint?(); lastSave = now }
            // A clear "no" from Google: don't keep asking.
            if gotPage, onGoogle, now.timeIntervalSince(lastArrival) > min(20, giveUpAfter) { throw Failure.driveLimit }
            if now.timeIntervalSince(lastArrival) > giveUpAfter { throw Failure.allLinksFailed }
        }
    }
}

/// Network links that can reach the internet right now (Wi-Fi, Ethernet,
/// cellular/iPhone USB, …), excluding loopback and VPN tunnels.
public enum NetworkLinks {
    public static func current(timeout: Duration = .seconds(2)) async -> [NWInterface] {
        await withCheckedContinuation { cont in
            let monitor = NWPathMonitor()
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                var seen = Set<String>()
                // The path can list one interface more than once; keep one each.
                let usable = path.status == .satisfied
                    ? path.availableInterfaces.filter {
                        [.wifi, .wiredEthernet, .cellular].contains($0.type) && seen.insert($0.name).inserted
                    }
                    : []
                cont.resume(returning: usable)
            }
            monitor.start(queue: .global(qos: .userInitiated))
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() { monitor.cancel(); cont.resume(returning: []) }
            }
        }
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
