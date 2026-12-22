import AppKit
import Observation
import SwiftUI
import WebKit

/// Talks to the router through its own admin page, after the user signs in
/// there. NetPeek never reads the password: it goes from the router's own
/// form straight to the router, and commands use the page's own functions.
///
/// Works with TP-Link pages that offer `$.act` / `$.exe` (Archer C50 and
/// relatives). Others show up as `.unsupported`.
@MainActor
@Observable
final class RouterSession: NSObject, WKNavigationDelegate, WKUIDelegate {

    enum State { case unknown, unsupported, signedOut, signedIn }

    struct Host: Equatable {
        let mac: String
        let ip: String
        let name: String?
    }
    struct Wifi: Identifiable, Equatable {
        /// The router's own handle for this radio.
        let id: String
        let band: String
        let name: String
        let enabled: Bool
        let hasPassword: Bool
    }
    enum Failure: LocalizedError {
        case refused(Int), conflict(String)
        var errorDescription: String? {
            switch self {
            case .refused: "The router didn't accept that. Sign in again and retry."
            case .conflict(let text): text
            }
        }
    }

    private(set) var state = State.unknown
    private(set) var webView: WKWebView?
    @ObservationIgnored private var page: URL?
    @ObservationIgnored private var loading: [CheckedContinuation<Void, Never>] = []

    /// Loads the router's page and finds out whether the user is signed in.
    /// Shares cookies with the built-in browser, so signing in there counts.
    func connect(_ url: URL) async {
        if webView == nil || page != url {
            page = url
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
            view.navigationDelegate = self
            view.uiDelegate = self
            webView = view
            state = .unknown
        }
        await check()
        // Never reload while the user is typing in the sign-in sheet.
        if state != .signedIn, webView?.window == nil { await reload(); await check() }
    }

    private func reload() async {
        guard let webView, let page else { return }
        webView.load(URLRequest(url: page, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10))
        await withCheckedContinuation { loading.append($0) }
    }

    /// Looks at the page as it is now; used while the sign-in sheet is open.
    func check() async {
        guard let webView, webView.url != nil, !webView.isLoading else { return }
        let answer = try? await webView.evaluateJavaScript("""
        (typeof $ === 'undefined' || !$ || typeof $.act !== 'function' || typeof $.exe !== 'function') ? 'unsupported'
          : (document.getElementById('pcPassword') || $.curPage === 'login.htm') ? 'signedOut' : 'signedIn'
        """) as? String
        state = answer == "signedIn" ? .signedIn : answer == "signedOut" ? .signedOut : .unsupported
    }

    func disconnect() {
        webView?.stopLoading()
        webView = nil
        state = .unknown
        finished()
    }

    // MARK: - What the router knows

    /// Devices the router gave an address to (they may have left since).
    func hosts() async -> [Host] {
        do {
            return try await read("LAN_HOST_ENTRY", ["leaseTimeRemaining", "MACAddress", "hostName", "IPAddress"]).compactMap { row in
                guard let mac = row["macaddress"].map(Self.plain), let ip = row["ipaddress"], row["leasetimeremaining"] != "0" else { return nil }
                return Host(mac: mac, ip: ip, name: row["hostname"].flatMap { ["", "unknown", "*"].contains($0.lowercased()) ? nil : $0 })
            }
        } catch {
            // Most likely the router signed the user out.
            if webView?.window == nil { await reload(); await check() }
            return []
        }
    }

    func wifi() async throws -> [Wifi] {
        try await read("LAN_WLAN", ["name", "SSID", "Enable", "X_TP_Band", "BeaconType", "BasicEncryptionModes"]).compactMap { row in
            guard let id = row["__stack"], let name = row["ssid"] else { return nil }
            return Wifi(id: id, band: (row["x_tp_band"] ?? "").replacingOccurrences(of: "GHz", with: " GHz"), name: name, enabled: row["enable"] == "1",
                        hasPassword: row["beacontype"] != "Basic")
        }
    }

    /// Hardware address → band, for devices on Wi-Fi right now.
    func wifiDevices(_ networks: [Wifi]) async -> [String: String] {
        var found: [String: String] = [:]
        for network in networks where network.enabled {
            let rows = (try? await read("LAN_WLAN_ASSOC_DEV", ["AssociatedDeviceMACAddress"], under: network.id)) ?? []
            for row in rows { if let mac = row["associateddevicemacaddress"] { found[Self.plain(mac)] = "Wi-Fi \(network.band)" } }
        }
        return found
    }

