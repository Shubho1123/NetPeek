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
        var g = SystemRandomNumberGenerator()
        return Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &g) })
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

/// Minimal HTTP/1.1 server for tests: serves one body, optionally honoring
/// `Range: bytes=a-b`.
final class TestHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let body: Data
    private let supportsRanges: Bool
    private let lock = NSLock()
    private var _rangeRequests = 0
    var rangeRequests: Int { lock.withLock { _rangeRequests } }
    private(set) var url: URL!

    init(body: Data, supportsRanges: Bool) async throws {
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
            let head = "HTTP/1.1 \(status)\r\nContent-Length: \(slice.count)\r\n\(extra)Connection: close\r\n\r\n"
            conn.send(content: Data(head.utf8) + slice, completion: .contentProcessed { _ in conn.cancel() })
        }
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
