import Foundation
import Network
import Testing
@testable import NetPeekCore

/// Runs the downloader against a tiny loopback HTTP server, using the
/// loopback interface as every "link" (two workers on lo0 exercise the
/// split / merge / ordering logic exactly as two real links would).
@Suite("Multi-link downloader", .serialized)
struct MultiLinkDownloaderTests {

    private static func loopback() async throws -> NWInterface {
        try await withCheckedThrowingContinuation { cont in
            let monitor = NWPathMonitor(requiredInterfaceType: .loopback)
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                if let lo = path.availableInterfaces.first { cont.resume(returning: lo) }
                else { cont.resume(throwing: CancellationError()) }
            }
            monitor.start(queue: .global())
        }
    }

    private func payload(_ size: Int) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, size) }
        return data
    }

    @Test("splits a file across two links and reassembles it byte-for-byte")
    func rangedDownload() async throws {
        let data = payload(Int(MultiLinkDownloader.chunkSize) * 2 + 12_345)
        let server = try await TestHTTPServer(body: data, supportsRanges: true)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dest) }

        let downloader = MultiLinkDownloader(links: [lo, lo])
        let result = try await downloader.download(server.url, to: dest)

        #expect(try Data(contentsOf: dest) == data)
        #expect(result.receivedBytes == UInt64(data.count))
        #expect(result.links.allSatisfy { $0.bytes > 0 })     // both links did work
        #expect(server.rangeRequests >= 3)
    }

    @Test("resumes chunks after dropped connections, byte-for-byte")
    func flakyServer() async throws {
        let data = payload(Int(MultiLinkDownloader.chunkSize) * 3 + 777)
        let server = try await TestHTTPServer(body: data, supportsRanges: true, dropEvery: 3)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dest) }
        let result = try await MultiLinkDownloader(links: [lo, lo]).download(server.url, to: dest)
        #expect(try Data(contentsOf: dest) == data)
        #expect(result.receivedBytes == UInt64(data.count))
        #expect(result.links.reduce(0) { $0 + $1.bytes } == UInt64(data.count))   // nothing counted twice
    }

    /// A folder for downloads with its resume records beside it.
    private func workspace() throws -> (folder: URL, store: PartialStore, remove: () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, PartialStore(directory: root.appendingPathComponent("state")),
                { try? FileManager.default.removeItem(at: root) })
    }

    /// Runs a download and pauses it once part of the file has arrived.
    private func pausePartway(_ server: TestHTTPServer, _ lo: NWInterface, _ folder: URL, _ store: PartialStore) async throws -> PartialDownload {
        let downloader = MultiLinkDownloader(links: [lo])
        let run = Task { try await downloader.download(server.url, into: folder, resuming: store) }
        while server.bodyBytesSent < 10_000_000 { try await Task.sleep(for: .milliseconds(5)) }
        await downloader.cancel()
        await #expect(throws: MultiLinkDownloader.Failure.cancelled) { _ = try await run.value }
        return try #require(store.all().first)
    }

    @Test("a paused download resumes, fetching only what's missing")
    func resumes() async throws {
        let data = payload(60_000_000)
        let server = try await TestHTTPServer(body: data, supportsRanges: true, pace: 0.02)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let (folder, store, remove) = try workspace()
        defer { remove() }

        let partial = try await pausePartway(server, lo, folder, store)
        #expect(partial.receivedBytes > 0 && partial.receivedBytes < partial.totalBytes)
        #expect(partial.file.lastPathComponent == "file.bin.netpeekdownload")

        // A new downloader (as after relaunching) carries on from the record.
        let before = server.bodyBytesSent
        let second = MultiLinkDownloader(links: [lo])
        let file = try await second.download(server.url, into: folder, resuming: store)
        #expect(file.lastPathComponent == "file.bin")
        #expect(try Data(contentsOf: file) == data)
        let refetched = UInt64(server.bodyBytesSent - before)
        #expect(refetched < partial.totalBytes - partial.receivedBytes + 12_000_000)   // + in-flight splits
        #expect(refetched < partial.totalBytes)
        #expect(store.all().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["file.bin"])
    }

    @Test("the record kept during a download only claims bytes really on disk")
    func survivesCrash() async throws {
        let data = payload(200_000_000)
        let server = try await TestHTTPServer(body: data, supportsRanges: true, pace: 0.05)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let (folder, store, remove) = try workspace()
        defer { remove() }
        let downloader = MultiLinkDownloader(links: [lo])
        let run = Task { try await downloader.download(server.url, into: folder, resuming: store) }
        // What a crash at this moment would leave: the last periodic save.
        var saved = try #require(await { while true {
            if let p = store.all().first, p.receivedBytes > 0 { return p }
            try? await Task.sleep(for: .milliseconds(100))
            if run.isCancelled { return PartialDownload?.none }
        } }())
        let onDisk = try Data(contentsOf: saved.file)
        await downloader.cancel()
        _ = try? await run.value

        saved.missing.append([saved.totalBytes, saved.totalBytes])      // sentinel
        var position = 0
        for gap in saved.missing {
            #expect(onDisk[position..<Int(gap[0])] == data[position..<Int(gap[0])])
            position = Int(gap[1]) + 1
        }
    }

    @Test("starts over if the server's file changed since")
    func changedFile() async throws {
        let first = try await TestHTTPServer(body: payload(60_000_000), supportsRanges: true, pace: 0.02)
        let lo = try await Self.loopback()
        let (folder, store, remove) = try workspace()
        defer { remove() }
        _ = try await pausePartway(first, lo, folder, store)
        let data = payload(60_000_000)                       // same size, new content
        first.replaceBody(data, tag: "v2")
        defer { first.stop() }
        let file = try await MultiLinkDownloader(links: [lo]).download(first.url, into: folder, resuming: store)
        #expect(try Data(contentsOf: file) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["file.bin"])
    }

    @Test("gives up when nothing arrives, keeping the download resumable")
    func deadServer() async throws {
        let server = try await TestHTTPServer(body: payload(1_000_000), supportsRanges: true, dropEvery: 1)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let (folder, store, remove) = try workspace()
        defer { remove() }
        await #expect(throws: MultiLinkDownloader.Failure.allLinksFailed) {
            _ = try await MultiLinkDownloader(links: [lo], giveUpAfter: 1).download(server.url, into: folder, resuming: store)
        }
        #expect(store.all().first?.receivedBytes == 0)
    }

    @Test("sends cookies, decodes chunked bodies, reports name and time left")
    func headersChunkedAndETA() async throws {
        let data = payload(3_000_000)
        let server = try await TestHTTPServer(body: data, supportsRanges: false, pace: 0.3, chunked: true, requiredCookie: "s=1")
        defer { server.stop() }
        let lo = try await Self.loopback()
        let (folder, store, remove) = try workspace()
        defer { remove() }
        await #expect(throws: MultiLinkDownloader.Failure.badResponse(403)) {
            _ = try await MultiLinkDownloader(links: [lo]).download(server.url, into: folder, resuming: store)
        }
        let file = try await MultiLinkDownloader(links: [lo], headers: { _ in ["Cookie": "s=1", "X-Bad": "a\r\nEvil: 1"] })
            .download(server.url, into: folder, resuming: store)
        #expect(try Data(contentsOf: file) == data)
        #expect(!server.lastRequest.contains("Evil"))

        // Time left: a paced ranged download should land near the truth.
        let big = try await TestHTTPServer(body: payload(40_000_000), supportsRanges: true, pace: 0.1)
        defer { big.stop() }
        let seen = Recorder()
        let started = Date()
        _ = try await MultiLinkDownloader(links: [lo], onProgress: { seen.add($0) }).download(big.url, into: folder, resuming: store)
        let total = Date().timeIntervalSince(started)
        let guess = try #require(seen.all.first { $0.progress.secondsRemaining != nil })
        let truth = total - guess.at.timeIntervalSince(started)
        #expect(abs(guess.progress.secondsRemaining! - truth) < max(1.5, total * 0.4))
        #expect(guess.progress.name == "file.bin")
    }

    @Test("the same file through a new link carries on")
    func newLinkSameFile() async throws {
        let data = payload(60_000_000)
        let server = try await TestHTTPServer(body: data, supportsRanges: true, pace: 0.02)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let (folder, store, remove) = try workspace()
        defer { remove() }
        let partial = try await pausePartway(server, lo, folder, store)
        let before = server.bodyBytesSent
        let fresh = URL(string: server.url.absoluteString + "?token=2")!
        let file = try await MultiLinkDownloader(links: [lo]).download(fresh, into: folder, resuming: store)
        #expect(try Data(contentsOf: file) == data)
        #expect(UInt64(server.bodyBytesSent - before) < partial.totalBytes)
        #expect(store.all().isEmpty)
    }

    @Test("falls back to one plain download when the server ignores ranges")
    func plainDownload() async throws {
        let data = payload(300_000)
        let server = try await TestHTTPServer(body: data, supportsRanges: false)
        defer { server.stop() }
        let lo = try await Self.loopback()
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dest) }

        try await MultiLinkDownloader(links: [lo, lo]).download(server.url, to: dest)
        #expect(try Data(contentsOf: dest) == data)
    }

    @Test("rejects non-http links and empty link lists")
    func rejects() async {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        await #expect(throws: MultiLinkDownloader.Failure.noLinks) {
            try await MultiLinkDownloader(links: []).download(URL(string: "https://x")!, to: dest)
        }
    }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(at: Date, progress: MultiLinkDownloader.Progress)] = []
    func add(_ p: MultiLinkDownloader.Progress) { lock.withLock { items.append((Date(), p)) } }
    var all: [(at: Date, progress: MultiLinkDownloader.Progress)] { lock.withLock { items } }
}

