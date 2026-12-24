import AppKit
import SwiftUI

/// Screenshot mode, for the README pictures and for checking windows by eye: launched with
/// `-PluckScreenshot <scene>`, Pluck opens that window or sheet by itself. Never active in normal
/// use (nothing sets that argument).
///
/// Scenes: main, search:<words>, convert, subtitles, tighten, cleanup, enhance, background, blur,
/// shorts, summarize, library, player, settings, live, derush, findshots, logo. Options: `-PluckScreenshotItem <title start>`
/// picks the item, `-PluckScreenshotDownloading <n>` shows the first n paused items as
/// downloading, `-PluckScreenshotSize <w>x<h>` sizes the main window and
/// `-PluckScreenshotAppearance light|dark` picks the look.
enum ScreenshotMode {
    @MainActor private static var didRun = false
    @MainActor
    /// The Library: a page of Pluck Studio's window, or basic Pluck's Library window.
    private static func openLibrary(_ openWindow: OpenWindowAction) {
        #if STUDIO
        StudioNavigator.shared.show(.library)
        #else
        openWindow(id: "library")
        #endif
    }

    /// Only from the launch arguments: a saved preference of that name never turns it on.
    static let scene: String? = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["PluckScreenshot"] as? String

    #if STUDIO
    /// The scenes that play a clip in the Raw Player ("playerscopes" is "raw" with the scopes shown).
    static var rawScene: Bool { scene == "raw" || scene == "playerscopes" || scene == "playercompare" }

    @MainActor
    static func run(manager: DownloadManager, ai: AIStudio, openWindow: OpenWindowAction, openSettings: @escaping () -> Void) {
        run(manager: manager, openWindow: openWindow, openSettings: openSettings, studio: { scene, item in
            studioScene(scene, item: item, manager: manager, ai: ai, openWindow: openWindow)
        })
    }
    #endif

    @MainActor
    static func run(manager: DownloadManager, openWindow: OpenWindowAction, openSettings: @escaping () -> Void,
                    studio: @escaping (String, DownloadItem?) -> Void = { _, _ in }) {
        // Once per launch: Pluck Studio's Home can appear again when its page is shown.
        guard let scene, !didRun else { return }
        didRun = true
        let defaults = UserDefaults.standard
        // The light or dark look, whatever the Mac uses.
        switch defaults.string(forKey: "PluckScreenshotAppearance") {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }

        // Show Pluck's windows on whichever desktop is in front (also over a full-screen app), so
        // they're drawn and can be captured. Repeats for a while to catch windows opened later.
        // -PluckScreenshotQuiet YES: renders in the background (launched hidden), never brought to the front.
        let quiet = defaults.bool(forKey: "PluckScreenshotQuiet")
        // -PluckScreenshotOffscreen <file.png>: nothing ever shows on screen (windows see-through and far off it); after
        // -PluckScreenshotWait seconds (6) the main window's content is drawn into that PNG, at -PluckScreenshotSize, and
        // Pluck quits. For checking layouts while someone works at this Mac.
        if let out = defaults.string(forKey: "PluckScreenshotOffscreen") {
            Offscreen.start(out: out, wait: defaults.object(forKey: "PluckScreenshotWait") as? Double ?? Double(defaults.string(forKey: "PluckScreenshotWait") ?? "") ?? 6,
                            size: defaults.string(forKey: "PluckScreenshotSize"))
        }
        var rounds = quiet || defaults.string(forKey: "PluckScreenshotOffscreen") != nil ? 31 : 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            MainActor.assumeIsolated {
                // A Pluck that was hidden (⌘H) when it quit comes back hidden.
                if NSApp.isHidden { NSApp.unhide(nil) }
                for window in NSApp.windows where window.styleMask.contains(.titled) || window.isSheet {
                    window.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
                    if quiet, !window.isSheet { Offscreen.keepOffActiveDisplay(window) }
                    if window.isVisible || window.isSheet { window.orderFrontRegardless() }
                }
            }
            rounds += 1
            // Quiet runs keep checking: a window opened later must not land on the display in use either.
            if rounds > 30, !quiet { timer.invalidate() }
        }

