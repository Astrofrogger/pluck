import AppKit
import ServiceManagement
import UserNotifications

/// Owns the app's long-lived state so it keeps running with no windows open: Pluck lives on in the
/// menu bar after its window closes, hiding its Dock icon until a window opens again.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let manager = DownloadManager()
    let updater = Updater()
    let appUpdater = AppUpdater()
    let toolsUpdater = HelperToolsUpdater()
    #if STUDIO
    /// Local-AI jobs (transcripts, summaries, shorts, stems) on finished files.
    lazy var ai = AIStudio(manager: manager)
    #endif
    private lazy var services = ServiceProvider(manager: manager)
    lazy var shortcut = GlobalShortcut { [weak self] in self?.downloadClipboardLink() }
    static weak var shared: AppDelegate?

    /// Set by a view that can open SwiftUI windows (the menu bar icon is always around).
    static var openMainWindow: (() -> Void)?
    /// Opens one of Pluck's windows by id (set by the first view that appears).
    static var openWindowByID: ((String) -> Void)?
    /// Whether the main window has already been through its first appearance this launch.
    static var didHandleLaunchWindow = false

    /// What quitting would cut short, a sentence each, by who does it ("live"): set while it runs, removed when it ends.
    static var runningWork: [String: String] = [:]

    /// That, with the downloads and offloads running now.
    static var allWork: [String: String] {
        var work = runningWork
        if let manager = shared?.manager, manager.activeCount > 0 {
            work["download"] = String(localized: "Downloads are running. They’re paused, ready to resume when you open Pluck again.")
        }
        #if STUDIO
        if OffloadCenter.shared.isCopying {
            work["offload"] = String(localized: "An offload is copying. It carries on when you open Pluck again: don’t format the card yet.")
        }
        #endif
        return work
    }

    private var showsMenuBarIcon: Bool { UserDefaults.standard.bool(forKey: Prefs.showMenuBarIcon) }

    /// Start silently in the menu bar when asked to (and there's a menu bar icon to come back to), and only when macOS opened
    /// Pluck at login: opened from the Dock, Spotlight or Finder it shows its window (the owner, 2026-11-13: it took two clicks).
    static var startsHidden: Bool {
        launchedAtLogin && UserDefaults.standard.bool(forKey: Prefs.startInMenuBar) && UserDefaults.standard.bool(forKey: Prefs.showMenuBarIcon)
    }

    /// Whether this launch was macOS opening Pluck as a login item (its launch event says so).
    static var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Screenshot mode drawing off screen: windows hidden from the very start (ScreenshotMode's Offscreen).
        if ScreenshotMode.scene != nil, UserDefaults.standard.string(forKey: "PluckScreenshotOffscreen") != nil { Offscreen.hideWindows(size: UserDefaults.standard.string(forKey: "PluckScreenshotSize")) }
        if let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            Self.launchedAtLogin = true
        }
        #if STUDIO
        // Thin scrollers that float over the content and show only while scrolling, even when the
        // Mac is set to always show them: no wide scroll columns next to panels (owner, 2026-11-12).
        // (Not saved: only for this run, so basic Pluck, which shares the settings, keeps the Mac's.)
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleShowScrollBars"] = "WhenScrolling"
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        #endif
        // Before anything writes preferences: an empty set means a fresh install, not an update.
        WhatsNew.prepare()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        CookieBrowser.chooseOnFirstLaunch()
        LibraryServer.shared.manager = manager
        Subscriptions.shared.start(manager: manager)
        LibraryServer.shared.startIfEnabled()
        #if STUDIO
        OfficeRenderServer.shared.manager = manager
        OfficeRenderServer.shared.startIfEnabled()
        RemotePullManager.install()
        RemoteStream.install()
        RemoteNetwork.shared.install()
        RemoteResolve.install()
        // Review projects: copies still to make, the helper while a link is live, reviews hosted for paired Macs.
        DeliverCopies.shared.resume()
        DeliverShareQueue.shared.resume()
        DeliverLink.shared.start()
        ReviewHosting.shared.update()
        ReviewPublish.shared.pullRegularly()
        DeliverClientPage.watch()
        PhotoClientShare.watch() // clients' picks onto the photos, whatever page is open
        DeliverHostWatch.shared.start()
        ShareRootNames.start() // which mounted shares are which NAS root, without its API key
        // Proxies still to fetch from the host Mac carry on in the background.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            ProxySync.shared.resume()
            SendSync.shared.resume()
            // Offloads cut short (a crash, a restart, a power cut) carry on.
            OffloadCenter.shared.resumeInterrupted()
        }
        #endif
        if ScreenshotMode.scene == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { CookieBrowser.warnIfBlocked() }
        }
        #if STUDIO
        manager.onFinished = { [weak self] item in
            self?.ai.downloadFinished(item)
            if let file = item.fileURL { VisualIndexer.shared.downloaded(file) }
        }
        VisualIndexer.shared.manager = manager
        #endif
        UNUserNotificationCenter.current().delegate = self
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        Self.shared = self
        shortcut.update(enabled: UserDefaults.standard.bool(forKey: Prefs.globalShortcut))

        updater.onStatusChange = { [weak self] in self?.toolsChanged() }
        toolsUpdater.onStatusChange = { [weak self] in self?.toolsChanged() }
        updater.startAutomaticChecks()
        toolsUpdater.startAutomaticChecks()
        appUpdater.startAutomaticChecks()
        #if STUDIO
        // RED clip folders as one item, when chosen (again for a moved or updated Pluck).
        if RedClipFolders.isOn { RedClipFolders.apply(true) }
        #endif

        if Self.startsHidden { NSApp.setActivationPolicy(.accessory) }
        // After the main window, so the notes open on top of it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            // Updating from before there were two editions: choose one first, then What's New.
            EditionChoice.showIfNeeded(updater: self.appUpdater) { WhatsNew.showIfNeeded() }
        }

        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateActivationPolicy(closing: nil) }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self?.updateActivationPolicy(closing: window) }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            #if STUDIO
            // A clip opened from Finder (Open With, Pluck as a raw clip's app) or dropped on the
            // Dock icon, or a folder of footage dropped there: the Player.
            if url.isFileURL, RawFormats.playable(url) {
                RawFormats.show(url)
                continue
            }
            #endif
            URLScheme.handle(url, manager: manager)
        }
    }

    /// Whether quitting asks first: something is running, and it isn't an update restarting Pluck or a test.
    static func asksBeforeQuitting(work: [String: String], updating: Bool, testing: Bool) -> Bool { !work.isEmpty && !updating && !testing }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Self.asksBeforeQuitting(work: Self.allWork, updating: appUpdater.step == .relaunching, testing: ScreenshotMode.scene != nil) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = String(localized: "Quit Pluck?")
        alert.informativeText = Self.allWork.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        #if STUDIO
        Task {
            await LiveRecorderView.shared.finishNow()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
        #else
        return .terminateNow
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager.shutDown()
        #if STUDIO
        // (An update restarting Pluck doesn't ask: the recording is still closed cleanly.)
        LiveRecorderView.shared.stop()
        // AI jobs' ffmpeg would otherwise go on running after Pluck has quit.
        ai.stopAll()
        // Photo edits made in the last second (saves wait a moment) are written before Pluck goes.
        PhotoSaving.saveAllNow()
        DeliverStore.flushComments()
        // Streamed shares' drives unmounted before their server goes with Pluck (no dead mounts left).
        RemoteNetwork.shared.unmountAllNow()
        #endif
        // An update made ready for now: swapped in once Pluck has quit.
        appUpdater.installPendingOnQuit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // (A live recording goes on without a window.)
        !showsMenuBarIcon && Self.allWork.isEmpty
    }

    /// Relaunching Pluck from Finder, Spotlight or the Dock while it's running brings the window back.
    /// A Dock click always brings the main window to the front: also when another of Pluck's windows is showing (Scopes, the
    /// Library, Settings: macOS then says windows are visible and nothing happened) or the main window is in the Dock.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let main = Self.mainWindow {
            if main.isMiniaturized { main.deminiaturize(nil) }
            if main.isVisible || main.isMiniaturized {
                main.makeKeyAndOrderFront(nil)
                NSApp.activate()
                return false
            }
        }
        Self.showMainWindow()
        return false
    }

    /// The main window (SwiftUI's Window "main"), when it has been made this launch.
    static var mainWindow: NSWindow? {
        NSApp.windows.first { window in
            guard let id = window.identifier?.rawValue else { return false }
            return id == "main" || id.hasPrefix("main-")
        }
    }

    /// Brings the main window back, also when it never appeared this launch (started in the menu
    /// bar), so no view has set `openMainWindow` yet.
    static func showMainWindow() {
        if let open = openMainWindow { NSApp.activate(); return open() }
        // SwiftUI lists the main window in the Window menu; that item opens it without a view.
        guard let item = NSApp.windowsMenu?.items.first(where: { $0.title == "Pluck" }), let action = item.action else { return }
        NSApp.activate()
        NSApp.sendAction(action, to: item.target, from: item)
    }

    /// The global shortcut: the clipboard's links start downloading without switching apps.
    private func downloadClipboardLink() {
        let links = Links.extract(from: NSPasteboard.general)
        guard !links.isEmpty else {
            NSSound.beep()
            return
        }
        manager.add(links, fromOtherDevice: false)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let info = response.notification.request.content.userInfo
        let files = info[Notifications.filesKey] as? [String] ?? []
        // (Review notifications carry the asset, version and comment they’re about; "deliverFound" = DeliverWatch.foundKey.)
        var passed: [String: Any] = [Notifications.filesKey: files]
        for key in ["reviewAsset", "reviewVersion", "reviewComment", "deliverFound"] { passed[key] = info[key] as? String }
        let userInfo = passed
        await MainActor.run { Notifications.handle(action: action, userInfo: userInfo) }
    }

    /// A Dock icon only while a real window (main or Settings) is open.
    private func updateActivationPolicy(closing: NSWindow?) {
        let hasWindow = NSApp.windows.contains { window in
            window !== closing && window.isVisible && window.styleMask.contains(.titled) && !(window is NSPanel)
        }
        if hasWindow {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
                NSApp.activate()
            }
        } else if showsMenuBarIcon, NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// Lets queued downloads start once first-run setup of yt-dlp, ffmpeg and Deno has finished.
    private func toolsChanged() {
        manager.toolsInstalling = updater.isBusy || toolsUpdater.isBusy
        manager.refreshVersion()
        manager.pump()
    }
}

/// "Open at login", backed by the system's Login Items list.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
