import NetPeekCore
import QuickLook
import SwiftUI

/// The Speed Boost screen.
struct BoostView: View {
    @Bindable var boost: BoostController
    let openInBrowser: (URL) -> Void
    @State private var toRemove: DownloadItem?
    @State private var preview: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                intro
                linksCard
                addCard
                if !boost.list.pending.isEmpty || !boost.pageDownloads.isEmpty { queueCard }
                historyCard
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .quickLookPreview($preview)
        .alert("Speed Boost", isPresented: Binding(get: { boost.notice != nil }, set: { if !$0 { boost.notice = nil } })) {
        } message: { Text(boost.notice ?? "") }
        .confirmationDialog("Remove this download?", isPresented: Binding(
            get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { item in
            Button("Remove", role: .destructive) { boost.remove(item.id) }
        } message: { item in
            Text("The \(RateFormatting.bytes(item.receivedBytes)) of “\(item.title)” downloaded so far will be deleted. This can't be undone.")
        }
        .task {
            while !Task.isCancelled {
                await boost.refreshLinks()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Download faster with every connection")
                .font(.system(size: 20, weight: .semibold))
            Text("Connect more than one network (for example Wi-Fi and Ethernet, or Wi-Fi and your iPhone over USB). NetPeek splits a download into parts and fetches them over all of them at once.")
                .font(Theme.Typo.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Links

    private var linksCard: some View {
        Card(title: "Your connections", subtitle: "\(boost.activeLinks.count) in use") {
            if boost.links.isEmpty {
                Text("No internet connections found.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: Theme.Space.s) {
                    ForEach(boost.links) { link in
                        HStack(spacing: Theme.Space.m) {
                            Image(systemName: link.symbol)
                                .frame(width: 22)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(link.name).font(Theme.Typo.body)
                                Text(link.id).font(Theme.Typo.caption).foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Toggle("Use", isOn: Binding(
                                get: { boost.isEnabled(link) }, set: { boost.setEnabled(link, $0) }))
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .disabled(boost.list.current != nil)
                        }
                    }
                }
                if boost.links.count == 1 {
                    Label("Connect a second network to get the speed boost.", systemImage: "info.circle")
                        .font(Theme.Typo.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Add

    private var addCard: some View {
        Card(title: "Add downloads", subtitle: nil) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HStack {
                    TextField("Paste one or more download links (https://…)", text: $boost.urlText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { boost.addTyped() }
                    Button(boost.isBusy ? "Add to queue" : "Download") { boost.addTyped() }
                        .buttonStyle(.borderedProminent)
                        .disabled(boost.typedLinks.isEmpty)
                }
                HStack(spacing: Theme.Space.s) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text("Save to").foregroundStyle(.secondary)
                    Text(FileManager.default.displayName(atPath: boost.folder.path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(boost.folder.path)
                    Spacer()
                    if boost.folder.standardizedFileURL != BoostController.defaultFolder.standardizedFileURL {
                        Button("Use Downloads") { boost.resetFolder() }
                            .buttonStyle(.borderless)
                    }
                    Button("Change…") { boost.chooseFolder() }
                        .help("Applies to downloads you add from now on")
                }
                .font(Theme.Typo.body)
            }
        }
    }

    // MARK: - Queue

    private var queueCard: some View {
        let waiting = boost.list.waitingCount
        return Card(title: "Queue", subtitle: waiting > 0 ? "\(waiting) waiting" : nil) {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                ForEach(boost.list.pending) { item in
                    if item.state == .downloading { currentRow(item) } else { waitingRow(item) }
                }
                ForEach(boost.pageDownloads) { download in
                    HStack(spacing: Theme.Space.m) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(download.name).font(Theme.Typo.body).lineLimit(1).truncationMode(.middle)
                            ProgressView(download.progress).labelsHidden()
                        }
                        Button("Cancel") { download.cancel() }
                    }
                }
            }
        }
    }

    private func currentRow(_ item: DownloadItem) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                Text(item.title).font(Theme.Typo.title).lineLimit(1).truncationMode(.middle).help(item.link.absoluteString)
                Spacer()
                Button("Pause") { boost.pause(item.id) }.help("Stops now and keeps what's downloaded")
                removeButton(item)
            }
            if let p = boost.progress {
                HStack(alignment: .firstTextBaseline) {
                    // Always Mbps here: it's what speed tests and providers use.
                    Text(RateFormatting.rate(p.bytesPerSecond, units: .megabits)).font(Theme.Typo.metric)
                    Text("combined · \(RateFormatting.rate(p.bytesPerSecond, units: .bytes))")
                        .font(Theme.Typo.label).foregroundStyle(.secondary)
                    Spacer()
                    Text(p.secondsRemaining.map { "\(Self.time($0)) left" } ?? "Estimating time…")
                        .font(Theme.Typo.title).monospacedDigit()
                }
                if p.totalBytes > 0 { ProgressView(value: p.fraction) } else { ProgressView().progressViewStyle(.linear) }
                Text(p.totalBytes > 0
                     ? "\(RateFormatting.bytes(p.receivedBytes)) of \(RateFormatting.bytes(p.totalBytes)) · \(Self.percent(p.fraction)) · \(Self.time(item.activeSeconds)) so far"
                     : "\(RateFormatting.bytes(p.receivedBytes)) · the site didn't say how big the file is")
                    .font(Theme.Typo.label).monospacedDigit().foregroundStyle(.secondary)
                ForEach(p.links) { link in
                    HStack {
                        Text(boost.linkName(link.id)).font(Theme.Typo.label)
                        if link.failed {
                            Text("reconnecting…").font(Theme.Typo.caption).foregroundStyle(.orange)
                        }
                        Spacer()
                        Text(RateFormatting.rate(link.bytesPerSecond, units: .megabits))
                            .font(Theme.Typo.label).monospacedDigit().foregroundStyle(.secondary)
                        Text(share(link, of: p))
                            .font(Theme.Typo.caption).monospacedDigit().foregroundStyle(.tertiary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            } else {
                ProgressView().progressViewStyle(.linear)
                Text("Connecting…").font(Theme.Typo.label).foregroundStyle(.secondary)
            }
        }
    }

    private func waitingRow(_ item: DownloadItem) -> some View {
        HStack(spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(Theme.Typo.body).lineLimit(1).truncationMode(.middle).help(item.link.absoluteString)
                if item.receivedBytes > 0 { ProgressView(value: item.fraction) }
                Text(waitingText(item))
                    .font(Theme.Typo.caption).monospacedDigit()
                    .foregroundStyle(item.state == .failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            switch item.state {
            case .waiting:
                Button("Start now") { boost.startNow(item.id) }
                    .help("Runs this one first; the current one waits")
            case .failed:
                if item.error == BoostController.signInMessage {
                    Button("Sign in to Google") { openInBrowser(BrowserModel.googleSignIn(then: item.page)) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Open in Browser") { openInBrowser(item.page ?? item.link) }
                }
                Button("Try again") { boost.resume(item.id) }
            default:
                Button("Resume") { boost.resume(item.id) }
            }
            removeButton(item)
        }
    }

    private func removeButton(_ item: DownloadItem) -> some View {
        Button("Remove", systemImage: "xmark") {
            if item.receivedBytes > 0 { toRemove = item } else { boost.remove(item.id) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Remove from the queue")
    }

    private func waitingText(_ item: DownloadItem) -> String {
        let done = item.receivedBytes > 0
            ? " · \(RateFormatting.bytes(item.receivedBytes)) of \(RateFormatting.bytes(item.totalBytes)) (\(Self.percent(item.fraction)))" : ""
        switch item.state {
        case .waiting: return (boost.activeLinks.isEmpty ? "Waiting for internet" : "Waiting") + done
        case .failed: return (item.error ?? "Failed") + done
        default: return "Paused" + done
        }
    }

    // MARK: - History

    private var historyCard: some View {
        let history = boost.list.history
        return Card(title: "History", subtitle: history.isEmpty ? nil : "\(history.count) downloaded") {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HStack {
                    Picker("Keep history", selection: $boost.retention) {
                        ForEach(BoostController.Retention.allCases) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                    Spacer()
                    Button("Clear history") { boost.clearHistory() }
                        .disabled(history.isEmpty)
                        .help("Clears this list. Your files stay where they are.")
                }
                .font(Theme.Typo.body)
                if history.isEmpty {
                    Text("Finished downloads appear here.").font(Theme.Typo.body).foregroundStyle(.secondary)
                } else {
                    LazyVStack(spacing: Theme.Space.s) {
                        ForEach(history) { item in
                            Divider()
                            HistoryRow(item: item, boost: boost, preview: $preview)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Text

    static func time(_ seconds: Double) -> String {
        Duration.seconds(max(1, seconds.rounded()))
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    static func percent(_ fraction: Double) -> String {
        // Never "100%" before it's done.
        (fraction * 100).rounded(.down).formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private func share(_ link: MultiLinkDownloader.LinkProgress, of p: MultiLinkDownloader.Progress) -> String {
        // Of what arrived this time; a resumed file started partly done.
        let arrived = p.links.reduce(0) { $0 + $1.bytes }
        guard arrived > 0 else { return "" }
        return (Double(link.bytes) / Double(arrived)).formatted(.percent.precision(.fractionLength(0)))
    }
}

/// A finished download: preview, open, show in its folder or delete.
private struct HistoryRow: View {
    let item: DownloadItem
    let boost: BoostController
    @Binding var preview: URL?

    var body: some View {
        let file = item.file.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        HStack(spacing: Theme.Space.m) {
            Image(nsImage: file.map { NSWorkspace.shared.icon(forFile: $0.path) }
                  ?? NSWorkspace.shared.icon(for: .data))
                .resizable().frame(width: 28, height: 28)
                .opacity(file == nil ? 0.4 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(Theme.Typo.body).lineLimit(1).truncationMode(.middle)
                Text(details(found: file != nil))
                    .font(Theme.Typo.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .help(item.file?.path ?? "")
            Spacer(minLength: 0)
            if let file {
                Button("Open") { boost.open(item) }
                Group {
                    Button("View", systemImage: "eye") { preview = file }.help("Quick look")
                    Button("Show in folder", systemImage: "folder") { boost.showInFolder(item) }.help("Show in folder")
                    Button("Delete file", systemImage: "trash") { boost.deleteFile(item) }.help("Move the file to the Trash")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            } else {
                Button("Remove from history", systemImage: "xmark") { boost.forget(item) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove from history")
            }
        }
        .contextMenu {
            if let file {
                Button("Open") { boost.open(item) }
                Button("Quick Look") { preview = file }
                Button("Show in Folder") { boost.showInFolder(item) }
                Divider()
                Button("Move File to Trash", role: .destructive) { boost.deleteFile(item) }
            }
            Button("Remove from History") { boost.forget(item) }
        }
    }

    private func details(found: Bool) -> String {
        var parts = [RateFormatting.bytes(item.totalBytes), "took \(BoostView.time(item.activeSeconds))"]
        if let speed = item.averageBytesPerSecond { parts.append("average \(RateFormatting.rate(speed, units: .megabits))") }
        if let date = item.finishedAt { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if !found { parts.append("file moved or deleted") }
        return parts.joined(separator: " · ")
    }
}
