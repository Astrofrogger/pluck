import AppKit
import Foundation
import Network
import Observation
import UniformTypeIdentifiers
import UserNotifications

enum Prefs {
    static let downloadPath = "downloadPath"
    static let kind = "kind"
    static let resolution = "resolution"
    static let codec = "codec"
    static let container = "container"
    static let prefer60fps = "prefer60fps"
    static let audioFormat = "audioFormat"
    static let audioBitrate = "audioBitrate"
    static let maxConcurrent = "maxConcurrent"
    static let embedMetadata = "embedMetadata"
    static let embedThumbnail = "embedThumbnail"
    static let embedSubtitles = "embedSubtitles"
    static let removeSponsors = "removeSponsors"
    static let cookiesBrowser = "cookiesBrowser"
    static let notify = "notify"
    static let ytdlpPath = "ytdlpPath"
    static let autoUpdate = "autoUpdate"
    static let nightly = "nightly"
    static let askLocation = "askLocation"
    static let appAutoUpdate = "appAutoUpdate"
    static let showMenuBarIcon = "showMenuBarIcon"
    static let globalShortcut = "globalShortcut"
    static let fileNaming = "fileNaming"
    static let customFileName = "customFileName"
    static let playlistFolders = "playlistFolders"
    static let lyrics = "lyrics"
    static let searchKind = "searchKind"
    static let startInMenuBar = "startInMenuBar"
    static let splitChapters = "splitChapters"
    static let musicImport = "musicImport"
    static let musicImportTypes = "musicImportTypes"
    static let musicImportAll = "musicImportAll"
    static let aiAutoTranscribe = "aiAutoTranscribe"
    static let visionModelEnabled = "visionModelEnabled"
    static let visionModel = "visionModel"
    /// The Photo page's favourite film stock (its id): Film turned on for a photo without film settings starts on it.
    static let favouriteFilm = "favouriteFilm"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            downloadPath: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].path,
            kind: MediaKind.video.rawValue,
            resolution: Resolution.best.rawValue,
            codec: VideoCodec.compatible.rawValue,
            container: VideoContainer.mp4.rawValue,
            prefer60fps: false,
            audioFormat: AudioFormat.m4a.rawValue,
            audioBitrate: AudioBitrate.best.rawValue,
            maxConcurrent: 3,
            embedMetadata: true,
            embedThumbnail: true,
            embedSubtitles: false,
            removeSponsors: false,
            cookiesBrowser: "none",
            notify: true,
            ytdlpPath: "",
            autoUpdate: true,
            nightly: false,
            askLocation: false,
            appAutoUpdate: true,
            showMenuBarIcon: true,
            globalShortcut: true,
            fileNaming: FileNaming.automatic.rawValue,
            customFileName: "{artist} - {title}",
            playlistFolders: true,
            lyrics: true,
            startInMenuBar: false,
            splitChapters: false,
            musicImport: false,
            musicImportTypes: MusicLibrary.defaultTypes,
            musicImportAll: true,
            aiAutoTranscribe: false,
        ])
    }
}

@MainActor
@Observable
final class DownloadManager {
    var items: [DownloadItem] = []
    /// Called when a download or conversion has finished successfully (local AI listens).
    @ObservationIgnored var onFinished: ((DownloadItem) -> Void)?
    var ytdlpVersion: String?
    /// A link handed over by a pluck:// URL, waiting in the link field for the user to confirm.
    var pendingLink: String?

    /// True while Pluck is downloading or updating its own yt-dlp/ffmpeg.
    var toolsInstalling = false

    /// Results since the queue was last empty, for one summary notification per batch.
    private var batchFinished: [String] = []
    private var batchFiles: [URL] = []
    private var batchFailed = 0

    private let defaults = UserDefaults.standard

    /// False while the Mac has no internet connection; retries wait for it to come back.
    private(set) var isOnline = true
    @ObservationIgnored private let pathMonitor = NWPathMonitor()

    init() {
        Prefs.registerDefaults()
        if Bundle.main.bundleIdentifier != nil {
            Notifications.registerActions()
        }
        refreshVersion()
        items = History.load()
        // Everything already finished goes into the library too (it starts empty after updating).
        LibraryStore.shared.record(items)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.isOnline != online else { return }
                self.isOnline = online
                self.updateRetryMessages()
                if online { self.pump() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Pluck.network"))
    }

    /// Saves finished, failed and cancelled downloads so the list survives a restart.
    /// Unfinished downloads are kept too (they come back paused), so a crash doesn't lose the queue.
    func saveHistory() {
        History.save(items)
    }

    @ObservationIgnored private var historySaveQueued = false
    /// Saves a moment later, once for a burst of changes (new items join the queue through pump).
    private func saveHistorySoon() {
        guard !historySaveQueued else { return }
        historySaveQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.historySaveQueued = false
            self?.saveHistory()
        }
    }

    /// Ends a running yt-dlp or ffmpeg with its own child processes (yt-dlp's ffmpeg otherwise
    /// carries on after yt-dlp has gone).
    nonisolated static func terminateWithChildren(_ process: Process?) {
        guard let process, process.isRunning else { return }
        var children = [pid_t](repeating: 0, count: 64)
        _ = proc_listchildpids(process.processIdentifier, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        for child in children where child > 0 { kill(child, SIGTERM) }
        process.terminate()
    }

    /// A cancelled download's own partial files: what yt-dlp was writing for it, nothing else. A picture or sound
    /// already in ("Title.f137.mp4") and the two being put together ("Title.temp.mp4") are partial too.
    private func removePartialFiles(of item: DownloadItem) {
        let fm = FileManager.default
        for target in item.downloadTargets {
            var leftovers = [target + ".part", target + ".ytdl"]
            if target != item.fileURL?.path, let format = target.range(of: #"\.f[\w-]+\.\w+$"#, options: .regularExpression) {
                leftovers += [target, target[..<format.lowerBound] + ".temp." + item.options.container.rawValue]
            }
            for leftover in leftovers { try? fm.removeItem(atPath: leftover) }
            let folder = (target as NSString).deletingLastPathComponent
            let fragments = (target as NSString).lastPathComponent + ".part-Frag"
            for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix(fragments) {
                try? fm.removeItem(atPath: (folder as NSString).appendingPathComponent(name))
            }
        }
        item.downloadTargets = []
    }


    var activeCount: Int { items.filter(\.isActive).count }
    var hasFinished: Bool { items.contains(where: \.isDone) }

    // MARK: - Locating yt-dlp

    nonisolated static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]

