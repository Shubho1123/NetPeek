import NetPeekCore
import Observation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// The built-in browser: tabs over the system's WebKit (Safari's engine).
/// Files a site offers go to the download queue instead of being shown.
@MainActor
@Observable
final class BrowserModel {
    private(set) var tabs: [BrowserTab] = []
    var selected: UUID?
    /// "Added to downloads" message, shown for a few seconds.
    private(set) var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored let boost: BoostController

    /// Set once the browser has been used, so plain downloads don't start
    /// WebKit just to look for cookies.
    static let usedKey = "browserUsed"

    init(boost: BoostController) {
        self.boost = boost
        newTab()
    }

    var current: BrowserTab? { tabs.first { $0.id == selected } }

    func newTab() { insert(BrowserTab(browser: self)) }

    /// Opens an address: in the current tab if it's empty, else a new one.
    func open(_ url: URL) {
        if current?.isBlank != true { newTab() }
        current?.load(url)
    }

    func insert(_ tab: BrowserTab) {
        let at = tabs.firstIndex { $0.id == selected }.map { $0 + 1 } ?? tabs.endIndex
        tabs.insert(tab, at: at)
        selected = tab.id
    }

    func close(_ tab: BrowserTab) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        tab.unload()
        tabs.remove(at: i)
        if tabs.isEmpty { newTab() }
        else if selected == tab.id { selected = tabs[max(0, i - 1)].id }
    }

    /// Frees the pages' memory when the window closes; tabs reload when
    /// shown again. Not while a page is still delivering a download.
    func unload() {
        guard boost.pageDownloads.isEmpty else { return }
        for tab in tabs { tab.unload() }
    }

    func queue(_ url: URL, name: String?, from page: URL?) {
        boost.add(url, name: name, referrer: Self.origin(page), page: page)
        show("Added to downloads: \(name ?? url.lastPathComponent)")
    }

    func show(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: - Shared with the downloader

    static let safariVersion = Bundle(path: "/Applications/Safari.app")?
        .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "26.0"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Safari/605.1.15"

    static func cookieHeader(for url: URL) async -> String? {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            .filter { applies($0, to: url) }
            .sorted { $0.path.count > $1.path.count }
        return cookies.isEmpty ? nil : cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// Whether someone is signed in to Google in NetPeek's browser. Google
    /// serves busy Drive files only to people who are.
    static func signedInToGoogle() async -> Bool {
        guard UserDefaults.standard.bool(forKey: usedKey) else { return false }
        return await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            .contains { $0.name == "SID" && $0.domain == ".google.com" }
    }

    /// Google's own sign-in page, returning to `page` afterwards.
    static func googleSignIn(then page: URL?) -> URL {
        var c = URLComponents(string: "https://accounts.google.com/ServiceLogin")!
        c.queryItems = [URLQueryItem(name: "continue", value: (page ?? URL(string: "https://drive.google.com/")!).absoluteString)]
        return c.url!
    }

    static func applies(_ cookie: HTTPCookie, to url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let domain = cookie.domain.lowercased()
        let sameSite = domain.hasPrefix(".")
            ? host == domain.dropFirst() || host.hasSuffix(domain)
            : host == domain
        let path = url.path.isEmpty ? "/" : url.path
        let inPath = cookie.path == "/" || path == cookie.path
            || path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/")
        return sameSite && inPath
            && (!cookie.isSecure || url.scheme?.lowercased() == "https")
            && (cookie.expiresDate.map { $0 > Date() } ?? true)
    }

    /// Only the site, never the full page address.
    private static func origin(_ page: URL?) -> String {
        guard let page, let scheme = page.scheme, ["http", "https"].contains(scheme), let host = page.host else { return "" }
        return "\(scheme)://\(host)\(page.port.map { ":\($0)" } ?? "")/"
    }

    /// What was typed in the address bar: an address, or words to search for.
    static func address(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let spaced = text.contains(where: \.isWhitespace)
        if !spaced, let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           ["http", "https"].contains(scheme), url.host != nil { return url }
        if !spaced, !text.contains("://"), let url = URL(string: "http://" + text), let host = url.host,
           host == "localhost" || host.contains(".") || host.contains(":") {
            // Routers and local servers rarely have certificates.
            let local = host == "localhost" || host.hasSuffix(".local") || host.allSatisfy { $0.isNumber || $0 == "." }
            return local ? url : URL(string: "https://" + text)
        }
        var search = URLComponents(string: "https://www.google.com/search")
        search?.queryItems = [URLQueryItem(name: "q", value: text)]
        return search?.url
    }
}

/// One browser tab.
@MainActor
@Observable
final class BrowserTab: NSObject, Identifiable {
    let id = UUID()
    private(set) var title = ""
    private(set) var url: URL?
    private(set) var isLoading = false
    private(set) var loadProgress = 0.0
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// Why the page couldn't be shown, instead of the page.
    private(set) var failure: String?
    private(set) var webView: BrowserWebView?
    var addressText = ""

    @ObservationIgnored private weak var browser: BrowserModel?
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []
    /// Opened by a page for a link; closed again if it only gave a download.
    @ObservationIgnored private var isPopup = false
    @ObservationIgnored private var openerPage: URL?
    /// A clicked link the site hasn't answered yet.
    @ObservationIgnored private var pendingLink: URL?
    @ObservationIgnored private var hasShownPage = false
    /// How each address was asked for: form answers can't be fetched again.
    @ObservationIgnored private var methods: [URL: String] = [:]
    @ObservationIgnored private var downloads: [ObjectIdentifier: (id: UUID, link: URL, file: URL, started: Date)] = [:]

    init(browser: BrowserModel, popup configuration: WKWebViewConfiguration? = nil, openedBy page: URL? = nil) {
        self.browser = browser
        super.init()
        if let configuration {
            isPopup = true
            openerPage = page
            attach(BrowserWebView(frame: .zero, configuration: configuration))
        }
    }

    var isBlank: Bool { url == nil && failure == nil && !isLoading }

    func load(_ url: URL) {
        failure = nil
        self.url = url
        addressText = url.absoluteString
        UserDefaults.standard.set(true, forKey: BrowserModel.usedKey)
        if webView == nil { attach(BrowserWebView(frame: .zero, configuration: Self.configuration())) }
        webView?.load(URLRequest(url: url))
    }

    /// Brings back a tab whose page was freed.
    func wake() { if webView == nil, failure == nil, let url { load(url) } }

    func stop() {
        pendingLink = nil
        webView?.stopLoading()
    }

    func reload() {
        if failure == nil, let webView, webView.url != nil { webView.reload() }
        else if let url { load(url) }
    }

    func unload() {
        observers = []
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        isLoading = false
        canGoBack = false
        canGoForward = false
    }

    /// Queues what's on screen (a video or PDF shown in the page, say).
    func downloadThis() {
        if let url, ["http", "https"].contains(url.scheme) { browser?.queue(url, name: nil, from: url) }
    }

    private static func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.applicationNameForUserAgent = "Version/\(BrowserModel.safariVersion) Safari/605.1.15"
        configuration.preferences.isElementFullscreenEnabled = true
        BrowserWebView.trackRightClicks(in: configuration)
        // Passkeys need an Apple entitlement NetPeek doesn't have, and fail
        // with a confusing error. Say so up front, so sites offer a password.
        configuration.userContentController.addUserScript(WKUserScript(
            source: "delete window.PublicKeyCredential;", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        return configuration
    }

    private func attach(_ view: BrowserWebView) {
        webView = view
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        view.onDownload = { [weak self] url in self?.browser?.queue(url, name: nil, from: self?.page) }
        observers = [
            view.observe(\.title) { [weak self] v, _ in MainActor.assumeIsolated { self?.title = v.title ?? "" } },
            view.observe(\.url) { [weak self] v, _ in
                MainActor.assumeIsolated {
                    guard let self, let url = v.url else { return }
                    self.url = url
                    self.addressText = url.absoluteString
                }
            },
            view.observe(\.isLoading) { [weak self] v, _ in MainActor.assumeIsolated { self?.isLoading = v.isLoading } },
            view.observe(\.estimatedProgress) { [weak self] v, _ in MainActor.assumeIsolated { self?.loadProgress = v.estimatedProgress } },
            view.observe(\.canGoBack) { [weak self] v, _ in MainActor.assumeIsolated { self?.canGoBack = v.canGoBack } },
            view.observe(\.canGoForward) { [weak self] v, _ in MainActor.assumeIsolated { self?.canGoForward = v.canGoForward } },
        ]
    }

    /// After a link turned out to be a file: back to the page it was on.
    private func tookDownload() {
        if isPopup, !hasShownPage { browser?.close(self); return }
        url = page
        addressText = url?.absoluteString ?? ""
    }

    /// The page on screen. (`webView.url` is already the clicked link while
    /// that is loading.)
    private var page: URL? { webView?.backForwardList.currentItem?.url ?? openerPage }

    /// A second click replaces a load the site hasn't answered yet. If that
    /// was a file, don't lose it.
    private func clicked(_ link: URL) {
        if let pending = pendingLink, pending != link, Self.looksLikeFile(pending) {
            browser?.queue(pending, name: nil, from: page)
        }
        pendingLink = link
    }

    static func looksLikeFile(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !url.pathExtension.isEmpty,
              let type = UTType(filenameExtension: url.pathExtension), !type.isDynamic else { return false }
        return [.archive, .diskImage, .audiovisualContent, .application, .executable, .pdf, .package,
                .spreadsheet, .presentation].contains { type.conforms(to: $0) }
    }
}

// MARK: - Navigation

extension BrowserTab: WKNavigationDelegate {
    private static let pageSchemes: Set<String> = ["http", "https", "about", "blob", "data", "javascript"]

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return decisionHandler(.cancel) }
        if !Self.pageSchemes.contains(scheme) {
            decisionHandler(.cancel)
            if scheme != "file" { openInOtherApp(url) }
            return
        }
        let method = action.request.httpMethod ?? "GET"
        methods[url] = method
        if action.shouldPerformDownload {
            guard scheme.hasPrefix("http"), method == "GET",
                  browser?.boost.browserOnlyHosts.contains(url.host ?? "") != true else { return decisionHandler(.download) }
            decisionHandler(.cancel)
            browser?.queue(url, name: nil, from: page)
            tookDownload()
            return
        }
        if action.targetFrame?.isMainFrame == true {
            if action.navigationType == .linkActivated { clicked(url) }
            else if pendingLink != nil { pendingLink = url }          // a redirect
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame { pendingLink = nil }
        let http = response.response as? HTTPURLResponse
        let attachment = http?.value(forHTTPHeaderField: "Content-Disposition")?
            .trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") ?? false
        guard attachment || !response.canShowMIMEType, (http?.statusCode ?? 200) < 400 else { return decisionHandler(.allow) }
        guard let url = response.response.url, url.scheme?.hasPrefix("http") == true, methods[url] ?? "GET" == "GET",
              browser?.boost.browserOnlyHosts.contains(url.host ?? "") != true else {
            return decisionHandler(.download)
        }
        decisionHandler(.cancel)
        browser?.queue(url, name: response.response.suggestedFilename, from: page)
        tookDownload()
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        tookDownload()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        failure = nil
        hasShownPage = true
        methods = methods.filter { $0.key == webView.url }
        if let url = webView.url, DownloadLink.isGoogle(url) { browser?.boost.googlePageOpened() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        show(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        show(error)
    }

    private func show(_ error: Error) {
        let error = error as NSError
        if error.code != NSURLErrorCancelled { pendingLink = nil }
        // Stopped by the user, or because the link became a download.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", [102, 204].contains(error.code) { return }
        if let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            url = failed
            addressText = failed.absoluteString
        }
        failure = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Only that page stopped; NetPeek and other tabs are separate.
        failure = "This page stopped working."
    }

    private func openInOtherApp(_ url: URL) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            browser?.show("No app on this Mac opens “\(url.scheme ?? "")” links.")
            return
        }
        let name = FileManager.default.displayName(atPath: app.path)
        ask("Open this link in \(name)?", detail: String(url.absoluteString.prefix(200)), ok: "Open") { yes in
            if yes { NSWorkspace.shared.open(url) }
        }
    }

    /// A question on the browser window.
    private func ask(_ text: String, detail: String = "", ok: String = "OK", cancel: Bool = true,
                     field: NSTextField? = nil, answer: @escaping @MainActor (Bool) -> Void) {
        guard let window = webView?.window else { return answer(false) }
        let alert = NSAlert()
        alert.messageText = text
        alert.informativeText = detail
        alert.accessoryView = field
        alert.addButton(withTitle: ok)
        if cancel { alert.addButton(withTitle: "Cancel") }
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { answer(response == .alertFirstButtonReturn) }
        }
    }
}