        // -PluckScreenshotSeed <folder>: its videos, songs and photos added as finished items (once),
        // so the list, Home and the Library have something to show.
        // -PluckScreenshotUpdatePrompt YES: a new version offered in its window.
        if defaults.bool(forKey: "PluckScreenshotUpdatePrompt") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                AppDelegate.shared?.appUpdater.pretendAvailable("3.2.0", notes: """
                    ## Pluck Studio 3.2

                    - **Whole RED takes in Quick Look:** a take the camera split into several files plays from start to end.
                    - **Updates you won't miss:** a new version is offered in a window of its own.

                    ### Download
                    Pick one of the two files below.
                    """)
            }
        }
        // -PluckScreenshotSendClips <file>, -PluckScreenshotLog <file>: the clip sent to Resolve as the
        // app sends it (into "Pluck Test"), and what came of it.
        if let file = defaults.string(forKey: "PluckScreenshotSendClips"), let log = defaults.string(forKey: "PluckScreenshotLog") {
            Task {
                let line: String
                do {
                    let sent = try await Resolve.sendClips([URL(fileURLWithPath: file)], bin: ["Pluck Test", "Sub"])
                    line = "ok \(sent.imported) \(sent.skipped) \(sent.linked) \(sent.project)"
                } catch {
                    line = "failed \(error.localizedDescription)"
                }
                try? line.write(toFile: log, atomically: true, encoding: .utf8)
            }
        }
        // -PluckScreenshotBinChooser <file>: the dialog asking which bin of Resolve it goes in.
        if let file = defaults.string(forKey: "PluckScreenshotBinChooser") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Resolve.sendClipsAndShow([URL(fileURLWithPath: file)]) }
        }
        // -PluckScreenshotUpdateReady YES: an update ready to go in when Pluck quits.
        if defaults.bool(forKey: "PluckScreenshotUpdateReady") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { AppDelegate.shared?.appUpdater.pretendReady("3.2.0") }
        }
        // -PluckScreenshotUpdateBar <0…1>: an update shown as installing, that far downloaded.
        if let fraction = Double(defaults.string(forKey: "PluckScreenshotUpdateBar") ?? "") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                AppDelegate.shared?.appUpdater.pretendInstalling("\(Edition.name) 3.2.0", received: Int64(fraction * 114_000_000), of: 114_000_000)
            }
        }
        if let seed = defaults.string(forKey: "PluckScreenshotSeed") {
            let files = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: seed), includingPropertiesForKeys: nil)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") && !$0.hasDirectoryPath }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            let known = Set(manager.items.compactMap { $0.fileURL?.path })
            _ = manager.addLocalFiles(files.filter { !known.contains($0.path) })
        }
        let wanted = defaults.string(forKey: "PluckScreenshotItem")
        let finished = manager.items.filter { $0.state == .finished && $0.existingFile != nil }
        let item = finished.first { wanted == nil || $0.title.hasPrefix(wanted!) } ?? finished.first

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            // In front and active, like a window someone is using (not when rendering quietly in the background).
            if !defaults.bool(forKey: "PluckScreenshotQuiet"), defaults.string(forKey: "PluckScreenshotOffscreen") == nil {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate()
                NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            }
            if let size = defaults.string(forKey: "PluckScreenshotSize")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
               let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
                window.setContentSize(NSSize(width: size[0], height: size[1]))
                window.center()
            }
            // Demo progress for paused items, so the main window shows downloads in action.
            let running = defaults.integer(forKey: "PluckScreenshotDownloading")
            for (index, item) in manager.items.filter({ $0.state == .paused }).prefix(running).enumerated() {
                item.state = .downloading
                item.speed = [8_400_000, 5_200_000, 11_800_000][index % 3]
                item.eta = [42, 95, 18][index % 3]
            }
            switch scene {
            case let search where search.hasPrefix("search:"):
                manager.startSearch(String(search.dropFirst("search:".count)), kind: .music)
            case "convert": if let file = item?.existingFile { manager.openConverter(for: [file]) }
            case "downloadtest":
                // -PluckScreenshotLocal YES: the checks of the whole download path, against a server on this Mac only. Or:
                // -PluckScreenshotLink <link> downloaded into each of -PluckScreenshotFile <a|b|…>; to -PluckScreenshotLog.
                Task { await DownloadSelfTest.run(defaults: defaults, manager: manager) }
            case "converttest":
                // Every file in -PluckScreenshotFile <folder> through each conversion, into -PluckScreenshotOutput; to -PluckScreenshotLog.
                Task { await ConvertSelfTest.run(defaults: defaults, manager: manager) }
            case "library":
                #if STUDIO
                // -PluckScreenshotAssets YES: on the asset library.
                if defaults.bool(forKey: "PluckScreenshotAssets") { LibraryView.startCollection = AssetLibraryView.libraryCollection }
                #endif
                openLibrary(openWindow)
            case "settings":
                // -PluckScreenshotSettings <section>: Settings open on that section (general, format, downloads…).
                if let section = defaults.string(forKey: "PluckScreenshotSettings") { defaults.set(section, forKey: "settingsTab") }
                openSettings()
            case "whatsnew":
                // What's New as someone updating from -PluckScreenshotFrom <version> (3.9.8) sees it.
                let from = defaults.string(forKey: "PluckScreenshotFrom") ?? "3.9.8"
                WhatsNew.pending = WhatsNew.releases.filter { WhatsNew.isNewer($0.version, than: from) }
                WhatsNew.showIfNeeded()
            case "subscriptiontest":
                // -PluckScreenshotLink <channel or feed>, -PluckScreenshotFile <folder>, -PluckScreenshotLog <file>.
                Subscriptions.shared.manager = manager
                if let link = defaults.string(forKey: "PluckScreenshotLink"), let folder = defaults.string(forKey: "PluckScreenshotFile"),
                   let log = defaults.string(forKey: "PluckScreenshotLog") {
                    Task { await Subscriptions.shared.selfTest(link: link, folder: folder, log: URL(fileURLWithPath: log)) }
                }
            case "picker":
                // -PluckScreenshotLink <channel, playlist or feed>: the picker, nothing downloaded.
                if let link = defaults.string(forKey: "PluckScreenshotLink") { manager.add([link], fromOtherDevice: false) }
            case "subscriptions":
                // The Library on the first subscription of the test list (subscriptions-test.json).
                LibraryView.startCollection = Subscriptions.shared.list.first.map { .subscription($0.id, $0.title) }
                openLibrary(openWindow)
            #if STUDIO
            case "footage":
                // The Library on a folder or clip put in it: -PluckScreenshotFile <path>
                // (-PluckScreenshotOpen YES: opened as from Finder instead).
                // -PluckScreenshotSplit <folder>: split, that folder on the right (below, with
                // -PluckScreenshotSplitBelow YES).
                // -PluckScreenshotQuickLook <file name>: that file chosen, and Quick Look on it.
                // -PluckScreenshotCopy <a|b> -PluckScreenshotCopyTo <folder>: copied there as the panes do.
                if let right = defaults.string(forKey: "PluckScreenshotSplit") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        FinderWorkspace.shared.split(defaults.bool(forKey: "PluckScreenshotSplitBelow") ? .vertical : .horizontal)
                        FinderWorkspace.shared.focused.go(to: URL(fileURLWithPath: right))
                    }
                }
                if let name = defaults.string(forKey: "PluckScreenshotQuickLook") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        let pane = FinderWorkspace.shared.panes[0]
                        guard let item = pane.shown.first(where: { $0.name == name || $0.url.lastPathComponent == name }) else { return }
                        FinderWorkspace.shared.focus(pane)
                        pane.selection = [item.url]
                        pane.anchor = item.url
                        FinderQuickLook.shared.toggle(pane)
                    }
                }
                // -PluckScreenshotTiling YES -PluckScreenshotLog <file>: split, move, swap and close, as
                // the keys do, each step written down.
                if defaults.bool(forKey: "PluckScreenshotTiling"), let log = defaults.string(forKey: "PluckScreenshotLog") {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(3))
                        let w = FinderWorkspace.shared
                        var lines: [String] = []
                        @MainActor func note(_ step: String) {
                            let names = w.panes.map { ($0.id == w.focusedID ? "*" : "") + $0.title }
                            lines.append("\(step): \(names.joined(separator: " | "))")
                        }
                        note("start")
                        w.split(.horizontal); w.focused.go(to: URL(fileURLWithPath: NSTemporaryDirectory())); note("split right")
                        try? await Task.sleep(for: .seconds(1))
                        w.split(.vertical); w.focused.go(to: FileManager.default.homeDirectoryForCurrentUser); note("split below")
                        try? await Task.sleep(for: .seconds(1))
                        w.move(.up); note("focus up")
                        w.move(.left); note("focus left")
                        w.swap(.right); note("swap right")
                        try? await Task.sleep(for: .seconds(1))
                        w.split(.horizontal); w.split(.horizontal); note("split twice more (4 max)")
                        try? await Task.sleep(for: .seconds(1))
                        w.close(); note("close")
                        w.close(); w.close(); w.close(); note("close all but one")
                        try? lines.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8)
                    }
                }
                // -PluckScreenshotWalk <a,b,…>: into those folders one after another, as clicks in the
                // columns do (each inside the last).
                if let walk = defaults.string(forKey: "PluckScreenshotWalk") {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2.5))
                        for name in walk.split(separator: ",") {
                            let pane = FinderWorkspace.shared.focused
                            pane.go(to: pane.url.appendingPathComponent(String(name)))
                            try? await Task.sleep(for: .seconds(0.8))
                        }
                    }
                }
                // -PluckScreenshotFinderMode <icons|list|columns>: the pane shows it so.
                if let mode = defaults.string(forKey: "PluckScreenshotFinderMode").flatMap(FinderViewMode.init(rawValue:)) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { FinderWorkspace.shared.focused.mode = mode }
                }
                if let items = defaults.string(forKey: "PluckScreenshotCopy"), let into = defaults.string(forKey: "PluckScreenshotCopyTo") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        LibraryPanes.shared.copy(items.split(separator: "|").map { URL(fileURLWithPath: String($0)) }, into: URL(fileURLWithPath: into))
                    }
                }
                if let path = defaults.string(forKey: "PluckScreenshotFile") {
                    if defaults.bool(forKey: "PluckScreenshotOpen") {
                        RawFormats.show(URL(fileURLWithPath: path))
                    } else if let item = FootageFolders.shared.add(URL(fileURLWithPath: path)) {
                        LibraryView.show(item.isFile ? .clips : .footage(item.id, item.name))
                    }
                }
            #endif
            case "remotelibrary":
                // The Library on another Mac's shared Library: -PluckScreenshotLink <its name>.
                LibraryView.startCollection = defaults.string(forKey: "PluckScreenshotLink").map { .network($0) }
                openLibrary(openWindow)
            case "editor":
                // -PluckScreenshotFile <video or song> in the Editor; -PluckScreenshotRange <in>-<out>
                // in seconds marks a range.
                if let path = defaults.string(forKey: "PluckScreenshotFile") {
                    let range = defaults.string(forKey: "PluckScreenshotRange")?.split(separator: "-").compactMap { Double($0) }
                    #if STUDIO
                    StudioNavigator.shared.open(EditorTarget(path: path), range: range.flatMap { $0.count == 2 ? $0[0]...$0[1] : nil })
                    #else
                    if let range, range.count == 2 { EditorModel.startRange = (range[0], range[1]) }
                    EditorTarget(path: path).open(openWindow)
                    #endif
                }
            case "clip":
                // -PluckScreenshotLink <video> in the field, with the clip row open.
                manager.pendingLink = defaults.string(forKey: "PluckScreenshotLink")
            default: studio(scene, item)
            }
        }
    }

    #if STUDIO
    /// The "anywherebrowse" scene: this Mac shares the folders and pairs with itself, then shows Browse.
    @MainActor private static func anywhereBrowse(defaults: UserDefaults) async {
        let server = OfficeRenderServer.shared, client = OfficeRenderClient.shared
        let folders = (defaults.string(forKey: "PluckScreenshotFiles") ?? "").split(separator: "|").map { URL(fileURLWithPath: String($0), isDirectory: true) }
        // Only these shared (a test home keeps other tests' shares).
        for folder in OfficeArchive.shared.folders where !folders.contains(folder) { OfficeArchive.shared.remove(folder) }
        for folder in folders { _ = OfficeArchive.shared.add(folder) }
        if let first = folders.first { UserDefaults.standard.set(OfficeProxies.id(first), forKey: "editAnywhereBrowseShare") }
        server.start()
        for _ in 0..<100 where !server.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        OfficeActions.registerAll()
        // A fresh pairing each time (keys from an earlier run aren't kept on both sides).
        client.forget()
        for device in server.devices { server.remove(device) }
        server.startPairing()
        if let code = server.pairing?.code { try? await client.pair(.address("127.0.0.1"), code: code) }
        if let item = defaults.string(forKey: "PluckScreenshotItem"), let first = folders.first {
            let key = RemoteFinderSource.favouritesKey
            let stored = UserDefaults.standard.string(forKey: key) ?? ""
            if !RemoteFinderSource.favourites(stored).contains(where: { $0.path == item }) {
                UserDefaults.standard.set(RemoteFinderSource.toggled(stored, share: OfficeProxies.id(first), path: item), forKey: key)
            }
        }
        UserDefaults.standard.set("home", forKey: "officeRenderSide")
        UserDefaults.standard.set("proxies", forKey: "editAnywherePane")
        UserDefaults.standard.set("columns", forKey: "finderViewMode")
        StudioNavigator.shared.open(windowID: "officeRender")
    }

    /// Proxies end to end in one Pluck (a test copy, on its own port and keys): shares
    /// -PluckScreenshotFile <footage folder>, pairs over this Mac, asks for proxies in both formats
    /// and fetches them into -PluckScreenshotOutput <folder>; what happens goes to -PluckScreenshotLog.
    @MainActor private static func proxySelfTest(defaults: UserDefaults) async {
        guard let folder = defaults.string(forKey: "PluckScreenshotFile"), let output = defaults.string(forKey: "PluckScreenshotOutput"),
              let logPath = defaults.string(forKey: "PluckScreenshotLog") else { return }
        var lines: [String] = []
        func note(_ text: String) {
            lines.append(text)
            try? lines.joined(separator: "\n").write(toFile: logPath, atomically: true, encoding: .utf8)
        }
        let server = OfficeRenderServer.shared, client = OfficeRenderClient.shared, sync = ProxySync.shared
        let footage = URL(fileURLWithPath: folder, isDirectory: true)
        server.setEnabled(true)
        OfficeArchive.shared.add(footage)
        // -PluckScreenshotProxyFolder <folder>: proxies made there on the host (one inside the
        // footage is refused first).
        if let chosen = defaults.string(forKey: "PluckScreenshotProxyFolder") {
            do {
                try OfficeProxies.shared.choose(footage.appendingPathComponent("Day 1"))
                note("NOT refused: a proxy folder inside the footage")
            } catch {
                note("refused inside footage: \(error.localizedDescription)")
            }
            try? OfficeProxies.shared.choose(URL(fileURLWithPath: chosen, isDirectory: true))
            note("proxy folder: \(OfficeProxies.shared.chosenFolder?.path ?? "none")")
        }
        server.startPairing()
        guard let code = server.pairing?.code else { return note("no pairing code: \(server.problem ?? "")") }
        do {
            try await client.pair(.address("127.0.0.1"), code: code)
            note("paired")
            try await sync.loadFolders()
            note("folders: \(sync.folders.map { "\($0.name) (\($0.files))" })")
            guard let shared = sync.folders.first else { throw OfficeLink.Failure.garbled }
            for format in OfficeProxies.Format.allCases {
                let start = Date.now
                try await sync.start(shared, format: format, parent: URL(fileURLWithPath: output).appendingPathComponent(format.rawValue))
                while Date.now.timeIntervalSince(start) < 600 {
                    try? await Task.sleep(for: .seconds(2))
                    guard let job = sync.jobs.first(where: { $0.folder == shared.id && $0.format == format }),
                          let state = sync.progress[job.id] else { continue }
                    if let problem = state.problem { note("  problem: \(problem)") }
                    if state.total > 0, state.here >= state.total { break }
                }
                let state = sync.jobs.first { $0.folder == shared.id && $0.format == format }.flatMap { sync.progress[$0.id] }
                note("\(format.rawValue): \(state?.here ?? 0) of \(state?.total ?? 0) here in \(Int(Date.now.timeIntervalSince(start))) s")
            }
            // A video that isn't in the folder, and one outside it, are refused.
            for path in ["nothing.mov", "../secret.mov"] {
                do {
                    _ = try await client.ask("proxyData", ["folder": shared.id, "format": "light", "path": path, "offset": 0])
                    note("NOT refused: \(path)")
                } catch {
                    note("refused \(path): \(error.localizedDescription)")
                }
            }
            // -PluckScreenshotKeep YES: stays paired with the window open on Proxies (for a screenshot).
            if defaults.bool(forKey: "PluckScreenshotKeep") {
                note("kept")
                return
            }
            for job in sync.jobs { sync.remove(job) }
        } catch {
            note("error: \(error.localizedDescription)")
        }
        // Back as it was: unpaired, nothing shared, the host's proxies gone.
        client.forget()
        for device in server.devices { server.remove(device) }
        OfficeArchive.shared.remove(footage)
        try? OfficeProxies.shared.choose(nil)
        for format in OfficeProxies.Format.allCases {
            try? FileManager.default.removeItem(at: OfficeProxies.root.appendingPathComponent("\(OfficeProxies.id(footage))-\(format.rawValue)"))
        }
        server.setEnabled(false)
        note("done")
    }

    /// Sending files end to end in one Pluck (a test copy on its own port and keys): the inbox is
    /// -PluckScreenshotOutput <folder>; -PluckScreenshotFile <folder> is kept in step, then one
    /// file in it changes and only that one goes again; -PluckScreenshotLink <file> is sent once.
    /// Also fetches the footage's originals. What happens goes to -PluckScreenshotLog.
    @MainActor private static func sendSelfTest(defaults: UserDefaults) async {
        guard let folder = defaults.string(forKey: "PluckScreenshotFile"), let output = defaults.string(forKey: "PluckScreenshotOutput"),
              let single = defaults.string(forKey: "PluckScreenshotLink"), let logPath = defaults.string(forKey: "PluckScreenshotLog") else { return }
        var lines: [String] = []
        func note(_ text: String) {
            lines.append(text)
            try? lines.joined(separator: "\n").write(toFile: logPath, atomically: true, encoding: .utf8)
        }
        let server = OfficeRenderServer.shared, client = OfficeRenderClient.shared, send = SendSync.shared
        let source = URL(fileURLWithPath: folder, isDirectory: true)
        do {
            try OfficeInbox.shared.choose(URL(fileURLWithPath: output, isDirectory: true).appendingPathComponent("inbox"))
        } catch {
            return note("inbox not set, stopped: \(error.localizedDescription)")
        }
        server.setEnabled(true)
        server.startPairing()
        guard let code = server.pairing?.code else { return note("no pairing code: \(server.problem ?? "")") }
        do {
            try await client.pair(.address("127.0.0.1"), code: code)
            note("paired: \(client.office?.address ?? "-") \(client.office?.addresses ?? []) network \(client.office?.network ?? "none")")
            send.trace = { note("  " + $0) }
            send.add(folder: source)
            send.send([URL(fileURLWithPath: single)])
            var start = Date.now
            await send.pass()
            while send.sending != nil || send.files.count > 0 { try? await Task.sleep(for: .milliseconds(200)) }
            note("first pass in \(Int(Date.now.timeIntervalSince(start))) s, problem \(send.problem ?? "none"), \(send.folders.first?.sent.count ?? 0) folder files sent")
            // One file changes: only it goes again.
            let changed = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).first { $0.pathExtension == "txt" }
            if let changed {
                try "changed at \(Date.now)".write(to: changed, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-60)], ofItemAtPath: changed.path)
            }
            start = .now
            var sentNames: [String] = []
            let watcher = Task { @MainActor in
                while !Task.isCancelled {
                    if let name = send.sending, sentNames.last != name { sentNames.append(name) }
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            await send.pass()
            watcher.cancel()
            note("second pass sent \(sentNames) in \(Int(Date.now.timeIntervalSince(start))) s")
            for path in ["../escape.txt", "/etc/x", ".hidden", "a/../../b"] {
                do {
                    _ = try await client.ask("send", ["path": path, "size": 1, "modified": 0, "offset": 0, "data": Data("x".utf8).base64EncodedString()])
                    note("NOT refused: \(path)")
                } catch {
                    note("refused \(path): \(error.localizedDescription)")
                }
            }
            // The other way: the footage's originals.
            OfficeArchive.shared.add(source)
            let sync = ProxySync.shared
            try await sync.loadFolders()
            if let shared = sync.folders.first {
                start = .now
                try await sync.start(shared, format: .original, parent: URL(fileURLWithPath: output).appendingPathComponent("originals"))
                while Date.now.timeIntervalSince(start) < 300 {
                    try? await Task.sleep(for: .seconds(1))
                    if let job = sync.jobs.first, let state = sync.progress[job.id], state.total > 0, state.here >= state.total { break }
                }
                let state = sync.jobs.first.flatMap { sync.progress[$0.id] }
                note("originals: \(state?.here ?? 0) of \(state?.total ?? 0) here")
                for job in sync.jobs { sync.remove(job) }
            }
            OfficeArchive.shared.remove(source)
        } catch {
            note("error: \(error.localizedDescription)")
        }
        for folder in send.folders { send.remove(folder) }
        client.forget()
        for device in server.devices { server.remove(device) }
        try? OfficeInbox.shared.choose(nil)
        server.setEnabled(false)
        note("done")
    }

    /// The scenes of Studio's windows and sheets.
    @MainActor
    private static func studioScene(_ scene: String, item: DownloadItem?, manager: DownloadManager, ai: AIStudio,
                                    openWindow: OpenWindowAction) {
        let defaults = UserDefaults.standard
        let batch = item.map { AIStudio.Batch([$0]) }
        switch scene {
            case "subtitles": ai.subtitleBatch = batch
            case "tighten": ai.tightenBatch = batch
            case "cleanup": ai.cleanupBatch = batch
            case "enhance": ai.enhanceBatch = batch
            case "background": ai.backgroundBatch = batch
            case "blur": ai.blurItem = item
            case "enhancebatch", "backgroundbatch", "blurbatch":
                // Every finished file (-PluckScreenshotSeed <folder>) as one batch.
                let all = AIStudio.Batch(manager.items.filter { $0.state == .finished && $0.existingFile != nil })
                if scene == "enhancebatch" { ai.enhanceBatch = all } else if scene == "backgroundbatch" { ai.backgroundBatch = all } else { ai.blurBatch = all }
            case "shorts": ai.shortsBatch = batch
            case "summarize": if let item { ai.languageAsk = AIStudio.LanguageAsk(item: item, action: .summarize) { _ in } }
            case "live":
                // -PluckScreenshotLink <stream> records it; -PluckScreenshotFile <path> analyses a file.
                StudioNavigator.shared.open(windowID: "liveRecorder")
                let session = LiveRecorderView.shared
                session.manager = manager
                let language = Locale(identifier: defaults.string(forKey: "PluckScreenshotLanguage") ?? "en-US")
                if let link = defaults.string(forKey: "PluckScreenshotLink") {
                    session.record(link, fromStart: false, language: language)
                }
            case "logo":
                // -PluckScreenshotFile <logo> is opened in the Logo Animator.
                let logo = defaults.string(forKey: "PluckScreenshotFile").map { URL(fileURLWithPath: $0) }
                LogoAnimatorView.openFile = logo
                StudioNavigator.shared.open(windowID: "logoAnimator")
                // A window left open from before has already looked for a logo: hand it over.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if LogoAnimatorView.openFile != nil, let logo {
                        NotificationCenter.default.post(name: LogoAnimatorView.openNotification, object: logo)
                    }
                }
            case "findshots":
                // -PluckScreenshotLink <words> is searched for.
                LibraryView.startSearch = defaults.string(forKey: "PluckScreenshotLink") ?? ""
                LibraryView.show(.all)
            case "archive":
                // -PluckScreenshotFile <FCPXML, EDL, .drp>: its media planned.
                ProjectArchiveView.openFile = defaults.string(forKey: "PluckScreenshotFile").map { URL(fileURLWithPath: $0) }
                // (A file opens Archive on Timeline; none shows Folders.)
                UserDefaults.standard.set(ProjectArchiveView.openFile != nil, forKey: "archiveMode")
                // -PluckScreenshotArchiveScreen projects|settings|history: that step or list; -PluckScreenshotLink <words>: searched.
                switch defaults.string(forKey: "PluckScreenshotArchiveScreen") {
                case "projects": ArchiveModel.shared.rescan(cached: false); ArchiveModel.shared.screen = .projects
                case "settings": ArchiveModel.shared.screen = .settings
                case "history": ArchiveModel.shared.screen = .history
                default: break
                }
                if let words = defaults.string(forKey: "PluckScreenshotLink") { ArchiveModel.shared.query = words }
                StudioNavigator.shared.open(windowID: "archive")
            case "synccameras":
                // -PluckScreenshotFile <folder> is added (and synced with -PluckScreenshotBuild).
                CameraSyncView.openFiles = defaults.string(forKey: "PluckScreenshotFile").map { [URL(fileURLWithPath: $0)] } ?? []
                StudioNavigator.shared.open(windowID: "syncCameras")
                // -PluckScreenshotLink shown: timecode on camera read, the viewer on Shown timecode.
                if defaults.string(forKey: "PluckScreenshotLink") == "shown" { CameraSyncModel.shared.shownTimecode = true; SyncAngleViewer.startChecking = true }
                if defaults.bool(forKey: "PluckScreenshotBuild") { DispatchQueue.main.asyncAfter(deadline: .now() + 4) { CameraSyncModel.shared.sync() } }
                // -PluckScreenshotItem <file name>: that clip chosen once synced.
                if let item = defaults.string(forKey: "PluckScreenshotItem") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 14) { CameraSyncModel.shared.selected = CameraSyncModel.shared.clips.first { $0.name == item }?.id }
                }
            case "syncreview", "syncsend", "syncing", "syncedit":
                // The review, the Send panel, a sync under way, the Edit media panel after it: set up by hand over -PluckScreenshotFile <folder>.
                CameraSyncScene.show(scene, folder: defaults.string(forKey: "PluckScreenshotFile"))
            case "cutdowns": SocialCutdownsView.openFile = defaults.string(forKey: "PluckScreenshotFile").map { URL(fileURLWithPath: $0) }; StudioNavigator.shared.open(windowID: "cutdowns")
                // -PluckScreenshotJobs YES: a finished render in the list (its Check button).
                SocialCutdownsView.showCaptionsOnOpen = defaults.bool(forKey: "PluckScreenshotCaptions")
                if defaults.bool(forKey: "PluckScreenshotJobs"), let file = SocialCutdownsView.openFile { CutdownQueue.shared.add("\(file.deletingPathExtension().lastPathComponent) · 9:16") { _ in file } }
            case "musicfit":
                // -PluckScreenshotFile <song> is chosen.
                MusicFitView.openFile = defaults.string(forKey: "PluckScreenshotFile").map { URL(fileURLWithPath: $0) }
                StudioNavigator.shared.open(windowID: "musicFit")
            case "resolvelog":
                // Logs the open DaVinci Resolve project (with a search open to show it).
                LibraryView.startSearch = "shot"
                LibraryView.show(.all)
                ResolveLogger.shared.start()
            case "office":
                StudioNavigator.shared.open(windowID: "officeRender")
            case "officemacs", "officefolders", "officeproxies", "officerenders":
                // Edit Anywhere › Share this Mac on that section, with sample Macs, folders, proxies and renders
                // (in memory only: nothing is stored; -PluckScreenshotEmpty YES: none). Launch with
                // -officeRenderEnabled NO so no server starts; it's then turned on here, in the argument domain only.
                var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
                arguments[OfficeRenderServer.enabledKey] = true
                arguments[OfficeRenderServer.folderKey] = "/Volumes/Work SSD/Renders"
                arguments["officeRenderSide"] = "office"
                arguments["editAnywhereSharePane"] = String(scene.dropFirst("office".count))
                UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
                if defaults.bool(forKey: "PluckScreenshotEmpty") { OfficeArchive.shared.showSample([]) } else { OfficeSample.load() }
                StudioNavigator.shared.open(windowID: "officeRender")
            case "goinghome":
                // Edit Anywhere's Going Home sheet with a sample result: -PluckScreenshotItem <ready|gaps|away>.
                let kind = defaults.string(forKey: "PluckScreenshotItem") ?? "gaps"
                var sample = RemoteGoingHome.Result(reachable: kind != "away", total: 12, here: kind == "ready" ? 12 : 9)
                if kind == "gaps" {
                    sample.missing = [.init(proxy: "Day 1/A001/A001C004.mov", why: .missing), .init(proxy: "Day 1/A001/A001C007.mov", why: .partial),
                                      .init(proxy: "Day 2/B002/B002C001.mov", why: .notPinned)]
                    sample.noProxy = ["Day 2/B002/B002C009.MXF"]
                    sample.orphans = [.init(proxy: "Day 1/A002/A002C003.mov", reel: "A002C003", timecode: "10:42:18:05")]
                }
                let share = OfficeRenderClient.RemoteShare(["id": "s", "name": "Project Share", "online": true])!
                let window = NSWindow(contentViewController: NSHostingController(rootView: RemoteGoingHomeSheet(share: share, path: "Day 1", preset: sample)))
                window.title = "Going Home"
                window.identifier = NSUserInterfaceItemIdentifier("goinghome")
                window.makeKeyAndOrderFront(nil)
            case "missingplan":
                // The Resolve pane's pre-flight with a sample plan: files, a LUT and a comp file to send, a different
                // LUT kept on the office, a comp file to copy by hand, a font missing (gx-missing).
                var plan = RemoteMissing.Plan(send: [.init(path: "/Volumes/Edit/Sound/Whoosh.wav", size: 4_200_000)],
                                              stuck: ["/Users/Shared/Desktop/Logo.png"], fonts: [.init(family: "Brand Sans", style: "Bold")])
                plan.placed = [.init(file: .init(path: "/Library/Application Support/Blackmagic Design/DaVinci Resolve/LUT/Look/Day.cube", size: 1_100_000), path: "Look/Day.cube"),
                               .init(file: .init(path: "/Volumes/Edit/GFX/Title.png", size: 800_000), share: "s", path: "GFX/Title.png")]
                plan.different = ["Look/Night.cube"]
                plan.takesFiles = true
                let window = NSWindow(contentViewController: NSHostingController(rootView: VStack(alignment: .leading, spacing: 12) {
                    RemoteResolvePane(host: "Office", pending: plan)
                }.padding(20).frame(width: 900)))
                window.title = "Resolve"
                window.identifier = NSUserInterfaceItemIdentifier("missingplan")
                window.makeKeyAndOrderFront(nil)
            case "relaysheet":
                // Macs › Connection › Your own relay with "Other DNS provider" filled with stand-ins.
                let window = NSWindow(contentViewController: NSHostingController(rootView: RelaySetupSheet(use: { _ in }, sample: true)))
                window.title = "Relay"
                window.identifier = NSUserInterfaceItemIdentifier("relaysheet")
                window.makeKeyAndOrderFront(nil)
            case "anywherehome":
                // Edit Anywhere › Use another Mac, not paired (a clean test home).
                UserDefaults.standard.set("home", forKey: "officeRenderSide")
                StudioNavigator.shared.open(windowID: "officeRender")
            case "anywherebrowse":
                // Edit Anywhere › Browse against this Mac itself: -PluckScreenshotFiles <a|b> shared, paired over
                // 127.0.0.1; -PluckScreenshotItem <folder in the first> starred as a favourite.
                Task { @MainActor in await anywhereBrowse(defaults: defaults) }
            case "playertest":
                // The Raw Player's checks (scopes), -PluckScreenshotLog <file>.
                Task { @MainActor in await PlayerSelfTest.run(defaults: defaults) }
            case "edittest":
                // The Edit page's checks: -PluckScreenshotFile <media folder>, -PluckScreenshotLog <file>.
                Task { @MainActor in await EditSelfTest.run(defaults: defaults, manager: manager) }
            case "resolvetest":
                // A round trip through DaVinci Resolve (see ResolveSelfTest).
                Task { @MainActor in await ResolveSelfTest.run(defaults: defaults) }
            case "luts":
                // The LUTs page: -PluckScreenshotLUTStills <a|b|…> (ordinary pictures, put into the LUT's input as test
                // frames), -PluckScreenshotLUTFilm YES (a Vision3 500T grade), -PluckScreenshotLUTRight curves|hue|film.
                Task { @MainActor in
                    let library = LUTLibrary.shared
                    var project = library.current
                    project.grade.adjust.exposure = 0.35; project.grade.adjust.contrast = 12; project.grade.adjust.temperature = 8
                    project.grade.adjust.vibrance = 10; project.grade.adjust.whites = -6
                    project.grade.adjust.wheels.primaries.lift.x = -0.03; project.grade.adjust.wheels.primaries.gain.x = 0.05
                    project.grade.adjust.curves.master = [CurvePoint(x: 0, y: 0.03), CurvePoint(x: 0.25, y: 0.2), CurvePoint(x: 0.55, y: 0.58), CurvePoint(x: 0.82, y: 0.86), CurvePoint(x: 1, y: 0.97)]
                    if defaults.bool(forKey: "PluckScreenshotLUTFilm") {
                        project.grade.filmOn = true
                        project.grade.film.film = "kodak_vision3_500t"
                        project.grade.film.paper = "kodak_2383"
                        project.grade.film.changed["print_exposure_ev"] = .number(0.2)
                        project.grade.name = "Vision3 500T · 2383"
                    }
                    // -PluckScreenshotLUTLook YES: a DWG to DWG look; -PluckScreenshotLUTShotIn C-Log2: the frames shot in a camera log.
                    if defaults.bool(forKey: "PluckScreenshotLUTLook") { project.grade.to = .davinci; project.grade.filmOn = false; project.grade.name = "Warm look" }
                    library.current = project
                    let shotIn = LUTSpace.inputs.first { $0.short == defaults.string(forKey: "PluckScreenshotLUTShotIn") } ?? project.grade.from
                    if library.current.frames.isEmpty, let files = defaults.string(forKey: "PluckScreenshotLUTStills") {
                        for path in files.split(separator: "|").map(String.init) {
                            guard let codes = Self.scene(URL(fileURLWithPath: path), in: shotIn) else { continue }
                            try? library.addFrame(codes, name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, shotIn: shotIn)
                        }
                    }
                    if let first = library.current.frames.first { LUTBench.shared.frame = first.id }
                    if let right = defaults.string(forKey: "PluckScreenshotLUTRight") { defaults.set(right, forKey: "lutsRight") }
                    StudioNavigator.shared.show(.luts)
                }
            case "phototest":
                // The Photo page's checks: -PluckScreenshotCatalog <file>, -PluckScreenshotPhotos <folder>, -PluckScreenshotLog <file>.
                Task { @MainActor in await PhotoSelfTest.run(defaults: defaults) }
            case "sendtest":
                Task { @MainActor in await sendSelfTest(defaults: defaults) }
            case "proxytest":
                Task { @MainActor in
                    await proxySelfTest(defaults: defaults)
                    if defaults.bool(forKey: "PluckScreenshotKeep") {
                        UserDefaults.standard.set("home", forKey: "officeRenderSide")
                        UserDefaults.standard.set("proxies", forKey: "editAnywherePane")
                        StudioNavigator.shared.open(windowID: "officeRender")
                    }
                }
            case "logogolden":
                // Golden frames for the Logo Animator: every logo in -PluckScreenshotFile <folder>,
                // every style and outro at eight moments, to -PluckScreenshotOutput <folder>
                // (PNGs and manifest.txt of pixel hashes); -PluckScreenshotBaseline <folder> compares
                // them with an earlier run in report.txt.
                guard let folder = defaults.string(forKey: "PluckScreenshotFile"),
                      let output = defaults.string(forKey: "PluckScreenshotOutput") else { break }
                Task.detached(priority: .userInitiated) {
                    let baseline = defaults.string(forKey: "PluckScreenshotBaseline").map { URL(fileURLWithPath: $0) }
                    LogoAnimation.renderGoldenFrames(from: URL(fileURLWithPath: folder), to: URL(fileURLWithPath: output), baseline: baseline)
                    await MainActor.run { NSApp.terminate(nil) }
                }
            case "logoprofile":
                // -PluckScreenshotFile <folder> of logos: each one's profile, as JSON lines, to -PluckScreenshotOutput <file>.
                guard let folder = defaults.string(forKey: "PluckScreenshotFile"),
                      let output = defaults.string(forKey: "PluckScreenshotOutput") else { break }
                Task.detached(priority: .userInitiated) {
                    LogoAnimation.writeProfiles(from: URL(fileURLWithPath: folder), to: URL(fileURLWithPath: output))
                    await MainActor.run { NSApp.terminate(nil) }
                }
            case "logodesign":
                // -PluckScreenshotFile <folder> of logos: three designed ideas each, to -PluckScreenshotOutput <folder>.
                guard let folder = defaults.string(forKey: "PluckScreenshotFile"),
                      let output = defaults.string(forKey: "PluckScreenshotOutput") else { break }
                Task.detached(priority: .userInitiated) {
                    LogoAnimation.writeDesigns(from: URL(fileURLWithPath: folder), to: URL(fileURLWithPath: output))
                    await MainActor.run { NSApp.terminate(nil) }
                }
            case "logoedits":
                // -PluckScreenshotFile <folder> of logos: random design edits checked, to -PluckScreenshotOutput <file>.
                guard let folder = defaults.string(forKey: "PluckScreenshotFile"),
                      let output = defaults.string(forKey: "PluckScreenshotOutput") else { break }
                Task.detached(priority: .userInitiated) {
                    LogoAnimation.checkEdits(from: URL(fileURLWithPath: folder), to: URL(fileURLWithPath: output))
                    await MainActor.run { NSApp.terminate(nil) }
                }
            case "logooutputs":
                // -PluckScreenshotFile <folder> of logos: outputs, loop, sound and files checked, into -PluckScreenshotOutput <folder>.
                guard let folder = defaults.string(forKey: "PluckScreenshotFile"),
                      let output = defaults.string(forKey: "PluckScreenshotOutput"), let ffmpeg = manager.tool("ffmpeg") else { break }
                Task.detached(priority: .userInitiated) {
                    await LogoAnimation.checkOutputs(from: URL(fileURLWithPath: folder), to: URL(fileURLWithPath: output), ffmpeg: ffmpeg)
                    await MainActor.run { NSApp.terminate(nil) }
                }
            case "brandpackcheck":
                // -PluckScreenshotFile <logo>: Brand Pack with and without a saved design, into -PluckScreenshotOutput <folder>.
                guard let logo = defaults.string(forKey: "PluckScreenshotFile"),
                      let output = defaults.string(forKey: "PluckScreenshotOutput"), let ffmpeg = manager.tool("ffmpeg") else { break }
                Task.detached(priority: .userInitiated) {
                    await LogoAnimation.checkBrandPack(URL(fileURLWithPath: logo), to: URL(fileURLWithPath: output), ffmpeg: ffmpeg)
                    await MainActor.run { NSApp.terminate(nil) }
                }
            case "motionsheet":
                // -PluckScreenshotOutput <folder>: every motion template drawn there, then quit.
                if let output = defaults.string(forKey: "PluckScreenshotOutput") {
                    MotionSheet.write(to: URL(fileURLWithPath: output))
                    try? MotionSheet.timing().write(to: URL(fileURLWithPath: output).appendingPathComponent("timing.txt"), atomically: true, encoding: .utf8)
                    NSApp.terminate(nil)
                }
            case "fusionsheet":
                // -PluckScreenshotOutput <folder>: each template as a Fusion title (.setting) and drawn by Pluck
                // at a few moments (PNGs to compare against Resolve's render), then quit.
                if let output = defaults.string(forKey: "PluckScreenshotOutput") {
                    FusionSheet.write(to: URL(fileURLWithPath: output))
                    NSApp.terminate(nil)
                }
            case "motionexport":
                // -PluckScreenshotOutput <folder>: Slab (see-through) and Headline (a card) written as video, then quit.
                if let output = defaults.string(forKey: "PluckScreenshotOutput"), let ffmpeg = manager.tool("ffmpeg") {
                    Task {
                        for template in [MotionTemplate.slab, MotionTemplate.headline] {
                            let url = URL(fileURLWithPath: output).appendingPathComponent(template.id + (template.fullFrame ? ".mp4" : ".mov"))
                            try? FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
                            let size = CGSize(width: 1920, height: 1080)
                            try? await LogoAnimation.writeVideo(to: url, size: size, frameRate: 25, length: template.placement.duration,
                                                                transparent: !template.fullFrame, motionBlur: 3, ffmpeg: ffmpeg, progress: { _ in }) { t, context in
                                template.render(t: t, in: context, canvas: size, style: MotionStyle(), placement: template.placement)
                            }
                        }
                        NSApp.terminate(nil)
                    }
                }
            case "brandpack":
                // -PluckScreenshotFile <logo> is loaded.
                let logo = defaults.string(forKey: "PluckScreenshotFile").map { URL(fileURLWithPath: $0) }
                BrandPackView.openFile = logo
                StudioNavigator.shared.open(windowID: "brandPack")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if BrandPackView.openFile != nil, let logo {
                        NotificationCenter.default.post(name: BrandPackView.openNotification, object: logo)
                    }
                }
            case "raw", "playerscopes", "playercompare":
                // -PluckScreenshotFile <clip or folder>: played in the Library ("playerscopes": with the scopes shown;
                // -PluckScreenshotScope waveform|parade|vectorscope).
                if defaults.string(forKey: "PluckScreenshot") == "playerscopes" {
                    defaults.set(true, forKey: "rawScopesShown")
                    defaults.set(defaults.string(forKey: "PluckScreenshotScope") ?? "waveform", forKey: "rawScopeKind")
                }
                if let path = defaults.string(forKey: "PluckScreenshotFile") { RawFormats.show(URL(fileURLWithPath: path)) }
            case "offload":
                // -PluckScreenshotOffloadFrom <folder> -PluckScreenshotOffloadTo <a|b>: offloaded at once.
                // -PluckScreenshotOffloadCard <folder>: shown as the only card plugged in.
                if let card = defaults.string(forKey: "PluckScreenshotOffloadCard") { OffloadView.cardsShown = [URL(fileURLWithPath: card)] }
                StudioNavigator.shared.open(windowID: "offload")
                // -PluckScreenshotOffloadCheck <folder>: that copy checked against its MHL.
                // -PluckScreenshotLog <file>: why an offload couldn't start, and each check's result.
                let log = defaults.string(forKey: "PluckScreenshotLog")
                func note(_ line: String) {
                    guard let log else { return }
                    let old = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
                    try? (old + line + "\n").write(toFile: log, atomically: true, encoding: .utf8)
                }
                if let folder = defaults.string(forKey: "PluckScreenshotOffloadCheck") {
                    OffloadCenter.shared.check(URL(fileURLWithPath: folder))
                    Task {
                        while let check = OffloadCenter.shared.checks.first, !check.finished { try? await Task.sleep(for: .milliseconds(200)) }
                        if let c = OffloadCenter.shared.checks.first {
                            note("check matched \(c.matched) changed \(c.changed) missing \(c.missing) extra \(c.extra) unchecked \(c.unchecked) problem \(c.problem ?? "-")")
                        }
                    }
                }
                // -PluckScreenshotOffloadRetry YES: the files that couldn't be copied, once more.
                if defaults.bool(forKey: "PluckScreenshotOffloadRetry") {
                    for job in OffloadCenter.shared.jobs where !job.problems.isEmpty { OffloadCenter.shared.retryProblems(job.id) }
                }
                // -PluckScreenshotOffloadResume YES: the unfinished ones carry on.
                if defaults.bool(forKey: "PluckScreenshotOffloadResume") {
                    for job in OffloadCenter.shared.jobs where job.finished == nil { OffloadCenter.shared.resume(job.id) }
                }
                if let from = defaults.string(forKey: "PluckScreenshotOffloadFrom"), let to = defaults.string(forKey: "PluckScreenshotOffloadTo") {
                    Task {
                        let problem = await OffloadCenter.shared.add(source: URL(fileURLWithPath: from),
                                                           roots: to.split(separator: "|").map { URL(fileURLWithPath: String($0)) },
                                                           name: defaults.string(forKey: "PluckScreenshotName") ?? "Card",
                                                           cascade: defaults.bool(forKey: "PluckScreenshotOffloadCascade"),
                                                           eject: defaults.bool(forKey: "PluckScreenshotOffloadEject"),
                                                           onlyVideo: defaults.bool(forKey: "PluckScreenshotOffloadOnlyVideo"))
                        note("add \(problem ?? "ok")")
                    }
                }
            case "fileeditstest":
                // -PluckScreenshotFile <video>, -PluckScreenshotLog <file>: editing a file's project
                // by its own time (cut out, put back, keep only, undo), each step's clips written down.
                Task { await FileEditsSelfTest.run(defaults: defaults) }
            case "deliverytest":
                // Every file in -PluckScreenshotFile <folder> checked for -PluckScreenshotDestination; to -PluckScreenshotLog.
                Task { await DeliveryCheck.selfTest(defaults: defaults) }
            case "delivery":
                // -PluckScreenshotFile <video> is checked.
                // (More files, "a|b|c": they join the queue, the last with its own spec, Social.)
                let paths = (defaults.string(forKey: "PluckScreenshotFile") ?? "").split(separator: "|").map { URL(fileURLWithPath: String($0)) }
                let video = paths.first
                DeliveryCheckView.openFile = video
                StudioNavigator.shared.open(windowID: "deliveryCheck")
                if paths.count > 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        for url in paths.dropFirst() { NotificationCenter.default.post(name: DeliveryCheckView.openNotification, object: url) }
                        if let last = DeliveryCheckStore.shared.items.last { DeliveryCheckStore.shared.setSpec("social", for: last.id, manager: AppDelegate.shared?.manager) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if DeliveryCheckView.openFile != nil, let video {
                        NotificationCenter.default.post(name: DeliveryCheckView.openNotification, object: video)
                    }
                }
            case "tools":
                StudioNavigator.shared.show(.tools)
            case "deliver":
                // -PluckScreenshotFiles <a|b>: a review project of these (made once); -PluckScreenshotDeliver
                // projects|project|asset|share: that view.
                DeliverPage.snapshot(files: (defaults.string(forKey: "PluckScreenshotFiles") ?? "").split(separator: "|").map { URL(fileURLWithPath: String($0)) },
                                     view: defaults.string(forKey: "PluckScreenshotDeliver") ?? "projects")
            case "derush":
                // -PluckScreenshotFile <file or folder> is added and analysed.
                StudioNavigator.shared.open(windowID: "derush")
                let derush = DerushView.shared
                derush.manager = manager
                if let path = defaults.string(forKey: "PluckScreenshotFile") {
                    derush.add([URL(fileURLWithPath: path)])
                    derush.showOverview = defaults.bool(forKey: "PluckScreenshotOverview")
                    derush.buildWhenReady = defaults.bool(forKey: "PluckScreenshotBuild")
                    derush.start(language: Locale(identifier: defaults.string(forKey: "PluckScreenshotLanguage") ?? "en-US"),
                                 lookAtPicture: true, kind: ShootPlan.Kind(rawValue: defaults.string(forKey: "derushKind") ?? "") ?? .corporate)
                }
            case "photo", "photosync", "photobeforeafter":
                // -PluckScreenshotPhotos <folder>: an album of its photos on the Photo page.
                if let folder = defaults.string(forKey: "PluckScreenshotPhotos") {
                    let catalog = PhotoCatalog.shared
                    if catalog.albums.isEmpty {
                        catalog.newAlbum(named: URL(fileURLWithPath: folder).lastPathComponent,
                                         with: PhotoCatalog.photos(in: [URL(fileURLWithPath: folder)]))
                    }
                }
                // -PluckScreenshotPhotoTab export: that inspector tab; -PluckScreenshotPhotoPresets "Web,Social": those export presets ticked,
                // and -PluckScreenshotPhotoWatermark YES: the watermark on.
                if let tab = defaults.string(forKey: "PluckScreenshotPhotoTab") { defaults.set(tab, forKey: "photoInspectorTab") }
                if let names = defaults.string(forKey: "PluckScreenshotPhotoPresets") {
                    defaults.set(String(data: (try? JSONEncoder().encode(names.split(separator: ",").map(String.init))) ?? Data(), encoding: .utf8), forKey: "photoExportChosenPresets")
                }
                if defaults.bool(forKey: "PluckScreenshotPhotoWatermark") {
                    var settings = PhotoExportSettings()
                    settings.watermark = PhotoWatermark()
                    defaults.set(try? JSONEncoder().encode(settings), forKey: "photoExportSettings")
                }
                StudioNavigator.shared.show(.photo)
                // -PluckScreenshotSidecarProblem <folder>: the "can't write sidecars" line over the photos (gy-photo).
                if let folder = defaults.string(forKey: "PluckScreenshotSidecarProblem") { PhotoCatalog.shared.sidecarProblem = folder }
            case "project":
                // -PluckScreenshotFiles <a|b|c>: a project with these files.
                // -PluckScreenshotStabilize <file>: steadies it.
                if let file = defaults.string(forKey: "PluckScreenshotStabilize") { Stabilizer.shared.start(file) }
                // -PluckEditPanel bottom|top|fullHeight and -PluckLibraryTab <tab>: the panel there, on that tab.
                if let position = defaults.string(forKey: "PluckEditPanel") { defaults.set(position, forKey: "editPanelPosition") }
                if let tab = defaults.string(forKey: "PluckLibraryTab") { defaults.set(tab, forKey: "editLibraryTab") }
                // -PluckScreenshotPacing YES: the timeline's pacing marks on.
                if defaults.bool(forKey: "PluckScreenshotPacing") { defaults.set(true, forKey: "projectPacing") }
                // -PluckScreenshotProject <file.json>: this project, opened.
                if let file = defaults.string(forKey: "PluckScreenshotProject"), let data = try? Data(contentsOf: URL(fileURLWithPath: file)) {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    if let project = try? decoder.decode(Project.self, from: data) {
                        ProjectStore.save(project)
                        StudioNavigator.shared.open(project)
                    }
                }
                // -PluckScreenshotTime <seconds>: the playhead there once it's built.
                if let seconds = Double(defaults.string(forKey: "PluckScreenshotTime") ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { StudioNavigator.shared.current?.project?.seek(to: seconds) }
                }
                // -PluckScreenshotTool trim|blade: that tool chosen.
                if let tool = defaults.string(forKey: "PluckScreenshotTool") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        StudioNavigator.shared.current?.project?.tool = tool == "trim" ? .trim : tool == "blade" ? .blade : .select
                    }
                }
                // -PluckScreenshotSong YES: the first song selected (its settings in the inspector).
                if defaults.bool(forKey: "PluckScreenshotSong") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                        if let model = StudioNavigator.shared.current?.project, let song = model.project.music.first { model.selected = [song.id] }
                    }
                }
                // -PluckScreenshotLook YES: a black-and-white look over 1–4 s, chosen (the lane and the inspector).
                if defaults.bool(forKey: "PluckScreenshotLook") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        guard let model = StudioNavigator.shared.current?.project else { return }
                        let id = model.addAdjustment(over: 1...4)
                        model.setAdjustment(id, record: true) { $0.color.saturation = -100 }
                        model.selected = [id]
                        model.seek(to: 2)
                    }
                }
                // -PluckScreenshotQuickExport YES: a quick export of the open project after 5 s (the page bar's chip shows).
                if defaults.bool(forKey: "PluckScreenshotQuickExport") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        if let model = StudioNavigator.shared.current?.project { quickExport(model, manager: manager) }
                    }
                }
                // -PluckScreenshotFavourite <file>: that file a favourite, and selected in the media panel.
                if let path = defaults.string(forKey: "PluckScreenshotFavourite") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        let source = MediaSource(path: path, span: nil)
                        if !MediaFavourites.shared.all.contains(source) { MediaFavourites.shared.toggle(source) }
                        MediaSelection.shared.source = source
                    }
                }
                if let list = defaults.string(forKey: "PluckScreenshotFiles") {
                    StudioNavigator.shared.newProject(with: list.split(separator: "|").map { URL(fileURLWithPath: String($0)) },
                                                      named: defaults.string(forKey: "PluckScreenshotName"))
                }
            case "player":
                if let item, let file = item.existingFile {
                    EditorMoment(filePath: file.path, transcriptID: item.transcriptID, start: 6, tab: "transcript").open(openWindow)
                }
            default: break
        }
    }
    #endif
}

