import Darwin
import Dispatch

/// Asynchronous reverse-DNS resolver with an LRU cache. Resolutions run off
/// the actor (on a background queue via a continuation) so neither the actor
/// nor the UI ever blocks on DNS. Negative results are cached too, so a peer
/// with no PTR record isn't retried on every tick. In-flight lookups for the
/// same IP are de-duplicated.
///
/// Reused by the connection inspector (M2.5) and, later, M3's per-domain
/// aggregation and enrichment.
public actor HostResolver {

    private struct Entry { let hostname: String? }

    private var cache: [String: Entry] = [:]
    private var lru: [String] = []
    private var inFlight: [String: Task<String?, Never>] = [:]
    private let limit: Int

    public init(limit: Int = 1024) {
        self.limit = limit
    }

    /// Already-resolved hostname for `ip`, without triggering a lookup.
    /// Returns nil if not yet resolved or resolved to nothing.
    public func cached(for ip: String) -> String? {
        cache[ip]?.hostname
    }

    /// Resolve `ip` to a hostname, caching the result (including negatives).
    public func hostname(for ip: String) async -> String? {
        if let entry = cache[ip] {
            touch(ip)
            return entry.hostname
        }
        if let existing = inFlight[ip] {
            return await existing.value
        }
        let task = Task { await Self.reverseDNS(ip) }
        inFlight[ip] = task
        let resolved = await task.value
        inFlight[ip] = nil
        store(ip, hostname: resolved)
        return resolved
    }

    // MARK: - LRU

    private func touch(_ ip: String) {
        if let index = lru.firstIndex(of: ip) { lru.remove(at: index) }
        lru.append(ip)
    }

    private func store(_ ip: String, hostname: String?) {
        cache[ip] = Entry(hostname: hostname)
        touch(ip)
        while lru.count > limit {
            let evicted = lru.removeFirst()
            cache[evicted] = nil
        }
    }

    // MARK: - Reverse DNS (off-actor)

    private static func reverseDNS(_ ip: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: blockingReverseDNS(ip))
            }
        }
    }

    private static func blockingReverseDNS(_ ip: String) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))

        var addr4 = sockaddr_in()
        if inet_pton(AF_INET, ip, &addr4.sin_addr) == 1 {
            addr4.sin_family = sa_family_t(AF_INET)
            addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            let rc = withUnsafePointer(to: &addr4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size),
                                &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
                }
            }
            return rc == 0 ? nonEmpty(host) : nil
        }

        var addr6 = sockaddr_in6()
        if inet_pton(AF_INET6, ip, &addr6.sin6_addr) == 1 {
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            let rc = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in6>.size),
                                &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
                }
            }
            return rc == 0 ? nonEmpty(host) : nil
        }

        return nil
    }

    private static func nonEmpty(_ cString: [CChar]) -> String? {
        let bytes = cString.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self)
        return name.isEmpty ? nil : name
    }
}
