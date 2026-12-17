import Foundation
import Network

/// A minimal HTTP/1.1 client over `NWConnection`, so each request can be
/// pinned to one network interface (URLSession can't do that). Supports GET
/// with an optional byte `Range`, redirects, and bodies delimited by
/// `Content-Length` or connection close. Chunked transfer encoding is
/// rejected (servers answer range requests with a fixed length).
enum HTTPRangeClient {

    struct Probe: Sendable {
        let finalURL: URL
        let length: UInt64?
        let acceptsRanges: Bool
    }

    enum ClientError: Error {
        case connectionFailed
        case malformedResponse
        case status(Int)
        case tooManyRedirects
        case shortBody
    }

    /// Asks for byte 0 only, to learn the size and whether ranges work.
    static func probe(_ url: URL, via link: NWInterface) async throws -> Probe {
        var current = url
        for _ in 0..<5 {
            let head = try await request(current, range: 0...0, via: link, bodySink: nil)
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
                return Probe(finalURL: current, length: total, acceptsRanges: total != nil)
            case 200:
                return Probe(finalURL: current,
                             length: head.headers["content-length"].flatMap(UInt64.init),
                             acceptsRanges: false)
            default:
                throw MultiLinkDownloader.Failure.badResponse(head.status)
            }
        }
        throw ClientError.tooManyRedirects
    }

    /// Fetches `range` (or the whole body) and hands each piece to `sink`
    /// with its absolute file offset.
    static func fetch(
        _ url: URL, range: ClosedRange<UInt64>?, via link: NWInterface,
        sink: @escaping @Sendable (UInt64, Data) async -> Void
    ) async throws {
        let head = try await request(url, range: range, via: link, bodySink: sink)
        let expected = range == nil ? 200 : 206
        guard head.status == expected else { throw ClientError.status(head.status) }
    }

    // MARK: - Core

    private struct Head {
        let status: Int
        let headers: [String: String]
    }

    private static func request(
        _ url: URL, range: ClosedRange<UInt64>?, via link: NWInterface,
        bodySink: (@Sendable (UInt64, Data) async -> Void)?
    ) async throws -> Head {
        guard let host = url.host, let scheme = url.scheme?.lowercased() else { throw ClientError.malformedResponse }
        let tls = scheme == "https"
        let port = url.port ?? (tls ? 443 : 80)
        let params = tls ? NWParameters(tls: .init(), tcp: .init()) : NWParameters.tcp
        params.requiredInterface = link
        let conn = Connection(NWConnection(host: .init(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: params))
        defer { conn.cancel() }
        try await conn.ready()

        var path = url.path.isEmpty ? "/" : url.path
        if let q = url.query { path += "?\(q)" }
        var req = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: NetPeek\r\nAccept-Encoding: identity\r\nConnection: close\r\n"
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

        // Only stream the body of a successful data response.
        guard let sink = bodySink, head.status == 200 || head.status == 206 else { return head }
        guard head.headers["transfer-encoding"]?.lowercased().contains("chunked") != true else {
            throw ClientError.malformedResponse
        }
        let expected = head.headers["content-length"].flatMap(UInt64.init)
        var offset = range?.lowerBound ?? 0
        var received: UInt64 = 0
        while true {
            if !body.isEmpty {
                await sink(offset, body)
                offset += UInt64(body.count)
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

    /// Next piece of data, or nil at end of stream.
    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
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
