import Foundation
import Network

/// A minimal HTTP/1.1 client over `NWConnection`, so each request can be
/// pinned to one network interface (URLSession can't do that). Supports GET
/// with an optional byte `Range`, redirects, and bodies delimited by
/// `Content-Length`, chunked encoding or connection close.
enum HTTPRangeClient {

    struct Probe: Sendable {
        let finalURL: URL
        let length: UInt64?
        let acceptsRanges: Bool
        let contentType: String?
        let contentDisposition: String?
        /// Identifies this version of the file (ETag, else Last-Modified).
        let validator: String?
    }

    enum ClientError: Error {
        case connectionFailed
        case malformedResponse
        case status(Int)
        case tooManyRedirects
        case shortBody
        /// A web page (an error message, usually) came instead of the file.
        case webPage
    }

    /// Extra headers for a request to a given address (cookies differ by
    /// site, so this is asked again after every redirect).
    typealias Headers = @Sendable (URL) async -> [String: String]

    /// Asks for byte 0 only, to learn the size and whether ranges work.
    static func probe(_ url: URL, via link: NWInterface, headers: @escaping Headers = { _ in [:] }) async throws -> Probe {
        var current = url
        for _ in 0..<5 {
            let head = try await request(current, range: 0...0, via: link, headers: headers, bodySink: nil)
            switch head.status {
            case 301, 302, 303, 307, 308:
                guard let loc = head.headers["location"], let next = URL(string: loc, relativeTo: current) else {
                    throw ClientError.malformedResponse
                }
                current = next.absoluteURL
            case 206:
                let total = head.headers["content-range"]
                    .flatMap { $0.split(separator: "/").last }
                    .flatMap { UInt64($0) }
                return Probe(finalURL: current, length: total, acceptsRanges: total != nil,
                             contentType: head.headers["content-type"],
                             contentDisposition: head.headers["content-disposition"],
                             validator: head.headers["etag"] ?? head.headers["last-modified"])
            case 200:
                return Probe(finalURL: current,
                             length: head.headers["content-length"].flatMap(UInt64.init),
                             acceptsRanges: false,
                             contentType: head.headers["content-type"],
                             contentDisposition: head.headers["content-disposition"],
                             validator: head.headers["etag"] ?? head.headers["last-modified"])
            default:
                throw MultiLinkDownloader.Failure.badResponse(head.status)
            }
        }
        throw ClientError.tooManyRedirects
    }

    /// Receives body bytes in order; returns false to stop the transfer early.
    typealias Sink = @Sendable (Data) async throws -> Bool

    /// Fetches `range` (or the whole body) and hands each piece to `sink`.
    static func fetch(
        _ url: URL, range: ClosedRange<UInt64>?, via link: NWInterface, headers: @escaping Headers = { _ in [:] },
        sink: @escaping Sink
    ) async throws {
        let head = try await request(url, range: range, via: link, headers: headers, bodySink: sink)
        let expected = range == nil ? 200 : 206
        if range != nil, head.status == 200, head.headers["content-type"]?.lowercased().hasPrefix("text/html") == true {
            throw ClientError.webPage
        }
        guard head.status == expected else { throw ClientError.status(head.status) }
    }

    /// The text of a small web page.
    static func page(_ url: URL, via link: NWInterface, headers: @escaping Headers) async -> String {
        let text = PageText()
        try? await fetch(url, range: nil, via: link, headers: {
            await headers($0).merging(["Accept-Language": "en"], uniquingKeysWith: { $1 })
        }) { await text.add($0) }
        return String(decoding: await text.data, as: UTF8.self)
    }

    private actor PageText {
        var data = Data()
        func add(_ piece: Data) -> Bool { data.append(piece); return data.count < 64 * 1024 }
    }

    // MARK: - Core

    private struct Head {
        let status: Int
        let headers: [String: String]
    }