    /// Bytes per device since the router started counting; nil when it isn't counting.
    func usage() async throws -> [String: UInt64]? {
        guard try await run("result = [$.act(ACT_GET, 'STAT_CFG')];").first?["enable"] == "1" else { return nil }
        var usage: [String: UInt64] = [:]
        for row in try await read("STAT_ENTRY", []) {
            if let mac = row["macaddress"], let bytes = row["totalbytes"].flatMap(UInt64.init) { usage[Self.plain(mac)] = bytes }
        }
        return usage
    }

    /// Devices kept off the Wi-Fi by the router's block list.
    func blocked() async throws -> Set<String> {
        Set(try await filters().filter { $0.on && !$0.allowOnly }.flatMap { $0.entries.filter(\.on).map(\.mac) })
    }

    // MARK: - Changes (each copies what the router's own page sends)

    func restart() async throws {
        try await run("$.act(ACT_OP, ACT_OP_REBOOT);")
        state = .unknown
    }

    func countUsage(_ on: Bool) async throws { try await run("$.act(ACT_SET, 'STAT_CFG', null, null, ['enable=\(on ? 1 : 0)']);") }
    func resetUsage() async throws { try await run("$.act(ACT_SET, 'STAT_CFG', null, null, ['action=1']);") }

    private struct Filter {
        struct Entry { let id: String; let mac: String; let on: Bool; let network: String }
        let id: String, network: String
        let up: Bool, on: Bool, allowOnly: Bool
        let entries: [Entry]
    }

    private func filters() async throws -> [Filter] {
        var filters: [Filter] = []
        for row in try await read("LAN_WLAN", ["name", "Status", "X_TP_MACAddressControlRule", "MACAddressControlEnabled"]) {
            guard let id = row["__stack"], let name = row["name"] else { continue }
            let entries = try await read("LAN_WLAN_MACTABLEENTRY", ["Enabled", "MACAddress", "HostName"], under: id)
            filters.append(Filter(id: id, network: name, up: row["status"] == "Up", on: row["macaddresscontrolenabled"] == "1",
                                  allowOnly: row["x_tp_macaddresscontrolrule"] == "allow",
                                  entries: entries.compactMap { e in
                guard let id = e["__stack"], let mac = e["macaddress"] else { return nil }
                return .init(id: id, mac: Self.plain(mac), on: e["enabled"] == "1", network: e["hostname"] ?? "")
            }))
        }
        return filters
    }

    func block(_ mac: String) async throws {
        let filters = try await filters().filter(\.up)
        guard !filters.isEmpty else { throw Failure.conflict("The router's Wi-Fi is off, so there is nothing to block.") }
        // Never take over a list the user made on the router's page.
        guard !filters.contains(where: { $0.on ? $0.allowOnly : $0.entries.contains { $0.on && $0.mac != mac } }) else {
            throw Failure.conflict("Your router already has its own Wi-Fi filter list. Change it under All settings › Wireless MAC Filtering.")
        }
        // All in one go: the router restarts its Wi-Fi, which could cut us off halfway.
        var commands: [String] = []
        for filter in filters {
            let known = filter.entries.filter { $0.mac == mac }
            for entry in known where !entry.on {
                commands.append("$.act(ACT_SET, 'LAN_WLAN_MACTABLEENTRY', \(Self.js(entry.id)), null, ['Enabled=1']);")
            }
            // One entry for the main network and one for each extra (guest) network that is on.
            let extra = try await read("LAN_WLAN_MSSIDENTRY", ["Enable", "Name"], under: filter.id).filter { $0["enable"] == "1" }.compactMap { $0["name"] }
            for network in [filter.network] + extra where !known.contains(where: { $0.network == network }) {
                commands.append("""
                $.act(ACT_ADD, 'LAN_WLAN_MACTABLEENTRY', null, \(Self.js(filter.id)),
                  { Enabled: 1, Description: 'NetPeek', MACAddress: \(Self.js(mac.uppercased())), HostName: \(Self.js(network)) });
                """)
            }
        }
        for filter in filters {
            if filter.allowOnly { commands.append("$.act(ACT_SET, 'LAN_WLAN', \(Self.js(filter.id)), null, ['X_TP_MACAddressControlRule=deny']);") }
            if !filter.on { commands.append("$.act(ACT_SET, 'LAN_WLAN', \(Self.js(filter.id)), null, ['MACAddressControlEnabled=1']);") }
        }
        guard !commands.isEmpty else { return }
        try await apply(commands.joined(separator: "\n")) {
            // On every network, not just one of them.
            try await self.filters().filter(\.up).allSatisfy { $0.on && !$0.allowOnly && $0.entries.contains { $0.on && $0.mac == mac } }
        }
    }