    var executableURL: URL? {
        let custom = defaults.string(forKey: Prefs.ytdlpPath) ?? ""
        if !custom.isEmpty, FileManager.default.isExecutableFile(atPath: custom) {
            return URL(fileURLWithPath: custom)
        }
        if defaults.bool(forKey: Prefs.autoUpdate), Updater.isInstalled {
            return Updater.binaryURL
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in Self.searchPaths + ["\(home)/.local/bin"] {
            let path = "\(dir)/yt-dlp"
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// yt-dlp needs ffmpeg to merge video and audio and to convert audio.
    var ffmpegMissing: Bool {
        !toolDirectories.contains { FileManager.default.isExecutableFile(atPath: "\($0)/ffmpeg") }
    }

    /// Pluck's own tools come first when auto-update is on, then the usual install locations.
    private var toolDirectories: [String] {
        (defaults.bool(forKey: Prefs.autoUpdate) ? [Updater.directory.path] : []) + Self.searchPaths
    }

    /// Apps launched from Finder get a minimal PATH, so add the usual places ffmpeg lives.
    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let existing = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (toolDirectories + [existing]).joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"
        // Pluck's static ffmpeg doesn't use the macOS keychain for HTTPS certificates; without a
        // bundle it can't fetch anything itself (clips, some streams). Use the system's.
        if env["SSL_CERT_FILE"] == nil, FileManager.default.fileExists(atPath: "/etc/ssl/cert.pem") {
            env["SSL_CERT_FILE"] = "/etc/ssl/cert.pem"
        }
        return env
    }

    func refreshVersion() {
        Task {
            let data = await capture(["--version"])
            let version = data.map { String(decoding: $0, as: UTF8.self) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            ytdlpVersion = (version?.isEmpty ?? true) ? nil : version
        }
    }

    /// Runs yt-dlp to completion and returns stdout, or nil if it couldn't run or failed.
    private func capture(_ arguments: [String]) async -> Data? {
        guard let exe = executableURL else { return nil }
        let env = environment
        return await Task.detached {
            let p = Process()
            p.executableURL = exe
            p.arguments = arguments
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? data : nil
        }.value
    }

    /// Like `capture`, with the last "ERROR:" line kept, and stopped after `timeout` seconds.
    private func captureReporting(_ arguments: [String], timeout: Double) async -> (data: Data?, error: String?) {
        guard let exe = executableURL else { return (nil, nil) }
        let env = environment
        return await Task.detached {
            let p = Process()
            p.executableURL = exe
            p.arguments = arguments
            p.environment = env
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            guard (try? p.run()) != nil else { return (nil, nil) }
            let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
            var errText = Data()
            let reader = Thread { errText = err.fileHandleForReading.readDataToEndOfFile() }
            reader.start()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            stop.cancel()
            while !reader.isFinished { usleep(1000) }
            let error = String(decoding: errText, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("ERROR:") }.map(String.init)
                ?? (p.terminationReason == .uncaughtSignal ? "ERROR: timed out" : nil)
            return (p.terminationStatus == 0 ? data : nil, error)
        }.value
    }

    /// A flat listing of a channel, playlist or feed: the newest `limit` entries, nothing downloaded.
    func listing(_ url: String, limit: Int) async -> Data? {
        await capture(["--flat-playlist", "--dump-single-json", "--no-warnings", "--yes-playlist",
                       "--playlist-end", "\(limit)"] + cookieArguments() + ["--", url])
    }

    /// Queues one upload a subscription found, with the title its listing gave (podcast feeds).
    func addListed(_ url: String, title: String?, show: String?, options: DownloadOptions, folder: String) {
        let item = DownloadItem(url: url, options: options, folder: folder)
        if let title {
            item.title = title
            item.listedTitle = title
            item.listedShow = show
        }
        items.insert(item, at: 0)
        pump()
    }

    /// In the download list already: waiting, downloading, or done with the file still there.
    func isQueuedOrDownloaded(_ url: String, isAudio: Bool) -> Bool {
        let key = Links.identity(url)
        return items.contains { item in
            item.clip == nil && item.options.isAudio == isAudio && Links.identity(item.url) == key
                && (item.existingFile != nil || item.isActive || item.state == .queued || item.state == .paused)
        }
    }

    /// A video's chapters, for clipping one (empty when it has none or can't be read).
    @ObservationIgnored private var chapterCache: [String: [VideoChapter]] = [:]

    func chapters(of url: String) async -> [VideoChapter] {
        if let cached = chapterCache[url] { return cached }
        let args = ["--dump-single-json", "--skip-download", "--no-playlist", "--no-warnings"] + cookieArguments() + ["--", url]
        guard let data = await capture(args),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let raw = json["chapters"] as? [[String: Any]] ?? []
        let duration = json["duration"] as? Double
        let found = raw.enumerated().compactMap { index, chapter -> VideoChapter? in
            guard let start = chapter["start_time"] as? Double else { return nil }
            var end = chapter["end_time"] as? Double
            if let e = end, let duration, e >= duration - 0.5 { end = nil }
            let title = (chapter["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Chapter \(index + 1)")
            return VideoChapter(id: index, title: title, start: start, end: end)
        }
        chapterCache[url] = found
        return found
    }

    // MARK: - Queue

    /// Adds downloads for one or more links. When "Ask where to save" is on, asks once for the batch.
    /// `fromOtherDevice`: links sent over Library sharing (the caller checks they're public sites). No default: every
    /// caller says where its links come from, so a new one can't get the browser cookies by forgetting it.
    func add(_ urls: [String], options: DownloadOptions = .current, folder override: String? = nil, clip: ClipRange? = nil,
             fromOtherDevice: Bool) {
        guard !urls.isEmpty, let folder = override ?? destinationFolder(count: urls.count) else { return }
        for url in urls {
            // (A video in a playlist, sent from another device: that video. Nobody may be here to choose.)
            if Playlists.looksLikePlaylist(url), !(fromOtherDevice && Playlists.focusedVideoID(in: url) != nil) {
                presentPicker(for: url, options: options, folder: folder, fromOtherDevice: fromOtherDevice)
                continue
            }
            // The same link in the same format, still on its way: once is enough (a paused one carries on).
            var wanted = options
            if MusicLinks.isMusicLink(url) { wanted.kind = .audio }
            let key = Links.identity(url)
            if let same = items.first(where: { ($0.isActive || $0.state == .paused) && $0.conversion == nil && $0.clip == clip
                && $0.options == wanted && $0.folder == folder && Links.identity($0.url) == key }) {
                resume(same)
            } else if !fromOtherDevice,
                      let existing = alreadyDownloaded(url, isAudio: options.isAudio || MusicLinks.isMusicLink(url), clip: clip) {
                duplicates.append(DuplicatePrompt(existing: existing, url: url, options: options, folder: folder, clip: clip,
                                                  fromOtherDevice: fromOtherDevice))
                AppDelegate.showMainWindow()
            } else if MusicLinks.isMusicLink(url) {
                addSpotify(url, options: options, folder: folder, clip: clip, fromOtherDevice: fromOtherDevice)
            } else {
                let item = DownloadItem(url: url, options: options, folder: folder)
                item.clip = clip
                item.fromOtherDevice = fromOtherDevice
                items.insert(item, at: 0)
            }
        }
        pump()
    }

    func add(_ url: String, options: DownloadOptions = .current, folder: String? = nil, clip: ClipRange? = nil) {
        add([url], options: options, folder: folder, clip: clip, fromOtherDevice: false)
    }

    /// The Downloads setting, or a folder the user picks when "Always ask where to save" is on.
    private func destinationFolder(count: Int) -> String? {
        let folder = defaults.string(forKey: Prefs.downloadPath) ?? NSHomeDirectory()
        return defaults.bool(forKey: Prefs.askLocation) ? askForFolder(starting: folder, count: count) : folder
    }

    /// File → Download Links from File…: every link in a text file.
    func chooseLinkFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.text]
        panel.allowsMultipleSelection = true
        panel.message = String(localized: "Choose a text file with links, one per line or mixed with other text.")
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        let links = panel.urls.flatMap(Links.extract(fromFile:))
        guard !links.isEmpty else { NSSound.beep(); return }
        add(links, fromOtherDevice: false)
        AppDelegate.showMainWindow()
    }

    // MARK: - Converting files on this Mac

    /// Files dropped on the window (or chosen in File → Convert Files…), waiting for the user to
    /// pick what to turn them into.
    var filesToConvert: [URL] = []
    /// Photos dropped or chosen, waiting for compression settings.
    var photosToCompress: [URL] = []
    /// Subtitle files (.srt, .vtt) dropped or chosen, waiting for a language to translate to.
    var subtitlesToTranslate: [URL] = []

    func chooseFilesToConvert() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audiovisualContent, .image] + Self.subtitleExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose videos, songs or photos to convert.")
        NSApp.activate()
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        openConverter(for: panel.urls)
        AppDelegate.showMainWindow()
    }

    /// Videos and songs open the convert sheet, photos the photo sheet and subtitle files the
    /// translate sheet (one after the other, when there are several kinds).
    func openConverter(for files: [URL]) {
        #if STUDIO
        // Pluck Studio has no convert window: a video or song opens in the Editor; several make a project.
        let editable = files.filter { Converting.isMedia($0) && EditorTarget.canOpen($0) }
        if editable.count > 1 {
            StudioNavigator.shared.newProject(with: editable)
        } else if let file = editable.first {
            StudioNavigator.shared.open(EditorTarget(path: file.path))
        }
        filesToConvert = files.filter { Converting.isMedia($0) && !EditorTarget.canOpen($0) }
        #else
        filesToConvert = files.filter(Converting.isMedia)
        #endif
        photosToCompress = files.filter(Photos.isPhoto)
        subtitlesToTranslate = files.filter(Self.isSubtitle)
    }

    /// Subtitle files, which Pluck Studio translates (basic Pluck leaves them alone).
    static func isSubtitle(_ file: URL) -> Bool {
        #if STUDIO
        SubtitleFiles.isSubtitle(file)
        #else
        false
        #endif
    }

    private static var subtitleExtensions: [String] {
        #if STUDIO
        Array(SubtitleFiles.extensions)
        #else
        []
        #endif
    }

    /// Videos and songs from this Mac, listed so local AI can work on them in place (the
    /// files themselves aren't copied). A file that's already listed is reused.
    @discardableResult
    func addLocalFiles(_ files: [URL]) -> [DownloadItem] {
        let added = files.map { file -> DownloadItem in
            if let existing = items.first(where: { $0.fileURL?.path == file.path && $0.state == .finished }) {
                return existing
            }
            var options = DownloadOptions()
            if !Converting.isVideo(file) { options.kind = .audio }
            let item = DownloadItem(url: file.absoluteString, options: options, folder: file.deletingLastPathComponent().path)
            item.title = file.deletingPathExtension().lastPathComponent
            item.state = .finished
            item.progress = 1
            item.fileURL = file
            item.fileSize = Self.size(of: file)
            item.finishedAt = .now
            item.splitChapters = false
            items.insert(item, at: 0)
            Task {
                item.thumbnail = await Converting.thumbnail(for: file)
                if let ffprobe = tool("ffprobe"), let info = await Converting.probe(file, ffprobe: ffprobe) {
                    item.duration = info.duration
                }
                saveHistory()
            }
            return item
        }
        saveHistory()
        return added
    }

    func compressPhotos(_ files: [URL], settings: Photos.Settings) {
        guard !files.isEmpty, let folder = destinationFolder(count: files.count) else { return }
        for file in files {
            let item = DownloadItem(url: file.absoluteString, options: DownloadOptions(), folder: folder)
            item.title = file.deletingPathExtension().lastPathComponent
            item.conversion = Conversion(source: file.path, preset: .photo, percent: Int((settings.quality * 100).rounded()),
                                         resolution: settings.maxPixel, photoFormat: settings.format,
                                         removeDetails: settings.removeDetails)
            item.splitChapters = false
            items.insert(item, at: 0)
            Task { item.thumbnail = await Converting.thumbnail(for: file) }
        }
        pump()
    }

    private func runPhoto(_ item: DownloadItem, _ conversion: Conversion) {
        let source = URL(fileURLWithPath: conversion.source)
        let settings = Photos.Settings(format: conversion.photoFormat ?? .jpeg,
                                       quality: Double(conversion.percent ?? 75) / 100,
                                       maxPixel: conversion.resolution,
                                       removeDetails: conversion.removeDetails ?? false)
        let output = Converting.reserveOutputURL(folder: item.folder,
                                          name: source.deletingPathExtension().lastPathComponent + String(localized: " (compressed)"),
                                          fileExtension: settings.format.fileExtension)
        item.phase = String(localized: "Compressing photo…")
        let run = item.run
        Task {
            let problem = await Task.detached { () -> String? in
                guard let data = Photos.compress(source, settings) else { return Converting.Failure.unreadable.localizedDescription }
                do { try data.write(to: output) } catch { return error.localizedDescription }
                return nil
            }.value
            guard item.run == run, item.state == .starting else {
                try? FileManager.default.removeItem(at: output)
                return
            }
            if let problem {
                try? FileManager.default.removeItem(at: output)
                item.errorMessage = problem
            } else {
                item.fileURL = output
            }
            finish(item, run: run, status: problem == nil ? 0 : 1)
        }
    }

    func convert(_ files: [URL], preset: Conversion.Preset, percent: Int? = nil, resolution: Int? = nil,
                 clip: ClipRange? = nil, gifWidth: Int? = nil) {
        guard !files.isEmpty, let folder = destinationFolder(count: files.count) else { return }
        let format = DownloadOptions.current
        for file in files {
            var options = DownloadOptions()
            if preset == .audio {
                options.kind = .audio
                options.audioFormat = format.audioFormat
                options.audioBitrate = format.audioBitrate
            }
            let item = DownloadItem(url: file.absoluteString, options: options, folder: folder)
            item.title = file.deletingPathExtension().lastPathComponent
            item.conversion = Conversion(source: file.path, preset: preset, percent: percent, resolution: resolution,
                                         clip: clip, gifWidth: gifWidth)
            item.clip = clip
            item.splitChapters = false
            items.insert(item, at: 0)
            Task { item.thumbnail = await Converting.thumbnail(for: file) }
        }
        pump()
    }