#if STUDIO
extension ScreenshotMode {
    /// An ordinary picture as if a camera had recorded it in a LUT's input: its light, encoded (test frames only).
    @MainActor static func scene(_ url: URL, in space: LUTSpace) -> CIImage? {
        guard let image = CIImage(contentsOf: url) else { return nil }
        let scale = min(1, 1600 / image.extent.width)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width), h = Int(small.extent.height)
        var px = [Float](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { PhotoEngine.context.render(small, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: small.extent,
                                                               format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)) }
        for i in stride(from: 0, to: px.count, by: 4) {
            let code = space.fromLinear(SIMD3(Double(px[i]), Double(px[i + 1]), Double(px[i + 2])) * 1.4, clip: false)
            px[i] = Float(code.x); px[i + 1] = Float(code.y); px[i + 2] = Float(code.z); px[i + 3] = 1
        }
        return CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16,
                       size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: nil)
    }
}
#endif

/// Screenshot mode's off-screen drawing (-PluckScreenshotOffscreen).
@MainActor
enum Offscreen {
    private static var hide: Timer?

    /// Every window see-through, unclickable and far off the screen, from the moment it exists.
    /// Quiet self-tests never draw on the display the owner is using (the one with the pointer): their windows go
    /// to another display, or off every screen when there is only one.
    static func keepOffActiveDisplay(_ window: NSWindow) {
        let mouse = NSEvent.mouseLocation
        guard let side = NSScreen.screens.last(where: { !NSMouseInRect(mouse, $0.frame, false) }) else {
            if window.frame.origin.x > -10_000 { window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)) }
            return
        }
        if side.frame.contains(window.frame) { return }
        let v = side.visibleFrame
        window.setFrameOrigin(NSPoint(x: v.minX + 20, y: max(v.minY, v.maxY - window.frame.height - 20)))
    }

    static func hideWindows(size: String?) {
        guard hide == nil else { return }
        let wanted = size?.split(separator: "x").compactMap { Double($0) }
        hide = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows {
                    window.alphaValue = 0
                    window.ignoresMouseEvents = true
                    if let wanted, wanted.count == 2, window.canBecomeMain, window.contentView?.frame.size != NSSize(width: wanted[0], height: wanted[1]) {
                        window.setContentSize(NSSize(width: wanted[0], height: wanted[1]))
                    }
                    if window.frame.origin.x > -10_000 { window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)) }
                }
            }
        }
    }

    static func start(out: String, wait: Double, size: String?) {
        hideWindows(size: size)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            let windows = NSApp.windows.filter { $0.canBecomeMain && $0.contentView != nil }
            // The settings and whatsnew scenes draw their own window, not the main one behind it.
            let own = ["settings", "whatsnew", "goinghome", "missingplan", "relaysheet"].first { $0 == ScreenshotMode.scene }
            // A sheet open on the window (the Photo import) is what's pictured.
            let sheet: NSWindow? = windows.compactMap { $0.attachedSheet }.first
            let named: NSWindow? = own.flatMap { own in windows.first { $0.identifier?.rawValue.hasPrefix(own) == true } }
            if let window = sheet ?? named ?? windows.first,
               let view = window.contentView?.superview ?? window.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            }
            NSApp.terminate(nil)
        }
    }
}
