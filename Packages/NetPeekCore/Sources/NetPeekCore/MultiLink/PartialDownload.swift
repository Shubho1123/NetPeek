import CryptoKit
import Foundation

/// An unfinished download: which bytes are still missing from a file on disk.
public struct PartialDownload: Codable, Sendable, Identifiable, Equatable {
    /// The link's direct form, so any style of link to the same Drive file matches.
    public let id: String
    /// The link as pasted, to start it again.
    public let link: URL
    public let name: String
    /// The incomplete file ("movie.mp4.netpeekdownload").
    public let file: URL
    public let totalBytes: UInt64
    /// ETag or Last-Modified: if it changes, the server's file is a new one.
    let validator: String?
    /// [first, last] byte pairs not yet on disk.
    var missing: [[UInt64]]

    public var receivedBytes: UInt64 {
        totalBytes - min(totalBytes, missing.reduce(0) { $0 + ($1[1] - $1[0] + 1) })
    }
    public var fraction: Double { totalBytes == 0 ? 0 : Double(receivedBytes) / Double(totalBytes) }

    static func key(for link: URL) -> String {
        DownloadLink.direct(link).absoluteString
            .replacingOccurrences(of: "&authuser=[^&]*", with: "", options: .regularExpression)
    }

    /// Whether the bytes on disk can be continued with what the server has now.
    func matches(length: UInt64?, validator: String?) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? UInt64
        return length == totalBytes && size == totalBytes && self.validator == validator
            && missing.allSatisfy { $0.count == 2 && $0[0] <= $0[1] && $0[1] < totalBytes }
    }
}

/// Remembers unfinished downloads across tab switches, quits and crashes:
/// one small JSON file each.
public struct PartialStore: Sendable {
    public static let suffix = "netpeekdownload"
    private let directory: URL

    public init(directory: URL) { self.directory = directory }

    private func path(_ id: String) -> URL {
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hash).json")
    }

    func load(_ id: String) -> PartialDownload? {
        (try? Data(contentsOf: path(id))).flatMap { try? JSONDecoder().decode(PartialDownload.self, from: $0) }
    }

    func save(_ partial: PartialDownload) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(partial).write(to: path(partial.id), options: .atomic)
    }

    func forget(_ id: String) { try? FileManager.default.removeItem(at: path(id)) }

    /// Unfinished downloads whose file is reachable, most recent first. (One
    /// on an unplugged drive is hidden, not forgotten.)
    public func all() -> [PartialDownload] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        return files.filter { $0.pathExtension == "json" }.sorted { date($0) > date($1) }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(PartialDownload.self, from: $0) } }
            .filter { FileManager.default.fileExists(atPath: $0.file.path) }
    }

    /// Deletes the incomplete file for a link, and its record.
    public func discard(link: URL) {
        let id = PartialDownload.key(for: link)
        if let partial = load(id) { try? FileManager.default.removeItem(at: partial.file) }
        forget(id)
    }

    /// Saved in the last half minute, i.e. it was running until just now.
    public func isRecent(_ partial: PartialDownload) -> Bool {
        let date = (try? path(partial.id).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return date.map { Date().timeIntervalSince($0) < 30 } ?? false
    }
}