    /// Length, codecs and size of a file, for the size estimate in the convert sheet.
    func mediaInfo(for file: URL) async -> Converting.MediaInfo? {
        guard let ffprobe = tool("ffprobe") else { return nil }
        return await Converting.probe(file, ffprobe: ffprobe)
    }

    func tool(_ name: String) -> String? {
        toolDirectories.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func runConversion(_ item: DownloadItem, _ conversion: Conversion) {
        let source = URL(fileURLWithPath: conversion.source)
        guard FileManager.default.fileExists(atPath: source.path) else {
            fail(item, Converting.Failure.sourceMissing.localizedDescription)
            return
        }
        guard let ffmpeg = tool("ffmpeg"), let ffprobe = tool("ffprobe") else {
            fail(item, Converting.Failure.noFFmpeg.localizedDescription)
            return
        }
        item.phase = String(localized: "Reading file…")
        Task {
            let info = await Converting.probe(source, ffprobe: ffprobe)
            guard item.state == .starting else { return }
            guard var info else { fail(item, Converting.Failure.unreadable.localizedDescription); return }
            item.duration = info.duration
            // A part of the file: plan (and size estimates) for that part only.
            var sourceSize = Self.size(of: source) ?? 0
            var cut: [String] = []
            var limit: [String] = []
            if let clip = conversion.clip {
                let full = info.duration ?? 0
                let end = full > 0 ? min(clip.end ?? full, full) : clip.end
                cut = ["-ss", String(clip.start)]
                if let end {
                    let length = max(end - clip.start, 0.1)
                    limit = ["-t", String(length)]
                    if full > 0 { sourceSize = Int64(Double(sourceSize) * length / full) }
                    info.duration = length
                }
            }
            item.sourceAudio = Self.describeAudio(codec: info.audioCodec, bitrate: info.audioBitrate.map { $0 / 1000 })
            let plan: Converting.Plan
            // Two-pass encodes keep their analysis here; removed when the conversion ends.
            let passLog = FileManager.default.temporaryDirectory
                .appendingPathComponent("pluck-pass-\(UUID().uuidString)").path
            do {
                plan = try Converting.plan(conversion, options: item.options, info: info,
                                           sourceExtension: source.pathExtension.lowercased(),
                                           sourceSize: sourceSize, passLog: passLog)
            } catch {
                fail(item, error.localizedDescription)
                return
            }
            let output = Converting.reserveOutputURL(folder: item.folder,
                                              name: source.deletingPathExtension().lastPathComponent + plan.suffix,
                                              fileExtension: plan.fileExtension)
            let input = ["-hide_banner", "-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-nostats"]
                + cut + ["-i", source.path] + limit
            var passes = [input + plan.arguments + [output.path]]
            if let first = plan.firstPass { passes.insert(input + first + ["/dev/null"], at: 0) }
            let run = item.run
            Task {
                let status = await runFFmpeg(item, ffmpeg: ffmpeg, passes: passes, duration: info.duration)
                for suffix in ["-0.log", "-0.log.mbtree", "-0.log.temp", "-0.log.mbtree.temp"] {
                    try? FileManager.default.removeItem(atPath: passLog + suffix)
                }
                if status == 0, item.run == run {
                    item.fileURL = output
                } else {
                    try? FileManager.default.removeItem(at: output)
                }
                finish(item, run: run, status: status)
            }
        }
    }

    /// Runs ffmpeg once per pass, with one progress bar across all of them. Returns the exit
    /// status of the last pass that ran.
    private func runFFmpeg(_ item: DownloadItem, ffmpeg: String, passes: [[String]], duration: Double?) async -> Int32 {
        let started = Date(), run = item.run
        var status: Int32 = 0
        for (index, arguments) in passes.enumerated() {
            guard item.run == run, item.state == .starting || item.state == .downloading else { return 15 }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = arguments
            process.environment = environment
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            item.process = process
            do {
                try process.run()
            } catch {
                item.errorMessage = error.localizedDescription
                return 1
            }
            item.phase = nil
            let errors = Task.detached {
                var last: String?
                for await line in PipeLines.stream(err.fileHandleForReading) where !line.isEmpty { last = line }
                return last
            }
            let count = Double(passes.count)
            for await line in PipeLines.stream(out.fileHandleForReading) where line.hasPrefix("out_time_us=") {
                guard let micro = Double(line.dropFirst("out_time_us=".count)), let duration, duration > 0,
                      item.run == run, item.state == .starting || item.state == .downloading else { continue }
                let progress = (Double(index) + min(max(micro / 1_000_000 / duration, 0), 1)) / count
                item.state = .downloading
                item.progress = progress
                let elapsed = Date().timeIntervalSince(started)
                item.eta = progress > 0.02 ? elapsed / progress - elapsed : nil
            }
            await Task.detached { process.waitUntilExit() }.value
            status = process.terminationStatus
            if status != 0 {
                if let last = await errors.value, item.run == run { item.errorMessage = last }
                return status
            }
        }
        return status
    }

    private func askForFolder(starting path: String, count: Int) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: path)
        panel.prompt = String(localized: "Download Here")
        panel.message = count == 1 ? String(localized: "Choose where to save this download.") : String(localized: "Choose where to save these \(count) downloads.")
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    // MARK: - Search

    /// The search shown in the main window, if any.
    var search: SearchSession?

    /// Searches YouTube or YouTube Music for text typed into a link field.
    func startSearch(_ query: String, kind: SearchSession.Kind? = nil) {
        // Opens on the tab used last, so music searches go straight to Music.
        let remembered = SearchSession.Kind(rawValue: defaults.string(forKey: Prefs.searchKind) ?? "") ?? .videos
        let chosen = kind ?? remembered
        defaults.set(chosen.rawValue, forKey: Prefs.searchKind)
        let session = SearchSession(query: query, kind: chosen)
        search = session
        AppDelegate.showMainWindow()
        Task { await run(session) }
    }

    /// Switches between Videos and Music for the current query.
    func changeSearchKind(_ kind: SearchSession.Kind) {
        guard let current = search, current.kind != kind else { return }
        startSearch(current.query, kind: kind)
    }

    private func run(_ session: SearchSession) async {
        // With the cookies a download uses: YouTube's bot check hits searches too.
        let (found, error) = await captureReporting(cookieArguments() + Searching.arguments(query: session.query, kind: session.kind), timeout: 60)
        guard let data = found else {
            guard search?.id == session.id else { return }
            if let error {
                let said = Self.explain(error, folder: "", drive: "")
                if !said.network { session.problem = said.message }
                repair(said.repair)
            }
            session.phase = .failed
            return
        }
        guard search?.id == session.id else { return }
        session.results = Searching.parse(data)
        session.phase = .ready
        // Music results show straight away; artist names fill in as they arrive.
        if session.kind == .music {
            let withArtists = await Searching.addArtists(to: session.results)
            if search?.id == session.id { session.results = withArtists }
        }
    }

    /// Downloads a result. Music results are saved as audio in the user's audio format.
    func download(_ result: SearchResult, from session: SearchSession) {
        var options = DownloadOptions.current
        if session.kind == .music { options.kind = .audio }
        guard let folder = destinationFolder(count: 1) else { return }
        let item = DownloadItem(url: result.url, options: options, folder: folder)
        item.title = result.title
        item.uploader = result.subtitle
        item.duration = result.duration
        item.thumbnail = result.thumbnail
        items.insert(item, at: 0)
        session.added.insert(result.id)
        pump()
    }

    // MARK: - Already downloaded

    /// A link that's already been downloaded, waiting for the user to choose what to do.
    struct DuplicatePrompt: Identifiable {
        let id = UUID()
        let existing: DownloadItem
        let url: String
        let options: DownloadOptions
        let folder: String
        let clip: ClipRange?
        let fromOtherDevice: Bool
    }

    var duplicates: [DuplicatePrompt] = []

    /// A finished download of the same video or track (same kind: audio or video), whose file
    /// is still where Pluck saved it. Clips never count as duplicates.
    func alreadyDownloaded(_ url: String, isAudio: Bool, clip: ClipRange? = nil) -> DownloadItem? {
        guard clip == nil else { return nil }
        let key = Links.identity(url)
        return items.first { item in
            item.clip == nil && item.options.isAudio == isAudio && item.existingFile != nil
                && Links.identity(item.url) == key
        }
    }

    /// Everything `alreadyDownloaded` would find, looked up once for a whole playlist.
    private func downloadedIdentities(isAudio: Bool) -> Set<String> {
        Set(items.filter { $0.clip == nil && $0.options.isAudio == isAudio && $0.existingFile != nil }.map { Links.identity($0.url) })
    }

    enum DuplicateChoice { case showInFinder, downloadAgain, cancel }

