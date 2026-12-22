import Darwin
import Foundation

/// What a device on the local network says about itself.
public struct DeviceHints: Sendable, Equatable {
    /// Name candidates with how trustworthy they are (higher wins).
    var names: [String: Int] = [:]
    public var model: String?
    /// Readable services: "AirPlay", "Printer", …
    public var services: Set<String> = []

    public init() {}

    public var name: String? { names.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key }

    mutating func addName(_ name: String?, _ rank: Int) {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.count < 80,
              !["none", "localhost", "unknown", "(none)"].contains(name.lowercased()) else { return }
        names[name] = max(names[name] ?? 0, rank)
    }

    mutating func merge(_ other: DeviceHints) {
        names.merge(other.names) { max($0, $1) }
        model = model ?? other.model
        services.formUnion(other.services)
    }
}

/// Just enough DNS to ask devices who they are (mDNS / "Bonjour").
struct DNSMessage {
    struct Record: Equatable {
        enum Value: Equatable {
            case pointer(String), service(host: String), text([String: String]), other
        }
        let name: String
        let value: Value
    }
    let records: [Record]

    static let pointer: UInt16 = 12, text: UInt16 = 16, service: UInt16 = 33

    static func query(_ questions: [(name: String, type: UInt16)]) -> Data {
        var out = Data([0, 0, 0, 0, UInt8(questions.count >> 8), UInt8(questions.count & 255), 0, 0, 0, 0, 0, 0])
        for (name, type) in questions {
            for label in split(name) {
                let bytes = Data(label.utf8.prefix(63))
                out.append(UInt8(bytes.count)); out.append(bytes)
            }
            // 0x8001: internet class, "answer me directly".
            out.append(contentsOf: [0, UInt8(type >> 8), UInt8(type & 255), 0x80, 0x01])
        }
        return out
    }

    /// Names are kept as "label.label", with dots inside a label escaped.
    private static func split(_ name: String) -> [String] {
        var labels = [""], escaped = false
        for c in name {
            if escaped { labels[labels.count - 1].append(c); escaped = false }
            else if c == "\\" { escaped = true }
            else if c == "." { labels.append("") }
            else { labels[labels.count - 1].append(c) }
        }
        return labels.filter { !$0.isEmpty }
    }

    /// "Living Room._airplay._tcp.local" → "Living Room"
    static func firstLabel(_ name: String) -> String { split(name).first ?? "" }

    /// nil for anything malformed: this comes from any device on the network.
    init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count >= 12, b[2] & 0x80 != 0 else { return nil }
        func u16(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }

