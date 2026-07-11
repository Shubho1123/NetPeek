import Darwin
import CNetPeek

/// System-wide interface byte counters via `sysctl NET_RT_IFLIST2`.
///
/// Chosen over `getifaddrs` because `if_msghdr2.ifm_data` is an `if_data64`
/// with 64-bit counters — `getifaddrs`' `if_data` counters are 32-bit and
/// wrap every 4 GiB. Public API, sandbox-safe (design §3.2).
///
/// Stateless snapshots; rate computation (deltas over time) belongs to the
/// caller (`MonitorEngine`, M1) so cadence stays in one place.
public enum InterfaceSampler {

    /// One counters row per active interface.
    public static func snapshot() throws -> [InterfaceCounters] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, u_int(mib.count), nil, &len, nil, 0) == 0 else {
            throw SyscallError("sysctl(NET_RT_IFLIST2, size)")
        }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, u_int(mib.count), &buf, &len, nil, 0) == 0 else {
            throw SyscallError("sysctl(NET_RT_IFLIST2, data)")
        }

        return buf.withUnsafeBytes { raw in
            var result: [InterfaceCounters] = []
            var offset = 0
            // Every routing message begins with { u_short msglen; u_char
            // version; u_char type; ... }. Walk by msglen alone — the dump
            // interleaves RTM_IFINFO2 (interface, an if_msghdr2) with smaller
            // RTM_NEWADDR messages, so we must NOT require each message to be
            // as large as an if_msghdr, or the first small message ends the
            // walk and every interface after lo0 is missed.
            while offset + 4 <= len {
                let messageLength = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard messageLength >= 4, offset + messageLength <= len else { break }
                let messageType = Int32(raw.loadUnaligned(fromByteOffset: offset + 3, as: UInt8.self))
                if messageType == RTM_IFINFO2,
                   offset + MemoryLayout<if_msghdr2>.size <= len {
                    let ifm2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    // The interface name lives in the sockaddr_dl that
                    // immediately follows the header — read it there rather
                    // than calling if_indextoname(), whose macOS
                    // implementation runs a full getifaddrs() per call and
                    // turned per-tick sampling into O(N²) syscalls.
                    let name = interfaceName(
                        in: raw, messageOffset: offset, messageLength: messageLength,
                        fallbackIndex: ifm2.ifm_index)
                    result.append(InterfaceCounters(
                        name: name,
                        rxBytes: ifm2.ifm_data.ifi_ibytes,
                        txBytes: ifm2.ifm_data.ifi_obytes,
                        isLoopback: (ifm2.ifm_flags & IFF_LOOPBACK) != 0
                    ))
                }
                offset += messageLength
            }
            return result
        }
    }

    /// Extracts the interface name from the `sockaddr_dl` that follows an
    /// `if_msghdr2` in the routing dump — a pure buffer read, no syscall.
    private static func interfaceName(
        in raw: UnsafeRawBufferPointer,
        messageOffset: Int,
        messageLength: Int,
        fallbackIndex: UInt16
    ) -> String {
        let headerSize = MemoryLayout<if_msghdr2>.size
        let dlOffset = messageOffset + headerSize
        let dlHeaderSize = MemoryLayout<sockaddr_dl>.size
        guard dlOffset + dlHeaderSize <= messageOffset + messageLength else {
            return "if\(fallbackIndex)"
        }
        let sdl = raw.loadUnaligned(fromByteOffset: dlOffset, as: sockaddr_dl.self)
        guard Int32(sdl.sdl_family) == AF_LINK else { return "if\(fallbackIndex)" }
        let nameLength = Int(sdl.sdl_nlen)
        // sdl_data holds the name (sdl_nlen bytes) followed by the link
        // address; the name starts at the sdl_data field's offset.
        let nameStart = dlOffset + MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)!
        guard nameLength > 0,
              nameStart + nameLength <= messageOffset + messageLength else {
            return "if\(fallbackIndex)"
        }
        let bytes = (0..<nameLength).map { raw[nameStart + $0] }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Summed counters across interfaces. Loopback excluded by default —
    /// it double-counts local traffic and isn't "network" to a user.
    public static func totals(includeLoopback: Bool = false) throws -> (rxBytes: UInt64, txBytes: UInt64) {
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        for counters in try snapshot() where includeLoopback || !counters.isLoopback {
            rx &+= counters.rxBytes
            tx &+= counters.txBytes
        }
        return (rx, tx)
    }
}
