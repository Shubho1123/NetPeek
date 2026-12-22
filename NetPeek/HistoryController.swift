import Foundation
import Observation
import NetPeekCore

/// Owns the history database and recorder in the app layer, wiring the
/// UI-independent `NetPeekCore` history types to the app's lifecycle:
/// database location, retention pruning, and flush-on-quit. Exposes the
/// `HistoryStore` for the dashboard's queries.
@MainActor
@Observable
final class HistoryController {

    private(set) var store: HistoryStore?
    private var recorder: HistoryRecorder?
    private let settings: Settings
    private var maintenanceTask: Task<Void, Never>?

    init(settings: Settings) {
        self.settings = settings
    }

    /// Open the database and start retention maintenance. Degrades quietly:
    /// if the store can't open, monitoring continues without history.
    func start() async {
        guard store == nil else { return }
        do {
            let url = try Self.databaseURL()
            Self.finishRestore(into: url)
            let store = try HistoryStore(path: url.path)
            self.store = store
            self.recorder = HistoryRecorder(store: store)
            await prune()
            scheduleMaintenance()
        } catch {
            store = nil
            recorder = nil
        }
    }

    func accumulate(interfaces: [InterfaceUsageSample], apps: [AppUsageSample]) async {
        await recorder?.accumulate(interfaces: interfaces, apps: apps)
    }

    /// Persist the in-progress bucket (call before quitting).
    func flush() async {
        await recorder?.flushPending()
    }

    // MARK: - Maintenance

    private func prune() async {
        guard let store else { return }
        let days = Double(settings.retention.rawValue)
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        try? await store.prune(before: cutoff)
    }

    private func scheduleMaintenance() {
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                await self?.prune()
            }
        }
    }

    // MARK: - Restore

    private static func stagedURL(_ database: URL) -> URL {
        database.deletingLastPathComponent().appendingPathComponent("history-restore.sqlite")
    }

    /// Checks a backup and leaves it ready to swap in at the next launch.
    func stageRestore(from backup: URL) async throws {
        let staged = Self.stagedURL(try Self.databaseURL())
        let copy = staged.appendingPathExtension("check")
        let files = FileManager.default
        func clean() { for end in ["", "-wal", "-shm"] { try? files.removeItem(atPath: copy.path + end) } }
        clean()
        defer { clean() }
        try files.copyItem(at: backup, to: copy)
        let checked = try HistoryStore(path: copy.path)
        guard try await checked.earliestSample() != nil else { throw CocoaError(.fileReadCorruptFile) }
        try? files.removeItem(at: staged)
        try await checked.backUp(to: staged)
    }

    private static func finishRestore(into database: URL) {
        let files = FileManager.default
        let staged = stagedURL(database)
        guard files.fileExists(atPath: staged.path) else { return }
        let old = database.deletingLastPathComponent().appendingPathComponent("history-before-restore.sqlite")
        for end in ["", "-wal", "-shm"] {
            try? files.removeItem(atPath: old.path + end)
            try? files.moveItem(atPath: database.path + end, toPath: old.path + end)
        }
        if !files.fileExists(atPath: database.path) { try? files.moveItem(at: staged, to: database) }
    }

    static func databaseURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("NetPeek", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("history.sqlite")
    }
}