    private static func request(
        _ url: URL, range: ClosedRange<UInt64>?, via link: NWInterface, headers: Headers,
        bodySink: Sink?
    ) async throws -> Head {
        guard let host = url.host, let scheme = url.scheme?.lowercased() else { throw ClientError.malformedResponse }
        let tls = scheme == "https"
        let port = url.port ?? (tls ? 443 : 80)
        let params = tls ? NWParameters(tls: .init(), tcp: .init()) : NWParameters.tcp
        params.requiredInterface = link
        let conn = Connection(NWConnection(host: .init(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: params))
        defer { conn.cancel() }
        let extra = await headers(url)
        return try await withTaskCancellationHandler {
            try await exchange(url, host: host, range: range, extra: extra, conn: conn, bodySink: bodySink)
        } onCancel: {
            conn.cancel()
        }
    }

    private static func exchange(
        _ url: URL, host: String, range: ClosedRange<UInt64>?, extra: [String: String], conn: Connection, bodySink: Sink?
    ) async throws -> Head {
        try await conn.ready()

        // Keep the path percent-encoded: `url.path` would decode "%20" to a
        // raw space and break the request line.
        let encoded = url.path(percentEncoded: true)
        var path = encoded.isEmpty ? "/" : encoded
        if let q = url.query { path += "?\(q)" }
        var req = "GET \(path) HTTP/1.1\r\nHost: \(host)\(url.port.map { ":\($0)" } ?? "")\r\nAccept: */*\r\nAccept-Encoding: identity\r\nConnection: close\r\n"
        for (name, value) in ["User-Agent": "NetPeek"].merging(extra, uniquingKeysWith: { $1 }) {
            // A line break in a value would let it add headers of its own.
            guard !value.contains(where: \.isNewline) else { continue }
            req += "\(name): \(value)\r\n"
        }
        if let range { req += "Range: bytes=\(range.lowerBound)-\(range.upperBound)\r\n" }
        req += "\r\n"
        try await conn.send(Data(req.utf8))

        // Read until the header terminator.
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            guard let piece = try await conn.receive() else { throw ClientError.malformedResponse }
            buffer.append(piece)
            headerEnd = buffer.range(of: separator)
            if buffer.count > 64 * 1024 && headerEnd == nil { throw ClientError.malformedResponse }
        }
        let head = try parseHead(buffer[..<headerEnd!.lowerBound])
        var body = Data(buffer[headerEnd!.upperBound...])

        // Only stream the body asked for: a 200 to a range request is the
        // whole file and would land at the wrong offset.
        guard let sink = bodySink, head.status == (range == nil ? 200 : 206) else { return head }
        if head.headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            var decoder = ChunkedDecoder()
            while true {
                let data = try decoder.feed(body)
                if !data.isEmpty { guard try await sink(data) else { return head } }
                if decoder.finished { return head }
                guard let piece = try await conn.receive() else { throw ClientError.shortBody }
                body = piece
            }
        }
        let expected = head.headers["content-length"].flatMap(UInt64.init)
        var received: UInt64 = 0
        while true {
            if !body.isEmpty {
                guard try await sink(body) else { return head }
                received += UInt64(body.count)
                body.removeAll(keepingCapacity: true)
            }
            if let expected, received >= expected { break }
            guard let piece = try await conn.receive() else { break }
            body = piece
        }
        if let expected, received < expected { throw ClientError.shortBody }
        return head
    }

    private static func parseHead(_ data: Data) throws -> Head {
        guard let text = String(data: data, encoding: .isoLatin1) else { throw ClientError.malformedResponse }
        let lines = text.components(separatedBy: "\r\n")
        let statusParts = lines.first?.split(separator: " ") ?? []
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { throw ClientError.malformedResponse }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Head(status: status, headers: headers)
    }
}

/// async/await wrapper over `NWConnection`.
final class Connection: @unchecked Sendable {
    private let nw: NWConnection
    private let queue = DispatchQueue(label: "netpeek.multilink")

    init(_ nw: NWConnection) { self.nw = nw }

    func ready(timeout: Duration = .seconds(15)) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            nw.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { cont.resume() }
                case .failed, .cancelled:
                    if once.claim() { cont.resume(throwing: HTTPRangeClient.ClientError.connectionFailed) }
                case .waiting:
                    // Link can't reach the host right now; fail fast so the
                    // chunk moves to another link.
                    if once.claim() { cont.resume(throwing: HTTPRangeClient.ClientError.connectionFailed) }
                default: break
                }
            }
            nw.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .seconds(Int(timeout.components.seconds))) {
                if once.claim() { cont.resume(throwing: HTTPRangeClient.ClientError.connectionFailed) }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            nw.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Next piece of data, or nil at end of stream. A link that goes silent
    /// (unplugged phone, lost signal) is dropped rather than waited on forever.
    func receive(timeout: Double = 20) async throws -> Data? {
        let stall = DispatchWorkItem { [nw] in nw.cancel() }
        queue.asyncAfter(deadline: .now() + timeout, execute: stall)
        defer { stall.cancel() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
            nw.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty { cont.resume(returning: data) }
                else if let error { cont.resume(throwing: error) }
                else if isComplete { cont.resume(returning: nil) }
                else { cont.resume(returning: Data()) }
            }
        }
    }

    func cancel() { nw.cancel() }
}
