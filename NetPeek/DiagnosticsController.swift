import CoreWLAN
import Foundation
import Network
import Observation

/// Network diagnosis: walks the chain from this Mac to a website one link at
/// a time (connection → router → DNS → internet → the site) and stops at the
/// first broken link, so the answer is "where" not just "it's down". Also
/// reads Wi-Fi signal quality and runs a speed test.
@MainActor
@Observable
final class DiagnosticsController {

    // MARK: - Types

    enum StepState: Equatable {
        case pending, running
        case ok(String)
        case warning(String)
        case failed(String)
    }

    struct Step: Identifiable, Equatable {
        let id: String
        let title: String
        var state: StepState = .pending
    }

    struct WiFiInfo: Equatable {
        var networkName: String?
        var rssi: Int          // dBm, e.g. -55
        var noise: Int         // dBm, e.g. -92
        var txRateMbps: Double
        var channel: String
        var band: String

        /// Signal-to-noise margin; above ~25 dB is good.
        var snr: Int { rssi - noise }

        var quality: (label: String, score: Double) {
            switch rssi {
            case (-55)...: ("Excellent", 1.0)
            case (-65)...: ("Good", 0.75)
            case (-72)...: ("Fair", 0.5)
            default: ("Weak", 0.25)
            }
        }
    }

    struct SpeedResult: Equatable {
        var downloadMbps: Double?
        var uploadMbps: Double?
        var latencyMs: Double?
        var jitterMs: Double?
    }

    // MARK: - State

    private(set) var steps: [Step] = []
    private(set) var isDiagnosing = false
    private(set) var wifi: WiFiInfo?
    private(set) var speed = SpeedResult()
    private(set) var speedPhase: String?
    var target = ""

    /// 0–100 from the last speed test + Wi-Fi signal (nil before a test).
    var healthScore: Int? {
        guard let latency = speed.latencyMs, let down = speed.downloadMbps else { return nil }
        let latencyScore = max(0, min(1, (200 - latency) / 180))          // 20 ms → 1, 200 ms → 0
        let jitterScore = max(0, min(1, (50 - (speed.jitterMs ?? 0)) / 45))
        let speedScore = max(0, min(1, down / 100))                        // 100 Mbps → full
        let signalScore = wifi?.quality.score ?? 1                         // Ethernet: full
        let score = 0.3 * latencyScore + 0.15 * jitterScore + 0.35 * speedScore + 0.2 * signalScore
        return Int((score * 100).rounded())
    }

    // MARK: - Wi-Fi

    func refreshWiFi() {
        guard let iface = CWWiFiClient.shared().interface(), iface.powerOn(),
              iface.rssiValue() != 0 else { wifi = nil; return }
        let channel = iface.wlanChannel()
        let band: String = switch channel?.channelBand {
        case .band2GHz: "2.4 GHz"
        case .band5GHz: "5 GHz"
        case .band6GHz: "6 GHz"
        default: "—"
        }
        wifi = WiFiInfo(
            networkName: iface.ssid(),     // nil unless Location access is allowed
            rssi: iface.rssiValue(),
            noise: iface.noiseMeasurement(),
            txRateMbps: iface.transmitRate(),
            channel: channel.map { "\($0.channelNumber)" } ?? "—",
            band: band)
    }

    // MARK: - Diagnosis

