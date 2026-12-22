import Darwin
import CNetPeek

/// Providers of the ntstat interface. Values per xnu bsd/net/ntstat.h;
/// historically append-only. Kernel providers cover BSD-socket traffic;
/// userland providers cover Network.framework's user-space stack.
public enum NTStatProvider: UInt32, Sendable, CaseIterable {
    case tcpKernel = 2
    case tcpUserland = 3
    case udpKernel = 4
    case udpUserland = 5
}

/// Parsed messages from the ntstat control socket.
public enum NTStatEvent: Sendable, Equatable {
    case srcAdded(srcRef: UInt64, provider: UInt32)
    case srcRemoved(srcRef: UInt64)
    case counts(srcRef: UInt64, rxBytes: UInt64, txBytes: UInt64)
    /// Raw descriptor payload (bytes after srcref); parsing pinned in M1.
    case sourceDescription(srcRef: UInt64, payload: [UInt8])
    case success(context: UInt64)
    case failure(context: UInt64, code: UInt32)
    case unknown(type: UInt32)
}

/// Client for the private `com.apple.network.statistics` kernel control
/// socket — macOS's only per-flow, per-PID byte-count source short of a
/// NetworkExtension (design §3.1–3.2). Same interface nettop uses; needs
/// no root and no entitlement, but is incompatible with the App Sandbox.
///
/// Layout-drift strategy: *sends* use C structs copied from xnu (compiler
/// guarantees kernel ABI layout); *receives* are parsed adaptively, keying
/// field offsets off each message's self-declared length, so an OS release
/// that appends fields does not break us.
///
/// Synchronous, single-owner API (not Sendable). `FlowSampler` (M1) will
/// own one instance behind an actor and service it with a DispatchSource —
/// event-driven, zero polling timers (design §7).
public final class NTStatClient {

    // Message type constants per xnu bsd/net/ntstat.h (stable since 10.9).
    enum MessageType: UInt32 {
        case success = 0
        case error = 1
        case addAllSrcs = 1002
        case querySrc = 1004
        case getSrcDesc = 1005
        case srcAdded = 10001
        case srcRemoved = 10002
        case srcDesc = 10003
        case srcCounts = 10004
    }

    /// QUERY_SRC / GET_SRC_DESC wildcard: all sources.
    public static let srcRefAll: UInt64 = 0xFFFF_FFFF_FFFF_FFFF

    public private(set) var isConnected = false
    private var fd: Int32 = -1
    private var nextContext: UInt64 = 1

    public init() {}

    deinit { close() }

    // MARK: - Lifecycle