    func resolve(_ prompt: DuplicatePrompt, with choice: DuplicateChoice) {
        duplicates.removeAll { $0.id == prompt.id }
        switch choice {
        case .showInFinder:
            if let file = prompt.existing.existingFile { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        case .downloadAgain:
            if MusicLinks.isMusicLink(prompt.url) {
                addSpotify(prompt.url, options: prompt.options, folder: prompt.folder, clip: prompt.clip, fromOtherDevice: prompt.fromOtherDevice)
            } else {
                let item = DownloadItem(url: prompt.url, options: prompt.options, folder: prompt.folder)
                item.wantsNewFile = true
                item.clip = prompt.clip
                item.fromOtherDevice = prompt.fromOtherDevice
                items.insert(item, at: 0)
            }
            pump()
        case .cancel:
            break
        }
    }

    // MARK: - Playlist picker

    /// Playlist links waiting for the user to choose videos; the first one is shown.
    var picks: [PlaylistPick] = []

    private func presentPicker(for url: String, options: DownloadOptions, folder: String, fromOtherDevice: Bool) {
        let pick = PlaylistPick(sourceURL: url, folder: folder, options: options)
        pick.fromOtherDevice = fromOtherDevice
        picks.append(pick)
        AppDelegate.showMainWindow()
        Task { await load(pick) }
    }

    private func load(_ pick: PlaylistPick) async {
        if let link = MusicLinks.parse(pick.sourceURL) {
            do {
                let collection = try await MusicLinks.fetch(link)
                pick.title = collection.name
                pick.owner = link.service == .spotify ? String(localized: "Spotify \(link.kind.rawValue)")
                                                      : String(localized: "Apple Music \(link.kind.rawValue)")
                if link.kind == .album, let artist = collection.tracks.first?.artists.first {
                    pick.folderPath = Folders.sanitize(artist) + "/" + Folders.sanitize(collection.name)
                } else {
                    pick.folderPath = Folders.sanitize(collection.name)
                }
                if collection.isCutOff {
                    pick.note = link.kind == .album
                        ? String(localized: "Spotify shows only the first \(collection.tracks.count) songs of this album.")
                        : String(localized: "Spotify shows only the first \(collection.tracks.count) songs of this playlist.")
                }
                // (A song twice in a playlist is listed once: same id, same file.)
                var seen = Set<String>()
                pick.entries = collection.tracks.filter { seen.insert($0.id).inserted }.map { track in
                    PlaylistEntry(id: track.id, url: track.url, title: track.title,
                                  subtitle: track.artists.joined(separator: ", "),
                                  duration: track.duration, thumbnail: track.cover, spotify: track)
                }
            } catch {
                pick.phase = .failed(error.localizedDescription)
                return
            }
        } else {
            let args = ["--flat-playlist", "--dump-single-json", "--no-warnings", "--yes-playlist",
                        "--playlist-end", "\(Playlists.limit)"] + (pick.fromOtherDevice ? [] : cookieArguments())
                + ["--", Subscriptions.listingURL(pick.sourceURL)]
            guard let data = await capture(args), let playlist = Playlists.parse(data) else {
                // Not a playlist after all, or unreadable: download the link as a single video.
                cancelPick(pick)
                let item = DownloadItem(url: pick.sourceURL, options: pick.options, folder: pick.folder)
                item.fromOtherDevice = pick.fromOtherDevice
                items.insert(item, at: 0)
                pump()
                return
            }
            pick.title = Subscriptions.cleanTitle(playlist.title ?? String(localized: "Playlist"))
            pick.folderPath = Folders.sanitize(pick.title)
            pick.owner = playlist.owner
            pick.entries = playlist.entries
            pick.hiddenCount = playlist.hidden
        }

        // Mark what's already downloaded; those aren't selected to begin with.
        let isAudio = pick.options.isAudio || pick.entries.first?.spotify != nil
        let had = downloadedIdentities(isAudio: isAudio)
        pick.downloaded = Set(pick.entries.filter { had.contains(Links.identity($0.url)) }.map(\.id))

        // A video link inside a playlist starts with just that video; a playlist link with everything new.
        if let focus = Playlists.focusedVideoID(in: pick.sourceURL), pick.entries.contains(where: { $0.id == focus }) {
            pick.selected = [focus]
        } else if pick.isFollowable {
            // A whole channel or podcast is rarely wanted at once: start with nothing, subscribed.
            pick.selected = []
            pick.subscribe = !pick.alreadySubscribed
        } else {
            pick.selected = Set(pick.entries.map(\.id)).subtracting(pick.downloaded)
            if pick.selected.isEmpty { pick.selectAll() }
        }
        pick.phase = pick.entries.isEmpty ? .failed(String(localized: "This playlist has no videos Pluck can download.")) : .ready
    }

    func cancelPick(_ pick: PlaylistPick) {
        picks.removeAll { $0.id == pick.id }
    }

    /// Queues the chosen entries, in playlist order.
    func confirm(_ pick: PlaylistPick) {
        // Uses the format picked in the sheet (stored like the main window's choice).
        var options = DownloadOptions.current
        let spotifyItems = pick.selectedEntries.contains { $0.spotify != nil }
        if spotifyItems { options.kind = .audio }
        if Subscriptions.isFeed(pick.sourceURL) { options = .podcast }
        // Two or more items from an album or playlist go into their own folder.
        var folder = pick.folder
        if pick.selected.count > 1, defaults.bool(forKey: Prefs.playlistFolders), let sub = pick.folderPath {
            folder = (pick.folder as NSString).appendingPathComponent(sub)
        }
        // A playlist sent from another device can't list links into this Mac's network either.
        let entries = pick.selectedEntries.filter { !pick.fromOtherDevice || URL(string: $0.url).map(LibraryServer.isPublicWeb) == true }
        let newItems = entries.map { entry -> DownloadItem in
            let item: DownloadItem
            if let track = entry.spotify {
                item = DownloadItem(spotify: track, options: options, folder: folder)
            } else {
                item = DownloadItem(url: entry.url, options: options, folder: folder)
                item.title = entry.title
                if Subscriptions.isFeed(pick.sourceURL) {
                    item.listedTitle = entry.title
                    item.listedShow = pick.title
                }
                item.uploader = entry.subtitle
                item.duration = entry.duration
                item.thumbnail = entry.thumbnail
            }
            item.fromOtherDevice = pick.fromOtherDevice
            return item
        }
        // Newest first in the list, so the playlist's first video ends up at the top of the batch.
        items.insert(contentsOf: newItems, at: 0)
        if pick.subscribe {
            var subscriptionFolder = pick.folder
            if defaults.bool(forKey: Prefs.playlistFolders), let sub = pick.folderPath {
                subscriptionFolder = (pick.folder as NSString).appendingPathComponent(sub)
            }
            Subscriptions.shared.subscribe(url: pick.sourceURL, title: pick.title, owner: pick.owner, options: options,
                                           folder: subscriptionFolder, known: pick.entries.map(\.id),
                                           downloadingNow: pick.selectedEntries.map(\.url))
        }
        cancelPick(pick)
        pump()
    }

    func cookieArguments() -> [String] {
        // Only when the cookies can actually be read: otherwise yt-dlp stops every download with
        // "could not find … cookies database" (macOS 27 blocks Chrome, Brave, Edge and Firefox).
        guard let browser = CookieBrowser(rawValue: defaults.string(forKey: Prefs.cookiesBrowser) ?? ""),
              browser.isInstalled, browser.hasReadableCookies, let value = browser.argument else { return [] }
        return ["--cookies-from-browser", value]
    }

    /// Spotify and Apple Music track links: read the song's details, then match it on YouTube Music.
    private func addSpotify(_ url: String, options: DownloadOptions, folder: String, clip: ClipRange? = nil,
                            fromOtherDevice: Bool) {
        // Music services are always audio; keep the chosen audio format even if video is selected.
        var audio = options
        audio.kind = .audio
        let service = MusicLinks.service(of: url) ?? .spotify

        let placeholder = DownloadItem(url: url, options: audio, folder: folder)
        placeholder.title = service.name
        placeholder.fromOtherDevice = fromOtherDevice
        placeholder.state = .starting
        placeholder.phase = service == .spotify ? String(localized: "Reading Spotify link…")
                                                : String(localized: "Reading Apple Music link…")
        items.insert(placeholder, at: 0)

        // A short share link (spotify.link…): read where it goes, then add that link as if it had been pasted.
        if Spotify.isShortLink(url) {
            Task {
                do {
                    let full = try await Spotify.resolveShortLink(url)
                    guard placeholder.state != .cancelled else { return }
                    items.removeAll { $0.id == placeholder.id }
                    add([full], options: options, folder: folder, clip: clip, fromOtherDevice: fromOtherDevice)
                } catch {
                    fail(placeholder, error.localizedDescription)
                }
            }
            return
        }

        guard let link = MusicLinks.parse(url) else {
            fail(placeholder, MusicLinks.unsupported(service))
            return
        }

        Task {
            do {
                let collection = try await MusicLinks.fetch(link)
                guard placeholder.state != .cancelled,
                      let index = items.firstIndex(where: { $0.id == placeholder.id }) else { return }
                let tracks = collection.tracks.map { track in
                    let item = DownloadItem(spotify: track, options: audio, folder: folder)
                    item.clip = clip
                    item.fromOtherDevice = fromOtherDevice
                    return item
                }
                items.replaceSubrange(index...index, with: tracks)
                pump()
            } catch {
                fail(placeholder, error.localizedDescription)
            }
        }
    }

    func cancel(_ item: DownloadItem) {
        guard item.isActive || item.state == .paused else { return }
        item.state = .cancelled
        Self.terminateWithChildren(item.process)
        // (One that's running does this when it has ended.)
        if item.process == nil { removePartialFiles(of: item) }
        pump()
        saveHistory()
    }

    func retry(_ item: DownloadItem) {
        guard !item.isLocalFile else { return }
        if item.spotify == nil, MusicLinks.isMusicLink(item.url) {
            // A Spotify link that failed before its tracks were read.
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items.remove(at: index)
            addSpotify(item.url, options: item.options, folder: item.folder, clip: item.clip, fromOtherDevice: item.fromOtherDevice)
            return
        }
        // A failed one may have a part to carry on with; for any other the name may have been taken since.
        if item.state != .failed { item.ownsName = false; item.nameNumber = 0; item.usesEarlierFile = false }
        item.reset()
        item.retryCount = 0
        item.retryAt = nil
        item.triedPageSearch = false
        if item.pageStream != nil {
            item.pageStream = nil
            item.resolvedURL = nil
        }
        // A Spotify song is looked for again: the video found last time may be the reason it failed.
        if item.spotify != nil { item.resolvedURL = nil }
        pump()
    }

    func remove(_ item: DownloadItem) {
        cancel(item)
        items.removeAll { $0.id == item.id }
        saveHistory()
    }

    func clearFinished() {
        items.removeAll(where: \.isDone)
        saveHistory()
    }

    /// Stops a download but keeps what's been downloaded so far; resuming continues from there.
    func pause(_ item: DownloadItem) {
        // (Also at "Fetching info…", for Pause all; not a conversion, nor a music link whose songs aren't read yet.)
        let starting = item.state == .starting && item.conversion == nil && (item.spotify != nil || !MusicLinks.isMusicLink(item.url))
        guard item.state == .downloading || item.state == .queued || starting else { return }
        item.state = .paused
        Self.terminateWithChildren(item.process)
        pump()
        saveHistory()
    }

    func resume(_ item: DownloadItem) {
        guard item.state == .paused else { return }
        // (A music link whose songs weren't read yet: read again.)
        if item.spotify == nil, MusicLinks.isMusicLink(item.url) { retry(item); return }
        if item.pageStream == nil { item.triedPageSearch = false }
        item.state = .queued
        item.errorMessage = nil
        item.retryCount = 0
        item.retryAt = nil
        pump()
    }

    /// Starts queued items, oldest first, up to the concurrency limit.
    func pump() {
        saveHistorySoon()
        if items.contains(where: \.isActive) { Notifications.requestPermissionIfNeeded() }
        // On first launch, wait for Pluck to finish fetching yt-dlp/ffmpeg instead of failing.
        if toolsInstalling, executableURL == nil || ffmpegMissing {
            updateBadge()
            return
        }
        let limit = max(1, defaults.integer(forKey: Prefs.maxConcurrent))
        var running = items.filter(\.isRunning).count
        let now = Date()
        for item in items.reversed() where item.state == .queued && running < limit {
            // A retry waits for its time, and for the connection to be back.
            if let retryAt = item.retryAt, retryAt > now || !isOnline { continue }
            running += 1
            start(item)
        }
        updateBadge()
    }

    private func fail(_ item: DownloadItem, _ message: String) {
        item.state = .failed
        item.errorMessage = message
        batchFailed += 1
        pump()
        saveHistory()
        notifyIfBatchDone(last: item)
    }

    /// Called when Pluck quits: remembers unfinished downloads (as interrupted) and stops yt-dlp,
    /// which would otherwise keep running in the background with nothing watching it.
    func shutDown() {
        saveHistory()
        for item in items { Self.terminateWithChildren(item.process) }
    }

    // MARK: - Running

    private func arguments(for item: DownloadItem, url: String) -> [String] {
        let options = item.options
        var args = [
            "--newline", "--progress", "--no-simulate",
            "--socket-timeout", "20", "--retries", "10", "--fragment-retries", "10",
            "--progress-template",
            "download:PLUCK|%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.eta)s|%(progress.filename)s",
            "--progress-template", "postprocess:PLUCKPP|%(progress.postprocessor)s",
            "--print", "video:PLUCKMETA %(.{title,uploader,channel,duration,thumbnail,acodec,abr,artist,track,language})j",
            "--print", "after_move:PLUCKFILE %(filepath)s",
            "-P", item.folder,
        ]
        args += options.arguments
        // Only download part of the video; cut exactly at the chosen times.
        // The video's id when another video already has the plain name.
        let idSuffix = item.nameNumber == 0 ? "" : " [%(id)s]" + (item.nameNumber > 1 ? " \(item.nameNumber)" : "")
        let clipSuffix = idSuffix + (item.clip?.fileSuffix ?? "")
        // The user's file name style (Settings → Downloads), plus the clip range for clips.
        let outputName = FileNaming.template(isAudio: options.isAudio) + clipSuffix + ".%(ext)s"
        if let clip = item.clip {
            args += ["--download-sections", clip.sectionArgument, "--force-keyframes-at-cuts"]
        } else if item.splitChapters, item.spotify == nil {
            // One file per chapter, in a folder named like the whole video would have been.
            args += ["--split-chapters",
                     "-o", "chapter:" + FileNaming.template(isAudio: options.isAudio) + idSuffix + "/%(section_number)02d - %(section_title)s.%(ext)s"]
        }

        if let stream = item.pageStream {
            // A raw stream found on the page: send the page as referer and name it after the page.
            args += ["--referer", stream.pageURL, "--no-playlist", "-o", outputName]
            if let agent = stream.userAgent { args += ["--user-agent", agent] }
            if stream.usePageTitle {
                args += ["--parse-metadata", "\(Spotify.metadataLiteral(item.title)):%(title)s"]
            }
            if defaults.bool(forKey: Prefs.embedThumbnail), options.canEmbedThumbnail { args.append("--embed-thumbnail") }
            if defaults.bool(forKey: Prefs.embedMetadata) { args.append("--embed-metadata") }
        } else if let title = item.listedTitle {
            // A podcast episode: named and tagged after the feed, the file kept as it is.
            args += ["--parse-metadata", "\(Spotify.metadataLiteral(title)):%(title)s"]
            if let show = item.listedShow {
                args += ["--parse-metadata", "\(Spotify.metadataLiteral(show)):%(artist)s",
                         "--parse-metadata", "\(Spotify.metadataLiteral(show)):%(album)s"]
            }
            args += ["-o", outputName, "--no-playlist", "--embed-metadata"]
        } else if let track = item.spotify {
            // Tag the file with Spotify's metadata rather than YouTube's.
            let artist = track.artists.joined(separator: ", ")
            args += ["--parse-metadata", "\(Spotify.metadataLiteral(track.title)):%(title)s"]
            args += ["--parse-metadata", "\(Spotify.metadataLiteral(track.title)):%(track)s"]
            args += ["--parse-metadata", "\(Spotify.metadataLiteral(artist)):%(artist)s"]
            if let album = track.album {
                args += ["--parse-metadata", "\(Spotify.metadataLiteral(album)):%(album)s"]
            }
            // Album position and year, so the song sorts right in Apple Music (meta_ fields go
            // straight into the file's tags).
            if let number = track.trackNumber {
                let value = track.trackCount.map { "\(number)/\($0)" } ?? "\(number)"
                args += ["--parse-metadata", "\(Spotify.metadataLiteral(value)):%(meta_track)s"]
            }
            if let disc = track.discNumber {
                args += ["--parse-metadata", "\(Spotify.metadataLiteral(String(disc))):%(meta_disc)s"]
            }
            if let year = track.year {
                args += ["--parse-metadata", "\(Spotify.metadataLiteral(year)):%(meta_date)s"]
            }
            args += ["-o", outputName, "--no-playlist", "--embed-metadata"]
            if options.canEmbedThumbnail {
                // YouTube Music art is 16:9 with bars; crop it to a square cover.
                args += ["--embed-thumbnail", "--convert-thumbnails", "jpg",
                         "--ppa", "ThumbnailsConvertor+FFmpeg_o:-c:v mjpeg -vf crop=\"'if(gt(ih,iw),iw,ih)':'if(gt(iw,ih),ih,iw)'\""]
            }
        } else {
            args += ["-o", outputName]
            // Playlists go through the picker, so a link here always means one video.
            args.append("--no-playlist")
            if defaults.bool(forKey: Prefs.embedMetadata) { args.append("--embed-metadata") }
            if defaults.bool(forKey: Prefs.embedThumbnail), options.canEmbedThumbnail { args.append("--embed-thumbnail") }
            if defaults.bool(forKey: Prefs.embedSubtitles), !options.isAudio {
                args += ["--write-subs", "--embed-subs", "--sub-langs", "all,-live_chat"]
            }
            if defaults.bool(forKey: Prefs.removeSponsors) { args += ["--sponsorblock-remove", "sponsor"] }
        }

        // A raw stream found by loading a page is a link that page chose, and a link from another
        // device is that device's choice. Never send the user's browser cookies along with them.
        let isPageStream = item.pageStream != nil // (an embed the page pointed to as well)
        if !isPageStream, !item.fromOtherDevice { args += cookieArguments() }
        if !item.ownsName { args += ["--exec", Self.stopIfTaken(options, folders: splitsChapters(item))] }
        args += ["--", url]
        return args
    }

    /// What yt-dlp runs just before it downloads: a file with this name (or the part of one) already there ends it, with
    /// that file's path said. Left alone, yt-dlp takes any file with the name for this video, tags it as this one and says
    /// it's done. `folders`: a folder with the name too (chapters go in it).
    private static func stopIfTaken(_ options: DownloadOptions, folders: Bool) -> String {
        // The names it could end up with: as downloaded, and as converted. (%% is yt-dlp's way to write %.)
        let names = (["${f##*.}"] + finalExtensions(options)).flatMap { ["\"$b.\($0)\"", "\"$b.\($0).part\""] }
            + ["\"$b\".f*.part"] + (folders ? ["\"$b\""] : [])
        return "before_dl:f=%(_filename)q; b=\"${f%%.*}\"; for p in \(names.joined(separator: " ")); do "
            + "if [ -e \"$p\" ]; then echo \"PLUCKTAKEN $p\"; kill $PPID; exit 75; fi; done; exit 0"
    }

    private static func finalExtensions(_ options: DownloadOptions) -> [String] {
        guard options.isAudio else { return [options.container.rawValue] }
        return options.audioFormat == .original ? ["opus", "m4a", "mp3", "ogg", "flac", "wav", "aac"] : [options.audioFormat.rawValue]
    }

    /// Unfinished downloads of other videos with this one's title, in its folder: they get the same file name.
    private func sharesName(_ item: DownloadItem) -> Bool {
        guard item.title != DownloadItem.placeholderTitle(item.url) else { return false }
        return items.contains {
            $0 !== item && $0.conversion == nil && ($0.isRunning || ($0.ownsName && [.queued, .paused, .failed].contains($0.state)))
                && $0.title == item.title && $0.folder == item.folder && $0.options.isAudio == item.options.isAudio
                && $0.spotify?.artists == item.spotify?.artists && $0.clip == item.clip && $0.nameNumber == item.nameNumber
        }
    }

    /// yt-dlp stopped because `taken` is there: the same video downloaded before is used as it is, a part of this
    /// download carries on, and anything else keeps its name (this one gets another).
    private func startAgain(_ item: DownloadItem, taken: String) {
        let entry = LibraryStore.shared.entries.first { $0.path == taken }
        // (Only in the format asked for: yt-dlp makes any other into that one and deletes it.)
        let isFile = Self.finalExtensions(item.options).contains((taken as NSString).pathExtension.lowercased())
        if taken.hasSuffix(".part") {
            let target = String(taken.dropLast(5))
            let another = sharesName(item) || items.contains { $0 !== item && $0.downloadTargets.contains(target) }
            // (No file named, and the other one just ended: looked at again when it starts.)
            if another { item.nameNumber += 1 } else if !target.isEmpty { item.ownsName = true }
        } else if !item.wantsNewFile, let entry, entry.source.map(Links.identity) == Links.identity(item.url),
                  isFile || (entry.kind == .other && splitsChapters(item)) {
            item.ownsName = true
            item.usesEarlierFile = isFile
        } else {
            clearExtras(of: item, beside: URL(fileURLWithPath: taken))
            item.nameNumber += 1
        }
        item.errorMessage = nil
        launch(item)
    }

    /// The picture and subtitles yt-dlp fetched for the name it then couldn't use.
    private func clearExtras(of item: DownloadItem, beside file: URL) {
        let isFolder = (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let name = (isFolder ? file : file.deletingPathExtension()).lastPathComponent + "."
        let extras = ["jpg", "jpeg", "png", "webp", "vtt", "srt", "ass", "ttml"]
        for other in (try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: [.creationDateKey])) ?? []
        where other.lastPathComponent.hasPrefix(name) && extras.contains(other.pathExtension.lowercased())
            && ((try? other.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast) >= item.launched {
            try? FileManager.default.removeItem(at: other)
        }
    }

    private func repair(_ what: YouTubeRepair?) {
        switch what {
        case .ytdlp: AppDelegate.shared?.updater.repair()
        case .helper: Task { await AppDelegate.shared?.toolsUpdater.check() }
        case nil: break
        }
    }

    private func start(_ item: DownloadItem) {
        item.run += 1
        item.state = .starting
        item.retryAt = nil
        item.phase = nil
        if let conversion = item.conversion {
            if conversion.preset == .photo { runPhoto(item, conversion) } else { runConversion(item, conversion) }
            return
        }
        guard executableURL != nil else {
            fail(item, String(localized: "yt-dlp not found. Install it with “brew install yt-dlp” or set its path in Settings."))
            return
        }

        if let track = item.spotify, item.resolvedURL == nil {
            item.phase = String(localized: "Finding on YouTube Music…")
            // (One search per start: a cancelled and restarted item's older search is ignored.)
            let token = UUID()
            item.matchToken = token
            let folder = item.folder
            Task {
                let (match, error) = await findMatch(for: track)
                guard item.state == .starting, item.matchToken == token else { return }
                if let match {
                    item.resolvedURL = match
                    launch(item)
                } else if let error {
                    // yt-dlp couldn't search (a bot check, an old yt-dlp, no connection): said as for a download.
                    let said = Self.explain(error, folder: folder, drive: Self.driveName(of: folder))
                    item.networkProblem = said.network
                    if scheduleRetryIfNetworkProblem(item) { return }
                    fail(item, said.message)
                    item.needsLogin = said.login
                    repair(said.repair)
                } else {
                    fail(item, String(localized: "Couldn’t find this song on YouTube Music."))
                }
            }
            return
        }
        launch(item)
    }

    /// Finds the best YouTube source for a Spotify track: the top YouTube Music song result when its
    /// title matches, otherwise the YouTube video whose title matches and length is closest.
    /// (No match: yt-dlp's error, when the search itself failed.)
    private func findMatch(for track: SpotifyTrack) async -> (url: String?, error: String?) {
        // With the cookies a download uses: YouTube's bot check hits searches too.
        let flat = ["--flat-playlist", "--dump-single-json", "--no-warnings"] + cookieArguments()

        let music = await captureReporting(flat + ["--playlist-items", "1:5", "--", Spotify.musicSearchURL(for: track)], timeout: 60)
        if let data = music.data, let entries = Self.entries(data),
           let hit = entries.first(where: { Spotify.titlesMatch($0["title"] as? String ?? "", track) }),
           let url = hit["url"] as? String {
            return (url, nil)
        }

        let videos = await captureReporting(flat + ["--", Spotify.videoSearchQuery(for: track)], timeout: 60)
        guard let data = videos.data, let entries = Self.entries(data), !entries.isEmpty else { return (nil, videos.error ?? music.error) }
        let target = track.duration ?? 0
        let scored = entries.compactMap { e -> (url: String, score: Double)? in
            guard let url = e["url"] as? String else { return nil }
            let titled = Spotify.titlesMatch(e["title"] as? String ?? "", track)
            let gap = (e["duration"] as? Double).map { abs($0 - target) }
            // A video whose title doesn't match is only taken when its length is (a wrong song, tagged as this one, is worse than none).
            guard titled || (target > 0 && (gap ?? .infinity) <= 10) else { return nil }
            var score = titled ? 100.0 : 0
            if let gap, target > 0 { score -= min(gap, 60) }
            return (url, score)
        }
        return (scored.max { $0.score < $1.score }?.url, nil)
    }

    /// The name of the drive a folder is on (its last path part when that can't be told).
    nonisolated static func driveName(of folder: String) -> String {
        let parts = (folder as NSString).standardizingPath.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" { return String(parts[1]) }
        return (try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
            ?? (folder as NSString).lastPathComponent
    }

    private nonisolated static func entries(_ data: Data) -> [[String: Any]]? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["entries"] as? [[String: Any]]
    }

    private func launch(_ item: DownloadItem) {
        guard let exe = executableURL else { return }
        // A folder on a drive that isn't connected: said so, not a "permission denied" from yt-dlp.
        if LibraryStore.isOnDisconnectedDrive(item.folder) {
            item.triedPageSearch = true
            fail(item, String(localized: "The drive “\(Self.driveName(of: item.folder))” isn’t connected. Connect it, or choose another download folder in Settings."))
            return
        }
        let folder = item.folder, drive = Self.driveName(of: item.folder)
        if !item.ownsName, item.nameNumber == 0, sharesName(item) { item.nameNumber = 1 }
        item.run += 1
        item.launched = .now
        item.takenName = nil
        item.networkProblem = false
        let run = item.run
        let process = Process()
        process.executableURL = exe
        process.arguments = arguments(for: item, url: item.resolvedURL ?? item.url)
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        item.process = process

        do {
            try process.run()
        } catch {
            fail(item, error.localizedDescription)
            return
        }

        let errors = Task.detached {
            for await line in PipeLines.stream(err.fileHandleForReading) where line.hasPrefix("ERROR:") {
                let said = Self.explain(line, folder: folder, drive: drive)
                await MainActor.run {
                    guard item.run == run else { return }
                    item.errorMessage = said.message
                    item.needsLogin = said.login
                    item.networkProblem = said.network
                    if said.local { item.triedPageSearch = true }
                    self.repair(said.repair)
                }
            }
        }
        Task.detached {
            for await line in PipeLines.stream(out.fileHandleForReading) {
                await self.handle(line, for: item, run: run)
            }
            process.waitUntilExit()
            // Let the error text land before deciding what to do next.
            await errors.value
            await self.finish(item, run: run, status: process.terminationStatus)
        }
    }

    /// yt-dlp errors that mean the connection failed, not the video.
    private nonisolated static let networkErrors = [
        "timed out", "timeout", "connection", "network is unreachable", "temporary failure in name resolution",
        "nodename nor servname", "getaddrinfo", "unable to download", "incompleteread", "remote end closed",
        "eof occurred", "ssl", "errno 50", "errno 51", "errno 54", "errno 60", "errno 61", "giving up after",
    ]

    /// Whether a yt-dlp error is the connection's fault, so trying again by itself helps. Told from yt-dlp's own (English)
    /// text, never from the translated message.
    private nonisolated static func isNetworkError(_ lower: String) -> Bool {
        if ["http error 5", "http error 408", "http error 429"].contains(where: lower.contains) { return true }
        // A full, locked or read-only drive ("unable to download video data: [Errno 28] No space left").
        if ["errno 28", "no space left", "errno 30", "read-only file", "errno 13", "permission denied"].contains(where: lower.contains) { return false }
        // The site answered: it isn't there, or not for you. (While downloading the video itself, a refusal is often an
        // address that ran out: asking for a new one helps.)
        if lower.contains("http error 4"), !lower.contains("video data"), !lower.contains("fragment") { return false }
        if ["unavailable", "private", "drm", "logged in", "logged-in", "log in", "login required", "copyright", "removed"].contains(where: lower.contains) {
            return false
        }
        return networkErrors.contains(where: lower.contains)
    }

    /// A yt-dlp "ERROR:" line in plain words: whether it needs a login, which repair helps, whether it's a
    /// problem on this Mac or the connection (no point looking on the page instead), and whether it's the connection.
    nonisolated static func explain(_ line: String, folder: String, drive: String)
        -> (message: String, login: Bool, repair: YouTubeRepair?, local: Bool, network: Bool) {
        // "ERROR: [youtube] abc123: Video unavailable" → "Video unavailable"
        var message = line
            .replacingOccurrences(of: "ERROR: ", with: "")
            .replacingOccurrences(of: #"^\[[^\]]+\] [^:]+: "#, with: "", options: .regularExpression)
        if message.localizedCaseInsensitiveContains("cookies database")
            || message.localizedCaseInsensitiveContains("decrypt") {
            message = String(localized: "Couldn’t read this browser’s cookies. Pick another browser (or None) in Settings → Advanced.")
        }
        let lower = message.lowercased()
        var login = false
        if lower.contains("logged-in") || lower.contains("login required") || lower.contains("log in to")
            || (lower.contains("--cookies") && !lower.contains("cookies database")) {
            message = String(localized: "This site needs you to be logged in. Log in with your browser, then choose that browser under Settings → Advanced → Use cookies from.")
            login = true
        } else if lower.contains("drm protected") {
            message = String(localized: "This video is DRM-protected and can’t be downloaded.")
        }
        // YouTube's checks: a person (cookies), or yt-dlp behind on how YouTube serves
        // videos now (the newest one is fetched at once).
        var repair: YouTubeRepair?
        if lower.contains("not a bot") || (lower.contains("confirm you") && !lower.contains("confirm your age")) {
            message = String(localized: "YouTube wants to be sure you’re a person. Log in to YouTube in your browser, then choose that browser under Settings → Advanced → Use cookies from.")
            login = true
        } else if lower.contains("javascript runtime") || lower.contains("js runtime") || lower.contains("deno") {
            message = String(localized: "YouTube needs a small JavaScript helper that isn’t installed yet. Pluck is getting it now: try again in a minute.")
            repair = .helper
        } else if lower.contains("po token") || lower.contains("po_token") || lower.contains("nsig") || lower.contains("signature")
                    || lower.contains("n challenge") || lower.contains("sabr")
                    || (lower.contains("requested format is not available") && line.contains("[youtube]")) {
            message = String(localized: "YouTube changed how it serves videos. Pluck is getting the newest yt-dlp: try again in a minute. If it keeps failing, choose your browser under Settings → Advanced → Use cookies from.")
            repair = .ytdlp
        }
        // Problems on this Mac or with the connection: in plain words, and no point looking
        // for a video on the page instead.
        var local = true
        if lower.contains("errno 28") || lower.contains("no space left") {
            message = String(localized: "There’s no room left on “\(drive)”. Make some room and try again: the download carries on where it stopped.")
        } else if lower.contains("errno 30") || lower.contains("read-only file system") {
            message = String(localized: "“\(drive)” can only be read, not written to. Choose another download folder in Settings.")
        } else if (lower.contains("errno 13") || lower.contains("permission denied"))
                    && (line.contains(folder) || lower.contains("for writing") || lower.contains("create directory") || lower.contains(".part")) {
            message = String(localized: "Pluck isn’t allowed to save in “\((folder as NSString).lastPathComponent)”. Choose another download folder in Settings.")
        } else if ["connection refused", "connection reset", "timed out", "network is unreachable", "name resolution",
                   "nodename nor servname", "incompleteread", "remote end closed", "connection aborted"].contains(where: lower.contains) {
            message = String(localized: "The site couldn’t be reached, or the connection dropped. Try again: the download carries on where it stopped.")
        } else {
            local = false
        }
        return (message, login, repair, local, !login && repair == nil && isNetworkError(lower))
    }

    private func handle(_ line: String, for item: DownloadItem, run: Int) {
        // (Lines still on their way after Pause or Cancel, or from the run before, no longer count.)
        guard item.run == run, item.state != .cancelled, item.state != .paused else { return }

        if line.hasPrefix("PLUCK|") {
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 7 else { return }
            let done = Double(f[2]) ?? 0
            let total = Double(f[3]) ?? Double(f[4]) ?? 0
            if total > 0 { item.progress = min(done / total, 1) }
            item.speed = Double(f[5])
            item.eta = Double(f[6])
            // The rest is the file name (which may itself hold "|").
            if f.count > 7 {
                let name = f[7...].joined(separator: "|")
                if name.hasPrefix("/"), name != "NA" { item.downloadTargets.insert(name) }
            }
            item.ownsName = true
            item.state = .downloading
        } else if line.hasPrefix("PLUCKTAKEN ") {
            item.takenName = String(line.dropFirst("PLUCKTAKEN ".count))
        } else if line.hasPrefix("PLUCKPP|") {
            item.state = .processing
            item.phase = Self.describe(postprocessor: String(line.dropFirst("PLUCKPP|".count)))
        } else if line.hasPrefix("PLUCKMETA ") {
            let json = Data(line.dropFirst("PLUCKMETA ".count).utf8)
            guard let meta = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return }
            if item.thumbnail == nil, let thumb = meta["thumbnail"] as? String, let url = URL(string: thumb),
               LibraryServer.isPublicWeb(url) { item.thumbnail = url }
            item.spokenLanguage = meta["language"] as? String
            if item.options.isAudio {
                item.sourceAudio = Self.describeAudio(codec: meta["acodec"] as? String, bitrate: meta["abr"] as? Double)
                item.musicArtist = meta["artist"] as? String
                item.musicTrack = meta["track"] as? String
            }
            // ffmpeg cuts clips without reporting progress; say what's happening meanwhile.
            if item.clip != nil, item.state == .starting { item.phase = String(localized: "Cutting clip…") }
            // Spotify items keep their own title, artist and length.
            guard item.spotify == nil else { return }
            if let t = meta["title"] as? String { item.title = t }
            item.uploader = (meta["uploader"] as? String) ?? (meta["channel"] as? String)
            item.duration = meta["duration"] as? Double
            // Another one with this title is on its way: this one starts again under its own name, before either is written.
            if !item.ownsName, item.takenName == nil, sharesName(item) {
                item.takenName = ".part"
                Self.terminateWithChildren(item.process)
            }
        } else if line.hasPrefix("PLUCKFILE ") {
            let file = URL(fileURLWithPath: String(line.dropFirst("PLUCKFILE ".count)))
            // (Chapters are found by the name yt-dlp gave it: tidied after them.)
            item.fileURL = splitsChapters(item) ? file : Self.tidiedName(file)
        }
    }

    /// A title ending in a full stop gives "Title..mp4": drop the stray dots (and spaces) before
    /// the extension. Leaves the file alone if the tidy name is already taken.
    nonisolated static func tidiedName(_ file: URL) -> URL {
        let base = file.deletingPathExtension().lastPathComponent
        let tidy = base.replacingOccurrences(of: "[.\\s]+$", with: "", options: .regularExpression)
        guard tidy != base, !tidy.isEmpty, !file.pathExtension.isEmpty else { return file }
        let target = file.deletingLastPathComponent().appendingPathComponent(tidy).appendingPathExtension(file.pathExtension)
        guard !FileManager.default.fileExists(atPath: target.path),
              (try? FileManager.default.moveItem(at: file, to: target)) != nil else { return file }
        return target
    }

    /// "Opus 272 kbps", "AAC 256 kbps"… from yt-dlp's codec id and average bitrate.
    static func describeAudio(codec: String?, bitrate: Double?) -> String? {
        guard let codec = codec?.lowercased(), codec != "none" else { return nil }
        let name = switch codec {
        case let c where c.hasPrefix("mp4a") || c == "aac": "AAC"
        case let c where c.hasPrefix("opus"): "Opus"
        case let c where c.hasPrefix("vorbis"): "Vorbis"
        case let c where c.hasPrefix("mp3"): "MP3"
        case let c where c.hasPrefix("flac"): "FLAC"
        case let c where c.hasPrefix("alac"): "ALAC"
        case let c where c.hasPrefix("pcm"): "PCM"
        default: codec.uppercased()
        }
        guard let bitrate, bitrate > 0 else { return name }
        return "\(name) \(Int(bitrate.rounded())) kbps"
    }

    private static func describe(postprocessor: String) -> String {
        switch postprocessor {
        case "Merger": String(localized: "Merging audio & video…")
        case "ExtractAudio": String(localized: "Converting audio…")
        case "EmbedThumbnail", "ThumbnailsConvertor": String(localized: "Embedding artwork…")
        case "FFmpegMetadata", "Metadata", "MetadataParser": String(localized: "Writing metadata…")
        case "EmbedSubtitle": String(localized: "Embedding subtitles…")
        case "SponsorBlock", "ModifyChapters": String(localized: "Removing sponsors…")
        case "SplitChapters": String(localized: "Splitting into chapters…")
        default: String(localized: "Finishing up…")
        }
    }

    /// Chapter files get their own titles and track numbers (the whole video is then removed).
    private func splitsChapters(_ item: DownloadItem) -> Bool {
        item.splitChapters && item.conversion == nil && item.clip == nil
    }

    /// `run`: the run that ended. One from before a pause or retry has nothing left to say.
    private func finish(_ item: DownloadItem, run: Int, status: Int32, finishingDone: Bool = false) {
        guard item.run == run else { return }
        item.process = nil
        if item.state == .cancelled { removePartialFiles(of: item) }
        guard item.state != .cancelled, item.state != .paused else { pump(); return }

        if let taken = item.takenName { startAgain(item, taken: taken); return }
        if status != 0, scheduleRetryIfNetworkProblem(item) { return }

        // The work after the download, in order: chapter files, the music service's own cover
        // art, lyrics. Only then does the download count as done.
        if status == 0, !finishingDone,
           splitsChapters(item) || artworkToEmbed(for: item) != nil || lyricsLookup(for: item) != nil {
            item.state = .processing
            Task {
                if splitsChapters(item) {
                    item.phase = String(localized: "Tagging chapters…")
                    await tagChapters(of: item)
                }
                if let artwork = artworkToEmbed(for: item) {
                    item.phase = String(localized: "Adding cover art…")
                    await embed(artwork, into: item)
                }
                if let song = lyricsLookup(for: item) {
                    item.phase = String(localized: "Adding lyrics…")
                    await addLyrics(to: item, artist: song.artist, title: song.title, duration: song.duration)
                }
                finish(item, run: run, status: 0, finishingDone: true)
            }
            return
        }

        if status != 0, shouldSearchPage(item) {
            searchPage(for: item)
            return
        }
        defer { pump() }

        defer { saveHistory() }
        if status == 0 {
            item.state = .finished
            item.finishedAt = .now
            item.progress = 1
            if let file = item.fileURL {
                item.fileSize = Self.size(of: file)
                batchFiles.append(file)
                if MusicLibrary.isEnabled, let rule = MusicLibrary.currentRule(isMusic: item.options.isAudio || item.spotify != nil) {
                    let ffmpeg = tool("ffmpeg")
                    Task {
                        if await MusicLibrary.add(file, rule: rule, ffmpeg: ffmpeg) {
                            item.addedToMusic = true
                            saveHistory()
                        }
                    }
                }
            }
            batchFinished.append(item.title)
            onFinished?(item)
        } else {
            item.state = .failed
            if item.errorMessage == nil { item.errorMessage = String(localized: "yt-dlp exited with code \(status).") }
            batchFailed += 1
        }

        notifyIfBatchDone(last: item)
    }

    /// One notification once nothing is left to do (a single failed download is named).
    private func notifyIfBatchDone(last item: DownloadItem) {
        guard !items.contains(where: { $0.isActive && $0.id != item.id }) else { return }
        switch (batchFinished.count, batchFailed) {
        case (1, 0): notify(title: String(localized: "Download complete"), body: batchFinished[0], files: batchFiles)
        case (let ok, 0): notify(title: String(localized: "Downloads complete"), body: String(localized: "\(ok) files saved"), files: batchFiles)
        case (0, 1): notify(title: String(localized: "Download failed"), body: item.title)
        case (let ok, let bad): notify(title: String(localized: "Downloads finished"), body: String(localized: "\(ok) saved, \(bad) failed"), files: batchFiles)
        }
        batchFinished = []
        batchFiles = []
        batchFailed = 0
    }

    // MARK: - Automatic retry

    static let retryDelays: [TimeInterval] = [5, 15, 30, 60, 120]

    /// Queues the download again after a pause that grows with each try (up to five). It continues
    /// from the partial file, and waits for the connection if the Mac is offline.
    private func scheduleRetryIfNetworkProblem(_ item: DownloadItem) -> Bool {
        guard item.conversion == nil, !isOnline || item.networkProblem, item.retryCount < Self.retryDelays.count else { return false }
        let delay = Self.retryDelays[item.retryCount]
        item.retryCount += 1
        item.retryAt = Date().addingTimeInterval(delay)
        item.state = .queued
        item.errorMessage = nil
        updateRetryMessages()
        Task {
            try? await Task.sleep(for: .seconds(delay))
            pump()
        }
        pump()
        return true
    }

    private func updateRetryMessages() {
        for item in items where item.state == .queued && item.retryAt != nil {
            item.phase = isOnline
                ? String(localized: "Connection problem · retrying (\(item.retryCount) of \(Self.retryDelays.count))…")
                : String(localized: "Waiting for an internet connection…")
        }
    }

    // MARK: - Lyrics

    /// Artist, title and length for an audio download that should get lyrics, or nil to skip it.
    /// Only songs whose artist is known (Spotify, YouTube Music…): plain videos would get guesses.
    private func lyricsLookup(for item: DownloadItem) -> (artist: String, title: String, duration: Double?)? {
        guard defaults.bool(forKey: Prefs.lyrics), item.options.isAudio, item.clip == nil, !item.hasLyrics,
              let file = item.fileURL, Lyrics.supportedExtensions.contains(file.pathExtension.lowercased())
        else { return nil }
        if let track = item.spotify, let artist = track.artists.first {
            return (artist, track.title, track.duration)
        }
        guard let artist = item.musicArtist, let title = item.musicTrack else { return nil }
        return (Lyrics.mainArtist(artist), title, item.duration)
    }

    private func addLyrics(to item: DownloadItem, artist: String, title: String, duration: Double?) async {
        guard let file = item.fileURL,
              let text = await Lyrics.find(artist: artist, title: title, duration: duration),
              let ffmpeg = toolDirectories.map({ "\($0)/ffmpeg" }).first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return }
        // Rewrite the file with the lyrics tag (streams copied as-is), then swap it in.
        let temp = file.deletingLastPathComponent()
            .appendingPathComponent(".pluck-lyrics-\(UUID().uuidString).\(file.pathExtension)")
        let env = environment
        let ok = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            // -dn: an MP4 chapter list copied as a data track can't be written back (the chapters
            // themselves are kept).
            p.arguments = ["-y", "-v", "error", "-i", file.path, "-map", "0", "-dn", "-c", "copy",
                           "-map_metadata", "0", "-metadata", "lyrics=\(text)", temp.path]
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }.value
        if ok, (try? FileManager.default.replaceItemAt(file, withItemAt: temp)) != nil {
            item.hasLyrics = true
        } else {
            try? FileManager.default.removeItem(at: temp)
        }
    }

