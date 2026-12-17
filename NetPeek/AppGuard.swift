import AppKit
import NetPeekCore
import Observation
import UserNotifications

/// Data Saver and Focus mode, without blocking.
///
/// Real per-app blocking needs a Network Extension (paid Apple Developer
/// account). Until then both modes watch per-app traffic and act through
/// what any app may do: a notification with a "Quit App" button, a list of
/// offenders with Quit buttons, and (Focus, opt-in) quitting automatically.
@MainActor
@Observable
final class AppGuard {

    struct Offender: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var bytesLastMinute: UInt64
        var id: String { bundleID }
    }

    /// Apps currently over the line (Data Saver: heavy in the background;
    /// Focus: any real traffic from a non-allowed app).
    private(set) var offenders: [Offender] = []

    private let settings: Settings
    /// bundleID → recent (time, bytes) samples, trimmed to the last minute.
    private var recent: [String: [(Date, UInt64)]] = [:]
    private var names: [String: String] = [:]
    private var lastWarned: [String: Date] = [:]

    static let quitCategory = "netpeek-quit-app"
    static let quitAction = "netpeek-quit-app.quit"

    /// Focus mode: below this an app's traffic is ignored (keep-alives).
    private static let focusThreshold: UInt64 = 1_000_000          // 1 MB / min
    private static let warnEvery: TimeInterval = 30 * 60

    init(settings: Settings) { self.settings = settings }

    var isActive: Bool { settings.dataSaverEnabled || settings.focusEnabled }

    /// Feed one full per-process sample.
    func observe(_ processes: [ProcessUsage]) {
        guard isActive else {
            if !offenders.isEmpty { offenders = [] }
            recent.removeAll()
            return
        }
        let now = Date()
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        for p in processes where p.pid > 0 {
            let bytes = p.rxBytes &+ p.txBytes
            guard bytes > 0, let owner = Self.ownerApp(pid: p.pid) else { continue }
            guard owner.bundleID != Bundle.main.bundleIdentifier else { continue }
            names[owner.bundleID] = owner.name
            recent[owner.bundleID, default: []].append((now, bytes))
        }
        let cutoff = now.addingTimeInterval(-60)
        var list: [Offender] = []
        for (id, samples) in recent {
            let kept = samples.filter { $0.0 >= cutoff }
            recent[id] = kept.isEmpty ? nil : kept
            let total = kept.reduce(UInt64(0)) { $0 &+ $1.1 }
            guard total > 0, let name = names[id] else { continue }

            if settings.focusEnabled, !settings.focusAllowed.contains(id), total >= Self.focusThreshold {
                list.append(Offender(bundleID: id, name: name, bytesLastMinute: total))
                if settings.focusAutoQuit {
                    quit(bundleID: id)
                } else {
                    warn(id, title: "\(name) is using the internet during Focus",
                         body: "\(RateFormatting.bytes(total)) in the last minute.")
                }
            } else if settings.dataSaverEnabled, id != front,
                      total >= UInt64(max(1, settings.dataSaverThresholdMB)) * 1_000_000 {
                list.append(Offender(bundleID: id, name: name, bytesLastMinute: total))
                warn(id, title: "\(name) is using a lot of data in the background",
                     body: "\(RateFormatting.bytes(total)) in the last minute. Quit it to save data.")
            }
        }
        offenders = list.sorted { $0.bytesLastMinute > $1.bytesLastMinute }
    }

    func quit(bundleID: String) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            app.terminate()
        }
        offenders.removeAll { $0.bundleID == bundleID }
        recent[bundleID] = nil
    }

    /// Opens Wi-Fi settings, where macOS's own Low Data Mode lives.
    func openLowDataModeSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Running GUI apps that could be allowed in Focus.
    static func runningApps() -> [(bundleID: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app in app.bundleIdentifier.map { ($0, app.localizedName ?? $0) } }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    // MARK: - Private

    private func warn(_ bundleID: String, title: String, body: String) {
        if let last = lastWarned[bundleID], Date().timeIntervalSince(last) < Self.warnEvery { return }
        lastWarned[bundleID] = Date()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = Self.quitCategory
        content.userInfo = ["bundleID": bundleID]
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(UNNotificationRequest(
                identifier: "guard-\(bundleID)-\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil))
        }
    }

    private static var ownerCache: [pid_t: (bundleID: String, name: String)?] = [:]

    /// The app a process belongs to: helpers inside Foo.app count as Foo.
    private static func ownerApp(pid: pid_t) -> (bundleID: String, name: String)? {
        if let cached = ownerCache[pid] { return cached }
        var result: (String, String)?
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            let path = String(cString: buf)
            // Outermost ".app" in the path.
            if let range = path.range(of: ".app/") {
                let appPath = String(path[..<range.lowerBound]) + ".app"
                if !appPath.hasPrefix("/System/"), let bundle = Bundle(path: appPath), let id = bundle.bundleIdentifier {
                    let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                        ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                        ?? URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
                    result = (id, name)
                }
            }
        }
        if ownerCache.count > 2000 { ownerCache.removeAll() }
        ownerCache[pid] = result
        return result
    }
}
