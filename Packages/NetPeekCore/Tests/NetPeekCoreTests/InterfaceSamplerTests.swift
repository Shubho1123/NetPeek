import Testing
import Darwin
@testable import NetPeekCore

@Suite("InterfaceSampler (sysctl NET_RT_IFLIST2)")
struct InterfaceSamplerTests {

    @Test("snapshot lists interfaces including loopback")
    func snapshotListsInterfaces() throws {
        let interfaces = try InterfaceSampler.snapshot()
        #expect(!interfaces.isEmpty)
        #expect(interfaces.contains { $0.isLoopback }, "no loopback interface found")
        #expect(interfaces.allSatisfy { !$0.name.isEmpty })
    }

    @Test("snapshot walks past loopback to physical interfaces")
    func snapshotIncludesNonLoopback() throws {
        // Regression guard: the message walk once broke after lo0 (it
        // required every message to be as large as an if_msghdr, but the
        // trailing RTM_NEWADDR messages are smaller), so only loopback was
        // parsed and the external total was a constant 0. Any Mac has real
        // interfaces beyond lo0.
        let interfaces = try InterfaceSampler.snapshot()
        #expect(interfaces.count > 1, "only \(interfaces.count) interface(s) parsed — walk stopped early")
        #expect(interfaces.contains { !$0.isLoopback }, "no non-loopback interface parsed")

        // A machine with any network history has non-zero external bytes;
        // this is the exact value the summary cards read.
        let external = try InterfaceSampler.totals()
        #expect(external.rxBytes > 0 || external.txBytes > 0,
                "external totals are zero — physical interface counters not read")
    }

    @Test("known loopback traffic moves the 64-bit counters")
    func loopbackTrafficMovesCounters() throws {
        let payload = 2_000_000
        let before = try InterfaceSampler.totals(includeLoopback: true)

        let connection = try LoopbackConnection()
        defer { connection.close() }
        try connection.transfer(byteCount: payload)

        let after = try InterfaceSampler.totals(includeLoopback: true)
        // Concurrent traffic can only inflate the delta, so ≥ is exact-safe.
        #expect(after.rxBytes >= before.rxBytes + UInt64(payload),
                "rx delta \(after.rxBytes - before.rxBytes) < \(payload)")
        #expect(after.txBytes >= before.txBytes + UInt64(payload),
                "tx delta \(after.txBytes - before.txBytes) < \(payload)")
    }

    @Test("default totals exclude loopback")
    func defaultTotalsExcludeLoopback() throws {
        let all = try InterfaceSampler.totals(includeLoopback: true)
        let external = try InterfaceSampler.totals()
        #expect(external.rxBytes <= all.rxBytes)
        #expect(external.txBytes <= all.txBytes)
    }

    @Test("interface names resolve without a syscall storm")
    func namesAreParsedNotLookedUp() throws {
        // Names must come from the routing dump's sockaddr_dl, not from
        // if_indextoname (whose macOS impl runs getifaddrs per call — an
        // O(N²) trap that once cost the idle CPU budget). This is a coarse
        // regression guard: 1000 snapshots must stay well under a second.
        let interfaces = try InterfaceSampler.snapshot()
        #expect(interfaces.contains { $0.name == "lo0" }, "loopback name not parsed")

        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            for _ in 0..<1000 { _ = try InterfaceSampler.snapshot() }
        }
        #expect(elapsed < .seconds(1),
                "1000 snapshots took \(elapsed) — name resolution likely regressed to a syscall")
    }
}
