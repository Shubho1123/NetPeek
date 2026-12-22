import Darwin
import Foundation
import NetPeekCore
import Observation

/// "Who's on my Wi-Fi": finds the devices on the local network and what they
/// say about themselves, and remembers the ones seen before.
///
/// How: touch every address in this Mac's subnet with a tiny UDP packet a few
/// times (sleeping phones miss the first), which makes macOS learn each live
/// device's hardware address, then ask each for its name (Bonjour, UPnP,
/// NetBIOS, the router's DNS). Everything stays on the local network.
@MainActor
@Observable
final class DevicesController {

    struct Device: Identifiable, Codable, Equatable {
        /// Hardware address, or "ip:<address>" when macOS keeps it from us.
        let mac: String
        var ip = ""
        var ipv6: String?
        /// The user's own name for it.
        var nickname: String?
        var name: String?
        var maker: String?
        var model: String?
        var services: [String] = []
        var firstSeen: Date?
        var lastSeen: Date?
        /// Hardware address of the router it was seen behind.
        var network: String?
        var isRouter = false
        var isThisMac = false
        var id: String { mac }
        var hardwareAddress: String? { mac.hasPrefix("ip:") ? nil : mac }

        /// Phones make up an address per Wi-Fi network for privacy; those
        /// have no maker.
        var hasPrivateAddress: Bool { UInt8(mac.prefix(2), radix: 16).map { $0 & 2 != 0 } ?? false }
        var title: String {
            nickname ?? (isThisMac ? "This Mac" : nil) ?? name ?? (isRouter ? "Router" : nil)
                ?? maker.map { "\($0) device" } ?? (hasPrivateAddress ? "Phone or computer (private address)" : "Unknown device")
        }
    }

    private(set) var online: [Device] = []
    /// Seen on this network before, not answering now.
    private(set) var offline: [Device] = []
    private(set) var newDevices: Set<String> = []
    private(set) var scanning = false
    private(set) var lastScan: Date?
    private(set) var subnet: String?
    private(set) var gateway: String?
    private(set) var router: UPnPDevice?
    private(set) var internet: UPnPDevice.InternetStatus?
    private(set) var openPorts: [UPnPDevice.OpenPort] = []
    let session = RouterSession()
    // From the router, while signed in.
    private(set) var wifi: [RouterSession.Wifi] = []
    private(set) var connections: [String: String] = [:]
    private(set) var blockedDevices: Set<String> = []
    /// Bytes per device; nil while the router isn't counting.
    private(set) var usage: [String: UInt64]?
    private(set) var changing = false
    /// macOS is keeping the local network from NetPeek (not even the router shows).
    private(set) var blocked = false
    var notice: String?

    @ObservationIgnored private var saved: [String: Device] = [:]
    @ObservationIgnored private var makers: [String: String]?
    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("NetPeek/devices.json")

