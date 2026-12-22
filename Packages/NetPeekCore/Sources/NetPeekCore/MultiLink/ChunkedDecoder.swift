import Foundation

/// Decodes an HTTP/1.1 `Transfer-Encoding: chunked` body as it arrives (used
/// by servers that build a file on the fly and don't know its size).
struct ChunkedDecoder {
    private enum State { case size, data(Int), dataEnd, trailer }
    private var state = State.size
    private var buffer = Data()
    private(set) var finished = false

    mutating func feed(_ piece: Data) throws -> Data {
        buffer.append(piece)
        var out = Data()
        while !finished {
            switch state {
            case .size:
                guard let line = try takeLine() else { return out }
                let hex = line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
                guard let size = Int(hex, radix: 16), size >= 0 else { throw HTTPRangeClient.ClientError.malformedResponse }
                state = size == 0 ? .trailer : .data(size)
            case .data(let left):
                guard !buffer.isEmpty else { return out }
                let part = buffer.prefix(left)
                out.append(part)
                buffer = Data(buffer.dropFirst(part.count))
                state = part.count == left ? .dataEnd : .data(left - part.count)
            case .dataEnd:
                guard let line = try takeLine() else { return out }
                guard line.isEmpty else { throw HTTPRangeClient.ClientError.malformedResponse }
                state = .size
            case .trailer:
                guard let line = try takeLine() else { return out }
                if line.isEmpty { finished = true }
            }
        }
        return out
    }

    private mutating func takeLine() throws -> String? {
        guard let end = buffer.range(of: Data("\r\n".utf8)) else {
            if buffer.count > 16 * 1024 { throw HTTPRangeClient.ClientError.malformedResponse }
            return nil
        }
        let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        buffer = Data(buffer[end.upperBound...])
        return line
    }
}