    func unblock(_ mac: String) async throws {
        var commands: [String] = []
        for filter in try await filters() where !filter.allowOnly {
            for entry in filter.entries where entry.mac == mac {
                commands.append("$.act(ACT_DEL, 'LAN_WLAN_MACTABLEENTRY', \(Self.js(entry.id)), null, {});")
            }
            if filter.up, filter.on, !filter.entries.contains(where: { $0.on && $0.mac != mac }) {
                commands.append("$.act(ACT_SET, 'LAN_WLAN', \(Self.js(filter.id)), null, ['MACAddressControlEnabled=0']);")
            }
        }
        guard !commands.isEmpty else { return }
        try await apply(commands.joined(separator: "\n")) {
            try await !self.filters().contains { !$0.allowOnly && $0.entries.contains { $0.mac == mac } }
        }
    }

    func turn(_ network: Wifi, on: Bool) async throws {
        try await apply("""
        const id = \(Self.js(network.id));
        const extra = $.act(ACT_GS, 'LAN_WLAN_MSSIDENTRY', null, id, ['Enable', 'Name']);
        const radios = $.act(ACT_GL, 'LAN_WLAN', null, null, ['Enable']);
        if ($.exe(null, true)) return 1;
        const allOff = \(on ? 0 : 1) && radios.every(r => r.__stack === id || r.enable != 1) ? 1 : 0;
        $.act(ACT_SET, 'LAN_WLAN', id, null, ['Enable=\(on ? 1 : 0)', '__syncApStatus=' + allOff]);
        $.act(ACT_SET, 'LAN_WLAN_TASK_SCHEDULE', id, null, ['isUsrCtrl=1']);
        for (const e of extra) $.act(ACT_SET, 'LAN_WLAN_MSSIDENTRY', e.__stack, null, ['enable=' + e.enable]);
        """) { try await self.wifi().first { $0.id == network.id }?.enabled == on }
    }

    /// New name and/or password for one Wi-Fi network; everything else stays.
    func change(_ network: Wifi, name: String?, password: String?) async throws {
        try await apply("""
        const id = \(Self.js(network.id)), name = \(name.map(Self.js) ?? "null"), password = \(password.map(Self.js) ?? "null");
        const all = $.act(ACT_GL, 'LAN_WLAN', null, null, ['Standard', 'RegulatoryDomain', 'AutoChannelEnable', 'Channel', 'X_TP_Bandwidth', 'Enable',
          'SSIDAdvertisementEnabled', 'BeaconType', 'WPAEncryptionModes', 'WPAAuthenticationMode', 'IEEE11iEncryptionModes', 'IEEE11iAuthenticationMode',
          'WPA3EncryptionModes', 'WPA3AuthenticationMode', 'WMMEnable', 'X_TP_FragmentThreshold', 'X_TP_GroupKeyUpdateInterval']);
        if ($.exe(null, true)) return 1;
        const found = all.find(r => r.__stack === id); if (!found) return 1;
        const now = {}; for (const k in found) now[k.toLowerCase()] = found[k];
        const same = (...keys) => keys.map(k => { if (now[k.toLowerCase()] === undefined) throw 1; return k + '=' + now[k.toLowerCase()]; });
        const sets = [];
        if (name !== null) sets.push(['SSID=' + name].concat(same('Standard', 'AutoChannelEnable', 'Channel', 'X_TP_Bandwidth', 'Enable',
          'SSIDAdvertisementEnabled', 'WMMEnable', 'X_TP_FragmentThreshold', 'RegulatoryDomain')));
        if (password !== null) {
          const wpa = ['WPAAuthenticationMode', 'WPAEncryptionModes'], wpa2 = ['IEEE11iAuthenticationMode', 'IEEE11iEncryptionModes'],
                wpa3 = ['WPA3AuthenticationMode', 'WPA3EncryptionModes'];
          const uses = { WPAand11i: wpa.concat(wpa2), WPA: wpa, '11i': wpa2, WPA3and11i: wpa3.concat(wpa2), WPA3: wpa3 }[now.beacontype];
          if (!uses) return 2;
          sets.push(same('BeaconType', ...uses).concat(['X_TP_PreSharedKey=' + password], same('X_TP_GroupKeyUpdateInterval')));
        }
        for (const s of sets) $.act(ACT_SET, 'LAN_WLAN', id, null, s);
        """) {
            // The password can't be read back, so there only the router's own answer counts.
            guard let name else { return nil }
            return try await self.wifi().first { $0.id == network.id }?.name == name
        }
    }

