import Darwin

/// A failed system call, carrying the call name and errno for diagnosis.
public struct SyscallError: Error, CustomStringConvertible, Sendable {
    public let call: String
    public let code: Int32

    public init(_ call: String, code: Int32 = errno) {
        self.call = call
        self.code = code
    }

    public var description: String {
        "\(call) failed: \(String(cString: strerror(code))) (errno \(code))"
    }
}

public enum TransportProtocol: String, Sendable, Hashable, Codable {
    case tcp
    case udp
}

/// Cumulative byte counters for one network interface (64-bit, no wrap).
/// Source: sysctl NET_RT_IFLIST2 → if_data64.
public struct InterfaceCounters: Sendable, Hashable {
    public let name: String
    public let rxBytes: UInt64
    public let txBytes: UInt64
    public let isLoopback: Bool
}

/// One open socket of a process, as enumerated via libproc.
/// Connection *metadata* only — byte counts come from the flow layer (ntstat).
public struct ConnectionInfo: Sendable, Hashable {
    public let transport: TransportProtocol
    public let localAddress: String
    public let localPort: UInt16
    public let remoteAddress: String
    public let remotePort: UInt16
    /// Raw TSI_S_* value for TCP sockets (4 = ESTABLISHED); nil for UDP.
    public let tcpState: Int32?
}
