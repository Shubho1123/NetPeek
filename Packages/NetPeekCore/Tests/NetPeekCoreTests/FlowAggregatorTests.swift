import Testing
import Darwin
@testable import NetPeekCore

@Suite("FlowAggregator (pure rate math)")
struct FlowAggregatorTests {

    private func sample(_ rx: UInt64, _ tx: UInt64) -> FlowAggregator.CountSample {
        .init(rx: rx, tx: tx)
    }

    @Test("sums deltas per pid and converts to per-second rates")
    func sumsPerPid() {
        // Two flows owned by pid 42, one by pid 7, over 2 seconds.
        let previous: [UInt64: FlowAggregator.CountSample] = [
            1: sample(0, 0), 2: sample(100, 0), 3: sample(0, 0),
        ]
        let current: [UInt64: FlowAggregator.CountSample] = [
            1: sample(2000, 500), 2: sample(1100, 0), 3: sample(0, 4000),
        ]
        let descriptors: [UInt64: FlowDescriptor] = [
            1: .init(pid: 42, processName: "Safari"),
            2: .init(pid: 42, processName: "Safari"),
            3: .init(pid: 7, processName: "curl"),
        ]
        let result = FlowAggregator.processes(
            previous: previous, current: current, descriptors: descriptors, elapsed: 2)

        let safari = try! #require(result.first { $0.pid == 42 })
        // rx: (2000-0) + (1100-100) = 3000 over 2s = 1500/s. tx: 500 over 2s = 250/s.
        #expect(safari.rxRate == 1500)
        #expect(safari.txRate == 250)
        #expect(safari.flowCount == 2)

        let curl = try! #require(result.first { $0.pid == 7 })
        #expect(curl.rxRate == 0)
        #expect(curl.txRate == 2000)  // 4000 over 2s
    }

    @Test("new flow (no previous sample) contributes nothing yet")
    func newFlowIgnored() {
        let result = FlowAggregator.processes(
            previous: [:],
            current: [1: sample(9999, 9999)],
            descriptors: [1: .init(pid: 1, processName: "x")],
            elapsed: 1)
        #expect(result.isEmpty)
    }

    @Test("counter reset yields 0, not a spurious spike")
    func counterResetClamped() {
        let result = FlowAggregator.processes(
            previous: [1: sample(1_000_000, 1_000_000)],
            current: [1: sample(10, 10)],  // srcref recycled: counters dropped
            descriptors: [1: .init(pid: 5, processName: "x")],
            elapsed: 1)
        let usage = try! #require(result.first)
        #expect(usage.rxRate == 0)
        #expect(usage.txRate == 0)
    }

    @Test("undescribed flows are grouped under pid 0 but still counted")
    func undescribedGrouped() {
        let result = FlowAggregator.processes(
            previous: [1: sample(0, 0)],
            current: [1: sample(500, 0)],
            descriptors: [:],
            elapsed: 1)
        let usage = try! #require(result.first)
        #expect(usage.pid == 0)
        #expect(usage.rxRate == 500)
    }

    @Test("results sorted by total rate descending")
    func sortedByRate() {
        let result = FlowAggregator.processes(
            previous: [1: sample(0, 0), 2: sample(0, 0)],
            current: [1: sample(100, 0), 2: sample(900, 0)],
            descriptors: [
                1: .init(pid: 1, processName: "a"),
                2: .init(pid: 2, processName: "b"),
            ],
            elapsed: 1)
        #expect(result.map(\.pid) == [2, 1])
    }

    @Test("aggregates per-host within a process, sorted by rate")
    func perHostBreakdown() {
        // pid 5, two flows to hostA and one to hostB, over 1 second.
        let previous: [UInt64: FlowAggregator.CountSample] = [
            1: sample(0, 0), 2: sample(0, 0), 3: sample(0, 0),
        ]
        let current: [UInt64: FlowAggregator.CountSample] = [
            1: sample(1000, 0), 2: sample(500, 0), 3: sample(4000, 0),
        ]
        let descriptors: [UInt64: FlowDescriptor] = [
            1: .init(pid: 5, processName: "Safari", remoteAddress: "1.1.1.1"),
            2: .init(pid: 5, processName: "Safari", remoteAddress: "1.1.1.1"),
            3: .init(pid: 5, processName: "Safari", remoteAddress: "2.2.2.2"),
        ]
        let result = FlowAggregator.processes(
            previous: previous, current: current, descriptors: descriptors, elapsed: 1)

        let safari = try! #require(result.first { $0.pid == 5 })
        #expect(safari.hosts.count == 2)
        // hostB (2.2.2.2) has 4000 B/s, hostA (1.1.1.1) has 1500 B/s → sorted.
        #expect(safari.hosts.map(\.host) == ["2.2.2.2", "1.1.1.1"])
        #expect(safari.hosts[0].rxRate == 4000)
        #expect(safari.hosts[1].rxRate == 1500)
    }

    @Test("flows without a remote address contribute no host rows")
    func noHostWhenAddressMissing() {
        let result = FlowAggregator.processes(
            previous: [1: sample(0, 0)],
            current: [1: sample(500, 0)],
            descriptors: [1: .init(pid: 5, processName: "x")],
            elapsed: 1)
        #expect(result.first?.hosts.isEmpty == true)
    }

    @Test("zero elapsed returns empty rather than dividing by zero")
    func zeroElapsed() {
        let result = FlowAggregator.processes(
            previous: [1: sample(0, 0)],
            current: [1: sample(100, 0)],
            descriptors: [:],
            elapsed: 0)
        #expect(result.isEmpty)
    }
}