    // MARK: - Commands

    /// All rows of one kind; keys in lowercase, because the router's spelling varies.
    private func read(_ object: String, _ fields: [String], under parent: String? = nil) async throws -> [[String: String]] {
        let list = fields.isEmpty ? "null" : "[" + fields.map(Self.js).joined(separator: ",") + "]"
        return try await run(parent == nil ? "result = $.act(ACT_GL, '\(object)', null, null, \(list));"
                                           : "result = $.act(ACT_GS, '\(object)', null, \(Self.js(parent!)), \(list));")
    }

    /// Runs one command with the page's own functions.
    @discardableResult
    private func run(_ command: String) async throws -> [[String: String]] {
        guard state == .signedIn, let webView else { throw Failure.refused(-1) }
        let text = try await webView.evaluateJavaScript("""
        (function () { var result = []; \(command)
          var error = $.exe(null, true) || 0;
          return JSON.stringify({ error: Number(error), result: result }); })()
        """) as? String
        guard let object = try JSONSerialization.jsonObject(with: Data((text ?? "").utf8)) as? [String: Any],
              let error = object["error"] as? Int else { throw Failure.refused(-1) }
        guard error == 0 else { throw Failure.refused(error) }
        return ((object["result"] as? [[String: Any]]) ?? []).map { row in
            Dictionary(row.map { ($0.key.lowercased(), "\($0.value)") }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// Makes a change that restarts the router's Wi-Fi, waits until this Mac is back on it, and checks the result.
    /// `check` returns nil when it can't tell.
    private func apply(_ command: String, check: () async throws -> Bool?) async throws {
        var problem: Error?
        do { try await send(command) } catch { problem = error }
        guard await routerIsBack() else {
            throw Failure.conflict("This Mac isn't back on the router's Wi-Fi yet, so NetPeek couldn't check the change. Join the Wi-Fi and press Scan Again.")
        }
        switch try await check() {
        case true?: return
        case false?: throw problem ?? Failure.refused(-1)
        case nil: if let problem { throw problem }
        }
    }

    /// The Wi-Fi goes down a few seconds after the change, so one good answer isn't enough.
    private func routerIsBack() async -> Bool {
        guard let page else { return false }
        let start = ContinuousClock.now
        var answers = 0, dropped = false
        while ContinuousClock.now - start < .seconds(75) {
            let request = URLRequest(url: page, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
            if (try? await URLSession.shared.data(for: request)) != nil { answers += 1 } else { answers = 0; dropped = true }
            if answers >= (dropped ? 3 : 12) { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    /// Sends without waiting for an answer that may never come.
    private func send(_ command: String) async throws {
        guard state == .signedIn, let webView else { throw Failure.refused(-1) }
        let answer = try await webView.callAsyncJavaScript("""
        \(command)
        return await new Promise(done => { $.exe(error => done(Number(error) || 0), true); setTimeout(() => done(0), 10000); });
        """, arguments: [:], in: nil, contentWorld: .page) as? Int
        guard let answer, answer == 0 else { throw Failure.refused(answer ?? -1) }
    }

    /// A JavaScript string literal. Line breaks would start a new router command, so they go.
    private static func js(_ text: String) -> String {
        let clean = text.filter { !$0.isNewline }
        return (try? JSONEncoder().encode(clean)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    private static func plain(_ mac: String) -> String { mac.lowercased().replacingOccurrences(of: "-", with: ":") }

    // MARK: - WebKit

    private func finished() {
        let waiting = loading
        loading = []
        waiting.forEach { $0.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finished() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finished() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { state = .unknown; finished() }

    /// Stays on the router: nothing here may lead anywhere else.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = action.request.url
        return url?.host == page?.host || url?.scheme == "about" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        guard webView.window != nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }
}

/// The router's own sign-in page, shown until the user is signed in.
struct RouterSignIn: View {
    let session: RouterSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign in to your router").font(Theme.Typo.title)
                    Text("This is your router's own page. NetPeek doesn't see or save the password.")
                        .font(Theme.Typo.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(Theme.Space.l)
            Divider()
            if let view = session.webView { Holder(view: view) }
        }
        .frame(width: 1000, height: 640)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await session.check()
                if session.state == .signedIn { dismiss(); return }
            }
        }
    }

    private struct Holder: NSViewRepresentable {
        let view: WKWebView
        func makeNSView(context: Context) -> WKWebView { view }
        func updateNSView(_ view: WKWebView, context: Context) {}
    }
}
