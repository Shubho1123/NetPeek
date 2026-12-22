import NetPeekCore
import SwiftUI

/// The "Devices" screen: the router and everything connected to it.
struct DevicesView: View {
    @Bindable var controller: DevicesController
    let openInBrowser: (URL) -> Void
    @State private var expanded: Set<String> = []
    @State private var closing: UPnPDevice.OpenPort?
    @State private var signingIn = false
    @State private var restarting = false
    @State private var blocking: DevicesController.Device?
    @State private var turningOff: RouterSession.Wifi?
    @State private var editing: RouterSession.Wifi?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                header
                if controller.blocked { blockedCard }
                if controller.changing {
                    HStack(spacing: Theme.Space.s) {
                        ProgressView().controlSize(.small)
                        Text("Applying the change. The Wi-Fi may drop for a moment.").font(Theme.Typo.body)
                    }
                }
                if controller.gateway != nil { routerCard }
                if controller.session.state == .signedIn {
                    if !controller.wifi.isEmpty { wifiCard; usageCard }
                }
                Card(title: "Connected now", subtitle: controller.subnet) {
                    if controller.online.isEmpty {
                        Text(controller.scanning ? "Looking for devices…" : "No devices found.")
                            .foregroundStyle(.secondary)
                    }
                    rows(controller.online, online: true)
                }
                if !controller.offline.isEmpty {
                    Card(title: "Seen before, not connected now", subtitle: nil) { rows(controller.offline, online: false) }
                }
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .task {
            while !Task.isCancelled {
                await controller.scan()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .sheet(isPresented: $signingIn, onDismiss: { Task { await controller.scan() } }) { RouterSignIn(session: controller.session) }
        .confirmationDialog("Restart your router?", isPresented: $restarting) {
            Button("Restart", role: .destructive) { Task { await controller.restartRouter() } }
        } message: { Text("Everyone on your Wi-Fi loses the internet for about two minutes.") }
        .confirmationDialog("\(isBlocked(blocking) ? "Unblock" : "Block") “\(blocking?.title ?? "")”?", isPresented: Binding(
            get: { blocking != nil }, set: { if !$0 { blocking = nil } }), presenting: blocking) { device in
            if isBlocked(device) {
                Button("Unblock") { Task { await controller.unblock(device) } }
            } else {
                Button("Block", role: .destructive) { Task { await controller.block(device) } }
            }
        } message: { device in
            Text((isBlocked(device) ? "It can use your Wi-Fi again."
                  : device.hasPrivateAddress
                  ? "It won't be able to use your Wi-Fi until you unblock it. This device hides its real address, so it could come back with a new one."
                  : "It won't be able to use your Wi-Fi until you unblock it.")
                 + " Everyone's Wi-Fi drops for about 30 seconds while the router applies this.")
        }
        .confirmationDialog("Turn off “\(turningOff?.name ?? "")”?", isPresented: Binding(
            get: { turningOff != nil }, set: { if !$0 { turningOff = nil } }), presenting: turningOff) { network in
            Button("Turn off", role: .destructive) { Task { await controller.turn(network, on: false) } }
        } message: { _ in
            Text("Devices on it get disconnected. If this Mac is on it and can't use the other network, you'll need a cable to turn it back on.")
        }
        .sheet(item: $editing) { network in WifiEditor(network: network) { name, password in
            Task { await controller.rename(network, name: name, password: password) }
        } }
        .alert("Router", isPresented: Binding(get: { controller.notice != nil }, set: { if !$0 { controller.notice = nil } })) {
        } message: { Text(controller.notice ?? "") }
        .confirmationDialog("Close port \(closing?.port ?? "")?", isPresented: Binding(
            get: { closing != nil }, set: { if !$0 { closing = nil } }), presenting: closing) { port in
            Button("Close port", role: .destructive) { Task { await controller.close(port) } }
        } message: { port in
            Text("“\(port.label)” will no longer be reachable from the internet. The app can ask the router to open it again.")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("^[\(controller.online.count) device](inflect: true) on your network")
                    .font(.system(size: 20, weight: .semibold))
                Text(caption).font(Theme.Typo.body).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await controller.scan() }
            } label: {
                Label(controller.scanning ? "Scanning…" : "Scan Again", systemImage: "arrow.clockwise")
            }
            .disabled(controller.scanning)
        }
    }

    private var caption: String {
        guard let last = controller.lastScan else { return "Checking your network…" }
        return "Last checked \(last.formatted(date: .omitted, time: .shortened)). A sleeping phone can take a few scans to show up."
    }

    private var blockedCard: some View {
        Card(title: "macOS is hiding your other devices", subtitle: nil) {
            HStack(alignment: .firstTextBaseline) {
                Text("Turn on NetPeek under Privacy & Security › Local Network, then scan again.")
                    .font(Theme.Typo.body).foregroundStyle(.secondary)
                Spacer()
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                }
            }
        }
    }

    // MARK: - Router

    private var routerCard: some View {
        let info = controller.router
        return Card(title: "Your router", subtitle: nil) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HStack(spacing: Theme.Space.m) {
                    Image(systemName: "wifi.router").font(.system(size: 22)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text([info?.maker, info?.model?.replacingOccurrences(of: "_", with: " ")].compactMap(\.self).joined(separator: " ").nonEmpty ?? "Router")
                            .font(Theme.Typo.title)
                        if let summary = info?.summary { Text(summary).font(Theme.Typo.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if controller.session.state == .signedIn {
                        Label("Signed in", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(Theme.Typo.body)
                        Button("Restart…") { restarting = true }
                    } else if controller.session.state == .signedOut {
                        Button("Sign in to control") { signingIn = true }.buttonStyle(.borderedProminent)
                    }
                    Button("All settings") { if let page = controller.routerPage { openInBrowser(page) } }
                        .help("Opens your router's own page in the built-in browser")
                }
                Text(controller.session.state == .signedOut
                     ? "Sign in with your router's admin password to block devices, manage the Wi-Fi and see how much internet each device used."
                     : "“All settings” opens your router's own page.")
                    .font(Theme.Typo.caption).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: Theme.Space.l, verticalSpacing: 6) {
                    if let connected = controller.internet?.connected { detail("Internet", connected ? "Connected" : "Not connected") }
                    if let address = controller.internet?.address {
                        detail("Internet address", address + (controller.internet?.isSharedAddress == true ? " (shared by your provider)" : ""))
                    }
                    detail("Router address", controller.gateway ?? "")
                    if let version = info?.version { detail("Hardware version", version) }
                }
                if !controller.openPorts.isEmpty {
                    Divider()
                    Text("Open to the internet").font(Theme.Typo.title)
                    Text("Apps asked the router to let the internet reach these. Close any you don't use.")
                        .font(Theme.Typo.caption).foregroundStyle(.secondary)
                    ForEach(controller.openPorts) { port in
                        HStack {
                            Text(port.label.nonEmpty ?? "Unnamed").font(Theme.Typo.body)
                            Text("\(port.kind) \(port.port) → \(controller.deviceName(ip: port.device))")
                                .font(Theme.Typo.caption).monospacedDigit().foregroundStyle(.secondary)
                            Spacer()
                            Button("Close") { closing = port }
                        }
                    }
                }
            }
        }
    }

    private func isBlocked(_ device: DevicesController.Device?) -> Bool {
        device.map { controller.blockedDevices.contains($0.mac) } ?? false
    }

    private var wifiCard: some View {
        Card(title: "Wi-Fi", subtitle: "Any change drops everyone's Wi-Fi for about 30 seconds") {
            ForEach(controller.wifi) { network in
                HStack(spacing: Theme.Space.m) {
                    Image(systemName: network.enabled ? "wifi" : "wifi.slash").frame(width: 22).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(network.name).font(Theme.Typo.body.weight(.medium))
                        Text(network.band + (network.hasPassword ? "" : " · No password")).font(Theme.Typo.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Change…") { editing = network }.disabled(controller.changing)
                    Toggle(network.name, isOn: Binding(get: { network.enabled }, set: { on in
                        if on { Task { await controller.turn(network, on: true) } } else { turningOff = network }
                    }))
                    .labelsHidden().toggleStyle(.switch).disabled(controller.changing)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var usageCard: some View {
        Card(title: "Internet used by each device", subtitle: nil) {
            HStack {
                Text(controller.usage == nil
                     ? "Your router isn't counting yet. It can only count from the moment you turn this on."
                     : "Counted by your router, download and upload together. Shown next to each device below.")
                    .font(Theme.Typo.caption).foregroundStyle(.secondary)
                Spacer()
                if controller.usage == nil {
                    Button("Start counting") { Task { await controller.countUsage(true) } }.buttonStyle(.borderedProminent).disabled(controller.changing)
                } else {
                    Button("Start from zero") { Task { await controller.resetUsage() } }.disabled(controller.changing)
                    Button("Stop") { Task { await controller.countUsage(false) } }.disabled(controller.changing)
                }
            }
        }
    }

    // MARK: - Devices

    private func rows(_ devices: [DevicesController.Device], online: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(devices) { d in
                if d.id != devices.first?.id { Divider() }
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { expanded.formSymmetricDifference([d.id]) }
                } label: { row(d, online: online) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows details")
                if expanded.contains(d.id) { details(d, online: online) }
            }
        }
    }

    private func row(_ d: DevicesController.Device, online: Bool) -> some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: symbol(d)).frame(width: 22).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(d.title).font(Theme.Typo.body.weight(.medium)).lineLimit(1)
                    if controller.blockedDevices.contains(d.mac) {
                        Text("Blocked").font(Theme.Typo.caption.weight(.semibold)).foregroundStyle(.red)
                    }
                    if online, controller.newDevices.contains(d.mac) {
                        Text("New").font(Theme.Typo.caption.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.orange.opacity(0.2), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text(subtitle(d)).font(Theme.Typo.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let used = controller.usage?[d.mac] {
                Text("\(bytes(used)) used").font(Theme.Typo.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Text(online ? d.ip : d.lastSeen.map { "Last seen \($0.formatted(.relative(presentation: .named)))" } ?? "")
                .font(Theme.Typo.body.monospacedDigit()).foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(Theme.Typo.caption).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded.contains(d.id) ? 90 : 0))
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func details(_ d: DevicesController.Device, online: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Grid(alignment: .leading, horizontalSpacing: Theme.Space.l, verticalSpacing: 6) {
                if let name = d.name, name != d.title { detail("Calls itself", name) }
                if d.hardwareAddress != nil || d.maker != nil { detail("Brand", d.maker ?? (d.hasPrivateAddress ? "Hidden (uses a private address)" : "Unknown")) }
                if let model = d.model { detail("Model", model) }
                if !d.services.isEmpty { detail("Offers", d.services.joined(separator: ", ")) }
                if !d.ip.isEmpty { detail("IP address", d.ip) }
                if let v6 = d.ipv6 { detail("IPv6 address", v6) }
                detail("Hardware address", d.hardwareAddress ?? "Hidden by macOS. Sign in to your router to see it")
                if online, let connection = controller.connections[d.mac] { detail("Connected by", connection) }
                if let used = controller.usage?[d.mac] { detail("Internet used", bytes(used)) }
                if let first = d.firstSeen { detail("First seen", first.formatted(date: .abbreviated, time: .shortened)) }
                if let last = d.lastSeen { detail("Last seen", last.formatted(date: .abbreviated, time: .shortened)) }
            }
            HStack {
                NicknameField(device: d) { controller.rename(d, to: $0) }
                Spacer()
                if controller.session.state == .signedIn, d.hardwareAddress != nil, !d.isRouter, !d.isThisMac {
                    if controller.blockedDevices.contains(d.mac) {
                        Button("Unblock…") { blocking = d }.disabled(controller.changing)
                    } else {
                        Button("Block from Wi-Fi…") { blocking = d }.disabled(controller.changing)
                    }
                }
                if !online, !controller.blockedDevices.contains(d.mac) { Button("Forget") { controller.forget(d) } }
            }
        }
        .padding(.leading, 34)
        .padding(.bottom, Theme.Space.m)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospacedDigit().textSelection(.enabled)
        }
        .font(Theme.Typo.body)
    }

    private func subtitle(_ d: DevicesController.Device) -> String {
        var parts: [String] = []
        if d.isRouter { parts.append("Router") }
        if let maker = d.maker, !d.title.contains(maker) { parts.append(maker) }
        if d.nickname != nil || d.isThisMac, let name = d.name { parts.append(name) }
        if let model = d.model, model != d.title { parts.append(model) }
        parts += d.services
        if let connection = controller.connections[d.mac] { parts.append(connection) }
        return parts.isEmpty ? d.hardwareAddress ?? "Sign in to your router for details" : parts.joined(separator: " · ")
    }

    private func bytes(_ n: UInt64) -> String { Int64(clamping: n).formatted(.byteCount(style: .file)) }

    private func symbol(_ d: DevicesController.Device) -> String {
        if d.isThisMac { return "laptopcomputer" }
        if d.isRouter { return "wifi.router" }
        let n = ([d.nickname, d.name, d.model, d.maker].compactMap(\.self) + d.services).joined(separator: " ").lowercased()
        func has(_ words: String...) -> Bool { words.contains { n.contains($0) } }
        if has("ipad", "tablet") { return "ipad" }
        if has("tv", "roku", "chromecast", "bravia") { return "tv" }
        if has("printer", "epson", "canon") { return "printer" }
        if has("iphone", "android", "phone", "poco", "redmi", "xiaomi", "galaxy", "oneplus", "vivo", "oppo", "realme", "pixel", "motorola") { return "iphone" }
        if has("sonos", "echo", "homepod", "speaker") { return "hifispeaker" }
        if has("macbook", "imac", "laptop", "desktop", "-pc", "windows") { return "laptopcomputer" }
        if has("camera", "hikvision", "dahua") { return "web.camera" }
        return "questionmark.circle"
    }
}

/// New name or password for one Wi-Fi network.
private struct WifiEditor: View {
    let network: RouterSession.Wifi
    let save: (String, String) -> Void
    @State private var name = ""
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    /// Same rules as the router's page: plain characters, 8 to 63 long.
    private var passwordOK: Bool { password.isEmpty || ((8...63).contains(password.count) && password.allSatisfy { $0.isASCII && !$0.isNewline }) }
    private var nameOK: Bool { (1...32).contains(name.utf8.count) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Change \(network.band) Wi-Fi").font(Theme.Typo.title)
            TextField("Name", text: $name)
            if network.hasPassword {
                SecureField("New password (leave empty to keep the old one)", text: $password)
                if !passwordOK { Text("Use 8 to 63 letters, numbers or symbols.").font(Theme.Typo.caption).foregroundStyle(.red) }
            }
            Text("Every device on this Wi-Fi will need to join again.")
                .font(Theme.Typo.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(name, password); dismiss() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!nameOK || !passwordOK || (name == network.name && password.isEmpty))
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(Theme.Space.xl)
        .frame(width: 420)
        .onAppear { name = network.name }
    }
}

private struct NicknameField: View {
    let device: DevicesController.Device
    let save: (String) -> Void
    @State private var text = ""

    var body: some View {
        TextField("Give it a name", text: $text)
            .textFieldStyle(.roundedBorder)
            .frame(width: 200)
            .onAppear { text = device.nickname ?? "" }
            .onSubmit { save(text) }
        Button("Save name") { save(text) }.disabled(text == (device.nickname ?? ""))
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
