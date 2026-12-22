import SwiftUI
import WebKit

/// The Browser screen: tabs, address bar and the page.
struct BrowserView: View {
    @Bindable var browser: BrowserModel
    let showDownloads: () -> Void
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            if let tab = browser.current {
                toolbar(tab)
                ZStack(alignment: .top) {
                    page(tab)
                    if tab.isLoading {
                        ProgressView(value: tab.loadProgress).progressViewStyle(.linear)
                            .controlSize(.mini).offset(y: -4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) { toast }
        .background(.background)
        .onAppear { focusIfBlank() }
        .onChange(of: browser.selected, initial: true) { browser.current?.wake(); focusIfBlank() }
    }

    private func focusIfBlank() { if browser.current?.isBlank == true { addressFocused = true } }

    private var tabBar: some View {
        HStack(spacing: Theme.Space.xs) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    ForEach(browser.tabs) { tab in
                        TabChip(tab: tab, selected: tab.id == browser.selected) {
                            browser.selected = tab.id
                        } close: {
                            browser.close(tab)
                        }
                    }
                }
            }
            Button("New tab", systemImage: "plus") { browser.newTab() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .keyboardShortcut("t")
                .help("New tab (⌘T)")
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.top, Theme.Space.s)
    }

    private func toolbar(_ tab: BrowserTab) -> some View {
        @Bindable var tab = tab
        return HStack(spacing: Theme.Space.s) {
            Group {
                Button("Back", systemImage: "chevron.left") { tab.webView?.goBack() }
                    .disabled(!tab.canGoBack)
                    .keyboardShortcut("[")
                Button("Forward", systemImage: "chevron.right") { tab.webView?.goForward() }
                    .disabled(!tab.canGoForward)
                    .keyboardShortcut("]")
                if tab.isLoading {
                    Button("Stop", systemImage: "xmark") { tab.stop() }
                } else {
                    Button("Reload", systemImage: "arrow.clockwise") { tab.reload() }
                        .disabled(tab.isBlank)
                        .keyboardShortcut("r")
                }
            }
            .buttonStyle(.borderless)
            .frame(minWidth: 22)
            TextField("Paste a link or search the web", text: $tab.addressText)
                .textFieldStyle(.roundedBorder)
                .focused($addressFocused)
                .onSubmit {
                    guard let url = BrowserModel.address(tab.addressText) else { return }
                    addressFocused = false
                    tab.load(url)
                }
            Button("Edit address", action: { addressFocused = true })
                .keyboardShortcut("l").frame(width: 0).opacity(0).accessibilityHidden(true)
            Button("Download this", systemImage: "arrow.down.to.line") { tab.downloadThis() }
                .buttonStyle(.borderless)
                .disabled(tab.isBlank)
                .help("Download what this page shows, such as a video or PDF")
            Button { showDownloads() } label: {
                Label("Downloads", systemImage: "tray.and.arrow.down")
                let count = browser.boost.list.pending.count
                if count > 0 { Text("\(count)").monospacedDigit() }
            }
            .help("Show the download queue and history")
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.s)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private func page(_ tab: BrowserTab) -> some View {
        if let failure = tab.failure {
            ContentUnavailableView {
                Label("This page can't be shown", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("Try again") { tab.reload() }.buttonStyle(.borderedProminent)
            }
        } else if let webView = tab.webView {
            WebViewHost(webView: webView).id(ObjectIdentifier(webView))
        } else {
            ContentUnavailableView("Open any website", systemImage: "safari",
                description: Text("Paste a link above. When you click download on a page, the file joins your Speed Boost queue."))
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let message = browser.toast {
            HStack(spacing: Theme.Space.m) {
                Text(message).lineLimit(1).truncationMode(.middle)
                Button("Show downloads") { showDownloads() }.buttonStyle(.link)
            }
            .font(Theme.Typo.body)
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.m)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator))
            .frame(maxWidth: 520)
            .padding(Theme.Space.l)
        }
    }
}

private struct TabChip: View {
    let tab: BrowserTab
    let selected: Bool
    let select: () -> Void
    let close: () -> Void

    private var name: String { tab.title.isEmpty ? tab.url?.host ?? "New tab" : tab.title }

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Button(action: select) {
                Text(name).lineLimit(1).font(Theme.Typo.label)
                    .frame(maxWidth: 160, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button("Close \(name)", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly).buttonStyle(.borderless).controlSize(.small)
        }
        .padding(.horizontal, Theme.Space.s)
        .padding(.vertical, 5)
        .background(selected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
