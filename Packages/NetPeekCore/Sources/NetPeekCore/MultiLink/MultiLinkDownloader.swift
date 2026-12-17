import Foundation
import Network

/// Downloads one file over several network links at once (Wi-Fi + Ethernet +
/// iPhone USB, …) so a single download can use their combined speed.
///
/// How: the file is split into chunks fetched with HTTP `Range` requests.
/// Each link runs one worker that takes the next unclaimed chunk, so a faster
/// link naturally does more of the work. Every worker's connection is pinned
/// to its link with `NWParameters.requiredInterface`. A chunk that fails on
/// one link goes back in the queue for any link. Servers without range
/// support fall back to a single ordinary download.
public actor MultiLinkDownloader {

    public struct LinkProgress: Sendable, Identifiable, Equatable {
        public let id: String            // interface name, e.g. "en0"
        public var bytes: UInt64 = 0
        public var bytesPerSecond: Double = 0
        public var failed = false
    }

    public struct Progress: Sendable, Equatable {
        public var totalBytes: UInt64
        public var receivedBytes: UInt64
        public var links: [LinkProgress]
        public var fraction: Double { totalBytes == 0 ? 0 : Double(receivedBytes) / Double(totalBytes) }
        public var bytesPerSecond: Double { links.reduce(0) { $0 + $1.bytesPerSecond } }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noLinks
        case unsupportedURL
        case badResponse(Int)
        case allLinksFailed
        case cancelled

        public var description: String {
            switch self {
            case .noLinks: "No network connections are available."
            case .unsupportedURL: "Only http and https links can be downloaded."
            case .badResponse(let code): "The server answered with error \(code)."
            case .allLinksFailed: "The download failed on every connection."
            case .cancelled: "The download was cancelled."
            }
        }
    }

    public static let chunkSize: UInt64 = 4 * 1024 * 1024

    private let links: [NWInterface]
    private var progress: Progress
    private var queue: [ClosedRange<UInt64>] = []
    private var cancelled = false
    private let onProgress: @Sendable (Progress) -> Void

    public init(links: [NWInterface], onProgress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.links = links
        self.onProgress = onProgress
        self.progress = Progress(totalBytes: 0, receivedBytes: 0,
                                 links: links.map { LinkProgress(id: $0.name) })
    }

    public func cancel() { cancelled = true }

    /// Downloads `url` to `destination`. Returns the final progress.
    @discardableResult
    public func download(_ url: URL, to destination: URL) async throws -> Progress {
        guard !links.isEmpty else { throw Failure.noLinks }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw Failure.unsupportedURL
        }

        // Probe on the first link: size and range support (follows redirects).
        let probe = try await HTTPRangeClient.probe(url, via: links[0])
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        guard let size = probe.length, probe.acceptsRanges, size > 0 else {
            // No range support: one plain download on the first link.
            progress.totalBytes = probe.length ?? 0
            let writer = ChunkWriter(handle: handle)
            try await HTTPRangeClient.fetch(probe.finalURL, range: nil, via: links[0]) { offset, data in
                await writer.write(data, at: offset)
                await self.record(link: 0, bytes: UInt64(data.count))
            }
            return progress
        }

        try handle.truncate(atOffset: size)
        progress.totalBytes = size
        queue = stride(from: UInt64(0), to: size, by: Int(Self.chunkSize)).map {
            $0...min($0 + Self.chunkSize, size) - 1
        }
        let writer = ChunkWriter(handle: handle)
        let started = Date()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in links.indices {
                group.addTask { try await self.worker(index, url: probe.finalURL, writer: writer) }
            }
            group.addTask { await self.rateTicker(started: started) }
            try await group.next()                 // first worker to finish…
            while let _ = try await group.next() {} // …then the rest
        }

        if cancelled { throw Failure.cancelled }
        guard progress.receivedBytes == size else { throw Failure.allLinksFailed }
        return progress
    }

    // MARK: - Workers

    private func worker(_ index: Int, url: URL, writer: ChunkWriter) async throws {
        var failures = 0
        while !cancelled, let range = takeChunk() {
            do {
                try await HTTPRangeClient.fetch(url, range: range, via: links[index]) { offset, data in
                    await writer.write(data, at: offset)
                    await self.record(link: index, bytes: UInt64(data.count))
                }
                failures = 0
            } catch {
                // Give the chunk back for any link to re-fetch whole, and
                // un-count the part of it that already arrived here.
                let partial = await writer.takePartial(for: range)
                subtract(partial, link: index)
                queue.insert(range, at: 0)
                failures += 1
                if failures >= 3 {
                    progress.links[index].failed = true
                    publish()
                    // If every link has failed, stop; else let others finish.
                    if progress.links.allSatisfy(\.failed) { throw Failure.allLinksFailed }
                    return
                }
                try? await Task.sleep(for: .milliseconds(300 * failures))
            }
        }
    }

    private func takeChunk() -> ClosedRange<UInt64>? {
        queue.isEmpty ? nil : queue.removeFirst()
    }

    private func record(link: Int, bytes: UInt64) {
        progress.links[link].bytes += bytes
        progress.receivedBytes += bytes
        publish()
    }

    private func subtract(_ bytes: UInt64, link: Int) {
        progress.links[link].bytes -= min(bytes, progress.links[link].bytes)
        progress.receivedBytes -= min(bytes, progress.receivedBytes)
        publish()
    }

    private var lastSample: (date: Date, bytes: [UInt64])?

    private func rateTicker(started: Date) async {
        while !cancelled, progress.receivedBytes < progress.totalBytes,
              !progress.links.allSatisfy(\.failed) {
            let now = Date()
            let current = progress.links.map(\.bytes)
            if let last = lastSample {
                let dt = now.timeIntervalSince(last.date)
                if dt > 0 {
                    for i in progress.links.indices {
                        let delta = Double(current[i] &- min(last.bytes[i], current[i]))
                        // Light smoothing so the numbers don't flicker.
                        progress.links[i].bytesPerSecond = 0.5 * progress.links[i].bytesPerSecond + 0.5 * delta / dt
                    }
                }
            }
            lastSample = (now, current)
            publish()
            try? await Task.sleep(for: .milliseconds(500))
        }
        for i in progress.links.indices { progress.links[i].bytesPerSecond = 0 }
        publish()
    }

    private func publish() { onProgress(progress) }
}

/// Serializes positioned writes into the destination file and remembers how
/// much of each chunk has been written (for retries).
actor ChunkWriter {
    private let handle: FileHandle
    private var written: [UInt64: UInt64] = [:]   // chunk start → bytes

    init(handle: FileHandle) { self.handle = handle }

    func write(_ data: Data, at offset: UInt64) {
        try? handle.seek(toOffset: offset)
        handle.write(data)
        let chunk = offset - offset % MultiLinkDownloader.chunkSize
        written[chunk, default: 0] += UInt64(data.count)
    }

    func takePartial(for range: ClosedRange<UInt64>) -> UInt64 {
        written.removeValue(forKey: range.lowerBound) ?? 0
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