    func diagnose() async {
        let host = Self.hostname(from: target)
        steps = [
            Step(id: "link", title: "Network connection"),
            Step(id: "router", title: "Router"),
            Step(id: "dns", title: "Name lookup (DNS)"),
            Step(id: "internet", title: "Internet"),
        ]
        if let host { steps.append(Step(id: "site", title: host)) }
        isDiagnosing = true
        defer { isDiagnosing = false }

        // 1. Link
        set("link", .running)
        let path = await Self.currentPath()
        guard path.status == .satisfied else {
            set("link", .failed("This Mac isn't connected to any network. Turn on Wi-Fi or plug in a cable."))
            return skipRest(after: "link")
        }
        let kind = path.usesInterfaceType(.wifi) ? "Wi-Fi" : path.usesInterfaceType(.wiredEthernet) ? "Ethernet" : "Connected"
        set("link", .ok(kind))

        // 2. Router
        set("router", .running)
        if let gateway = await Self.defaultGateway() {
            if let ping = await Self.ping(gateway, count: 3), ping.loss < 1 {
                let msg = "Reachable in \(Int(ping.avgMs)) ms"
                set("router", ping.loss > 0 || ping.avgMs > 50 ? .warning(msg + (ping.loss > 0 ? ", some packets lost" : ", slow")) : .ok(msg))
            } else {
                // Many routers ignore ping; not a hard failure on its own.
                set("router", .warning("Router doesn't answer ping (\(gateway)) — often normal."))
            }
        } else {
            set("router", .failed("No router found. Reconnect to your network or restart the router."))
            return skipRest(after: "router")
        }

        // 3. DNS
        set("dns", .running)
        let dnsStart = Date()
        guard await Self.resolves("apple.com") else {
            set("dns", .failed("Websites can't be looked up. Try restarting the router, or set DNS to 1.1.1.1 in System Settings."))
            return skipRest(after: "dns")
        }
        set("dns", .ok("Working (\(Int(Date().timeIntervalSince(dnsStart) * 1000)) ms)"))

        // 4. Internet
        set("internet", .running)
        switch await Self.httpCheck(URL(string: "https://captive.apple.com/hotspot-detect.html")!) {
        case .success(let body) where body.contains("Success"):
            set("internet", .ok("Online"))
        case .success:
            set("internet", .failed("A sign-in page is blocking the internet (hotel/café Wi-Fi). Open a browser to sign in."))
            return skipRest(after: "internet")
        case .failure:
            set("internet", .failed("Your network is up but the internet isn't reachable. The problem is your router or internet provider."))
            return skipRest(after: "internet")
        }

        // 5. Specific site / service
        guard let host else { return }
        set("site", .running)
        guard await Self.resolves(host) else {
            set("site", .failed("\(host) can't be found. Check the spelling; if it's right, its DNS is down or blocked on this network."))
            return
        }
        switch await Self.httpCheck(URL(string: "https://\(host)")!) {
        case .success:
            set("site", .ok("Reachable — if the app still fails, the problem is inside the app or your account."))
        case .failure(let error):
            set("site", .failed("Found, but not answering (\(error)). The service may be down, or blocked by a VPN, firewall or this network."))
        }
    }

    private func set(_ id: String, _ state: StepState) {
        if let i = steps.firstIndex(where: { $0.id == id }) { steps[i].state = state }
    }