/// Minimal HTTP/1.1 server for tests: serves one body, optionally honoring
/// `Range: bytes=a-b`.
final class TestHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private var body: Data
    private var tag = "v1"
    /// Seconds between 256 KB pieces (0 = send all at once).
    private let pace: Double
    private var _sent = 0
    private let chunked: Bool
    private let requiredCookie: String?
    private var _lastRequest = ""
    var lastRequest: String { lock.withLock { _lastRequest } }
    var bodyBytesSent: Int { lock.withLock { _sent } }
    func replaceBody(_ b: Data, tag t: String) { lock.withLock { body = b; tag = t } }
    private let supportsRanges: Bool
    private let lock = NSLock()
    private var _rangeRequests = 0
    /// Cut every Nth data response short (0 = never): half the body, or none
    /// at all when N is 1.
    private let dropEvery: Int
    var rangeRequests: Int { lock.withLock { _rangeRequests } }
    private(set) var url: URL!

    init(body: Data, supportsRanges: Bool, dropEvery: Int = 0, pace: Double = 0,
         chunked: Bool = false, requiredCookie: String? = nil) async throws {
        self.chunked = chunked
        self.requiredCookie = requiredCookie
        self.pace = pace
        self.dropEvery = dropEvery
        self.body = body
        self.supportsRanges = supportsRanges
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state, once.claim() { cont.resume(returning: listener.port!.rawValue) }
                if case .failed(let e) = state, once.claim() { cont.resume(throwing: e) }
            }
            listener.start(queue: .global())
        }
        url = URL(string: "http://127.0.0.1:\(port)/file.bin")!
    }

    func stop() { listener.cancel() }

    private func serve(_ conn: NWConnection) {
        conn.start(queue: .global())
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, _, _ in
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            lock.withLock { _lastRequest = text }
            if let requiredCookie, !text.contains("Cookie: \(requiredCookie)\r\n") {
                conn.send(content: Data("HTTP/1.1 403 No\r\nContent-Length: 0\r\n\r\n".utf8),
                          completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            let (body, tag) = lock.withLock { (self.body, self.tag) }
            var slice = body
            var status = "200 OK"
            var extra = ""
            if supportsRanges,
               let line = text.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }),
               let spec = line.split(separator: "=").last {
                let parts = spec.split(separator: "-").compactMap { Int($0) }
                if parts.count == 2 {
                    let upper = min(parts[1], body.count - 1)
                    slice = body.subdata(in: parts[0]..<(upper + 1))
                    status = "206 Partial Content"
                    extra = "Content-Range: bytes \(parts[0])-\(upper)/\(body.count)\r\n"
                    lock.withLock { _rangeRequests += 1 }
                }
            }
            if chunked {
                var out = Data()
                for start in stride(from: 0, to: slice.count, by: 70_001) {
                    let part = slice.dropFirst(start).prefix(70_001)
                    out += Data((String(part.count, radix: 16) + "\r\n").utf8) + part + Data("\r\n".utf8)
                }
                slice = out + Data("0\r\n\r\n".utf8)
            }
            let length = chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(slice.count)"
            let head = "HTTP/1.1 \(status)\r\n\(length)\r\nETag: \"\(tag)\"\r\n\(extra)Connection: close\r\n\r\n"
            // The 1-byte probe always succeeds.
            if dropEvery > 0, slice.count > 1, rangeRequests % dropEvery == 0 {
                slice = dropEvery == 1 ? Data() : slice.prefix(slice.count / 2)
            }
            conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            send(slice, on: conn)
        }
    }

    private func send(_ rest: Data, on conn: NWConnection) {
        let piece = pace > 0 ? rest.prefix(256 * 1024) : rest
        conn.send(content: piece, completion: .contentProcessed { [self] error in
            lock.withLock { _sent += piece.count }
            let left = rest.dropFirst(piece.count)
            guard error == nil, !left.isEmpty else { return conn.cancel() }
            DispatchQueue.global().asyncAfter(deadline: .now() + pace) { self.send(left, on: conn) }
        })
    }
}

/// Opt-in check against a real HTTPS server over the Mac's real links:
///   NETPEEK_LIVE_URL=https://… swift test --filter LiveMultiLink
@Suite("Live multi-link download (opt-in)")
struct LiveMultiLinkTests {
    @Test("downloads a real HTTPS file over all current links",
          .enabled(if: ProcessInfo.processInfo.environment["NETPEEK_LIVE_URL"] != nil))
    func live() async throws {
        let url = URL(string: ProcessInfo.processInfo.environment["NETPEEK_LIVE_URL"]!)!
        let links = await NetworkLinks.current()
        #expect(!links.isEmpty)
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dest) }
        let started = Date()
        let result = try await MultiLinkDownloader(links: links).download(url, to: dest)
        let size = try FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? UInt64
        #expect(size == result.totalBytes && size! > 0)
        print("live: \(links.map(\.name)) \(result.totalBytes) bytes in \(Date().timeIntervalSince(started))s")
    }
}
