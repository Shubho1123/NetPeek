import Foundation

/// Turns the link a person pastes into something downloadable, and works out
/// what to call the file.
public enum DownloadLink {

    /// Google Drive share links open a preview *page*. Rewrite them to Drive's
    /// direct download address; every other link is returned unchanged.
    /// `confirm=t` skips the "can't scan for viruses" page on large files.
    public static func direct(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(),
              ["drive.google.com", "docs.google.com", "drive.usercontent.google.com"].contains(host)
        else { return url }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems ?? []
        let parts = url.pathComponents       // "/", "file", "d", "<id>", "view"

        var id: String?
        if parts.contains("file"), let d = parts.firstIndex(of: "d"), parts.count > d + 1 {
            id = parts[d + 1]            // also matches /file/u/0/d/<id>
        } else if ["uc", "open", "download"].contains(parts.last ?? "") {
            id = items.first { $0.name == "id" }?.value
        }
        guard let id, !id.isEmpty else { return url }

        var out = URLComponents(string: "https://drive.usercontent.google.com/download")!
        out.queryItems = [.init(name: "id", value: id), .init(name: "export", value: "download"),
                          .init(name: "confirm", value: "t")]
        // Older shared files also need the key from their share link.
        if let key = items.first(where: { $0.name.lowercased() == "resourcekey" }) {
            out.queryItems?.append(.init(name: "resourcekey", value: key.value))
        }
        // Which signed-in Google account, when someone uses several.
        if let user = items.first(where: { $0.name == "authuser" })?.value, user != "0" {
            out.queryItems?.append(.init(name: "authuser", value: user))
        }
        return out.url ?? url
    }

    /// Where the "Download anyway" button on Drive's page for big files leads.
    static func confirmation(in page: String) -> URL? {
        guard let form = page.range(of: "(?s)<form[^>]*id=\"download-form\".*?</form>", options: [.regularExpression, .caseInsensitive])
        else { return nil }
        let html = String(page[form])
        guard let action = attribute("action", in: html), var out = URLComponents(string: action),
              out.scheme == "https", out.host == "drive.usercontent.google.com" else { return nil }
        var items: [URLQueryItem] = []
        var rest = html[...]
        while let input = rest.range(of: "(?s)<input[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            let tag = String(rest[input])
            if let name = attribute("name", in: tag), let value = attribute("value", in: tag) { items.append(.init(name: name, value: value)) }
            rest = rest[input.upperBound...]
        }
        guard items.contains(where: { $0.name == "id" }) else { return nil }
        out.queryItems = items
        // "+" would be read as a space.
        out.percentEncodedQuery = out.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return out.url
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let r = tag.range(of: "\\s\(name)=\"[^\"]*\"", options: [.regularExpression, .caseInsensitive]),
              let quote = tag[r].firstIndex(of: "\"") else { return nil }
        return tag[r][tag.index(after: quote)...].dropLast().replacingOccurrences(of: "&amp;", with: "&")
    }

    static func pageTitle(_ page: String) -> String {
        guard let r = page.range(of: "(?s)<title[^>]*>.*?</title>", options: [.regularExpression, .caseInsensitive]) else { return "untitled" }
        return String(page[r].replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression).prefix(80))
    }

    public static func isGoogle(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return host == "google.com" || host.hasSuffix(".google.com")
    }

    /// The server's name for the file if it gave one, else the link's.
    static func fileName(contentDisposition: String?, url: URL) -> String {
        clean(contentDisposition.flatMap(dispositionName) ?? "") ?? clean(url.lastPathComponent) ?? "download"
    }

    private static func dispositionName(_ header: String) -> String? {
        // RFC 5987 form wins: filename*=UTF-8''na%C3%AFve.zip
        if let r = header.range(of: "filename\\*\\s*=\\s*[^';]*'[^']*'[^;]+", options: [.regularExpression, .caseInsensitive]),
           let raw = header[r].split(separator: "'", omittingEmptySubsequences: false).last,
           let name = raw.trimmingCharacters(in: .whitespaces).removingPercentEncoding {
            return name
        }
        guard let r = header.range(of: "filename\\s*=\\s*(\"[^\"]*\"|[^;]+)", options: [.regularExpression, .caseInsensitive]),
              let eq = header[r].firstIndex(of: "=") else { return nil }
        let name = header[r][header.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        // Headers are read as Latin-1, but servers often send raw UTF-8 here.
        return name.data(using: .isoLatin1).flatMap { String(data: $0, encoding: .utf8) } ?? name
    }

    /// Never let a server-supplied name leave the folder or hide the file.
    private static func clean(_ name: String) -> String? {
        var n = name.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
        while n.hasPrefix(".") { n.removeFirst() }
        while n.utf8.count > 200 { n.removeFirst() }     // keep the extension
        n = n.trimmingCharacters(in: .whitespaces)
        return n.isEmpty || n == "_" ? nil : n
    }

    /// `name` in `folder`, numbered if that name is taken ("file 2.zip").
    public static func freeDestination(for name: String, in folder: URL) -> URL {
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}
