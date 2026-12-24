import QuickLook
import SwiftUI

struct ContentView: View {
    @Environment(DownloadManager.self) private var manager
    #if STUDIO
    @Environment(AIStudio.self) private var ai
    #endif
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openPluckSettings) private var openSettings
    @Environment(AppUpdater.self) private var appUpdater
    @Environment(HelperToolsUpdater.self) private var toolsUpdater
    @Environment(Updater.self) private var updater
    @State private var confirmUpdate = false
    @AppStorage(Prefs.downloadPath) private var downloadPath = ""
    @State private var urlText = ""
    /// Home shows every download as a full row instead of the short list.
    @State private var allDownloads = false
    /// Selected rows: click selects one, ⌘-click adds or removes, ⇧-click selects a range.
    @State private var selection: Set<DownloadItem.ID> = []
    /// The row clicked last, where ⇧-click ranges and the arrow keys start from.
    @State private var anchor: DownloadItem.ID?
    @State private var clipping = false
    @State private var clipStart = ""
    @State private var clipEnd = ""
    /// The link's chapters, to clip one, and the link they're for.
    @State private var chapters: [VideoChapter] = []
    @State private var chaptersLink = ""
    @State private var chaptersLoading = false
    @State private var previewURL: URL?
    @FocusState private var listFocused: Bool
    @State private var lastAutofilled: String?
    @State private var isTargeted = false
    @FocusState private var fieldFocused: Bool
    #if STUDIO
    /// Home's search (title bar): a click opens Edit ▸ Search (⌘F), which looks everywhere.
    @FocusState private var homeSearchFocused: Bool
    #endif

    private var trimmed: String { urlText.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Several links pasted at once (one per line, or separated by spaces) download together.
    private var fieldLinks: [String] { Links.extract(fromText: trimmed) }
    private var isMultiple: Bool { fieldLinks.count > 1 }
    private var isValid: Bool {
        if isMultiple { return true }
        if MusicLinks.parse(trimmed) != nil { return true }
        guard let url = URL(string: trimmed), let scheme = url.scheme else { return false }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    /// Words rather than a link: Return searches YouTube.
    private var isSearch: Bool { !trimmed.isEmpty && !isValid && !clipping }

    var body: some View {
        VStack(spacing: 0) {
            if appUpdater.status == .installing {
                UpdateBar()
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if let version = appUpdater.readyForQuit {
                readyBanner(version)
            } else if appUpdater.showsBanner, let release = appUpdater.release {
                updateBanner(release)
            }
            // First launch (or a tool gone): what's being set up, as it goes, or what went wrong.
            if manager.ffmpegMissing || manager.executableURL == nil {
                if updater.isBusy || toolsUpdater.isBusy || manager.toolsInstalling {
                    setupBanner
                } else {
                    toolsBanner
                }
            }
            #if STUDIO
            studioHome
            #else
            inputBar
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, clipping ? 10 : 16)

            if clipping {
                clipBar
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if manager.items.isEmpty {
                emptyState
            } else {
                downloadList
            }
            #endif
        }
        .frame(minWidth: 560, minHeight: 400)
        .navigationTitle(Edition.isStudio ? "" : "Pluck")
        .navigationSubtitle(Edition.isStudio ? "" : subtitle)
        .toolbar { toolbarContent }
        .overlay { if isTargeted { dropHighlight } }
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $isTargeted) { providers in
            Task { await handleDrop(providers) }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if ScreenshotMode.scene == nil { autofillFromClipboard() }
        }
        .onAppear(perform: appeared)
        .onChange(of: manager.pendingLink) { _ = takePendingLink() }
        #if !STUDIO
        // Pluck Studio shows these over its whole window, whatever page is open.
        .modifier(DownloadSheets())
        #endif
    }

    private func appeared() {
        #if !STUDIO
        AppDelegate.openMainWindow = { openWindow(id: "main"); NSApp.activate() }
        AppDelegate.openWindowByID = { openWindow(id: $0); NSApp.activate() }
        #endif
        if !AppDelegate.didHandleLaunchWindow {
            AppDelegate.didHandleLaunchWindow = true
            if AppDelegate.startsHidden, manager.pendingLink == nil {
                dismissWindow(id: "main")
                return
            }
        }
        if ScreenshotMode.scene != nil {
            // Nothing from the clipboard: screenshots show only demo content.
            #if STUDIO
            ScreenshotMode.run(manager: manager, ai: ai, openWindow: openWindow, openSettings: { openSettings() })
            #else
            ScreenshotMode.run(manager: manager, openWindow: openWindow, openSettings: { openSettings() })
            #endif
            return
        }
        if !takePendingLink() { autofillFromClipboard() }
        fieldFocused = true
    }

    private var subtitle: String {
        let active = manager.activeCount
        return active == 0 ? "" : String(localized: "\(active) downloading")
    }

    // MARK: - Banners

    private func updateBanner(_ release: AppUpdater.Release) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.app.fill")
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Pluck \(release.version) is available").font(.headline)
                Text("You have \(appUpdater.currentVersion).").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Group {
                Button("What’s New") { NSWorkspace.shared.open(release.page) }
                    .buttonStyle(.borderless)
                Button("Later") { withAnimation { appUpdater.dismissedVersion = release.version } }
                    .glassButtonStyle()
                Button("Install & Relaunch") {
                    if manager.activeCount > 0 { confirmUpdate = true } else { install() }
                }
                .glassProminentButtonStyle()
            }
        }
        .padding(12)
        .glassBackground(in: .rect(cornerRadius: Design.Radius.card))
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .transition(.move(edge: .top).combined(with: .opacity))
        .confirmationDialog("Downloads are still running", isPresented: $confirmUpdate) {
            Button("Install & Relaunch", role: .destructive, action: install)
        } message: {
            Text("Updating now quits Pluck and stops \(manager.activeCount) download(s).")
        }
    }

    /// An update made ready: it goes in when Pluck quits (or now).
    private func readyBanner(_ version: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green).accessibilityHidden(true)
            Text("\(Edition.name) \(version) installs when you quit").font(.headline)
            Spacer()
            Button("Install Now") { install() }
                .glassButtonStyle()
        }
        .padding(12)
        .glassBackground(in: .rect(cornerRadius: Design.Radius.card))
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func install() {
        Task { await appUpdater.installAndRelaunch() }
    }

    /// What's downloading right now, e.g. "yt-dlp: 34% (12 of 37 MB)".
    private var setupProgress: String? {
        if let progress = updater.progress { return Updater.progressText("yt-dlp", done: progress.done, total: progress.total) }
        if let progress = toolsUpdater.progress { return Updater.progressText(progress.tool, done: progress.done, total: progress.total) }
        return nil
    }

    private var setupBanner: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Setting up yt-dlp and ffmpeg… Downloads will start as soon as they’re ready.")
                    .font(.callout)
                if let setupProgress {
                    Text(setupProgress).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer()
        }
        .padding(12)
        .glassBackground(in: .rect(cornerRadius: Design.Radius.card))
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    /// A tool Pluck needs is missing and setting it up failed (or automatic setup is off).
    private var toolsBanner: some View {
        let automatic = UserDefaults.standard.bool(forKey: Prefs.autoUpdate)
        let ytdlpMissing = manager.executableURL == nil
        let problem = [updater.failureMessage, toolsUpdater.failureMessage].compactMap { $0 }.first
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityLabel("Warning")
            VStack(alignment: .leading, spacing: 2) {
                Text(ytdlpMissing
                     ? (automatic ? "Couldn’t download yt-dlp, so nothing can be downloaded yet." : "yt-dlp isn’t installed, so nothing can be downloaded.")
                     : (automatic ? "Couldn’t download ffmpeg, so merging video and converting audio will fail."
                                  : "ffmpeg isn’t installed, so merging video and converting audio will fail."))
                    .font(.callout)
                if automatic, let problem {
                    Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if automatic {
                Button("Try Again") {
                    Task { await updater.check(force: ytdlpMissing) }
                    Task { await toolsUpdater.check(force: manager.ffmpegMissing) }
                }
                .glassButtonStyle()
            } else {
                Button("Copy Install Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ytdlpMissing ? "brew install yt-dlp ffmpeg" : "brew install ffmpeg", forType: .string)
                }
                .glassButtonStyle()
                .help("Needs Homebrew from brew.sh")
            }
        }
        .padding(12)
        .glassBackground(in: .rect(cornerRadius: Design.Radius.card), tint: .orange.opacity(0.15))
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    #if STUDIO
    // MARK: - Studio Home

    /// Pluck Studio's start page: one field for a link or a file, the files being edited, new
    /// from subscriptions, and the downloads.
    private var studioHome: some View {
        GeometryReader { geometry in
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                // One big place to paste or drop (layout reference, page 1).
                VStack(spacing: 14) {
                    studioDropZone
                    if clipping {
                        clipBar.transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, homeIsEmpty ? 0 : 64)

                ContinueEditing()
                HomeActivity(allDownloads: $allDownloads)

                if allDownloads, !manager.items.isEmpty {
                    LazyVStack(spacing: 10) {
                        ForEach(manager.items) { item in
                            DownloadRow(item: item,
                                        isSelected: selection.contains(item.id),
                                        batch: selection.count > 1 ? manager.items.filter { selection.contains($0.id) } : [],
                                        onSelect: { select(item.id) },
                                        onQuickLook: { quickLook(item) })
                        }
                    }
                    .quickLookPreview($previewURL)
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 32)
            .frame(maxWidth: 1040 + 64)
            .frame(maxWidth: .infinity)
            // Nothing yet (a fresh Pluck): the start sits in the middle of the page.
            .frame(minHeight: geometry.size.height - (homeIsEmpty ? 60 : 0), alignment: homeIsEmpty ? .center : .top)
        }
        .scrollContentBackground(.hidden)
        }
    }

    /// The paste field (owner's pick "A", 2026-11-12): one slim field with the link icon, the format and
    /// Open… inside it; with a link in it, the clip button and Download instead of Open….
    private var studioDropZone: some View {
        let field = RoundedRectangle(cornerRadius: Design.Studio.panelRadius, style: .continuous)
        let filled = !urlText.isEmpty
        return HStack(spacing: 12) {
            Image(systemName: "link")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(filled ? Design.Brand.pink : Design.Studio.textQuiet)
                .accessibilityHidden(true)
            TextField("Paste a link or drop files", text: $urlText)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($fieldFocused)
                .onSubmit(submit)
            if isMultiple {
                Text("\(fieldLinks.count) links").font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
            }
            FormatMenu(inBar: true, studio: true)
            Button {
                withAnimation(.snappy(duration: 0.25)) { clipping.toggle() }
            } label: {
                Image(systemName: "scissors")
                    .foregroundStyle(clipping ? Design.Brand.pink : Design.Studio.textQuiet)
                    .frame(width: 32, height: 32)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isMultiple)
            .accessibilityLabel(clipping ? "Download Whole Video" : "Download a Clip")
            .help(clipping ? "Download the whole video" : "Download only part of the video")
            if filled {
                Button(action: submit) {
                    Text(isSearch ? "Search" : "Download")
                        .font(Design.Studio.body)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Design.Brand.deep, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!(isValid || isSearch) || (clipping && clip == nil))
                .keyboardShortcut(.defaultAction)
                .help(isSearch ? String(localized: "Search YouTube") : String(localized: "Download"))
            } else {
                Rectangle().fill(Design.Studio.line).frame(width: 1, height: 18)
                Button { openFilesToEdit() } label: {
                    Text("Open…").font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
                        .padding(.horizontal, 10).frame(height: 32).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Open files to edit")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 48)
        .background(Design.Studio.backdrop, in: field)
        .overlay(field.strokeBorder(filled ? Design.Brand.deep : LinearGradient(colors: [Design.Studio.line], startPoint: .top, endPoint: .bottom), lineWidth: 1))
        .animation(.snappy(duration: 0.2), value: filled)
    }

    /// Open…: files picked to edit open on the Edit page.
    private func openFilesToEdit() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where EditorTarget.canOpen(url) { StudioNavigator.shared.open(EditorTarget(path: url.path)) }
    }

    /// Nothing to show under the field yet: no files edited, no downloads, no subscriptions.
    private var homeIsEmpty: Bool {
        StudioNavigator.shared.recent.isEmpty && manager.items.isEmpty && Subscriptions.shared.list.isEmpty
    }
    #endif

    // MARK: - Input

    private var inputBar: some View {
        GlassGroup(spacing: Design.Spacing.controls) {
            HStack(spacing: Design.Spacing.controls) {
                HStack(spacing: Design.Spacing.controls) {
                    Image(systemName: "link")
                        .font(.system(size: Design.Size.icon - 2, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(Edition.isStudio ? "Paste a link, or drop a file to edit" : "Paste a link, or type to search YouTube", text: $urlText)
                        .textFieldStyle(.plain)
                        .font(Design.Typography.control)
                        .focused($fieldFocused)
                        .onSubmit(submit)
                    if isMultiple {
                        Text("\(fieldLinks.count) links")
                            .font(Design.Typography.badge)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.tint.opacity(0.15), in: .capsule)
                            .foregroundStyle(.tint)
                            .transition(.opacity.combined(with: .scale))
                    }
                    if !urlText.isEmpty {
                        Button {
                            urlText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tertiary)
                        .accessibilityLabel("Clear Link")
                        .help("Clear")
                        .transition(.opacity.combined(with: .scale))
                    }
                }
                .barControl()

                FormatMenu(inBar: true)

                Button {
                    withAnimation(.snappy(duration: 0.25)) { clipping.toggle() }
                } label: {
                    Image(systemName: "scissors")
                        .foregroundStyle(clipping ? Color.accentColor : Color.primary)
                }
                .buttonStyle(BarButtonStyle())
                .disabled(isMultiple)
                .accessibilityLabel(clipping ? "Download Whole Video" : "Download a Clip")
                .help(clipping ? "Download the whole video" : "Download only part of the video")

                Button(action: submit) {
                    Image(systemName: isSearch ? "magnifyingglass" : "arrow.down")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(BarButtonStyle(prominent: true))
                .disabled(!(isValid || isSearch) || (clipping && clip == nil))
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel(isSearch ? String(localized: "Search") : String(localized: "Download"))
                .help(isSearch ? String(localized: "Search YouTube") : String(localized: "Download"))
            }
        }
        .animation(.snappy(duration: 0.2), value: urlText.isEmpty)
    }

    // MARK: - Clip

    /// The range typed in the clip row, or nil when it isn't valid (or not set).
    private var clip: ClipRange? { ClipRange.from(start: clipStart, end: clipEnd) }

    private var clipIsInvalid: Bool {
        (!clipStart.isEmpty || !clipEnd.isEmpty) && clip == nil
    }

    private var clipBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "scissors")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Clip from")
            TextField("0:00", text: $clipStart)
                .frame(width: 72)
                .accessibilityLabel("Clip start")
            Text("to")
            TextField("end", text: $clipEnd)
                .frame(width: 72)
                .accessibilityLabel("Clip end")
            chapterMenu
            Group {
                if clipIsInvalid {
                    Label("Use times like 1:30, with the end after the start", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                } else if let clip {
                    Text(clip.end == nil ? String(localized: "From \(Format.duration(clip.start)) to the end")
                                         : String(localized: "\(Format.duration((clip.end ?? 0) - clip.start)) clip"))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Times like 1:30 or 1:02:03").foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, Design.Spacing.inset)
        .frame(height: Design.Size.control)
        .glassBackground(in: .capsule)
        .onSubmit(submit)
        .task(id: isValid && !isMultiple ? trimmed : "") { await loadChapters() }
    }

    /// Picks a chapter instead of typing times; there while the link's chapters load or when it has some.
    @ViewBuilder private var chapterMenu: some View {
        if chaptersLoading {
            ProgressView().controlSize(.small)
                .help("Looking for chapters…")
        } else if !chapters.isEmpty {
            Menu {
                ForEach(chapters) { chapter in
                    Button {
                        clipStart = Format.duration(chapter.start)
                        clipEnd = chapter.end.map(Format.duration) ?? ""
                    } label: {
                        Text(verbatim: "\(chapter.title)  \(chapter.range.label)")
                    }
                }
            } label: {
                Label("Chapter", systemImage: "list.number")
            }
            .menuStyle(.button)
            .fixedSize()
            .help("Clip one chapter")
        }
    }

    /// The chapters of the link in the field, and its start time (…?t=80) as the clip's start.
    private func loadChapters() async {
        let link = isValid && !isMultiple ? trimmed : ""
        guard link != chaptersLink else { return }
        chaptersLink = link
        chapters = []
        chaptersLoading = false
        guard !link.isEmpty else { return }
        if clipStart.isEmpty, let start = ClipRange.startTime(in: link) { clipStart = Format.duration(start) }
        guard clipping else { chaptersLink = ""; return }
        chaptersLoading = true
        let found = await manager.chapters(of: link)
        guard link == chaptersLink else { return }
        chapters = found
        chaptersLoading = false
    }

    private func submit() {
        if isSearch {
            manager.startSearch(trimmed)
            return
        }
        guard isValid else { return }
        if isMultiple {
            manager.add(fieldLinks, fromOtherDevice: false)
        } else if clipping {
            guard let clip else { NSSound.beep(); return }
            manager.add(trimmed, clip: clip)
            withAnimation(.snappy(duration: 0.25)) { clipping = false }
            clipStart = ""
            clipEnd = ""
        } else {
            manager.add(trimmed)
        }
        lastAutofilled = trimmed
        withAnimation(.snappy) { urlText = "" }
    }

    /// Fills in a link handed over by a pluck:// URL. It's never started automatically.
    private func takePendingLink() -> Bool {
        guard let link = manager.pendingLink else { return false }
        manager.pendingLink = nil
        urlText = link
        lastAutofilled = link
        fieldFocused = true
        if ScreenshotMode.scene == "clip" { clipping = true }
        return true
    }

    private func autofillFromClipboard() {
        guard urlText.isEmpty else { return }
        if #available(macOS 15.4, *) {
            // Asks only whether a link was copied (no paste prompt, nothing read); read only then.
            Task {
                let found = try? await NSPasteboard.general.detectedPatterns(for: [\.probableWebURL, \.links])
                if found?.isEmpty == false { fillFromClipboard() }
            }
        } else {
            fillFromClipboard()
        }
    }

    private func fillFromClipboard() {
        // Several copied links fill the field together, ready to download as a batch.
        let copied = Links.extract(from: NSPasteboard.general)
        if urlText.isEmpty, copied.count > 1 {
            let joined = copied.joined(separator: " ")
            guard joined != lastAutofilled else { return }
            lastAutofilled = joined
            urlText = joined
            return
        }
        guard urlText.isEmpty,
              let link = Clipboard.videoURL(),
              link != lastAutofilled,
              !manager.items.contains(where: { $0.url == link })
        else { return }
        lastAutofilled = link
        urlText = link
    }

    // MARK: - List

    private var downloadList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(manager.items) { item in
                    DownloadRow(item: item,
                                isSelected: selection.contains(item.id),
                                batch: selection.count > 1 ? manager.items.filter { selection.contains($0.id) } : [],
                                onSelect: { select(item.id) },
                                onQuickLook: { quickLook(item) })
                        .transition(.asymmetric(
                            insertion: .move(edge: .top).combined(with: .opacity),
                            removal: .opacity
                        ))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .animation(.smooth, value: manager.items.map(\.id))
        }
        .softTopScrollEdge()
        // Click a row to select it; Space opens Quick Look, ↑/↓ move the selection.
        .focusable()
        .focused($listFocused)
        .focusEffectDisabled()
        .onKeyPress(.space) {
            guard let item = selectedItem else { return .ignored }
            quickLook(item)
            return .handled
        }
        .onKeyPress(.upArrow) { moveSelection(by: -1) }
        .onKeyPress(.downArrow) { moveSelection(by: 1) }
        .quickLookPreview($previewURL)
    }

    private var selectedItem: DownloadItem? {
        manager.items.first { $0.id == anchor }
    }

    private func select(_ id: DownloadItem.ID) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        if modifiers.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else if modifiers.contains(.shift), let anchor,
                  let from = manager.items.firstIndex(where: { $0.id == anchor }),
                  let to = manager.items.firstIndex(where: { $0.id == id }) {
            selection = Set(manager.items[min(from, to)...max(from, to)].map(\.id))
        } else {
            selection = [id]
        }
        anchor = id
        fieldFocused = false
        listFocused = true
    }

    private func quickLook(_ item: DownloadItem) {
        select(item.id)
        guard let file = item.existingFile else { NSSound.beep(); return }
        previewURL = previewURL == file ? nil : file
    }

    private func moveSelection(by offset: Int) -> KeyPress.Result {
        let ids = manager.items.map(\.id)
        guard !ids.isEmpty else { return .ignored }
        let current = anchor.flatMap { ids.firstIndex(of: $0) } ?? (offset > 0 ? -1 : ids.count)
        let next = min(max(current + offset, 0), ids.count - 1)
        selection = [ids[next]]
        anchor = ids[next]
        if previewURL != nil { previewURL = manager.items[next].existingFile }
        return .handled
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Nothing Downloading", systemImage: "arrow.down.circle.dotted")
        } description: {
            Text("Paste one or more links above, or drop links, a list of links, or a video, song or photo to convert anywhere in this window.")
        } actions: {
            let copied = Links.extract(from: NSPasteboard.general)
            if copied.count > 1 {
                Button("Download \(copied.count) Links from Clipboard") { manager.add(copied, fromOtherDevice: false) }
                    .glassButtonStyle()
            } else if let link = Clipboard.videoURL() {
                Button("Download from Clipboard") { manager.add(link) }
                    .glassButtonStyle()
                    .help(link)
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// Links (or text containing them) start downloading; text files are read for their links;
    /// videos, songs, photos and subtitle files from this Mac open the matching sheet.
    private func handleDrop(_ providers: [NSItemProvider]) async {
        var links: [String] = []
        var media: [URL] = []
        for provider in providers {
            let url = await provider.load(URL.self)
            if let url, url.isFileURL {
                if Converting.isConvertible(url) || DownloadManager.isSubtitle(url) {
                    media.append(url)
                } else if Converting.isText(url) {
                    links += Links.extract(fromFile: url)
                }
            } else if let link = url.flatMap({ Links.validated($0.absoluteString) }) {
                links.append(link)
            } else if let text = await provider.load(String.self) {
                // Selected text from a browser or a note, with one or more links in it.
                links += Links.extract(fromText: text)
            }
        }
        if !links.isEmpty { manager.add(links, fromOtherDevice: false) }
        if !media.isEmpty { manager.openConverter(for: media) }
        if links.isEmpty, media.isEmpty { NSSound.beep() }
    }

    private var dropHighlight: some View {
        RoundedRectangle(cornerRadius: Design.Radius.panel, style: .continuous)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
            .background(Color.accentColor.opacity(0.06), in: .rect(cornerRadius: Design.Radius.panel, style: .continuous))
            .padding(10)
            .allowsHitTesting(false)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if STUDIO
        ToolbarItem(placement: .principal) {
            StudioSearchField(text: .constant(""), prompt: "Search everything", focused: $homeSearchFocused)
                .overlay { Color.clear.contentShape(Rectangle()).onTapGesture { SearchPalette.shared.show() } }
                .accessibilityAddTraits(.isButton)
        }.studioFlat()
        ToolbarItem {
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: downloadPath))
            } label: {
                Label("Show Downloads Folder", systemImage: "arrow.down.to.line")
            }
            .help("Open \((downloadPath as NSString).abbreviatingWithTildeInPath)")
        }.studioFlat()
        ToolbarItem {
            Button { openSettings() } label: { Label("Settings", systemImage: "slider.horizontal.3") }
                .help("Settings (⌘,)")
        }.studioFlat()
        #else
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: downloadPath))
            } label: {
                Label("Show Downloads Folder", systemImage: "folder")
            }
            .help("Open \((downloadPath as NSString).abbreviatingWithTildeInPath)")

            #if !STUDIO
            Button {
                openWindow(id: "library")
            } label: {
                Label("Library", systemImage: "books.vertical")
            }
            .help("Everything Pluck has saved, with collections and tags (⇧⌘L)")
            #endif

            Button {
                withAnimation { manager.clearFinished() }
            } label: {
                Label("Clear Finished", systemImage: "checklist.checked")
            }
            .disabled(!manager.hasFinished)
            .help("Clear finished downloads")

            #if !STUDIO
            Button { openSettings() } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Settings (⌘,)")
            #endif
        }.studioFlat()
        #endif
    }
}