// MARK: - New windows, dialogs, uploads

extension BrowserTab: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let browser else { return nil }
        let tab = BrowserTab(browser: browser, popup: configuration, openedBy: page)
        browser.insert(tab)
        return tab.webView
    }

    func webViewDidClose(_ webView: WKWebView) { browser?.close(self) }

    private var site: String { webView?.url?.host ?? "This page" }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        ask(site, detail: message, cancel: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        ask(site, detail: message) { completionHandler($0) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        ask(site, detail: prompt, field: field) { completionHandler($0 ? field.stringValue : nil) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.begin { response in
            MainActor.assumeIsolated { completionHandler(response == .OK ? panel.urls : nil) }
        }
    }

    /// NetPeek has no use for the camera or microphone.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}

// MARK: - Downloads only the page can make

extension BrowserTab: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard let boost = browser?.boost else { return completionHandler(nil) }
        let file = DownloadLink.freeDestination(for: suggestedFilename, in: boost.folder)
        let id = boost.pageDownloadBegan(name: file.lastPathComponent, progress: download.progress) {
            download.cancel { _ in }
        }
        downloads[ObjectIdentifier(download)] = (id, response.url ?? download.originalRequest?.url ?? file, file, Date())
        browser?.show("Downloading \(file.lastPathComponent)")
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) { end(download, ok: true) }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        end(download, ok: false)
        if (error as NSError).code != NSURLErrorCancelled { browser?.show("The download failed. \(error.localizedDescription)") }
    }

    private func end(_ download: WKDownload, ok: Bool) {
        guard let d = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        browser?.boost.pageDownloadEnded(d.id, link: d.link, file: ok ? d.file : nil, started: d.started)
    }
}

