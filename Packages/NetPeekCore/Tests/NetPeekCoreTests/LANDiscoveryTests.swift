import Foundation
import Testing
@testable import NetPeekCore

@Suite("Devices on the network")
struct LANDiscoveryTests {
    private func name(_ s: [String]) -> [UInt8] { s.flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0] }
    private func record(_ owner: [UInt8], _ type: UInt8, _ data: [UInt8]) -> [UInt8] {
        owner + [0, type, 0, 1, 0, 0, 0, 60, UInt8(data.count >> 8), UInt8(data.count & 255)] + data
    }
    private func hints(_ records: [[UInt8]]) -> DeviceHints {
        var h = DeviceHints()
        DNSMessage(Data([0, 0, 0x84, 0, 0, 0, 0, UInt8(records.count), 0, 0, 0, 0] + records.flatMap { $0 }))?.apply(to: &h)
        return h
    }

    @Test("reads names, models and services from Bonjour answers")
    func bonjour() {
        let cast = ["_googlecast", "_tcp", "local"]
        let tv = hints([record(name(cast), 12, name(["Cast-0123456789ab"] + cast)),
                        record(name(["Cast-0123456789ab"] + cast), 16, [15] + Array("fn=Living Room.".utf8) + [13] + Array("md=Chromecast".utf8))])
        #expect(tv.name == "Living Room." && tv.model == "Chromecast" && tv.services == ["Chromecast"])
        let mi = ["_mi-connect", "_udp", "local"]
        #expect(hints([record(name(mi), 12, name([#"{"nm":"POCO M3","ip":"104"}"#] + mi))]).name == "POCO M3")
        // Compressed name: pointer to offset 12.
        let air = ["_airplay", "_tcp", "local"]
        let mac = hints([record(name(air), 12, [8] + Array("My.Mac 1".utf8) + [0xC0, 12])])
        #expect(mac.name == "My.Mac 1" && mac.services == ["AirPlay"])
    }

    @Test("ignores malformed and looping packets")
    func malformed() {
        #expect(DNSMessage(Data()) == nil)
        var loop: [UInt8] = [0, 0, 0x84, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 12, 0, 1, 0, 1]
        #expect(DNSMessage(Data(loop)) == nil)
        loop[5] = 0; loop[7] = 5
        #expect(DNSMessage(Data(loop))?.records.isEmpty == true)
        var g = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var junk = (0..<Int.random(in: 0...80, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) }
            if junk.count > 8 { junk[2] = 0x84; junk[4] = 0; junk[5] %= 3; junk[6] = 0; junk[7] %= 4 }
            var h = DeviceHints()
            DNSMessage(Data(junk))?.apply(to: &h)
            _ = LANDiscovery.netBIOSName(junk)
        }
    }

    @Test("reads a router's description and stays on that router")
    func router() throws {
        let xml = """
        <?xml version="1.0"?><root xmlns="urn:x"><device><deviceType>a</deviceType><friendlyName>Archer_C50</friendlyName>
        <manufacturer>TP-Link</manufacturer><modelName>Archer_C50</modelName><modelNumber>6.0</modelNumber>
        <serviceList><service><serviceType>urn:schemas-upnp-org:service:Layer3Forwarding:1</serviceType><controlURL>http://evil.example/x</controlURL></service>
        <service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>/upnp/control/WANIPConn1</controlURL></service></serviceList></device></root>
        """
        let d = try #require(UPnPDevice(xml: Data(xml.utf8), location: URL(string: "http://192.168.0.1:1900/gatedesc.xml")!))
        #expect(d.isRouter && d.model == "Archer_C50" && d.maker == "TP-Link" && d.version == "6.0")
        #expect(d.controls.values.map(\.absoluteString) == ["http://192.168.0.1:1900/upnp/control/WANIPConn1"])
        #expect(UPnPDevice.isShared("172.25.1.1") && UPnPDevice.isShared("100.64.0.1") && !UPnPDevice.isShared("8.8.8.8"))
    }

    @Test("live network (opt-in)", .enabled(if: ProcessInfo.processInfo.environment["NETPEEK_LIVE_LAN"] != nil))
    func live() async throws {
        let me = ProcessInfo.processInfo.environment["NETPEEK_LIVE_LAN"]!
        let base = me.split(separator: ".").prefix(3).joined(separator: ".")
        async let names = LANDiscovery.bonjour(localIP: me, devices: ["102", "104", "106"].map { "\(base).\($0)" })
        for (ip, url) in await LANDiscovery.upnp(localIP: me) {
            let d = await UPnPDevice.load(url)
            print("LAN upnp", ip, d?.name ?? "-", d?.model ?? "-", d?.isRouter ?? false)
            if let d, d.isRouter { print("LAN", await d.internetStatus().connected ?? false, await d.openPorts().map { "\($0.label) \($0.kind) \($0.port)" }) }
        }
        for (ip, h) in await names { print("LAN mdns", ip, h.names, h.model ?? "-", h.services) }
        print("LAN netbios", await LANDiscovery.netBIOS(localIP: me, devices: (1...254).map { "\(base).\($0)" }))
    }
}