    private func skipRest(after id: String) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        for j in steps.indices where j > i { steps[j].state = .warning("Skipped") }
    }

    // MARK: - Speed test (Cloudflare's public speed endpoints)

    func runSpeedTest() async {
        speed = SpeedResult()
        refreshWiFi()

        speedPhase = "Measuring delay…"
        var samples: [Double] = []
        for _ in 0..<8 {
            let start = Date()
            if case .success = await Self.httpCheck(URL(string: "https://speed.cloudflare.com/__down?bytes=0")!) {
                samples.append(Date().timeIntervalSince(start) * 1000)
            }
        }
        if !samples.isEmpty {
            let sorted = samples.sorted()
            speed.latencyMs = sorted[sorted.count / 2]
            let diffs = zip(samples, samples.dropFirst()).map { abs($0 - $1) }
            speed.jitterMs = diffs.isEmpty ? 0 : diffs.reduce(0, +) / Double(diffs.count)
        }

        speedPhase = "Testing download…"
        speed.downloadMbps = await Self.measureDownload(bytes: 50_000_000)

        speedPhase = "Testing upload…"
        speed.uploadMbps = await Self.measureUpload(bytes: 15_000_000)
        speedPhase = nil
    }

    private static func measureDownload(bytes: Int) async -> Double? {
        let url = URL(string: "https://speed.cloudflare.com/__down?bytes=\(bytes)")!
        let start = Date()
        guard let (data, _) = try? await URLSession.shared.data(from: url), !data.isEmpty else { return nil }
        return Double(data.count * 8) / Date().timeIntervalSince(start) / 1_000_000
    }

    private static func measureUpload(bytes: Int) async -> Double? {
        var request = URLRequest(url: URL(string: "https://speed.cloudflare.com/__up")!)
        request.httpMethod = "POST"
        let body = Data(count: bytes)
        let start = Date()
        guard (try? await URLSession.shared.upload(for: request, from: body)) != nil else { return nil }
        return Double(bytes * 8) / Date().timeIntervalSince(start) / 1_000_000
    }

    // MARK: - Probes

    static func hostname(from text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return nil }
        if let url = URL(string: t.contains("://") ? t : "https://\(t)"), let host = url.host, host.contains(".") {
            return host
        }
        return nil
    }

    private static func currentPath() async -> NWPath {
        await withCheckedContinuation { cont in
            let monitor = NWPathMonitor()
            let once = OnceGate()
            monitor.pathUpdateHandler = { path in
                if once.claim() { monitor.cancel(); cont.resume(returning: path) }
            }
            monitor.start(queue: .global())
        }
    }

    private static func resolves(_ host: String) async -> Bool {
        await Task.detached {
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, "443", nil, &result)
            if result != nil { freeaddrinfo(result) }
            return status == 0
        }.value
    }

    private static func httpCheck(_ url: URL) async -> Result<String, Error> {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "GET"
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return .success(String(decoding: data.prefix(2048), as: UTF8.self))
        } catch {
            return .failure((error as? URLError).map { URLErrorDescriber.describe($0) } ?? error)
        }
    }

    private static func defaultGateway() async -> String? {
        let output = await run("/sbin/route", ["-n", "get", "default"])
        return output?.split(separator: "\n")
            .first { $0.contains("gateway:") }
            .map { $0.split(separator: ":").last!.trimmingCharacters(in: .whitespaces) }
    }

    struct PingResult { let avgMs: Double; let loss: Double }

    private static func ping(_ host: String, count: Int) async -> PingResult? {
        guard let output = await run("/sbin/ping", ["-c", "\(count)", "-t", "4", "-q", host]) else { return nil }
        // "3 packets transmitted, 3 packets received, 0.0% packet loss"
        // "round-trip min/avg/max/stddev = 1.2/2.3/3.4/0.5 ms"
        var loss = 1.0
        var avg = 0.0
        for line in output.split(separator: "\n") {
            if line.contains("packet loss"), let pct = line.split(separator: ",").first(where: { $0.contains("loss") })?
                .split(separator: "%").first?.split(separator: " ").last, let v = Double(pct) {
                loss = v / 100
            }
            if line.contains("round-trip"), let stats = line.split(separator: "=").last?
                .trimmingCharacters(in: .whitespaces).split(separator: "/"), stats.count >= 2 {
                avg = Double(stats[1]) ?? 0
            }
        }
        return PingResult(avgMs: avg, loss: loss)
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

/// Plain-language names for the URL errors people actually hit.
enum URLErrorDescriber {
    struct Described: LocalizedError, CustomStringConvertible {
        let text: String
        var description: String { text }
        var errorDescription: String? { text }
    }

    static func describe(_ e: URLError) -> Described {
        let text: String = switch e.code {
        case .timedOut: "timed out"
        case .cannotConnectToHost: "connection refused"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
            "secure connection failed"
        case .notConnectedToInternet: "no internet"
        case .networkConnectionLost: "connection dropped"
        case .cannotFindHost, .dnsLookupFailed: "name not found"
        default: "error \(e.code.rawValue)"
        }
        return Described(text: text)
    }
}

final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
