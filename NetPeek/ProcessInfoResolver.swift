import AppKit
import Darwin
import NetPeekCore

/// Resolves a pid to a user-facing display name and icon, cached.
///
/// Order of preference:
///  1. `NSRunningApplication` — localized app name + real app icon (GUI apps).
///  2. The executable path (`proc_pidpath`) → its enclosing `.app` bundle
///     icon, or the executable's icon, via `NSWorkspace` (daemons, helpers).
///  3. The ntstat descriptor name / `proc_name` / executable basename.
///
/// All lookups are cached per pid so the sampling path never repeatedly hits
/// AppKit (CPU budget, design §7).
@MainActor
final class ProcessInfoResolver {

    struct Resolved {
        let displayName: String
        let icon: NSImage?
        /// Executable path — the stable identity for history. nil if unknown.
        let executable: String?
        let bundleID: String?
    }

    private var cache: [pid_t: Resolved] = [:]

    static let systemIdentity = AppIdentity(
        executable: "/System/Library/Kernels/kernel", bundleID: nil,
        displayName: "macOS & system services")

    func resolve(pid: pid_t, fallbackName: String) -> Resolved {
        if let cached = cache[pid] { return cached }

        let resolved: Resolved
        if pid == 0 {
            resolved = Resolved(displayName: "macOS & system services",
                                icon: NSImage(named: NSImage.computerName),
                                executable: nil, bundleID: nil)
        } else if let app = NSRunningApplication(processIdentifier: pid) {
            let name = app.localizedName ?? nonEmpty(fallbackName) ?? procName(pid) ?? "PID \(pid)"
            resolved = Resolved(
                displayName: name, icon: app.icon,
                executable: app.executableURL?.path ?? executablePath(pid),
                bundleID: app.bundleIdentifier)
        } else {
            resolved = resolveFromExecutable(pid: pid, fallbackName: fallbackName)
        }
        cache[pid] = resolved
        return resolved
    }

    /// A stable `AppIdentity` for history, or nil for unattributed traffic
    /// (pid 0) or when no executable path can be determined.
    func identity(pid: pid_t, fallbackName: String) -> AppIdentity? {
        // Traffic the kernel handles itself (file sharing, Time Machine,
        // AirDrop, network drives) has no owning process. Keep it under one
        // stable identity so app totals add up to the interface totals.
        guard pid != 0 else { return Self.systemIdentity }
        let resolved = resolve(pid: pid, fallbackName: fallbackName)
        guard let executable = resolved.executable else { return nil }
        return AppIdentity(
            executable: executable,
            bundleID: resolved.bundleID,
            displayName: resolved.displayName)
    }

    /// Drop cache entries for pids no longer active, keeping it bounded.
    func prune(livePids: Set<pid_t>) {
        cache = cache.filter { livePids.contains($0.key) || $0.key == 0 }
    }

    // MARK: - Private

    private func resolveFromExecutable(pid: pid_t, fallbackName: String) -> Resolved {
        let path = executablePath(pid)
        let bundlePath = path.flatMap(enclosingBundlePath)
        let iconPath = bundlePath ?? path

        let icon = iconPath.map { NSWorkspace.shared.icon(forFile: $0) }
        let name = nonEmpty(fallbackName)
            ?? bundlePath.map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "") }
            ?? procName(pid)
            ?? path.map { ($0 as NSString).lastPathComponent }
            ?? "PID \(pid)"
        return Resolved(displayName: name, icon: icon, executable: path, bundleID: nil)
    }

    /// The `.app` directory containing an executable, e.g.
    /// `/Applications/Safari.app/Contents/MacOS/Safari` → `…/Safari.app`.
    private func enclosingBundlePath(_ executable: String) -> String? {
        guard let range = executable.range(of: ".app/", options: .backwards) else { return nil }
        return String(executable[..<range.lowerBound]) + ".app"
    }

    private func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func nonEmpty(_ s: String) -> String? {
        s.isEmpty ? nil : s
    }

    private func procName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self)
        return name.isEmpty ? nil : name
    }
}
