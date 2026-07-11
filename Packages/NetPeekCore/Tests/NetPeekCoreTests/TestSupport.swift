import Darwin
import Dispatch

struct TestSetupError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// A real TCP connection over loopback, built with BSD sockets so the
/// kernel providers (not Network.framework's userland stack) account it.
/// Generates precisely known traffic for validating samplers.
///
/// `@unchecked Sendable`: the file descriptors are immutable after `init`;
/// tests always quiesce/cancel the sender before calling `close`, so there
/// is no concurrent use of the same fd.
final class LoopbackConnection: @unchecked Sendable {
    let serverPort: UInt16
    private let listenFD: Int32
    private let clientFD: Int32
    private let acceptedFD: Int32

    init() throws {
        // Work in locals so closures don't capture a half-initialized self;
        // assign the stored properties only once everything succeeds.
        let listen = socket(AF_INET, SOCK_STREAM, 0)
        guard listen >= 0 else { throw TestSetupError("socket(listen) failed: errno \(errno)") }

        var addr = Self.loopbackAddress(port: 0)
        let addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listen, $0, addrLen) }
        }
        guard bound == 0, Darwin.listen(listen, 1) == 0 else {
            Darwin.close(listen)
            throw TestSetupError("bind/listen failed: errno \(errno)")
        }

        var boundAddr = sockaddr_in()
        var boundLen = addrLen
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listen, $0, &boundLen) }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else {
            Darwin.close(listen)
            throw TestSetupError("socket(client) failed: errno \(errno)")
        }
        var serverAddr = Self.loopbackAddress(port: port)
        let connected = withUnsafePointer(to: &serverAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, addrLen) }
        }
        guard connected == 0 else {
            Darwin.close(listen); Darwin.close(client)
            throw TestSetupError("connect failed: errno \(errno)")
        }

        let accepted = accept(listen, nil, nil)
        guard accepted >= 0 else {
            Darwin.close(listen); Darwin.close(client)
            throw TestSetupError("accept failed: errno \(errno)")
        }

        for fd in [client, accepted] {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }

        listenFD = listen
        clientFD = client
        acceptedFD = accepted
        serverPort = port
    }

    /// Send exactly `byteCount` bytes client → server; a background reader
    /// drains the server side so loopback buffers never deadlock.
    func transfer(byteCount: Int) throws {
        final class ReadResult: @unchecked Sendable {
            // Written only by the reader thread before signal; read only
            // after wait — the semaphore provides the happens-before edge.
            var received = 0
        }
        let result = ReadResult()
        let done = DispatchSemaphore(value: 0)
        let readFD = acceptedFD
        DispatchQueue.global().async {
            var buf = [UInt8](repeating: 0, count: 65536)
            var total = 0
            while total < byteCount {
                let n = read(readFD, &buf, buf.count)
                guard n > 0 else { break }
                total += n
            }
            result.received = total
            done.signal()
        }

        var chunk = [UInt8](repeating: 0xAB, count: 65536)
        var sent = 0
        while sent < byteCount {
            let n = write(clientFD, &chunk, min(chunk.count, byteCount - sent))
            guard n > 0 else { throw TestSetupError("write failed: errno \(errno)") }
            sent += n
        }

        guard done.wait(timeout: .now() + 30) == .success else {
            throw TestSetupError("reader timed out")
        }
        guard result.received == byteCount else {
            throw TestSetupError("expected \(byteCount) bytes, reader got \(result.received)")
        }
    }

    func close() {
        for fd in [clientFD, acceptedFD, listenFD] where fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    private static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        return addr
    }
}
