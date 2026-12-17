import Darwin
import Foundation
import Observation
import SwiftUI

/// "Who's on my Wi-Fi": finds devices on the local network.
///
/// How: touch every address in this Mac's subnet with one tiny UDP packet,
/// which makes macOS learn each live device's hardware address (ARP), then
/// read the ARP table and look up names. No admin rights needed. Devices
/// that use private (randomized) addresses can show up as new more than once.
@MainActor
@Observable
final class DevicesController {

    struct Device: Identifiable, Equatable {
        let ip: String
        let mac: String
        var name: String?
        var isRouter = false
        var isThisMac = false
        var isNew = false
        var id: String { mac }
    }

    private(set) var devices: [Device] = []
    private(set) var scanning = false
    private(set) var lastScan: Date?
    private(set) var subnet: String?

    private static let knownKey = "knownDevices"

    func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }

        guard let local = Self.localIPv4() else { subnet = nil; devices = []; return }
        let prefix = local.ip.split(separator: ".").prefix(3).joined(separator: ".")
        subnet = "\(prefix).0/24"
        let gateway = await Self.run("/sbin/route", ["-n", "get", "default"])?
            .split(separator: "\n").first { $0.contains("gateway:") }?
            .split(separator: ":").last?.trimmingCharacters(in: .whitespaces)

        // Only sweep /24-or-smaller networks; bigger ones would take too long.
        if local.prefixLength >= 24 {
            await Task.detached { Self.poke(prefix: prefix) }.value
            try? await Task.sleep(for: .seconds(2))     // let ARP replies arrive
        }

        let table = await Self.arpTable(interface: local.interface)
        var known = Set(UserDefaults.standard.stringArray(forKey: Self.knownKey) ?? [])
        let firstScan = known.isEmpty
        var found: [Device] = table.map { ip, mac in
            Device(ip: ip, mac: mac, isRouter: ip == gateway, isNew: !firstScan && !known.contains(mac))
        }
        found.append(Device(ip: local.ip, mac: local.mac ?? "this-mac", name: Host.current().localizedName,
                            isThisMac: true))
        found.sort { Self.lastOctet($0.ip) < Self.lastOctet($1.ip) }
        devices = found

        // Names in the background (reverse DNS via the router).
        for i in devices.indices where devices[i].name == nil {
            let ip = devices[i].ip
            let name = await Task.detached { Self.reverseName(ip) }.value
            if let j = devices.firstIndex(where: { $0.ip == ip }) { devices[j].name = name }
        }
        known.formUnion(found.map(\.mac))
        UserDefaults.standard.set(Array(known), forKey: Self.knownKey)
        lastScan = .now
    }

    // MARK: - Helpers

    private static func lastOctet(_ ip: String) -> Int { Int(ip.split(separator: ".").last ?? "") ?? 0 }

    struct LocalAddress { let ip: String; let prefixLength: Int; let interface: String; let mac: String? }

    /// The primary interface's IPv4 address and netmask.
    nonisolated static func localIPv4() -> LocalAddress? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var macs: [String: String] = [:]
        var candidates: [LocalAddress] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = ptr.pointee
            let name = String(cString: a.ifa_name)
            guard let addr = a.ifa_addr else { continue }
            if addr.pointee.sa_family == UInt8(AF_LINK) {
                addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { sdl in
                    let len = Int(sdl.pointee.sdl_alen)
                    guard len == 6 else { return }
                    let base = UnsafeRawPointer(sdl).advanced(by: MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)! + Int(sdl.pointee.sdl_nlen))
                    macs[name] = (0..<6).map { String(format: "%02x", base.load(fromByteOffset: $0, as: UInt8.self)) }.joined(separator: ":")
                }
            }
            guard addr.pointee.sa_family == UInt8(AF_INET), name.hasPrefix("en"),
                  (Int32(a.ifa_flags) & IFF_UP) != 0, let mask = a.ifa_netmask else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            candidates.append(LocalAddress(ip: ip, prefixLength: m.nonzeroBitCount, interface: name, mac: nil))
        }
        guard let pick = candidates.first(where: { !$0.ip.hasPrefix("169.254") }) else { return nil }
        return LocalAddress(ip: pick.ip, prefixLength: pick.prefixLength, interface: pick.interface, mac: macs[pick.interface])
    }

    /// One UDP datagram to the discard port of every host in the /24.
    nonisolated private static func poke(prefix: String) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var byte: UInt8 = 0
        for host in 1...254 {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(9).bigEndian
            inet_pton(AF_INET, "\(prefix).\(host)", &addr.sin_addr)
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, &byte, 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            usleep(2_000)
        }
    }

    /// `arp -an` → [(ip, mac)] for complete entries on one interface.
    private static func arpTable(interface: String) async -> [(String, String)] {
        guard let out = await run("/usr/sbin/arp", ["-an", "-i", interface]) else { return [] }
        // "? (192.168.0.1) at 50:c7:bf:1:2:3 on en0 ifscope [ethernet]"
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count >= 4, parts[2] == "at", !line.contains("incomplete"),
                  !line.contains("permanent") || !line.contains("ff:ff:ff") else { return nil }
            let ip = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            let mac = parts[3].split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
            guard mac != "ff:ff:ff:ff:ff:ff", !ip.hasSuffix(".255"), !ip.hasPrefix("224.") else { return nil }
            return (ip, mac)
        }
    }

    nonisolated private static func reverseName(_ ip: String) -> String? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, ip, &addr.sin_addr)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard rc == 0 else { return nil }
        let name = String(cString: host)
        return name == ip ? nil : name.replacingOccurrences(of: ".local", with: "").replacingOccurrences(of: ".lan", with: "")
    }

    private static func run(_ tool: String, _ args: [String]) async -> String? {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }.value
    }
}

