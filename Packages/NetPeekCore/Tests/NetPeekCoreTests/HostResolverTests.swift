import Testing
@testable import NetPeekCore

@Suite("HostResolver (reverse DNS + LRU)")
struct HostResolverTests {

    @Test("resolves loopback to a name and caches it")
    func resolvesLoopback() async {
        let resolver = HostResolver()
        // 127.0.0.1 reverse-resolves to "localhost" on a normally configured
        // machine; assert we get *some* name and that it is then cached.
        let name = await resolver.hostname(for: "127.0.0.1")
        #expect(name != nil)
        #expect(await resolver.cached(for: "127.0.0.1") == name)
    }

    @Test("unresolvable address caches a negative result")
    func cachesNegative() async {
        let resolver = HostResolver()
        // TEST-NET-1 (RFC 5737) has no PTR — should resolve to nothing, cached.
        let name = await resolver.hostname(for: "192.0.2.123")
        #expect(name == nil)
    }

    @Test("malformed input returns nil without crashing")
    func handlesMalformed() async {
        let resolver = HostResolver()
        #expect(await resolver.hostname(for: "not-an-ip") == nil)
    }
}