// MARK: - Right-click

/// Adds "Download with Speed Boost" to the right-click menu of links, images
/// and videos (WebKit's own download items don't work inside other apps).
final class BrowserWebView: WKWebView {
    var onDownload: ((URL) -> Void)?
    private static let world = WKContentWorld.world(name: "NetPeek")
    private static let receiver = Receiver()

    static func trackRightClicks(in configuration: WKWebViewConfiguration) {
        let script = """
        addEventListener("contextmenu", e => {
          const at = e.composedPath().filter(n => n.closest);
          const link = at.find(n => n.tagName === "A" && n.href);
          const media = at.find(n => ["IMG", "VIDEO", "AUDIO"].includes(n.tagName));
          webkit.messageHandlers.rightClick.postMessage(
            String((link && link.href) || (media && (media.currentSrc || media.src)) || ""));
        }, true);
        """
        configuration.userContentController.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        configuration.userContentController.add(receiver, contentWorld: world, name: "rightClick")
    }

    private final class Receiver: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            (message.webView as? BrowserWebView)?.clicked = (message.body as? String).flatMap(URL.init(string:))
        }
    }

    private(set) var clicked: URL?

    override func rightMouseDown(with event: NSEvent) {
        clicked = nil
        super.rightMouseDown(with: event)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        let broken = menu.items.filter { ($0.identifier?.rawValue ?? "").contains("Download") }
        if let first = broken.first, let at = menu.items.firstIndex(of: first) {
            let item = NSMenuItem(title: "Download with Speed Boost", action: #selector(downloadClicked), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: at)
            broken.forEach(menu.removeItem)
        }
        super.willOpenMenu(menu, with: event)
    }

    @objc private func downloadClicked() {
        if let clicked, ["http", "https"].contains(clicked.scheme?.lowercased() ?? "") { onDownload?(clicked) }
    }
}
