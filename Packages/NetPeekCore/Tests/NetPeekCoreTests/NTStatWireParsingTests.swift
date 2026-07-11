import Testing
@testable import NetPeekCore

/// Deterministic tests of the adaptive wire parser — synthetic buffers,
/// no kernel. Both known SRC_COUNTS layouts (with/without event_flags)
/// must parse to the same result.
@Suite("NTStat wire parsing")
struct NTStatWireParsingTests {

    private func header(context: UInt64, type: UInt32, length: UInt16) -> [UInt8] {
        var bytes = [UInt8]()
        bytes.append(contentsOf: withUnsafeBytes(of: context.littleEndian, Array.init))
        bytes.append(contentsOf: withUnsafeBytes(of: type.littleEndian, Array.init))
        bytes.append(contentsOf: withUnsafeBytes(of: length.littleEndian, Array.init))
        bytes.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian, Array.init)) // flags
        return bytes
    }

    private func parse(_ bytes: [UInt8]) -> [NTStatEvent] {
        bytes.withUnsafeBytes { NTStatClient.parseEvents($0) }
    }

    @Test("SRC_ADDED: leading srcref @16, provider @24 (real layout)")
    func srcAdded() {
        var msg = header(context: 0, type: 10001, length: 32)
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(0xABCD).littleEndian, Array.init)) // srcref @16
        msg.append(contentsOf: withUnsafeBytes(of: UInt32(2).littleEndian, Array.init))      // provider @24
        msg.append(contentsOf: [0, 0, 0, 0])                                                 // padding
        #expect(msg.count == 32)
        #expect(parse(msg) == [.srcAdded(srcRef: 0xABCD, provider: 2)])
    }

    @Test("SRC_COUNTS modern layout (event_flags present, length 144)")
    func srcCountsModern() {
        var msg = header(context: 0, type: 10004, length: 144)
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(7).littleEndian, Array.init))   // srcref
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(0).littleEndian, Array.init))   // event_flags
        // nstat_counts: rxpackets, rxbytes, txpackets, txbytes, then 6×u64 + 8×u32
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(10).littleEndian, Array.init))
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(1234).littleEndian, Array.init))
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(20).littleEndian, Array.init))
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(5678).littleEndian, Array.init))
        msg.append(contentsOf: [UInt8](repeating: 0, count: 6 * 8 + 8 * 4))
        #expect(msg.count == 144)
        #expect(parse(msg) == [.counts(srcRef: 7, rxBytes: 1234, txBytes: 5678)])
    }

    @Test("SRC_COUNTS legacy layout (no event_flags, length 136)")
    func srcCountsLegacy() {
        var msg = header(context: 0, type: 10004, length: 136)
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(9).littleEndian, Array.init))   // srcref
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(1).littleEndian, Array.init))   // rxpackets
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(111).littleEndian, Array.init)) // rxbytes
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(2).littleEndian, Array.init))   // txpackets
        msg.append(contentsOf: withUnsafeBytes(of: UInt64(222).littleEndian, Array.init)) // txbytes
        msg.append(contentsOf: [UInt8](repeating: 0, count: 6 * 8 + 8 * 4))
        #expect(msg.count == 136)
        #expect(parse(msg) == [.counts(srcRef: 9, rxBytes: 111, txBytes: 222)])
    }

    @Test("success/error responses carry context; multiple messages per datagram")
    func responsesAndSequencing() {
        var buf = header(context: 42, type: 0, length: 16)                                 // SUCCESS
        var errMsg = header(context: 43, type: 1, length: 24)
        errMsg.append(contentsOf: withUnsafeBytes(of: UInt32(22).littleEndian, Array.init)) // EINVAL
        errMsg.append(contentsOf: [0, 0, 0, 0])
        buf.append(contentsOf: errMsg)
        #expect(parse(buf) == [.success(context: 42), .failure(context: 43, code: 22)])
    }

    @Test("unknown types and truncated buffers don't crash or misparse")
    func defensiveParsing() {
        let unknown = header(context: 0, type: 99999, length: 16)
        #expect(parse(unknown) == [.unknown(type: 99999)])
        // Truncated header: silently ignored.
        #expect(parse([1, 2, 3]).isEmpty)
        // Length overruns buffer: consumed defensively, no crash.
        let overrun = header(context: 5, type: 0, length: 60000)
        #expect(parse(overrun) == [.success(context: 5)])
    }
}