/// The "Devices" screen.
struct DevicesView: View {
    @State private var devicesController = DevicesController()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(devicesController.devices.count) devices on your network")
                            .font(.system(size: 20, weight: .semibold))
                        Text(caption).font(Theme.Typo.body).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await devicesController.scan() }
                    } label: {
                        Label(devicesController.scanning ? "Scanning…" : "Scan Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(devicesController.scanning)
                }

                Card(title: "Devices", subtitle: devicesController.subnet) {
                    if devicesController.devices.isEmpty {
                        Text(devicesController.scanning ? "Looking for devices…" : "No devices found.")
                            .foregroundStyle(.secondary)
                    }
                    VStack(spacing: 0) {
                        ForEach(devicesController.devices) { d in
                            HStack(spacing: Theme.Space.m) {
                                Image(systemName: symbol(d))
                                    .frame(width: 22)
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(title(d)).font(Theme.Typo.body.weight(.medium))
                                        if d.isNew {
                                            Text("New").font(Theme.Typo.caption.weight(.semibold))
                                                .padding(.horizontal, 6).padding(.vertical, 1)
                                                .background(.orange.opacity(0.2), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text(d.mac).font(Theme.Typo.caption).foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Text(d.ip).font(Theme.Typo.body.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task { await devicesController.scan() }
    }

    private var caption: String {
        if let last = devicesController.lastScan {
            return "Last checked \(last.formatted(date: .omitted, time: .shortened)). “New” means not seen before."
        }
        return "Checking your network…"
    }

    private func title(_ d: DevicesController.Device) -> String {
        if d.isThisMac { return "This Mac" + (d.name.map { " (\($0))" } ?? "") }
        if d.isRouter { return "Router" + (d.name.map { " (\($0))" } ?? "") }
        return d.name ?? "Unknown device"
    }

    private func symbol(_ d: DevicesController.Device) -> String {
        if d.isThisMac { return "desktopcomputer" }
        if d.isRouter { return "wifi.router" }
        let n = (d.name ?? "").lowercased()
        if n.contains("iphone") || n.contains("android") || n.contains("phone") { return "iphone" }
        if n.contains("ipad") || n.contains("tab") { return "ipad" }
        if n.contains("tv") || n.contains("roku") || n.contains("chromecast") { return "tv" }
        if n.contains("mac") || n.contains("laptop") || n.contains("pc") || n.contains("desktop") { return "laptopcomputer" }
        if n.contains("printer") || n.contains("hp") || n.contains("epson") { return "printer" }
        return "questionmark.circle"
    }
}