        func name(_ at: inout Int) -> String? {
            var labels: [String] = [], i = at, jumped = false, steps = 0
            while true {
                steps += 1
                guard i < b.count, steps < 64 else { return nil }
                let n = Int(b[i])
                if n == 0 { if !jumped { at = i + 1 }; break }
                if n & 0xC0 == 0xC0 {
                    guard i + 1 < b.count else { return nil }
                    if !jumped { at = i + 2; jumped = true }
                    i = (n & 0x3F) << 8 | Int(b[i + 1])
                    continue
                }
                guard n < 64, i + 1 + n <= b.count else { return nil }
                labels.append(String(decoding: b[(i + 1)..<(i + 1 + n)], as: UTF8.self)
                    .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ".", with: "\\."))
                i += 1 + n
            }
            return labels.joined(separator: ".")
        }

        var at = 12, found: [Record] = []
        for _ in 0..<u16(4) {
            guard name(&at) != nil, at + 4 <= b.count else { return nil }
            at += 4
        }
        for _ in 0..<(u16(6) + u16(8) + u16(10)) {
            guard let owner = name(&at), at + 10 <= b.count else { break }
            let type = UInt16(u16(at)), length = u16(at + 8)
            let start = at + 10, end = start + length
            guard end <= b.count else { break }
            var value = Record.Value.other
            switch type {
            case Self.pointer:
                var i = start
                if let target = name(&i) { value = .pointer(target) }
            case Self.service where length > 6:
                var i = start + 6
                if let host = name(&i) { value = .service(host: host) }
            case Self.text:
                var i = start, pairs: [String: String] = [:]
                while i < end {
                    let n = Int(b[i])
                    guard i + 1 + n <= end else { break }
                    let pair = String(decoding: b[(i + 1)..<(i + 1 + n)], as: UTF8.self)
                    if let eq = pair.firstIndex(of: "=") {
                        pairs[pair[..<eq].lowercased()] = String(pair[pair.index(after: eq)...])
                    }
                    i += 1 + n
                }
                value = .text(pairs)
            default: break
            }
            found.append(Record(name: owner, value: value))
            at = end
        }
        records = found
    }

    // MARK: - What the answers mean

    static let services: [(type: String, label: String?)] = [
        ("_airplay._tcp", "AirPlay"), ("_googlecast._tcp", "Chromecast"), ("_ipp._tcp", "Printer"),
        ("_printer._tcp", "Printer"), ("_pdl-datastream._tcp", "Printer"), ("_spotify-connect._tcp", "Spotify Connect"),
        ("_smb._tcp", "File sharing"), ("_ssh._tcp", "Remote login"), ("_rfb._tcp", "Screen sharing"), ("_hap._tcp", "HomeKit"),
        ("_matter._tcp", "Matter"), ("_androidtvremote2._tcp", "Android TV"), ("_amzn-wplay._tcp", "Amazon device"),
        ("_sonos._tcp", "Sonos"), ("_companion-link._tcp", nil), ("_mi-connect._udp", nil), ("_device-info._tcp", nil),
        ("_raop._tcp", nil),
    ]

    func apply(to hints: inout DeviceHints) {
        for record in records {
            let service = Self.services.first { record.name.contains($0.type) }
            if let label = service?.label { hints.services.insert(label) }
            switch record.value {
            case .pointer(let target):
                if record.name.hasSuffix("in-addr.arpa") {
                    hints.addName(Self.hostName(target), 2)
                } else if let service, target.hasSuffix(record.name) {
                    let instance = Self.firstLabel(target)
                    switch service.type {
                    case "_airplay._tcp", "_companion-link._tcp", "_smb._tcp", "_device-info._tcp", "_rfb._tcp", "_ssh._tcp":
                        hints.addName(instance, 4)
                    case "_ipp._tcp", "_printer._tcp", "_pdl-datastream._tcp", "_androidtvremote2._tcp", "_hap._tcp", "_sonos._tcp":
                        hints.addName(instance, 3)
                    case "_mi-connect._udp":
                        // {"nm":"POCO M3", …}
                        if let json = try? JSONSerialization.jsonObject(with: Data(instance.utf8)) as? [String: Any] {
                            hints.addName(json["nm"] as? String, 5)
                        }
                    default: break                       // ids, not names
                    }
                }
            case .service(let host):
                hints.addName(Self.hostName(host), 1)
            case .text(let pairs):
                if record.name.contains("_googlecast") {
                    hints.addName(pairs["fn"], 6)
                    hints.model = hints.model ?? pairs["md"]
                }
                if record.name.contains("_ipp") { hints.model = hints.model ?? pairs["ty"] }
                if record.name.contains("_airplay") || record.name.contains("_device-info") {
                    hints.model = hints.model ?? pairs["model"]
                }
            case .other: break
            }
        }
    }

    /// Drops ".local" and names that are only an address or id.
    private static func hostName(_ name: String) -> String? {
        let label = firstLabel(name)
        let id = label.replacingOccurrences(of: "-", with: "")
        return id.count >= 12 && id.allSatisfy(\.isHexDigit) ? nil : label
    }
}