    // MARK: - Cover art

    /// Apple Music's album art, for songs saved in a format that holds a cover.
    private func artworkToEmbed(for item: DownloadItem) -> URL? {
        guard let artwork = item.spotify?.artwork, item.clip == nil, !item.hasArtwork,
              let file = item.fileURL, ["m4a", "mp3", "flac"].contains(file.pathExtension.lowercased()),
              defaults.bool(forKey: Prefs.embedThumbnail) else { return nil }
        return artwork
    }

    /// Swaps YouTube Music's thumbnail for the service's album art (streams copied as-is).
    private func embed(_ artwork: URL, into item: DownloadItem) async {
        guard let file = item.fileURL, let ffmpeg = tool("ffmpeg"),
              let (data, response) = try? await URLSession.shared.data(from: artwork),
              (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return }
        let folder = file.deletingLastPathComponent()
        let image = folder.appendingPathComponent(".pluck-cover-\(UUID().uuidString).jpg")
        let temp = folder.appendingPathComponent(".pluck-cover-\(UUID().uuidString).\(file.pathExtension)")
        guard (try? data.write(to: image)) != nil else { return }
        defer { try? FileManager.default.removeItem(at: image) }
        var args = ["-y", "-v", "error", "-i", file.path, "-i", image.path, "-map", "0:a", "-map", "1:0",
                    "-c", "copy", "-map_metadata", "0", "-disposition:v:0", "attached_pic"]
        if file.pathExtension.lowercased() == "mp3" {
            args += ["-id3v2_version", "3", "-metadata:s:v", "title=Album cover", "-metadata:s:v", "comment=Cover (front)"]
        }
        let env = environment
        let ok = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = args + [temp.path]
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }.value
        if ok, (try? FileManager.default.replaceItemAt(file, withItemAt: temp)) != nil {
            item.hasArtwork = true
        } else {
            try? FileManager.default.removeItem(at: temp)
        }
    }

    // MARK: - Chapters

    /// After `--split-chapters`: each chapter file gets its chapter as title, a track number and
    /// the video as album (yt-dlp copies the whole video's tags into every piece). The full-length
    /// file is removed and the row points at the folder. Videos without chapters are left alone.
    private func tagChapters(of item: DownloadItem) async {
        guard let file = item.fileURL, let ffmpeg = tool("ffmpeg") else { return }
        let folder = file.deletingPathExtension()
        // Only this split's own files ("03 - Title.m4a", written since the download began), never
        // anything else already in a folder of that name.
        let began = ((try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast).addingTimeInterval(-2)
        let pieces = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { Self.isChapterPiece($0, since: began) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !pieces.isEmpty else {
            if !item.usesEarlierFile { item.fileURL = Self.tidiedName(file) }
            return
        }
        let album = item.title
        let env = environment
        await Task.detached {
            for (index, piece) in pieces.enumerated() {
                // "03 - Chapter Title.m4a" → "Chapter Title"
                let name = piece.deletingPathExtension().lastPathComponent
                let title = name.range(of: #"^\d+ - "#, options: .regularExpression).map { String(name[$0.upperBound...]) } ?? name
                let temp = folder.appendingPathComponent(".pluck-tag-\(UUID().uuidString).\(piece.pathExtension)")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ffmpeg)
                p.arguments = ["-y", "-v", "error", "-i", piece.path, "-map", "0", "-dn", "-c", "copy",
                               "-map_metadata", "0", "-map_chapters", "-1",
                               "-metadata", "title=\(title)", "-metadata", "track=\(index + 1)/\(pieces.count)",
                               "-metadata", "album=\(album)", temp.path]
                p.environment = env
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { continue }
                p.waitUntilExit()
                if p.terminationStatus == 0 {
                    _ = try? FileManager.default.replaceItemAt(piece, withItemAt: temp)
                } else {
                    try? FileManager.default.removeItem(at: temp)
                }
            }
        }.value
        // (A video that was there before this download stays.)
        if !item.usesEarlierFile { try? FileManager.default.removeItem(at: file) }
        item.fileURL = folder
        item.chapterCount = pieces.count
    }

    /// A file a chapter split wrote: named like its output ("03 - Title.ext") and written since `since`.
    nonisolated static func isChapterPiece(_ url: URL, since: Date) -> Bool {
        url.lastPathComponent.range(of: #"^\d{2,} - "#, options: .regularExpression) != nil
            && ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) >= since
    }

    /// A file's size, or everything in a folder (chapter splits).
    static func size(of url: URL) -> Int64? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return nil }
        guard isFolder.boolValue else {
            return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    // MARK: - Page fallback

    /// Sites yt-dlp has a dedicated extractor for are left alone; so are login/cookie problems,
    /// which a fresh, logged-out web view can't fix.
    private func shouldSearchPage(_ item: DownloadItem) -> Bool {
        guard !item.triedPageSearch, item.spotify == nil, item.pageStream == nil, !item.fromOtherDevice,
              let host = URL(string: item.url)?.host?.lowercased() else { return false }
        let skip = ["youtube.com", "youtu.be", "spotify.com", "music.apple.com"]
        if skip.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) { return false }
        let message = item.errorMessage?.lowercased() ?? ""
        return !item.needsLogin && !["cookie", "logged-in", "log in", "login", "drm"].contains { message.contains($0) }
    }

    private func searchPage(for item: DownloadItem) {
        guard let url = URL(string: item.url) else { return }
        let originalError = item.errorMessage
        item.triedPageSearch = true
        item.state = .starting
        item.errorMessage = nil
        item.phase = String(localized: "Looking for a video on the page…")
        let run = item.run

        Task {
            let sniffer = PageSniffer()
            let result = await sniffer.sniff(url)
            guard item.run == run, item.state == .starting else { return }
            guard let result else {
                fail(item, originalError.map { String(localized: "\($0) No playable video was found on the page either.") }
                     ?? String(localized: "No playable video was found on this page."))
                return
            }
            if let title = result.title { item.title = title }
            if item.thumbnail == nil { item.thumbnail = result.thumbnail }
            item.pageStream = .init(pageURL: item.url, userAgent: result.isEmbed ? nil : result.userAgent,
                                    usePageTitle: !result.isEmbed)
            item.resolvedURL = result.mediaURL.absoluteString
            item.phase = nil
            launch(item)
        }
    }

    func notify(title: String, body: String, files: [URL] = []) {
        guard defaults.bool(forKey: Prefs.notify),
              Bundle.main.bundleIdentifier != nil,
              !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        // Buttons to play the file or show it (them) in Finder; see Notifications.
        if !files.isEmpty {
            content.userInfo = [Notifications.filesKey: files.map(\.path)]
            let isFolder = (try? files[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            content.categoryIdentifier = files.count == 1 && !isFolder
                ? Notifications.fileCategory : Notifications.filesCategory
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func updateBadge() {
        let count = activeCount
        NSApp?.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }
}

/// Lines from a pipe as they arrive. This deliberately avoids `FileHandle.bytes`: two of those
/// reading at once (yt-dlp's stdout and stderr) block each other, so progress only reached the
/// app when yt-dlp exited. `readabilityHandler` reads each pipe independently.
enum PipeLines {
    private final class Buffer: @unchecked Sendable { var data = Data() }

    static func stream(_ handle: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            let buffer = Buffer()
            handle.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else {
                    if !buffer.data.isEmpty { continuation.yield(String(decoding: buffer.data, as: UTF8.self)) }
                    handle.readabilityHandler = nil
                    continuation.finish()
                    return
                }
                buffer.data.append(chunk)
                while let newline = buffer.data.firstIndex(of: 0x0A) {
                    var line = buffer.data[buffer.data.startIndex..<newline]
                    if line.last == 0x0D { line = line.dropLast() }
                    continuation.yield(String(decoding: line, as: UTF8.self))
                    buffer.data.removeSubrange(buffer.data.startIndex...newline)
                }
            }
        }
    }
}

/// What fixes a YouTube failure: a newer yt-dlp, or the JavaScript helper (Deno) it needs.
enum YouTubeRepair { case ytdlp, helper }