/// What the download list asks about, over the main window: a link that's already downloaded,
/// search results, a playlist to pick from, and the convert, photo and local-AI sheets.
struct DownloadSheets: ViewModifier {
    @Environment(DownloadManager.self) private var manager
    #if STUDIO
    @Environment(AIStudio.self) private var ai
    #endif
    @State private var shownPickID: PlaylistPick.ID?

    func body(content: Content) -> some View {
        content
            .alert(duplicateTitle, isPresented: Binding(
                get: { manager.picks.isEmpty && !manager.duplicates.isEmpty },
                set: { shown in if !shown, let prompt = manager.duplicates.first { manager.resolve(prompt, with: .cancel) } }
            ), presenting: manager.duplicates.first) { prompt in
                Button("Show in Finder") { manager.resolve(prompt, with: .showInFinder) }
                Button("Download Again") { manager.resolve(prompt, with: .downloadAgain) }
                Button("Cancel", role: .cancel) { manager.resolve(prompt, with: .cancel) }
            } message: { prompt in
                Text("It’s saved as “\(prompt.existing.existingFile?.lastPathComponent ?? prompt.existing.title)”.")
            }
            .sheet(item: Binding(get: { manager.picks.isEmpty ? manager.search : nil },
                                 set: { if $0 == nil { manager.search = nil } })) { session in
                SearchResultsView(session: session)
                    .environment(manager)
            }
            .sheet(isPresented: Binding(get: { !manager.filesToConvert.isEmpty && manager.picks.isEmpty },
                                        set: { if !$0 { manager.filesToConvert = [] } })) {
                ConvertSheet(files: manager.filesToConvert)
                    .environment(manager)
                    #if STUDIO
                    .environment(ai)
                    #endif
            }
            .sheet(isPresented: Binding(get: { !manager.photosToCompress.isEmpty && manager.filesToConvert.isEmpty && manager.picks.isEmpty },
                                        set: { if !$0 { manager.photosToCompress = [] } })) {
                PhotoSheet(files: manager.photosToCompress)
                    .environment(manager)
            }
            #if STUDIO
            .modifier(AISheets(ai: ai, manager: manager))
            #endif
            .sheet(item: Binding(get: { manager.picks.first }, set: { newValue in
                // Closing the sheet cancels only the playlist that was on screen, never the next one.
                if newValue == nil, let shown = manager.picks.first(where: { $0.id == shownPickID }) {
                    manager.cancelPick(shown)
                }
            })) { pick in
                PlaylistPickerView(pick: pick)
                    .environment(manager)
                    .onAppear { shownPickID = pick.id }
            }
    }

