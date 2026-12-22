import Foundation
import Testing
@testable import NetPeekCore

@Suite("Download links")
struct DownloadLinkTests {
    @Test("follows Drive's own Download anyway button, and only to Drive")
    func driveConfirmation() {
        let page = """
        <title>Google Drive - Virus scan warning</title>
        <form id="download-form" action="https://drive.usercontent.google.com/download" method="get">
        <input type="submit" id="uc-download-link" value="Download anyway"/><input type="hidden" name="id" value="abc">
        <input type="hidden" name="confirm" value="t"><input type="hidden" name="at" value="x+y:1&amp;2"></form>
        """
        #expect(DownloadLink.confirmation(in: page)?.absoluteString
                == "https://drive.usercontent.google.com/download?id=abc&confirm=t&at=x%2By:1%262")
        #expect(DownloadLink.confirmation(in: page.replacingOccurrences(of: "drive.usercontent.google.com", with: "evil.com")) == nil)
        #expect(DownloadLink.pageTitle(page) == "Google Drive - Virus scan warning")
    }

    @Test("Drive share links become direct downloads", arguments: [
        "https://drive.google.com/file/d/ABC_1-2/view?usp=sharing",
        "https://drive.google.com/file/u/0/d/ABC_1-2/view",
        "https://drive.google.com/open?id=ABC_1-2",
        "https://drive.google.com/uc?export=download&id=ABC_1-2",
        "https://drive.google.com/u/0/uc?id=ABC_1-2&export=download",
    ])
    func drive(_ link: String) {
        #expect(DownloadLink.direct(URL(string: link)!).absoluteString
                == "https://drive.usercontent.google.com/download?id=ABC_1-2&export=download&confirm=t")
    }

    @Test("resource key is kept; other links are untouched")
    func others() {
        let keyed = DownloadLink.direct(URL(string: "https://drive.google.com/file/d/A/view?resourcekey=0-k")!)
        #expect(keyed.absoluteString.hasSuffix("&resourcekey=0-k"))
        for link in ["https://example.com/file/d/A/view", "https://drive.google.com/drive/folders/A"] {
            #expect(DownloadLink.direct(URL(string: link)!).absoluteString == link)
        }
    }

    @Test("a file that doesn't fit says so and leaves nothing behind")
    func noSpace() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("netpeek-\(UUID()).bin")
        #expect { try MultiLinkDownloader.create(file, size: 1 << 60) } throws: {
            guard case .notEnoughSpace(let needed, let free)? = $0 as? MultiLinkDownloader.Failure else { return false }
            return needed == 1 << 60 && free > 0
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("trying again uses the newly chosen folder, unless the file has begun")
    func newFolder() {
        let link = URL(string: "https://x.com/a.mp4")!, a = URL(filePath: "/a"), b = URL(filePath: "/b")
        var list = DownloadList()
        let id = list.add(link, folder: a)
        list[id]?.state = .failed
        #expect(list.add(link, folder: b) == id && list[id]?.folder == b)
        list[id]?.receivedBytes = 5
        list[id]?.state = .failed
        list.add(link, folder: a)
        #expect(list[id]?.folder == b)
    }

    @Test("file names come from the server and can't escape the folder")
    func names() {
        let url = URL(string: "https://x.com/download?id=1")!
        func name(_ h: String?) -> String { DownloadLink.fileName(contentDisposition: h, url: url) }
        #expect(name("attachment; filename=\"my file.zip\"") == "my file.zip")
        #expect(name("attachment; filename=\"a.zip\"; filename*=UTF-8''na%C3%AFve.zip") == "naïve.zip")
        #expect(name("attachment; filename=\"../../.ssh/keys\"") == "_.._.ssh_keys")
        #expect(name(nil) == "download")
    }

    @Test("live Drive download", .enabled(if: ProcessInfo.processInfo.environment["NETPEEK_LIVE_DRIVE"] != nil))
    func liveDrive() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let links = await NetworkLinks.current()
        let agent: @Sendable (URL) async -> [String: String] = { _ in ["User-Agent":
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"] }
        let store = PartialStore(directory: folder.appendingPathComponent("state"))
        let url = URL(string: ProcessInfo.processInfo.environment["NETPEEK_LIVE_DRIVE"]!)!
        let file = try await MultiLinkDownloader(links: links, headers: agent).download(url, into: folder, resuming: store)
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! Int
        let head = try FileHandle(forReadingFrom: file).read(upToCount: 4)!
        print("LIVE \(file.lastPathComponent) \(size) bytes, starts \([UInt8](head))")
        // A private/missing file must explain itself, and leave nothing behind.
        await #expect(throws: MultiLinkDownloader.Failure.driveNotAccessible) {
            _ = try await MultiLinkDownloader(links: links).download(
                URL(string: "https://drive.google.com/file/d/1AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/view")!, into: folder, resuming: store)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [file.lastPathComponent, "state"].sorted())
    }
}

@Suite("Download list")
struct DownloadListTests {
    private let folder = URL(fileURLWithPath: "/tmp/x", isDirectory: true)
    private func link(_ n: Int) -> URL { URL(string: "https://x.com/\(n).zip")! }

    @Test("runs in order, skips paused, re-queues a stopped link instead of duplicating")
    func queue() {
        var list = DownloadList()
        let a = list.add(link(1), folder: folder), b = list.add(link(2), folder: folder), c = list.add(link(3), folder: folder)
        #expect(list.next?.id == a)
        list[a]?.state = .downloading
        #expect(list.current?.id == a && list.next?.id == b)
        #expect(list.add(link(1), folder: folder) == a && list[a]?.state == .downloading)
        list.moveToFront(c)
        #expect(list.next?.id == c)
        list[c]?.state = .paused
        #expect(list.next?.id == b)
        #expect(list.add(link(3), folder: folder) == c && list[c]?.state == .waiting)
        list[a]?.state = .finished
        #expect(list.add(link(1), folder: folder) != a)          // finished: download again
        #expect(list.items.count == 4)
    }

    @Test("history stays until cleared; auto-clear only drops old finished ones")
    func history() throws {
        var list = DownloadList()
        let now = Date()
        for (n, age) in [(1, 30.0), (2, 10 * 3600), (3, 9 * 86400)] {
            let id = list.add(link(n), folder: folder)
            list[id]?.state = .finished
            list[id]?.finishedAt = now.addingTimeInterval(-age)
        }
        let waiting = list.add(link(4), folder: folder)
        #expect(list.history.map(\.title) == ["1.zip", "2.zip", "3.zip"])
        list = try JSONDecoder().decode(DownloadList.self, from: JSONEncoder().encode(list))
        #expect(list.history.count == 3)
        list.clearHistory(olderThan: 7 * 86400, now: now)
        #expect(list.history.count == 2)
        list.clearHistory()
        #expect(list.items.map(\.id) == [waiting])
    }

    @Test("after a relaunch, the running download continues and stray files are listed")
    func restore() {
        var list = DownloadList()
        let a = list.add(link(1), folder: folder)
        list[a]?.state = .downloading
        func partial(_ n: Int) -> PartialDownload {
            PartialDownload(id: PartialDownload.key(for: link(n)), link: link(n), name: "\(n).zip",
                            file: folder.appendingPathComponent("\(n)"), totalBytes: 100, validator: nil, missing: [[60, 99]])
        }
        list.restore(partials: [partial(1), partial(2), partial(3)]) { $0.name == "3.zip" }
        #expect(list.items.map(\.state) == [.waiting, .paused, .waiting])
        #expect(list.items.allSatisfy { $0.fraction == 0.6 })
    }
}
