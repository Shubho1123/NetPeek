import Darwin
import CNetPeek

/// Enumerates a process's open TCP/UDP sockets via libproc
/// (`PROC_PIDLISTFDS` + `PROC_PIDFDSOCKETINFO`). Public API (design §3.2).
///
/// Gives connection *metadata* (addresses, ports, TCP state) — the public
/// structs carry no cumulative byte counts (verified M0, design §3.1).
/// Used for the per-process detail view and as a cross-check for the
/// ntstat flow layer; never polled in bulk (CPU budget, design §7).
public enum ConnectionEnumerator {

    /// Human-readable name for a TCP state value (TSI_S_* / TCPS_*, which
    /// share the same 0–10 ordering). Public API, reliable — used to enrich
    /// ntstat connections with state for the inspector.
    public static func tcpStateName(_ raw: Int32) -> String? {
        switch raw {
        case 0: "Closed"
        case 1: "Listen"
        case 2: "SYN Sent"
        case 3: "SYN Received"
        case 4: "Established"
        case 5: "Close Wait"
        case 6: "FIN Wait 1"
        case 7: "Closing"
        case 8: "Last ACK"
        case 9: "FIN Wait 2"
        case 10: "Time Wait"
        default: nil
        }
    }

    public static func connections(for pid: pid_t) throws -> [ConnectionInfo] {
        let fdInfoStride = MemoryLayout<proc_fdinfo>.stride
        let sizeNeeded = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard sizeNeeded > 0 else { throw SyscallError("proc_pidinfo(PROC_PIDLISTFDS, size)") }

        // Slack for fds opened between the two calls.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(sizeNeeded) / fdInfoStride + 32)
        let bytesUsed = fds.withUnsafeMutableBytes { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
        }
        guard bytesUsed > 0 else { throw SyscallError("proc_pidinfo(PROC_PIDLISTFDS, data)") }

        var result: [ConnectionInfo] = []
        for fdInfo in fds.prefix(Int(bytesUsed) / fdInfoStride)
        where fdInfo.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socketInfo = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            // Sockets can close mid-enumeration; skip, don't fail.
            guard proc_pidfdinfo(pid, fdInfo.proc_fd, PROC_PIDFDSOCKETINFO, &socketInfo, size) == size else {
                continue
            }
            if let connection = Self.connection(from: socketInfo.psi) {
                result.append(connection)
            }
        }
        return result
    }

    private static func connection(from info: socket_info) -> ConnectionInfo? {
        switch Int(info.soi_kind) {
        case SOCKINFO_TCP:
            let tcp = info.soi_proto.pri_tcp
            let endpoints = endpoints(from: tcp.tcpsi_ini)
            return ConnectionInfo(
                transport: .tcp,
                localAddress: endpoints.local, localPort: endpoints.localPort,
                remoteAddress: endpoints.remote, remotePort: endpoints.remotePort,
                tcpState: tcp.tcpsi_state
            )
        case SOCKINFO_IN where Int(info.soi_protocol) == IPPROTO_UDP:
            let endpoints = endpoints(from: info.soi_proto.pri_in)
            return ConnectionInfo(
                transport: .udp,
                localAddress: endpoints.local, localPort: endpoints.localPort,
                remoteAddress: endpoints.remote, remotePort: endpoints.remotePort,
                tcpState: nil
            )
        default:
            return nil
        }
    }

    private static func endpoints(
        from ini: in_sockinfo
    ) -> (local: String, localPort: UInt16, remote: String, remotePort: UInt16) {
        // Ports are stored in network byte order in the low 16 bits.
        let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
        let remotePort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
        let isIPv4 = (Int32(ini.insi_vflag) & INI_IPV4) != 0
        let local = isIPv4
            ? ipv4String(ini.insi_laddr.ina_46.i46a_addr4)
            : ipv6String(ini.insi_laddr.ina_6)
        let remote = isIPv4
            ? ipv4String(ini.insi_faddr.ina_46.i46a_addr4)
            : ipv6String(ini.insi_faddr.ina_6)
        return (local, localPort, remote, remotePort)
    }

    private static func ipv4String(_ address: in_addr) -> String {
        var addr = address
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count))
        return string(fromCString: buf)
    }

    private static func ipv6String(_ address: in6_addr) -> String {
        var addr = address
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count))
        return string(fromCString: buf)
    }

    private static func string(fromCString buf: [CChar]) -> String {
        let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