    init() {
        if let data = try? Data(contentsOf: Self.file), let list = try? JSONDecoder().decode([Device].self, from: data) {
            saved = Dictionary(list.filter { Self.isDevice($0.mac) }.map { ($0.mac, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    func scan() async {
        guard !scanning, !changing else { return }
        scanning = true
        defer { scanning = false }
        guard let local = Self.localIPv4() else { subnet = nil; online = []; offline = []; return }
        let prefix = local.ip.split(separator: ".").prefix(3).joined(separator: ".")
        subnet = "\(prefix).0/24"
        let gateway = await Self.run("/sbin/route", ["-n", "get", "default"])?
            .split(separator: "\n").first { $0.contains("gateway:") }?
            .split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
        self.gateway = gateway
        if makers == nil { makers = await Self.loadMakers() }

        // Addresses seen before the first ever scan with this version.
        let legacy = Set(UserDefaults.standard.stringArray(forKey: "knownDevices") ?? [])
        let firstScan = saved.isEmpty && legacy.isEmpty
        let before = Set(saved.keys).union(legacy)
        let now = Date()

        async let neighbours = Self.ipv6Neighbours(interface: local.interface)
        async let described = LANDiscovery.upnp(localIP: local.ip)
        var addresses: [String: String] = [:]           // mac → ip
        for round in 0..<3 {
            // Only sweep /24-or-smaller networks; bigger ones would take too long.
            if local.prefixLength >= 24 { await Task.detached { Self.poke(prefix: prefix) }.value }
            try? await Task.sleep(for: .seconds(round == 0 ? 1.5 : 1))
            // The Wi-Fi is restarting: keep the list we have.
            if changing { return }
            for (ip, mac) in Self.arpTable(interface: local.interface) where ip != local.ip { addresses[mac] = ip }
            if let mac = local.mac { addresses[mac] = local.ip }
            show(addresses, local: local, gateway: gateway, now: now, isNew: { !firstScan && !before.contains($0) })
        }
        for (mac, v6) in await neighbours {
            if addresses[mac] == nil, mac != local.mac { addresses[mac] = "" }
            saved[mac, default: Device(mac: mac)].ipv6 = v6
        }
        show(addresses, local: local, gateway: gateway, now: now, isNew: { !firstScan && !before.contains($0) })

        blocked = gateway != nil && !addresses.values.contains(gateway!)

        // What the router knows, if the user signed in to it.
        if let page = routerPage { await session.connect(page) }
        if session.state == .signedIn, !changing, let networks = try? await session.wifi() {
            let hosts = await session.hosts()
            let onWifi = await session.wifiDevices(networks)
            let network = addresses.first { $0.value == gateway }?.key
            for host in hosts {
                // Now we have the real hardware address.
                if addresses.removeValue(forKey: "ip:\(host.ip)") != nil {
                    addresses[host.mac] = host.ip
                    if let nickname = saved.removeValue(forKey: "ip:\(host.ip)")?.nickname, saved[host.mac]?.nickname == nil {
                        saved[host.mac, default: Device(mac: host.mac)].nickname = nickname
                    }
                }
                // An address on loan doesn't mean it's here; being on the Wi-Fi does.
                if onWifi[host.mac] != nil { addresses[host.mac] = host.ip }
                var device = saved[host.mac] ?? Device(mac: host.mac)
                device.ip = host.ip
                device.name = device.name ?? host.name
                device.network = network ?? device.network
                saved[host.mac] = device
            }
            for (mac, _) in onWifi where addresses[mac] == nil { addresses[mac] = "" }
            if let list = try? await session.blocked() { blockedDevices = list }
            for mac in blockedDevices {
                var device = saved[mac] ?? Device(mac: mac)
                device.network = network ?? device.network
                saved[mac] = device
            }
            connections = onWifi
            do { usage = try await session.usage() } catch {}
            // Last: the page shows the router's cards once this is filled.
            wifi = networks
        }

        // Names and details.
        let ips = addresses.values.filter { !$0.isEmpty }
        async let bonjour = LANDiscovery.bonjour(localIP: local.ip, devices: ips)
        async let windows = LANDiscovery.netBIOS(localIP: local.ip, devices: ips)
        async let dns = Self.reverseNames(ips)
        var pages: [String: UPnPDevice] = [:]
        for (ip, url) in await described { pages[ip] = await UPnPDevice.load(url) }
        let (hints, computers, dnsNames) = await (bonjour, windows, dns)
        for (mac, ip) in addresses where !ip.isEmpty {
            guard var device = saved[mac] else { continue }
            device.name = hints[ip]?.name ?? pages[ip]?.name ?? computers[ip] ?? dnsNames[ip] ?? device.name
            device.model = hints[ip]?.model ?? pages[ip]?.model ?? device.model
            device.maker = pages[ip]?.maker ?? device.maker
            if let services = hints[ip]?.services, !services.isEmpty { device.services = services.sorted() }
            saved[mac] = device
        }
        show(addresses, local: local, gateway: gateway, now: now, isNew: { !firstScan && !before.contains($0) })
        save()
        lastScan = .now

        router = gateway.flatMap { pages[$0] }.flatMap { $0.isRouter ? $0 : nil } ?? pages.values.first(where: \.isRouter) ?? router
        await refreshRouter()
    }

    private func show(_ addresses: [String: String], local: LocalAddress, gateway: String?, now: Date, isNew: (String) -> Bool) {
        let network = addresses.first { $0.value == gateway }?.key
        for (mac, ip) in addresses {
            var device = saved[mac] ?? Device(mac: mac)
            device.ip = ip.isEmpty ? device.ip : ip
            device.firstSeen = device.firstSeen ?? now
            device.lastSeen = now
            device.network = network ?? device.network
            device.isRouter = !ip.isEmpty && ip == gateway
            device.isThisMac = mac == local.mac
            if device.isThisMac { device.name = Host.current().localizedName }
            if device.maker == nil, device.hardwareAddress != nil, !device.hasPrivateAddress {
                device.maker = makers?[mac.replacingOccurrences(of: ":", with: "").prefix(6).lowercased()]
            }
            saved[mac] = device
            if device.hardwareAddress != nil, isNew(mac) { newDevices.insert(mac) }
        }
        func order(_ d: Device) -> (Int, Int, String) {
            (d.isRouter ? 0 : d.isThisMac ? 1 : 2, Int(d.ip.split(separator: ".").last ?? "") ?? 999, d.mac)
        }
        online = addresses.keys.compactMap { saved[$0] }.sorted { order($0) < order($1) }
        offline = saved.values.filter { addresses[$0.mac] == nil && $0.hardwareAddress != nil && $0.network != nil && $0.network == network }
            .sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
    }

    func rename(_ device: Device, to name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        update(device.mac) { $0.nickname = name.isEmpty ? nil : name }
    }

    func forget(_ device: Device) {
        saved[device.mac] = nil
        offline.removeAll { $0.mac == device.mac }
        save()
    }

    private func update(_ mac: String, _ change: (inout Device) -> Void) {
        guard var device = saved[mac] else { return }
        change(&device)
        saved[mac] = device
        if let i = online.firstIndex(where: { $0.mac == mac }) { online[i] = device }
        if let i = offline.firstIndex(where: { $0.mac == mac }) { offline[i] = device }
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved.values.sorted { $0.mac < $1.mac }).write(to: Self.file, options: .atomic)
    }

    // MARK: - Router

    var routerPage: URL? { gateway.flatMap { URL(string: "http://\($0)/") } }

    private func refreshRouter() async {
        guard let router else { return }
        internet = await router.internetStatus()
        openPorts = await router.openPorts()
    }

    func restartRouter() async {
        do {
            try await session.restart()
            notice = "Your router is restarting. The internet will be back in about two minutes."
        } catch { notice = error.localizedDescription }
    }

    func block(_ device: Device) async { await change { try await $0.block(device.mac) } }
    func unblock(_ device: Device) async { await change { try await $0.unblock(device.mac) } }
    func countUsage(_ on: Bool) async { await change { try await $0.countUsage(on) } }
    func resetUsage() async { await change { try await $0.resetUsage() } }
    func turn(_ network: RouterSession.Wifi, on: Bool) async { await change { try await $0.turn(network, on: on) } }
    func rename(_ network: RouterSession.Wifi, name: String, password: String) async {
        await change {
            try await $0.change(network, name: name == network.name ? nil : name, password: password.isEmpty ? nil : password)
        }
    }

    private func change(_ work: (RouterSession) async throws -> Void) async {
        guard !changing else { return }
        changing = true
        do { try await work(session) } catch { notice = error.localizedDescription }
        // Show what the router says now, not what we hoped for; keep the old values if it doesn't answer.
        do {
            wifi = try await session.wifi()
            blockedDevices = try await session.blocked()
            usage = try await session.usage()
        } catch {}
        changing = false
        await scan()
    }

    func close(_ port: UPnPDevice.OpenPort) async {
        do { try await router?.close(port) }
        catch { notice = "The router didn't close that port. You can do it in the router's own controls." }
        await refreshRouter()
    }

    /// The device a port leads to, by name.
    func deviceName(ip: String) -> String { online.first { $0.ip == ip }?.title ?? ip }

    // MARK: - Helpers

    nonisolated private static func loadMakers() async -> [String: String] {
        await Task.detached {
            guard let url = Bundle.main.url(forResource: "device-makers", withExtension: "txt"),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
            var makers: [String: String] = [:]
            for line in text.utf8.split(separator: UInt8(ascii: "\n")) where line.count > 7 {
                makers[String(Substring(line.prefix(6)))] = String(Substring(line.dropFirst(7)))
            }
            return makers
        }.value
    }

    /// Hardware address → IPv6 address, for devices that answer over IPv6.
    private static func ipv6Neighbours(interface: String) async -> [String: String] {
        _ = await run("/sbin/ping6", ["-c", "3", "-i", "1", "ff02::1%\(interface)"])
        guard let out = await run("/usr/sbin/ndp", ["-an"]) else { return [:] }
        var found: [String: String] = [:]
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 3, parts[2] == interface, parts[1].contains(":") else { continue }
            let ip = String(parts[0].split(separator: "%")[0])
            let mac = padded(parts[1])
            guard isDevice(mac) else { continue }
            // A global address says more than the link-only fe80 one.
            if found[mac] == nil || !ip.hasPrefix("fe80") { found[mac] = ip }
        }
        return found
    }

    /// Not a group address, and not the stand-in macOS gives apps that may
    /// not see the local network.
    nonisolated private static func isDevice(_ mac: String) -> Bool {
        guard mac != "02:00:00:00:00:00", mac != "00:00:00:00:00:00", let first = UInt8(mac.prefix(2), radix: 16) else { return false }
        return first & 1 == 0
    }

    private static func padded(_ mac: Substring) -> String {
        mac.split(separator: ":").map { $0.count == 1 ? "0\($0)" : String($0) }.joined(separator: ":")
    }

    nonisolated private static func reverseNames(_ ips: [String]) async -> [String: String] {
        await withTaskGroup(of: (String, String?).self) { group in
            for ip in ips { group.addTask { (ip, await Task.detached { reverseName(ip) }.value) } }
            var names: [String: String] = [:]
            for await (ip, name) in group { names[ip] = name }
            return names
        }
    }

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
        defer { Darwin.close(fd) }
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

    /// The Mac's own list of local devices (its ARP table) for one interface:
    /// [(ip, hardware address, or "ip:<ip>" when macOS withholds it)].
    /// Asked directly: the `arp` tool prints nothing when an app runs it.
    nonisolated static func arpTable(interface: String) -> [(String, String)] {
        let index = if_nametoindex(interface)
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        size += 4096                                    // it can grow between the two calls
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &bytes, &size, nil, 0) == 0 else { return [] }
        var found: [(String, String)] = []
        bytes.withUnsafeBytes { raw in
            let header = MemoryLayout<rt_msghdr>.size
            var at = 0
            while at + header + 8 <= size {
                let message = raw.loadUnaligned(fromByteOffset: at, as: rt_msghdr.self)
                let end = at + Int(message.rtm_msglen)
                guard message.rtm_msglen > 0, end <= size else { return }
                defer { at = end }
                // Two addresses follow: the IP address, then the hardware one.
                let ip = at + header
                let link = ip + max(4, (Int(raw[ip]) + 3) & ~3)
                guard UInt32(message.rtm_index) == index, raw[ip + 1] == UInt8(AF_INET), link + 8 <= end,
                      raw[link + 1] == UInt8(AF_LINK), raw[link + 6] == 6 else { continue }   // 6 bytes = it answered
                let start = link + 8 + Int(raw[link + 5])
                guard start + 6 <= end else { continue }
                let address = (4..<8).map { String(raw[ip + $0]) }.joined(separator: ".")
                let mac = (0..<6).map { String(format: "%02x", raw[start + $0]) }.joined(separator: ":")
                guard !address.hasSuffix(".255"), !address.hasPrefix("224."), !address.hasPrefix("239.") else { continue }
                if mac == "02:00:00:00:00:00" { found.append((address, "ip:\(address)")) }
                else if isDevice(mac) { found.append((address, mac)) }
            }
        }
        return found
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