/// Asks everything on the local network to introduce itself. Read-only.
public enum LANDiscovery {
    /// Bonjour: one question to everyone, plus one to each known address.
    public static func bonjour(localIP: String, devices: [String], seconds: Double = 4) async -> [String: DeviceHints] {
        await Task.detached { () -> [String: DeviceHints] in
            guard let socket = UDPSocket(localIP: localIP) else { return [:] }
            let everyone = DNSMessage.query(DNSMessage.services.map { ("\($0.type).local", DNSMessage.pointer) })
            func ask() {
                socket.send(everyone, to: "224.0.0.251", port: 5353)
                for ip in devices {
                    let reverse = ip.split(separator: ".").reversed().joined(separator: ".") + ".in-addr.arpa"
                    let question = DNSMessage.query([(reverse, DNSMessage.pointer)])
                    socket.send(question, to: ip, port: 5353)
                    socket.send(question, to: "224.0.0.251", port: 5353)
                    // Phones often answer a direct question but not the group's.
                    socket.send(everyone, to: ip, port: 5353)
                }
            }
            ask()
            var found: [String: DeviceHints] = [:], asked = Set<String>()
            let end = Date() + seconds
            var again = Date() + seconds / 2
            while Date() < end {
                if Date() > again { ask(); again = .distantFuture }
                guard let (data, ip) = socket.receive(), let message = DNSMessage(data) else { continue }
                message.apply(to: &found[ip, default: DeviceHints()])
                // Follow up on announced services for their model and name.
                for case .pointer(let instance) in message.records.map(\.value)
                where instance.hasSuffix(".local") && instance.contains("._") && asked.count < 300 && asked.insert(ip + instance).inserted {
                    socket.send(DNSMessage.query([(instance, DNSMessage.text), (instance, DNSMessage.service)]), to: ip, port: 5353)
                }
            }
            return found
        }.value
    }

    /// Windows PCs and file servers: ask for their NetBIOS name.
    public static func netBIOS(localIP: String, devices: [String]) async -> [String: String] {
        await Task.detached { () -> [String: String] in
            guard let socket = UDPSocket(localIP: localIP) else { return [:] }
            let query = Data([0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x20] + Array("CKAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".utf8) + [0, 0, 0x21, 0, 1])
            for ip in devices { socket.send(query, to: ip, port: 137) }
            var found: [String: String] = [:]
            let end = Date() + 2
            while Date() < end {
                if let (data, ip) = socket.receive(), let name = netBIOSName([UInt8](data)) { found[ip] = name }
            }
            return found
        }.value
    }

    static func netBIOSName(_ b: [UInt8]) -> String? {
        guard b.count > 57 else { return nil }
        for i in 0..<Int(b[56]) {
            let at = 57 + i * 18
            guard at + 18 <= b.count else { return nil }
            // Suffix 0 and not a group name = the computer's own name.
            if b[at + 15] == 0, b[at + 16] & 0x80 == 0 {
                let name = String(decoding: b[at..<(at + 15)], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : name
            }
        }
        return nil
    }

    /// UPnP: address → description page (router, TVs, media players).
    public static func upnp(localIP: String) async -> [String: URL] {
        await Task.detached { () -> [String: URL] in
            guard let socket = UDPSocket(localIP: localIP) else { return [:] }
            for target in ["upnp:rootdevice", "urn:schemas-upnp-org:device:InternetGatewayDevice:1"] {
                socket.send(Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(target)\r\n\r\n".utf8),
                            to: "239.255.255.250", port: 1900)
            }
            var found: [String: URL] = [:]
            let end = Date() + 3.5
            while Date() < end {
                guard let (data, ip) = socket.receive() else { continue }
                for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                where line.lowercased().hasPrefix("location:") {
                    // Only ever contact the device that answered.
                    if let url = URL(string: line.dropFirst(9).trimmingCharacters(in: .whitespaces)),
                       url.scheme == "http", url.host == ip { found[ip] = found[ip] ?? url }
                }
            }
            return found
        }.value
    }
}

/// A UDP socket on one network interface.
private final class UDPSocket {
    private let fd: Int32

    init?(localIP: String) {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var address = Self.address(localIP, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &address.sin_addr, socklen_t(MemoryLayout<in_addr>.size))
        var wait = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { if fd >= 0 { close(fd) } }

    private static func address(_ ip: String, _ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &a.sin_addr)
        return a
    }

    func send(_ data: Data, to ip: String, port: UInt16) {
        var a = Self.address(ip, port)
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// The next packet and who sent it, or nil after a short wait.
    func receive() -> (Data, String)? {
        var buffer = [UInt8](repeating: 0, count: 9000)
        var from = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &size) }
        }
        guard n > 0 else { return nil }
        return (Data(buffer[0..<n]), String(cString: inet_ntoa(from.sin_addr)))
    }
}
