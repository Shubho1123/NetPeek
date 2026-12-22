import AppKit
import NetPeekCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Your Data: spreadsheet export, backup, and restore.
struct DataToolsSection: View {
    let history: HistoryController
    @State private var message: String?
    @State private var restoring = false

    var body: some View {
        Section {
            HStack {
                Button("Export Spreadsheet…") { export() }
                Button("Back Up…") { backUp() }
                Button("Restore…") { restoring = true }
                Spacer()
            }
            .disabled(history.store == nil)
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Your Data")
        } footer: {
            Text("The spreadsheet lists each day's use for every app. A backup holds all your history, including your phone's.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("Replace your history with a backup?", isPresented: $restoring) {
            Button("Choose Backup…") { restore() }
        } message: { Text("NetPeek restarts to finish. Your current history is kept in a separate file, just in case.") }
    }

    private func save(_ name: String, _ type: UTType) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url : nil
    }
    private var stamp: String { Date.now.formatted(.iso8601.year().month().day()) }
    private static let backupType = UTType(filenameExtension: "netpeekbackup") ?? .data

    private func export() {
        guard let store = history.store, let url = save("NetPeek \(stamp).csv", .commaSeparatedText) else { return }
        Task {
            do {
                try Data(try await store.csv().utf8).write(to: url, options: .atomic)
                message = "Saved \(url.lastPathComponent)."
            } catch { message = "The spreadsheet couldn't be saved. Check the folder and try again." }
        }
    }

    private func backUp() {
        guard let store = history.store, let url = save("NetPeek \(stamp).netpeekbackup", Self.backupType) else { return }
        Task {
            await history.flush()
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            do {
                try await store.backUp(to: temp)
                try Data(contentsOf: temp).write(to: url, options: .atomic)
                message = "Saved \(url.lastPathComponent)."
            } catch { message = "The backup couldn't be saved. Check the folder and try again." }
        }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.backupType]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await history.stageRestore(from: url)
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = true
                await history.flush()
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
                NSApp.terminate(nil)
            } catch { message = "That file isn't a NetPeek backup, or it couldn't be read. Nothing was changed." }
        }
    }
}