    public func connect() throws {
        precondition(!isConnected, "already connected")
        let sock = socket(CNP_PF_SYSTEM, SOCK_DGRAM, CNP_SYSPROTO_CONTROL)
        guard sock >= 0 else { throw SyscallError("socket(PF_SYSTEM)") }

        var ctlID: UInt32 = 0
        guard cnp_ctl_id(sock, CNP_NET_STAT_CONTROL_NAME, &ctlID) == 0 else {
            let err = SyscallError("ioctl(CTLIOCGINFO, \(CNP_NET_STAT_CONTROL_NAME))")
            Darwin.close(sock)
            throw err
        }

        var addr = sockaddr_ctl()
        addr.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
        addr.sc_family = sa_family_t(CNP_PF_SYSTEM)
        addr.ss_sysaddr = UInt16(CNP_AF_SYS_CONTROL)
        addr.sc_id = ctlID
        addr.sc_unit = 0
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_ctl>.size))
            }
        }
        guard connectResult == 0 else {
            let err = SyscallError("connect(com.apple.network.statistics)")
            Darwin.close(sock)
            throw err
        }

        // Subscribe bursts can be large (one SRC_ADDED per existing flow);
        // grow the receive buffer so the kernel doesn't drop messages.
        var rcvBuf: Int32 = 2 * 1024 * 1024
        setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        // Short receive timeout: `receive()` returning [] means "quiet now",
        // callers own overall deadlines.
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        fd = sock
        isConnected = true
    }

    public func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        isConnected = false
    }

    // MARK: - Requests

    /// Subscribe to all current and future sources of a provider.
    /// Returns the request context (echoed by the kernel's response).
    ///
    /// The kernel validates and reports rejection *asynchronously* via an
    /// NSTAT_MSG_TYPE_ERROR message (not through `send`'s errno), so callers
    /// confirm acceptance by reading the response for this context — see
    /// `collect(untilResponseTo:)`.
    @discardableResult
    public func subscribeAllSources(provider: NTStatProvider) throws -> UInt64 {
        let context = allocateContext()
        var msg = cnp_nstat_msg_add_all_srcs()
        msg.hdr.context = context
        msg.hdr.type = MessageType.addAllSrcs.rawValue
        msg.hdr.length = UInt16(MemoryLayout<cnp_nstat_msg_add_all_srcs>.size)
        msg.provider = provider.rawValue
        try sendMessage(&msg)
        return context
    }

    /// Request current counts; `srcRef` defaults to all sources.
    /// The kernel replies with SRC_COUNTS message(s), then SUCCESS.
    @discardableResult
    public func queryCounts(srcRef: UInt64 = NTStatClient.srcRefAll) throws -> UInt64 {
        try sendSrcRequest(type: .querySrc, srcRef: srcRef)
    }

    /// Request a source's descriptor (addresses, owning pid, process name).
    @discardableResult
    public func requestDescription(srcRef: UInt64) throws -> UInt64 {
        try sendSrcRequest(type: .getSrcDesc, srcRef: srcRef)
    }

    // MARK: - Receiving

    /// Receive and parse one datagram. Returns [] after the socket timeout
    /// (≈300 ms of silence) — callers loop against their own deadline.
    public func receive() throws -> [NTStatEvent] {
        precondition(isConnected, "not connected")
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &buf, buf.count, 0)
        if n < 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN { return [] }
            throw SyscallError("recv(ntstat)")
        }
        if n == 0 { return [] }
        return buf.withUnsafeBytes { raw in
            Self.parseEvents(UnsafeRawBufferPointer(rebasing: raw.prefix(n)))
        }
    }

    /// Accumulate events until the kernel responds (success/failure) to
    /// `context`, or the deadline passes. Timeout gaps do not terminate.
    public func collect(
        untilResponseTo context: UInt64,
        deadlineSeconds: Double = 10
    ) throws -> (events: [NTStatEvent], response: NTStatEvent?) {
        var events: [NTStatEvent] = []
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(deadlineSeconds))
        while clock.now < deadline {
            for event in try receive() {
                switch event {
                case .success(let ctx) where ctx == context,
                     .failure(let ctx, _) where ctx == context:
                    return (events, event)
                default:
                    events.append(event)
                }
            }
        }
        return (events, nil)
    }

    /// Accumulate events until the socket goes quiet (one timeout gap)
    /// or the deadline passes.
    public func drain(deadlineSeconds: Double = 5) throws -> [NTStatEvent] {
        var events: [NTStatEvent] = []
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(deadlineSeconds))
        while clock.now < deadline {
            let batch = try receive()
            if batch.isEmpty { break }
            events.append(contentsOf: batch)
        }
        return events
    }

    // MARK: - Descriptor parsing

    /// Owning-process identity and remote peer from a source-description
    /// payload (the bytes after the srcref in an NSTAT_MSG_TYPE_SRC_DESC
    /// message).
    ///
    /// TCP and UDP records are laid out differently (`tcpLayout`,
    /// `udpLayout`; measured against live connections). The one that fits is
    /// recognised by its two address slots, so an unknown layout degrades to
    /// "flow unattributed" rather than fabricating data. The number at
    /// offset 16 is NOT the pid but the never-reused "unique" one; they're
    /// equal only until the Mac has started ~100,000 processes.
    public static func parseDescriptor(_ payload: [UInt8]) -> FlowDescriptor? {
        guard let layout = [tcpLayout, udpLayout].first(where: {
            hasSockaddr(payload, at: $0.local) && hasSockaddr(payload, at: $0.remote)
        }), payload.count >= layout.pid + 4 else { return nil }

        let rawPid = payload.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: layout.pid, as: UInt32.self)
        }
        guard rawPid > 0, rawPid < UInt32(Int32.max) else { return nil }

        var name = ""
        if payload.count > layout.name {
            let bytes = payload[layout.name..<min(layout.name + 64, payload.count)].prefix { $0 != 0 }
            let candidate = String(decoding: bytes, as: UTF8.self)
            // Guard against reading garbage as a name if the layout shifts.
            if candidate.allSatisfy({ $0.isASCII && !$0.isNewline }) {
                name = candidate
            }
        }

        let remote = parseSockaddr(payload, at: layout.remote)
        return FlowDescriptor(
            pid: pid_t(rawPid), processName: name,
            remoteAddress: remote?.address, remotePort: remote?.port,
            localPort: parsePort(payload, at: layout.local))
    }

    typealias DescriptorLayout = (pid: Int, local: Int, remote: Int, name: Int)
    static let tcpLayout: DescriptorLayout = (pid: 132, local: 140, remote: 168, name: 212)
    static let udpLayout: DescriptorLayout = (pid: 144, local: 72, remote: 100, name: 148)

    /// A 28-byte slot holding an IPv4 or IPv6 sockaddr (length, then family).
    private static func hasSockaddr(_ payload: [UInt8], at offset: Int) -> Bool {
        guard payload.count >= offset + 28 else { return false }
        return (payload[offset] == 16 && Int32(payload[offset + 1]) == AF_INET)
            || (payload[offset] == 28 && Int32(payload[offset + 1]) == AF_INET6)
    }

    /// Just the port from a sockaddr (independent of address validity — the
    /// local endpoint is often 0.0.0.0 but still has a meaningful port).
    static func parsePort(_ payload: [UInt8], at offset: Int) -> UInt16? {
        guard payload.count >= offset + 4 else { return nil }
        let family = Int32(payload[offset + 1])
        guard family == AF_INET || family == AF_INET6 else { return nil }
        let port = (UInt16(payload[offset + 2]) << 8) | UInt16(payload[offset + 3])
        return port == 0 ? nil : port
    }

    /// Reads an IPv4/IPv6 endpoint from a `sockaddr_in`/`sockaddr_in6` at the
    /// given payload offset. Returns nil for unrecognized families or the
    /// unspecified address (0.0.0.0 / ::), which carry no useful peer.
    static func parseSockaddr(_ payload: [UInt8], at offset: Int) -> (address: String, port: UInt16)? {
        guard payload.count >= offset + 4 else { return nil }
        let family = Int32(payload[offset + 1])
        let port = (UInt16(payload[offset + 2]) << 8) | UInt16(payload[offset + 3])

        switch family {
        case AF_INET:
            guard payload.count >= offset + 8 else { return nil }
            let bytes = Array(payload[(offset + 4)..<(offset + 8)])
            guard bytes.contains(where: { $0 != 0 }) else { return nil }
            let address = bytes.map(String.init).joined(separator: ".")
            return (address, port)

        case AF_INET6:
            guard payload.count >= offset + 24 else { return nil }
            let bytes = Array(payload[(offset + 8)..<(offset + 24)])
            guard bytes.contains(where: { $0 != 0 }) else { return nil }
            return (formatIPv6(bytes), port)

        default:
            return nil
        }
    }

    private static func formatIPv6(_ bytes: [UInt8]) -> String {
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { raw in
            for i in 0..<min(16, bytes.count) { raw[i] = bytes[i] }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count))
        let ascii = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: ascii, as: UTF8.self)
    }

    // MARK: - Wire parsing (adaptive; internal for unit tests)

    static func parseEvents(_ raw: UnsafeRawBufferPointer) -> [NTStatEvent] {
        var events: [NTStatEvent] = []
        var offset = 0
        let total = raw.count
        while offset + 16 <= total {
            let context = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            let type = raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)
            var length = Int(raw.loadUnaligned(fromByteOffset: offset + 12, as: UInt16.self))
            // Defensive: malformed/legacy length ⇒ consume the rest.
            if length < 16 || offset + length > total { length = total - offset }

            switch MessageType(rawValue: type) {
            case .srcAdded where length >= 24:
                // {hdr, srcref u64 @16, provider u32 @24} — srcref FIRST.
                // Field order confirmed live in M0 (dump of real SRC_ADDED
                // showed incrementing srcrefs at offset 16, provider at 24);
                // this differs from the ordering guessed from xnu headers.
                let srcRef = raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)
                let provider = length >= 28
                    ? raw.loadUnaligned(fromByteOffset: offset + 24, as: UInt32.self)
                    : 0
                events.append(.srcAdded(srcRef: srcRef, provider: provider))

            case .srcRemoved where length >= 24:
                let srcRef = raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)
                events.append(.srcRemoved(srcRef: srcRef))

            case .srcCounts where length >= 136:
                // {hdr, srcref u64, [event_flags u64 — 10.11+], nstat_counts}.
                // nstat_counts leads with u64 rxpackets, rxbytes, txpackets,
                // txbytes. length distinguishes the two known layouts.
                let srcRef = raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)
                let countsOffset = offset + (length >= 144 ? 32 : 24)
                let rx = raw.loadUnaligned(fromByteOffset: countsOffset + 8, as: UInt64.self)
                let tx = raw.loadUnaligned(fromByteOffset: countsOffset + 24, as: UInt64.self)
                events.append(.counts(srcRef: srcRef, rxBytes: rx, txBytes: tx))

            case .srcDesc where length >= 24:
                let srcRef = raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)
                let payload = Array(raw[(offset + 24)..<(offset + length)])
                events.append(.sourceDescription(srcRef: srcRef, payload: payload))

            case .success:
                events.append(.success(context: context))

            case .error where length >= 20:
                let code = raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt32.self)
                events.append(.failure(context: context, code: code))

            default:
                events.append(.unknown(type: type))
            }
            offset += length
        }
        return events
    }

    // MARK: - Private

    private func allocateContext() -> UInt64 {
        defer { nextContext += 1 }
        return nextContext
    }

    private func sendSrcRequest(type: MessageType, srcRef: UInt64) throws -> UInt64 {
        let context = allocateContext()
        var msg = cnp_nstat_msg_src_req()
        msg.hdr.context = context
        msg.hdr.type = type.rawValue
        msg.hdr.length = UInt16(MemoryLayout<cnp_nstat_msg_src_req>.size)
        msg.srcref = srcRef
        try sendMessage(&msg)
        return context
    }

    private func sendMessage<T>(_ message: inout T) throws {
        precondition(isConnected, "not connected")
        let sent = withUnsafeBytes(of: &message) { buf in
            Darwin.send(fd, buf.baseAddress, buf.count, 0)
        }
        guard sent == MemoryLayout<T>.size else { throw SyscallError("send(ntstat)") }
    }
}
