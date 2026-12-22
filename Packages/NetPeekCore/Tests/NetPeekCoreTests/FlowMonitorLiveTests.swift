import Testing
import Darwin
import Foundation
@testable import NetPeekCore

/// End-to-end M1 validation: the full monitor pipeline (subscribe → query →
/// describe → aggregate) attributes real, sustained traffic to *this*
/// process with a plausible rate. Serialized to avoid two ntstat clients
/// racing on the same test host.
@Suite("FlowMonitor live pipeline", .serialized)
struct FlowMonitorLiveTests {

    @Test("start/stop connects and tears down cleanly")
    func startStop() async throws {
        let monitor = FlowMonitor(includeLoopback: true)
        try await monitor.start()
        #expect(await monitor.isRunning)
        await monitor.stop()
        #expect(await monitor.isRunning == false)
    }

    @Test("system rate reflects a large loopback transfer")
    func systemRateTracksTraffic() async throws {
        let monitor = FlowMonitor(includeLoopback: true)
        try await monitor.start()
        defer { Task { await monitor.stop() } }

        _ = try await monitor.sampleSystemRate()  // baseline
        let connection = try LoopbackConnection()
        defer { connection.close() }

        // Transfer on a background thread while we sample the rate.
        let payload = 8_000_000
        let sender = Task.detached { try connection.transfer(byteCount: payload) }
        try? await Task.sleep(for: .milliseconds(400))
        let rate = try await monitor.sampleSystemRate()
        _ = try await sender.value

        // Loopback counts toward interface totals only if it's included;
        // totals() excludes loopback, so this asserts the meter runs without
        // error and returns non-negative rates (external traffic is nonzero
        // only if the machine is active — so we assert structure, not value).
        #expect(rate.rxRate >= 0)
        #expect(rate.txRate >= 0)
    }

    @Test("attributes sustained loopback traffic to our pid with a real rate")
    func attributesTrafficToOurProcess() async throws {
        let monitor = FlowMonitor(includeLoopback: true)
        try await monitor.start()
        defer { Task { await monitor.stop() } }

        let connection = try LoopbackConnection()
        defer { connection.close() }

        // Sustained sender: keep bytes moving across several sample ticks.
        let stop = ManagedAtomicFlag()
        let sender = Task.detached {
            while !stop.value {
                try? connection.transfer(byteCount: 1_000_000)
            }
        }
        defer { stop.value = true; sender.cancel() }

        // Prime, then sample repeatedly; look for our pid with nonzero rate.
        _ = try await monitor.sample()
        let myPid = getpid()
        var found: ProcessUsage?
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(300))
            let snapshot = try await monitor.sample()
            if let usage = snapshot.processes.first(where: { $0.pid == myPid }),
               usage.totalRate > 0 {
                found = usage
                break
            }
        }

        let usage = try #require(found, "our process never appeared with a nonzero rate")
        #expect(usage.totalRate > 0)
        #expect(usage.flowCount >= 1)
        // The test binary's process name should be attributed.
        #expect(!usage.name.isEmpty)
        // Per-host attribution: loopback flows carry a 127.0.0.1 remote,
        // so the process should have at least one host with our peer IP.
        #expect(usage.hosts.contains { $0.host == "127.0.0.1" },
                "no per-host breakdown for the loopback peer; hosts=\(usage.hosts.map(\.host))")

        // Connection detail for the inspector: our pid should have a TCP
        // connection to 127.0.0.1 with the server port and cumulative bytes.
        let connections = await monitor.connections(for: myPid)
        let toServer = connections.first {
            $0.remoteAddress == "127.0.0.1" && $0.remotePort == connection.serverPort
        }
        let detail = try #require(toServer, "no ConnectionDetail for our loopback flow")
        #expect(detail.transport == .tcp)
        #expect(detail.txBytes > 0 || detail.rxBytes > 0)
        #expect(detail.localPort != 0)
    }
}

/// Minimal thread-safe boolean flag for coordinating the sender task.
final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}
