import AppKit
import Foundation
import NetPeekCore
import Observation
import UserNotifications

/// Checks the release feed and applies NetPeek's update policy:
/// - patch releases (0.2.1 → 0.2.2) download, verify, and install silently,
///   restarting NetPeek only while no NetPeek window is in use;
/// - minor/major releases post a notification with an "Install" action.
///
/// No third-party updater: the feed is `update.json` on the latest GitHub
/// release, and every zip must carry an Ed25519 signature from the release
/// key (see `UpdatePublicKey`) before it is installed.
@MainActor
@Observable
final class UpdateController: NSObject {

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(String)          // waiting for the user
        case downloading(String)
        case readyToRestart(String)     // patch staged; waits for an idle moment
        case unsupportedSystem(String)
        case failed(String)
    }

    static let defaultFeedURL = URL(string: "https://github.com/shubho1123/NetPeek/releases/latest/download/update.json")!

    /// The feed to poll. For local release testing only, a `localhost` feed
    /// can be set with `defaults write <bundle-id> updateFeedURL http://127.0.0.1:8765/update.json`.
    /// Any other override is ignored. The Ed25519 signature check still applies.
    static var feedURL: URL {
        if let raw = UserDefaults.standard.string(forKey: "updateFeedURL"),
           let url = URL(string: raw), isLocalTestURL(url) { return url }
        return defaultFeedURL
    }

    static func isLocalTestURL(_ url: URL) -> Bool {
        url.scheme == "http" && ["127.0.0.1", "localhost"].contains(url.host ?? "")
    }
    static let checkInterval: Duration = .seconds(6 * 60 * 60)
    private static let notificationCategory = "NETPEEK_UPDATE"
    private static let installAction = "INSTALL"

    private(set) var state: State = .idle
    private(set) var lastChecked: Date?
    private(set) var latestNotes: String?

    let currentVersion: SemanticVersion
    private let settings: Settings
    /// True when restarting would not interrupt the user (no dropdown or
    /// dashboard open).
    private let isIdle: @MainActor () -> Bool
    /// Handles "Quit App" from Data Saver / Focus notifications.
    var onQuitApp: ((String) -> Void)?
    private var pending: UpdateManifest?
    private var stagedApp: URL?
    private var loopTask: Task<Void, Never>?
    private var notifiedVersion: String?

    init(settings: Settings, isIdle: @escaping @MainActor () -> Bool) {
        self.settings = settings
        self.isIdle = isIdle
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.currentVersion = raw.flatMap(SemanticVersion.init) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        super.init()
    }

    // MARK: - Lifecycle

    func start() {
        guard loopTask == nil else { return }
        configureNotifications()
        loopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))   // let launch settle
            while !Task.isCancelled {
                guard let self else { return }
                if self.settings.checkForUpdates { await self.check(userInitiated: false) }
                try? await Task.sleep(for: Self.checkInterval)
            }
        }
        // Retry a staged restart each minute until NetPeek is idle.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                if case .readyToRestart = self.state, self.isIdle() { self.relaunchIntoStagedApp() }
            }
        }
    }

    // MARK: - Checking

    func check(userInitiated: Bool) async {
        switch state {
        case .checking, .downloading: return
        default: break
        }
        state = .checking
        do {
            var request = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw UpdateError.message("The update feed is not reachable right now.")
            }
            let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
            lastChecked = .now
            latestNotes = manifest.notes
            // A user-initiated check of a patch still installs quietly; a
            // user-initiated check of a big one just shows "available".
            let decision = UpdatePolicy.decide(
                current: currentVersion, manifest: manifest,
                autoInstallPatches: settings.autoInstallPatches)
            switch decision {
            case .upToDate:
                state = .upToDate
            case .unsupportedSystem(let v):
                state = .unsupportedSystem(v.description)
            case .installSilently:
                pending = manifest
                await downloadAndStage(manifest)
            case .notifyUser(let v):
                pending = manifest
                state = .available(v.description)
                if !userInitiated { notify(version: v.description, notes: manifest.notes) }
            }
        } catch {
            state = .failed(Self.describe(error))
        }
    }

    /// User clicked "Install" (Settings or notification).
    func installPending() async {
        guard let manifest = pending else { return }
        await downloadAndStage(manifest)
        if case .readyToRestart = state { relaunchIntoStagedApp() }
    }

    // MARK: - Download, verify, stage

    private func downloadAndStage(_ manifest: UpdateManifest) async {
        state = .downloading(manifest.version)
        do {
            guard manifest.url.scheme == "https" || Self.isLocalTestURL(manifest.url) else { throw UpdateError.message("Insecure download URL.") }
            let (file, response) = try await URLSession.shared.download(from: manifest.url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw UpdateError.message("Download failed.")
            }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            try UpdateVerifier.verify(data: data, manifest: manifest, publicKeyBase64: UpdatePublicKey.base64)

            let staging = FileManager.default.temporaryDirectory
                .appendingPathComponent("NetPeekUpdate-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try await Self.run("/usr/bin/ditto", ["-x", "-k", file.path, staging.path])
            let app = staging.appendingPathComponent("NetPeek.app")
            try validateStagedApp(app, expectedVersion: manifest.version)
            // Already signature-checked above; drop the download quarantine so
            // Gatekeeper doesn't block the relaunch of an un-notarized build.
            try? await Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])

            stagedApp = app
            state = .readyToRestart(manifest.version)
            if isIdle() { relaunchIntoStagedApp() }
        } catch {
            state = .failed(Self.describe(error))
        }
    }

    private func validateStagedApp(_ app: URL, expectedVersion: String) throws {
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              let v = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              SemanticVersion(v) == SemanticVersion(expectedVersion)
        else { throw UpdateError.message("The downloaded app doesn't match the release.") }
    }

    // MARK: - Install

    /// Swaps the running bundle for the staged one and relaunches. A detached
    /// shell helper waits for this process to exit, moves the old app aside, moves the new one in place, and opens it. If the
    /// swap fails it restores the old app and reopens that instead.
    private func relaunchIntoStagedApp() {
        guard let staged = stagedApp else { return }
        let target = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
            state = .failed("NetPeek can't replace itself in \(target.deletingLastPathComponent().path). Move it to Applications.")
            return
        }
        let backup = staged.deletingLastPathComponent().appendingPathComponent("NetPeek-old.app")
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        if mv "$2" "$4" && mv "$3" "$2"; then
          rm -rf "$4"
        else
          [ -d "$4" ] && [ ! -d "$2" ] && mv "$4" "$2"
        fi
        open "$2"
        """
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, "netpeek-updater",
                            String(ProcessInfo.processInfo.processIdentifier),
                            target.path, staged.path, backup.path]
        do {
            try helper.run()
            NSApp.terminate(nil)
        } catch {
            state = .failed("Couldn't start the installer.")
        }
    }

    // MARK: - Notifications

    private func configureNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let install = UNNotificationAction(identifier: Self.installAction, title: "Install & Restart")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.notificationCategory, actions: [install],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: AppGuard.quitCategory,
                                   actions: [UNNotificationAction(identifier: AppGuard.quitAction,
                                                                  title: "Quit App", options: [.destructive])],
                                   intentIdentifiers: []),
        ])
    }

    private func notify(version: String, notes: String?) {
        guard notifiedVersion != version else { return }   // once per version per run
        notifiedVersion = version
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "NetPeek \(version) is available"
            content.body = notes.map { String($0.prefix(180)) } ?? "A new version of NetPeek is ready to install."
            content.categoryIdentifier = Self.notificationCategory
            content.sound = .default
            try? await center.add(UNNotificationRequest(
                identifier: "netpeek-update-\(version)", content: content, trigger: nil))
        }
    }

    // MARK: - Helpers

    private enum UpdateError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { m } else { nil } }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case UpdateVerifier.Failure.checksumMismatch, UpdateVerifier.Failure.badSignature:
            "The update failed its security check and was not installed."
        case is DecodingError:
            "The update feed couldn't be read."
        default:
            (error as? LocalizedError)?.errorDescription ?? "Couldn't check for updates."
        }
    }

    private static func run(_ tool: String, _ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            p.terminationHandler = { proc in
                proc.terminationStatus == 0
                    ? cont.resume()
                    : cont.resume(throwing: UpdateError.message("\(tool) failed while installing."))
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }
}

extension UpdateController: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let category = response.notification.request.content.categoryIdentifier
        let bundleID = response.notification.request.content.userInfo["bundleID"] as? String
        await MainActor.run {
            if category == AppGuard.quitCategory {
                if action == AppGuard.quitAction, let bundleID { self.onQuitApp?(bundleID) }
                return
            }
            switch action {
            case Self.installAction:
                Task { await self.installPending() }
            case UNNotificationDefaultActionIdentifier:
                // Clicked the banner itself: open Preferences to the update row.
                NSApp.activate()
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            default:
                break
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
