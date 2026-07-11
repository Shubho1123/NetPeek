import Testing
import Darwin
@testable import NetPeekCore

@Suite("NTStat descriptor parsing")
struct DescriptorParsingTests {

    /// Build a synthetic descriptor payload with pid @16, name @212, and an
    /// optional IPv4 remote sockaddr @168.
    private func descriptor(
        pid: UInt32, name: String, length: Int = 360,
        remoteIPv4: (a: UInt8, b: UInt8, c: UInt8, d: UInt8)? = nil, remotePort: UInt16 = 0,
        localPort: UInt16 = 0
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: length)
        withUnsafeBytes(of: pid.littleEndian) { src in
            for i in 0..<4 { bytes[16 + i] = src[i] }
        }
        if localPort != 0 {
            bytes[140 + 1] = UInt8(AF_INET)          // local sin_family
            bytes[140 + 2] = UInt8(localPort >> 8)   // local sin_port (big-endian)
            bytes[140 + 3] = UInt8(localPort & 0xFF)
        }
        if let ip = remoteIPv4 {
            bytes[168 + 1] = UInt8(AF_INET)          // sin_family
            bytes[168 + 2] = UInt8(remotePort >> 8)  // sin_port (big-endian)
            bytes[168 + 3] = UInt8(remotePort & 0xFF)
            bytes[168 + 4] = ip.a
            bytes[168 + 5] = ip.b
            bytes[168 + 6] = ip.c
            bytes[168 + 7] = ip.d
        }
        let nameBytes = Array(name.utf8)
        for (i, b) in nameBytes.enumerated() where 212 + i < length { bytes[212 + i] = b }
        return bytes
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

    @Test("payload with pid but no room for name still yields the pid")
    func pidOnlyWhenShort() {
        var bytes = [UInt8](repeating: 0, count: 32)
        withUnsafeBytes(of: UInt32(99).littleEndian) { src in
            for i in 0..<4 { bytes[16 + i] = src[i] }
        }
        #expect(NTStatClient.parseDescriptor(bytes) == FlowDescriptor(pid: 99, processName: ""))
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
