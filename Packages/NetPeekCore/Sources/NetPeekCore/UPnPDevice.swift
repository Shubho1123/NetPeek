import Foundation

/// A device's own description page (UPnP), and for routers the standard
/// controls that work without the admin password.
public struct UPnPDevice: Sendable, Equatable {
    public let name: String?
    public let maker: String?
    public let model: String?
    public let summary: String?
    public let version: String?
    let location: URL
    /// Service type → control address.
    let controls: [String: URL]

    public struct InternetStatus: Sendable, Equatable {
        public var connected: Bool?
        public var address: String?
        /// Private or carrier-shared: the provider puts another router in front.
        public var isSharedAddress: Bool { address.map(UPnPDevice.isShared) ?? false }
    }

    /// A port the router lets the internet reach a device through.
    public struct OpenPort: Sendable, Equatable, Identifiable {
        public let port: String
        public let kind: String          // TCP or UDP
        public let device: String
        public let label: String
        let remoteHost: String
        public var id: String { "\(kind)\(port)\(remoteHost)" }
    }

    public enum Failure: Error { case refused }

    public static func load(_ location: URL) async -> UPnPDevice? {
        guard let (data, _) = try? await session.data(from: location), data.count < 512 * 1024 else { return nil }
        return UPnPDevice(xml: data, location: location)
    }

    init?(xml: Data, location: URL) {
        let elements = XMLElements.parse(xml)
        func first(_ name: String) -> String? { elements.first { $0.name == name && !$0.text.isEmpty }?.text }
        guard elements.contains(where: { $0.name == "deviceType" || $0.name == "friendlyName" }) else { return nil }
        self.location = location
        name = first("friendlyName")
        maker = first("manufacturer")
        model = first("modelName")
        summary = first("modelDescription")
        version = first("modelNumber")
        var controls: [String: URL] = [:], type: String?
        for element in elements {
            if element.name == "serviceType" { type = element.text }
            if element.name == "controlURL", let service = type,
               let url = URL(string: element.text, relativeTo: location)?.absoluteURL, url.host == location.host {
                controls[service] = url
                type = nil
            }
        }
        self.controls = controls
    }

    private var internet: (type: String, url: URL)? {
        controls.first { $0.key.contains(":WANIPConnection:") || $0.key.contains(":WANPPPConnection:") }.map { ($0.key, $0.value) }
    }
    public var isRouter: Bool { internet != nil }

    public func internetStatus() async -> InternetStatus {
        async let status = try? call("GetStatusInfo")
        async let address = try? call("GetExternalIPAddress")
        return InternetStatus(connected: await status?["NewConnectionStatus"].map { $0 == "Connected" },
                              address: await address?["NewExternalIPAddress"].flatMap { $0.isEmpty ? nil : $0 })
    }

    public func openPorts() async -> [OpenPort] {
        var ports: [OpenPort] = []
        for index in 0..<100 {
            guard let r = try? await call("GetGenericPortMappingEntry", [("NewPortMappingIndex", "\(index)")]),
                  let port = r["NewExternalPort"], let kind = r["NewProtocol"] else { break }
            ports.append(OpenPort(port: port, kind: kind, device: r["NewInternalClient"] ?? "",
                                  label: r["NewPortMappingDescription"] ?? "", remoteHost: r["NewRemoteHost"] ?? ""))
        }
        return ports
    }

    /// Stops the internet from reaching a device through this port.
    public func close(_ port: OpenPort) async throws {
        _ = try await call("DeletePortMapping", [("NewRemoteHost", port.remoteHost), ("NewExternalPort", port.port), ("NewProtocol", port.kind)])
    }

    private func call(_ action: String, _ arguments: [(String, String)] = []) async throws -> [String: String] {
        guard let internet else { throw Failure.refused }
        let body = arguments.map { "<\($0.0)>\(Self.escape($0.1))</\($0.0)>" }.joined()
        var request = URLRequest(url: internet.url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(internet.type)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        request.httpBody = Data("""
        <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
        <u:\(action) xmlns:u="\(Self.escape(internet.type))">\(body)</u:\(action)></s:Body></s:Envelope>
        """.utf8)
        let (data, response) = try await Self.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.refused }
        let elements = XMLElements.parse(data)
        guard !elements.contains(where: { $0.name == "Fault" }) else { throw Failure.refused }
        return Dictionary(elements.map { ($0.name, $0.text) }, uniquingKeysWith: { a, _ in a })
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func isShared(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168) || (p[0] == 100 && (64...127).contains(p[1]))
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        return URLSession(configuration: c)
    }()
}

/// Flat list of XML elements in document order, namespaces dropped.
private final class XMLElements: NSObject, XMLParserDelegate {
    private var found: [(name: String, text: String)] = []
    private var open: [Int] = []

    static func parse(_ data: Data) -> [(name: String, text: String)] {
        let delegate = XMLElements()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.found.map { ($0.name, $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        open.append(found.count)
        found.append((name.split(separator: ":").last.map(String.init) ?? name, ""))
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if let i = open.last { found[i].text += string } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { open.removeLast() }
}
