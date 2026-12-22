import Testing
import Darwin
@testable import NetPeekCore

@Suite("NTStat descriptor parsing")
struct DescriptorParsingTests {

    /// A synthetic payload shaped like the kernel's.
    private func descriptor(
        pid: UInt32, name: String, layout: NTStatClient.DescriptorLayout = NTStatClient.tcpLayout,
        remoteIPv4: (a: UInt8, b: UInt8, c: UInt8, d: UInt8) = (0, 0, 0, 0), remotePort: UInt16 = 0,
        localPort: UInt16 = 0
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 376)
        func put(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { for i in 0..<4 { bytes[offset + i] = $0[i] } }
        }
        put(273_062, at: 16)                         // the "unique" id: a decoy
        put(pid, at: layout.pid)
        for (offset, port) in [(layout.local, localPort), (layout.remote, remotePort)] {
            bytes[offset] = 16
            bytes[offset + 1] = UInt8(AF_INET)
            bytes[offset + 2] = UInt8(port >> 8)     // big-endian
            bytes[offset + 3] = UInt8(port & 0xFF)
        }
        for (i, b) in [remoteIPv4.a, remoteIPv4.b, remoteIPv4.c, remoteIPv4.d].enumerated() { bytes[layout.remote + 4 + i] = b }
        for (i, b) in name.utf8.enumerated() { bytes[layout.name + i] = b }
        return bytes
    }

    @Test("UDP records, laid out differently, are read too")
    func readsUDP() {
        let parsed = NTStatClient.parseDescriptor(descriptor(
            pid: 719, name: "Google Chrome He", layout: NTStatClient.udpLayout,
            remoteIPv4: (142, 250, 1, 1), remotePort: 443, localPort: 50123))
        #expect(parsed == FlowDescriptor(pid: 719, processName: "Google Chrome He",
                                         remoteAddress: "142.250.1.1", remotePort: 443, localPort: 50123))
    }

    @Test("extracts pid and process name at the pinned offsets")
    func extractsPidAndName() {
        let parsed = NTStatClient.parseDescriptor(descriptor(pid: 4321, name: "Safari"))
        #expect(parsed?.pid == 4321)
        #expect(parsed?.processName == "Safari")
        #expect(parsed?.remoteAddress == nil)  // no sockaddr in this payload
    }

    @Test("extracts remote IPv4 endpoint at offset 168")
    func extractsRemoteEndpoint() {
        let payload = descriptor(pid: 100, name: "curl",
                                 remoteIPv4: (140, 82, 121, 4), remotePort: 443)
        let parsed = NTStatClient.parseDescriptor(payload)
        #expect(parsed?.remoteAddress == "140.82.121.4")
        #expect(parsed?.remotePort == 443)
    }

    @Test("unspecified address (0.0.0.0) yields no remote endpoint")
    func ignoresUnspecifiedAddress() {
        let payload = descriptor(pid: 100, name: "x",
                                 remoteIPv4: (0, 0, 0, 0), remotePort: 0)
        #expect(NTStatClient.parseDescriptor(payload)?.remoteAddress == nil)
    }

    @Test("local port is read even when the local address is unspecified")
    func extractsLocalPort() {
        let payload = descriptor(pid: 100, name: "curl",
                                 remoteIPv4: (1, 2, 3, 4), remotePort: 443, localPort: 52000)
        let parsed = NTStatClient.parseDescriptor(payload)
        #expect(parsed?.localPort == 52000)
        #expect(parsed?.remotePort == 443)
    }

    @Test("an unknown layout is left unattributed")
    func unknownLayout() {
        #expect(NTStatClient.parseDescriptor([UInt8](repeating: 7, count: 376)) == nil)
    }

    @Test("rejects too-short payloads and pid 0")
    func rejectsInvalid() {
        #expect(NTStatClient.parseDescriptor([1, 2, 3]) == nil)
        #expect(NTStatClient.parseDescriptor(descriptor(pid: 0, name: "x")) == nil)
    }

    @Test("non-ASCII garbage at the name offset is dropped, pid kept")
    func garbageNameDropped() {
        var bytes = descriptor(pid: 500, name: "")
        for i in 0..<8 { bytes[212 + i] = 0xFF }  // invalid UTF-8 / non-ASCII
        let parsed = try! #require(NTStatClient.parseDescriptor(bytes))
        #expect(parsed.pid == 500)
        #expect(parsed.processName.isEmpty)
    }
}
