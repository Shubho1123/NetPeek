import Testing
import Darwin
@testable import NetPeekCore

/// M0 exit criteria (design §8): prove — against the live kernel on this
/// OS — that ntstat yields per-flow byte counts with PID attribution,
/// unprivileged. If this suite fails, the §3.2 fallback discussion reopens.
///
/// Strategy (validated by the M0 probes): generate a known amount of
/// loopback traffic on a unique ephemeral port, then locate *our* flow by
/// scanning the bulk source descriptors for that port. Uses wildcard
/// (all-sources) requests, each terminated by the kernel's SUCCESS for the
/// request context — the per-source request path has no SUCCESS ack and is
/// far slower, so production and tests both use the bulk form.
@Suite("NTStat live kernel validation", .serialized)
struct NTStatLiveTests {

    @Test("connects to com.apple.network.statistics unprivileged")
    func connects() throws {
        let client = NTStatClient()
        defer { client.close() }
        try client.connect()
        #expect(client.isConnected)
    }

    @Test("at least one provider accepts ADD_ALL_SRCS (56-byte layout)")
    func subscribeSucceeds() throws {
        let client = NTStatClient()
        defer { client.close() }
        try client.connect()

        var accepted: [NTStatProvider] = []
        for provider in NTStatProvider.allCases {
            let context = try client.subscribeAllSources(provider: provider)
            let (_, response) = try client.collect(untilResponseTo: context)
            if case .success = response { accepted.append(provider) }
        }
        #expect(!accepted.isEmpty,
                "no ntstat provider accepted ADD_ALL_SRCS — layout drift (design §3.2)")
    }

    @Test("byte-accurate per-flow counts with PID attribution for known loopback traffic")
    func perFlowCountsWithPIDAttribution() throws {
        let payload = 2_000_000
        let client = NTStatClient()
        defer { client.close() }
        try client.connect()

        // Register sources for every provider (fully consume each SUCCESS).
        var subscribed = false
        for provider in NTStatProvider.allCases {
            let context = try client.subscribeAllSources(provider: provider)
            let (_, response) = try client.collect(untilResponseTo: context)
            if case .success = response { subscribed = true }
        }
        try #require(subscribed, "no provider accepted subscription")

        // Known traffic on a unique server port → an identifiable flow.
        let connection = try LoopbackConnection()
        defer { connection.close() }
        try connection.transfer(byteCount: payload)
        // Let the kernel register the new flow before we enumerate.
        _ = try client.drain(deadlineSeconds: 1)

        // Bulk-fetch all source descriptors; find ours by the unique port,
        // and confirm our pid is attributed to it.
        let portPattern = withUnsafeBytes(of: connection.serverPort.bigEndian, Array.init)
        let pidPattern = withUnsafeBytes(of: UInt32(bitPattern: getpid()).littleEndian, Array.init)
        let descContext = try client.requestDescription(srcRef: NTStatClient.srcRefAll)
        let (descEvents, descResponse) = try client.collect(untilResponseTo: descContext)
        try #require(descResponse != nil, "GET_SRC_DESC(all) did not complete")

        var ourFlows = Set<UInt64>()
        var pidAttributed = false
        for case let .sourceDescription(srcRef, bytes) in descEvents
        where contains(bytes, pattern: portPattern) {
            ourFlows.insert(srcRef)
            if contains(bytes, pattern: pidPattern) { pidAttributed = true }
        }
        try #require(!ourFlows.isEmpty,
                     "our loopback flow (port \(connection.serverPort)) not found in ntstat")
        #expect(pidAttributed, "our pid not attributed to the loopback flow")

        // Bulk-fetch all counts; sum rx+tx over our flows. Loopback carries
        // the payload once in each direction across the two flow endpoints,
        // so the total must be at least the payload we sent.
        let countsContext = try client.queryCounts()
        let (countEvents, countResponse) = try client.collect(untilResponseTo: countsContext)
        try #require(countResponse != nil, "QUERY_SRC(all) did not complete")

        var totalBytes: UInt64 = 0
        for case let .counts(srcRef, rx, tx) in countEvents where ourFlows.contains(srcRef) {
            totalBytes += rx + tx
        }
        #expect(totalBytes >= UInt64(payload),
                "per-flow counts \(totalBytes) < payload \(payload) — counts not byte-accurate")
    }

    private func contains(_ haystack: [UInt8], pattern: [UInt8]) -> Bool {
        guard haystack.count >= pattern.count, !pattern.isEmpty else { return false }
        return (0...(haystack.count - pattern.count)).contains { start in
            haystack[start..<(start + pattern.count)].elementsEqual(pattern)
        }
    }
}
