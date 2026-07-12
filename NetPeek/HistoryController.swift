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

    static func databaseURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("NetPeek", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("history.sqlite")
    }
}