    private var duplicateTitle: String {
        guard let prompt = manager.duplicates.first else { return "" }
        return String(localized: "“\(prompt.existing.title)” is already downloaded")
    }
}

extension NSItemProvider {
    /// Loads a dropped URL or string, or nil when the item isn't one.
    func load<T: _ObjectiveCBridgeable>(_ type: T.Type) async -> T? where T._ObjectiveCType: NSItemProviderReading {
        guard canLoadObject(ofClass: type) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: type) { value, _ in continuation.resume(returning: value) }
        }
    }
}

#if STUDIO
/// The local-AI windows the main window can show: search, and subtitles for a download.
private struct AISheets: ViewModifier {
    let ai: AIStudio
    let manager: DownloadManager

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { !manager.subtitlesToTranslate.isEmpty && manager.filesToConvert.isEmpty
                                                    && manager.photosToCompress.isEmpty && manager.picks.isEmpty },
                                        set: { if !$0 { manager.subtitlesToTranslate = [] } })) {
                TranslateSubtitlesSheet(files: manager.subtitlesToTranslate)
            }
            .sheet(item: Binding(get: { ai.tightenBatch }, set: { ai.tightenBatch = $0 })) { batch in
                TightenSheet(items: batch.items)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.languageAsk }, set: { ai.languageAsk = $0 })) { ask in
                SpokenLanguageSheet(ask: ask)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.backgroundBatch }, set: { ai.backgroundBatch = $0 })) { batch in
                BackgroundSheet(items: batch.items)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.blurBatch }, set: { ai.blurBatch = $0 })) { batch in
                BlurBatchSheet(items: batch.items)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.blurItem }, set: { ai.blurItem = $0 })) { item in
                PrivacyBlurSheet(item: item)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.enhanceBatch }, set: { ai.enhanceBatch = $0 })) { batch in
                EnhanceSheet(items: batch.items)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.cleanupBatch }, set: { ai.cleanupBatch = $0 })) { batch in
                AudioCleanupSheet(items: batch.items)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.shortsBatch }, set: { ai.shortsBatch = $0 })) { batch in
                ShortsSheet(items: batch.items)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.deliverablesItem }, set: { ai.deliverablesItem = $0 })) { item in
                DeliverablesSheet(item: item)
                    .environment(ai)
            }
            .sheet(item: Binding(get: { ai.subtitleBatch }, set: { ai.subtitleBatch = $0 })) { batch in
                if #available(macOS 26, *) {
                    SubtitleSheet(items: batch.items)
                        .environment(ai)
                }
            }
    }
}
#endif
