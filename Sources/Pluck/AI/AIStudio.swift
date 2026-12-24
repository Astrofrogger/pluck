import AppKit
import Foundation

/// Runs Pluck's local-AI jobs on finished downloads and converted files: transcripts and
/// subtitles, summaries and chapters, shorts and stems. Progress shows in the item's row.
@MainActor
@Observable
final class AIStudio {
    @ObservationIgnored private unowned let manager: DownloadManager

    init(manager: DownloadManager) {
        self.manager = manager
    }

    /// Files waiting for the user to choose subtitle options.
    var subtitleBatch: Batch?

    /// One or more items an AI action runs on with the same options (a selection in the list,
    /// or several files dropped at once).
    struct Batch: Identifiable {
        let id = UUID()
        let items: [DownloadItem]
        init(_ items: [DownloadItem]) { self.items = items }

        /// The item's title, or "3 files".
        @MainActor var title: String {
            items.count == 1 ? items[0].title : String(localized: "\(items.count) files")
        }
    }
    /// Videos waiting for the user to choose shorts options.
    var shortsBatch: Batch?
    /// A video waiting for the user to choose its deliverables.
    var deliverablesItem: DownloadItem?
    /// Summarize or Add Chapters waiting for the spoken language (files without a transcript).
    var languageAsk: LanguageAsk?

    struct LanguageAsk: Identifiable {
        enum Action { case summarize, chapters }
        let id = UUID()
        let item: DownloadItem
        let action: Action
        let openMoment: (EditorMoment) -> Void
    }

    /// Summarize or Add Chapters: straight away when there's a transcript, otherwise after asking
    /// which language is spoken (a guess from the title is often wrong for files from this Mac).
    func start(_ action: LanguageAsk.Action, _ item: DownloadItem, openMoment: @escaping (EditorMoment) -> Void) {
        let hasTranscript = item.transcriptID.flatMap(TranscriptStore.load)?.filePath == item.existingFile?.path
        guard !hasTranscript, LocalAI.canTranscribe else {
            switch action {
            case .summarize: summarize(item, openMoment: openMoment)
            case .chapters: addChapters(item, openMoment: openMoment)
            }
            return
        }
        languageAsk = LanguageAsk(item: item, action: action, openMoment: openMoment)
    }

    /// A file waiting for Remove Silences & Fillers options.
    var tightenBatch: Batch?
    /// A file waiting for Clean Up Audio options.
    var cleanupBatch: Batch?
    /// Videos waiting for Upscale & Smooth options.
    var enhanceBatch: Batch?
    /// Videos waiting for New Background options.
    var backgroundBatch: Batch?
    /// A video waiting for Privacy Blur options.
    var blurItem: DownloadItem?
    /// Several videos waiting for Privacy Blur options (every face blurred in each).
    var blurBatch: Batch?
    /// Search, as a pop-up over the main window.
    var searchShown = false
    @ObservationIgnored let search = TranscriptSearch()

    // MARK: - Transcripts in the background (for search)

    /// AI jobs run one at a time, in the order they were asked for, so a pile of them doesn't
    /// overload the Mac. Each item shows "Waiting…" until its turn.
    @ObservationIgnored private var jobs: [(item: DownloadItem, work: @MainActor () async -> Void)] = []
    @ObservationIgnored private var jobsRunning = false
    @ObservationIgnored private var current: (item: DownloadItem, task: Task<Void, Never>)?

    func enqueue(_ item: DownloadItem, waiting: String = String(localized: "Waiting…"), _ work: @escaping @MainActor () async -> Void) {
        item.aiStatus = waiting
        item.aiProgress = nil
        jobs.append((item, work))
        guard !jobsRunning else { return }
        jobsRunning = true
        Task {
            while !jobs.isEmpty {
                let job = jobs.removeFirst()
                let task = Task { await job.work() }
                current = (job.item, task)
                await task.value
                current = nil
                // (Stopped: a step that was just ending may have said something since. A new job's own words stay.)
                if task.isCancelled, !jobs.contains(where: { $0.item === job.item }) { job.item.aiStatus = nil; job.item.aiProgress = nil }
            }
            jobsRunning = false
            showProblems()
        }
    }

    /// What went wrong in the jobs, told once the queue is empty: an alert in between would keep
    /// the jobs behind it waiting (all night, for a pile of videos).
    @ObservationIgnored private var problems: [(title: String, text: String)] = []

    func report(_ title: String, _ text: String) {
        problems.append((title, text))
        showProblems()
    }

    private func showProblems() {
        guard !jobsRunning, let message = Self.message(for: problems) else { return }
        problems = []
        // Not from inside a task: everything else on the main thread would wait for the answer.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.messageText = message.title
                alert.informativeText = message.text
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    /// One alert for all of them: a single problem as it is, several as a list.
    nonisolated static func message(for problems: [(title: String, text: String)]) -> (title: String, text: String)? {
        guard let first = problems.first else { return nil }
        guard problems.count > 1 else { return first }
        let shown = problems.prefix(8).map { $0.title + "\n" + $0.text }.joined(separator: "\n\n")
        return (String(localized: "\(problems.count) things need your attention"), problems.count > 8 ? shown + "\n\n…" : shown)
    }

    /// The row's Stop: the item's running job is stopped (its ffmpeg ends, half-made files go),
    /// or its waiting one taken off the queue.
    func stop(_ item: DownloadItem) {
        if current?.item === item { current?.task.cancel() }
        jobs.removeAll { $0.item === item }
        item.aiStatus = nil
        item.aiProgress = nil
    }

    /// Pluck quitting: every job stops, so no ffmpeg carries on without it.
    func stopAll() {
        jobs.removeAll()
        current?.task.cancel()
    }

    /// Work off the main thread that the row's Stop still reaches (a detached task alone doesn't
    /// hear about the job being cancelled).
    nonisolated static func offMain<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// A download finished: transcribe it if automatic transcripts are on.
    func downloadFinished(_ item: DownloadItem) {
        guard UserDefaults.standard.bool(forKey: Prefs.aiAutoTranscribe) else { return }
        transcribeInBackground([item])
    }

    /// Videos opened in the Editor (or found in a watched folder): transcribed too, when
    /// automatic transcripts are on, so search finds them.
    func imported(_ files: [URL]) {
        guard UserDefaults.standard.bool(forKey: Prefs.aiAutoTranscribe), let manager = AppDelegate.shared?.manager else { return }
        let media = files.filter { Converting.isMedia($0) && FileManager.default.fileExists(atPath: $0.path) }
        guard !media.isEmpty else { return }
        transcribeInBackground(manager.addLocalFiles(media))
    }

    /// Videos and songs among these that have no transcript yet.
    func needsTranscript(_ items: [DownloadItem]) -> [DownloadItem] {
        items.filter { item in
            guard item.transcriptID == nil, let file = item.existingFile, !file.hasDirectoryPath else { return false }
            return Converting.isMedia(file)
        }
    }

    /// Transcribes one file at a time, quietly, so search can find what was said in them.
    func transcribeInBackground(_ items: [DownloadItem]) {
        guard LocalAI.canTranscribe else { return }
        for item in needsTranscript(items) where item.aiStatus == nil {
            enqueue(item, waiting: String(localized: "Waiting to transcribe…")) {
                guard #available(macOS 26, *), let file = item.existingFile else { item.aiStatus = nil; return }
                do {
                    _ = try await self.existingOrNewTranscript(for: item, file: file)
                } catch {
                    // A file without speech just doesn't get a transcript; nothing to tell anyone.
                }
                guard !Task.isCancelled else { return }
                item.aiStatus = nil
                item.aiProgress = nil
            }
        }
    }

    // MARK: - Transcripts and subtitles

    struct SubtitleRequest {
        var language: Locale
        /// Also make subtitles in these languages (translated on this Mac).
        var translateTo: [Locale.Language] = []
        /// The translation to burn into the picture; nil for the spoken language.
        var burnInLanguage: Locale.Language?
        /// Put "Name:" in front of lines where the speaker changes.
        var labelSpeakers = false
        var saveFile = true
        var embed = false
        var burnIn = false
        var design = CaptionDesign.load(CaptionDesign.subtitlesKey)
    }

    /// Whether this file can get subtitle tracks added (video containers ffmpeg can write them to).
    static func canEmbedSubtitles(_ file: URL) -> Bool {
        ["mp4", "m4v", "mov", "mkv", "webm"].contains(file.pathExtension.lowercased())
    }

    static func isVideo(_ file: URL) -> Bool { Converting.isVideo(file) }

    func makeSubtitles(for item: DownloadItem, _ request: SubtitleRequest) {
        guard #available(macOS 26, *), let file = item.existingFile, item.aiStatus == nil else { return }
        enqueue(item) { [self] in
            item.aiStatus = String(localized: "Preparing…")
            item.aiProgress = nil
            do {
                var transcript = try await transcript(for: item, file: file, language: request.language)
                if request.labelSpeakers, !transcript.hasSpeakers, Speakers.isSupported {
                    try await addSpeakers(to: &transcript, file: file, item: item)
                }
                let cues = transcript.cues()
                // Names go in after translating, so they're never translated themselves.
                let finish = { (cues: [Transcript.Cue]) in request.labelSpeakers ? transcript.labeled(cues) : cues }
                var tracks: [(cues: [Transcript.Cue], language: Locale.Language)] = [(cues, request.language.language)]
                let targets = request.translateTo.filter { $0.languageCode != request.language.language.languageCode }
                for (index, target) in targets.enumerated() {
                    item.aiStatus = targets.count > 1
                        ? String(localized: "Translating \(index + 1) of \(targets.count)…")
                        : String(localized: "Translating…")
                    item.aiProgress = targets.count > 1 ? Double(index) / Double(targets.count) : nil
                    tracks.append((try await OnDeviceTranslation.translate(cues, from: request.language, to: target), target))
                }
                let base = file.deletingPathExtension()
                if request.saveFile {
                    for (index, track) in tracks.enumerated() {
                        // "Video.srt" for the spoken language, "Video.nl.srt" for a translation.
                        let name = index == 0 ? base.lastPathComponent : "\(base.lastPathComponent).\(track.language.minimalIdentifier)"
                        // A file already there is kept: the new one gets a free name ("Video 2.srt").
                        let srt = Converting.outputURL(folder: base.deletingLastPathComponent().path, name: name, fileExtension: "srt")
                        try Transcript.srt(finish(track.cues)).write(to: srt, atomically: true, encoding: .utf8)
                    }
                }
                if request.embed, Self.canEmbedSubtitles(file) {
                    item.aiStatus = String(localized: "Adding subtitles to the video…")
                    try await embed(tracks.map { (finish($0.cues), $0.language) }, into: file)
                }
                if request.burnIn, Self.isVideo(file),
                   let chosen = tracks.first(where: { $0.language.minimalIdentifier == request.burnInLanguage?.minimalIdentifier }) ?? tracks.first {
                    item.aiStatus = String(localized: "Burning in subtitles…")
                    item.aiProgress = 0
                    try await burnIn(finish(chosen.cues), design: request.design, into: file, item: item)
                }
                finishJob(item)
            } catch {
                failJob(item, error)
            }
        }
    }

    /// The saved transcript, or a new one: in `language` if the user chose it, otherwise in the
    /// guessed language (for jobs that just need one).
    @available(macOS 26, *)
    func existingOrNewTranscript(for item: DownloadItem, file: URL, language chosen: Locale? = nil) async throws -> Transcript {
        if let chosen { return try await transcript(for: item, file: file, language: chosen) }
        if let id = item.transcriptID, let saved = TranscriptStore.load(id), saved.filePath == file.path { return saved }
        if let made = Self.earlierTranscript(of: file) { return use(made, for: item) }
        let guess = LocalAI.guessLanguage(title: item.title, metadata: item.spokenLanguage)
        let supported = await OnDeviceSpeech.languages()
        let language = LocalAI.match(guess, in: supported) ?? Locale(identifier: "en-US")
        return try await transcript(for: item, file: file, language: language)
    }

    // MARK: - Summaries and chapters

    func summarize(_ item: DownloadItem, language: Locale? = nil, openMoment: @escaping (EditorMoment) -> Void) {
        guard #available(macOS 26, *), LocalAI.canSummarize, let file = item.existingFile, item.aiStatus == nil else { return }
        enqueue(item) { [self] in
            item.aiStatus = String(localized: "Preparing…")
            item.aiProgress = nil
            do {
                var transcript = try await existingOrNewTranscript(for: item, file: file, language: language)
                item.aiStatus = String(localized: "Summarizing…")
                item.aiProgress = 0
                let (summary, points) = try await OnDeviceWriter.summarize(transcript) { progress in
                    Task { @MainActor in item.aiProgress = progress }
                }
                TranscriptStore.update(&transcript) { $0.summary = summary; $0.keyPoints = points }
                finishJob(item)
                openMoment(EditorMoment(filePath: file.path, transcriptID: transcript.id, start: nil, tab: "summary"))
            } catch {
                failJob(item, error)
            }
        }
    }

    func addChapters(_ item: DownloadItem, language: Locale? = nil, openMoment: @escaping (EditorMoment) -> Void) {
        guard #available(macOS 26, *), LocalAI.canSummarize, let file = item.existingFile, item.aiStatus == nil else { return }
        enqueue(item) { [self] in
            item.aiStatus = String(localized: "Preparing…")
            item.aiProgress = nil
            do {
                var transcript = try await existingOrNewTranscript(for: item, file: file, language: language)
                item.aiStatus = String(localized: "Finding chapters…")
                item.aiProgress = 0
                let chapters = try await OnDeviceWriter.chapters(transcript) { progress in
                    Task { @MainActor in item.aiProgress = progress }
                }
                TranscriptStore.update(&transcript) { $0.chapters = chapters }
                if chapters.count > 1, ["mp4", "m4v", "mov", "m4a", "mkv"].contains(file.pathExtension.lowercased()) {
                    item.aiStatus = String(localized: "Adding chapters to the file…")
                    item.aiProgress = nil
                    try await write(chapters, nextTo: file, duration: transcript.duration ?? item.duration)
                }
                finishJob(item)
                openMoment(EditorMoment(filePath: file.path, transcriptID: transcript.id, start: nil, tab: "chapters"))
            } catch {
                failJob(item, error)
            }
        }
    }

    /// A "(chapters)" copy next to the file with chapter markers (streams copied), so QuickTime,
    /// Apple Music and other players show them. The original is never rewritten.
    func write(_ chapters: [Transcript.Chapter], nextTo file: URL, duration: Double?) async throws {
        var meta = ";FFMETADATA1\n"
        for (index, chapter) in chapters.enumerated() {
            let end = index + 1 < chapters.count ? chapters[index + 1].start : (duration ?? chapter.start + 1)
            let title = chapter.title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "=", with: "\\=")
                .replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: "#", with: "\\#")
            meta += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(Int(chapter.start * 1000))\nEND=\(Int(end * 1000))\ntitle=\(title)\n"
        }
        let metaFile = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-chapters-\(UUID().uuidString).txt")
        try meta.write(to: metaFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: metaFile) }
        try await copy(file, suffix: String(localized: " (chapters)"),
                       ["-i", file.path, "-i", metaFile.path, "-map", "0", "-map_metadata", "0", "-map_chapters", "1", "-c", "copy"])
    }

    /// A copy of `file` with every stream (data tracks like timecode included) next to it as
    /// "Name<suffix>.ext". A data track this container can't take stops it, rather than being dropped.
    private func copy(_ file: URL, suffix: String, _ args: [String]) async throws {
        let output = Converting.outputURL(folder: file.deletingLastPathComponent().path,
                                          name: file.deletingPathExtension().lastPathComponent + suffix, fileExtension: file.pathExtension)
        do {
            try await ffmpeg(["-y", "-v", "error"] + args + [output.path], failure: LocalAI.Failure.noAudio)
        } catch let error as ToolFailure {
            guard await streamCount(file, "d") > 0 else { throw error }
            throw ToolFailure(message: String(localized: "This file has a data track (like timecode or location) that can’t be kept in a copy, so no copy was made.")
                + " (" + error.message + ")")
        }
    }

    func finishJob(_ item: DownloadItem) {
        // (Stopped at the last moment: the status is no longer this job's, see `failJob`.)
        if !Task.isCancelled {
            item.aiStatus = nil
            item.aiProgress = nil
        }
        manager.saveHistory()
    }

    func failJob(_ item: DownloadItem, _ error: Error, title: String? = nil) {
        // Stopped from the row: nothing went wrong, whatever the error says, and Stop cleared the
        // status (what's there now can be a new job's).
        guard !Task.isCancelled else { return }
        item.aiStatus = nil
        item.aiProgress = nil
        guard !(error is CancellationError) else { return }
        report(title ?? String(localized: "“\(item.title)” couldn’t be finished"), error.localizedDescription)
    }

    /// A transcript made of this file before (in `language`, or the current one), unless the file has changed since.
    nonisolated static func earlierTranscript(of file: URL, language: Locale? = nil) -> Transcript? {
        let changed = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return TranscriptStore.versions(forFile: file.path).first { made in
            made.created.addingTimeInterval(2) > changed
                && (language.map { $0.language.languageCode == Locale(identifier: made.language).language.languageCode } ?? true)
        }
    }

    private func use(_ transcript: Transcript, for item: DownloadItem) -> Transcript {
        TranscriptStore.choose(transcript)
        if item.transcriptID != transcript.id {
            item.transcriptID = transcript.id
            manager.saveHistory()
        }
        return transcript
    }

    /// The file's transcript: one made before if it's in the same language, otherwise a new one
    /// beside it (another language never replaces a transcript that may have been corrected).
    @available(macOS 26, *)
    func transcript(for item: DownloadItem, file: URL, language: Locale) async throws -> Transcript {
        if let id = item.transcriptID, let saved = TranscriptStore.load(id),
           Locale(identifier: saved.language).language.languageCode == language.language.languageCode,
           saved.filePath == file.path {
            return use(saved, for: item)
        }
        if let made = Self.earlierTranscript(of: file, language: language) { return use(made, for: item) }
        item.aiStatus = String(localized: "Reading sound…")
        let audio = try await extractAudio(from: file)
        defer { try? FileManager.default.removeItem(at: audio) }
        let words = try await OnDeviceSpeech.transcribe(audio, locale: language, duration: item.duration) { status, progress in
            Task { @MainActor in
                item.aiStatus = status
                item.aiProgress = progress
            }
        }
        let transcript = Transcript(id: UUID().uuidString, title: item.title, filePath: file.path,
                                    sourceURL: item.conversion == nil ? item.url : nil, language: language.identifier,
                                    duration: item.duration, created: .now, words: words)
        TranscriptStore.save(transcript)
        item.transcriptID = transcript.id
        manager.saveHistory()
        return transcript
    }

    /// 16 kHz mono WAV, what the speech recognizer works from.
    func extractAudio(from file: URL) async throws -> URL {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-\(UUID().uuidString).wav")
        try await ffmpeg(["-y", "-v", "error", "-i", file.path, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", temp.path],
                         failure: LocalAI.Failure.noAudio)
        return temp
    }

    /// A "(subtitled)" copy of the video with subtitle tracks added (streams copied, nothing
    /// re-encoded). The original is never rewritten.
    func embed(_ tracks: [(cues: [Transcript.Cue], language: Locale.Language)], into file: URL) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-subs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var args: [String] = ["-i", file.path]
        for (index, track) in tracks.enumerated() {
            let srt = folder.appendingPathComponent("\(index).srt")
            try Transcript.srt(track.cues).write(to: srt, atomically: true, encoding: .utf8)
            args += ["-i", srt.path]
        }
        let existing = await streamCount(file, "s")
        let codec = switch file.pathExtension.lowercased() {
        case "mkv": "srt"
        case "webm": "webvtt"
        default: "mov_text"
        }
        args += ["-map", "0"]
        for index in tracks.indices { args += ["-map", "\(index + 1):0"] }
        args += ["-map_metadata", "0", "-c", "copy", "-c:s", codec]
        for (index, track) in tracks.enumerated() {
            let code = track.language.languageCode?.identifier(.alpha3) ?? "und"
            args += ["-metadata:s:s:\(existing + index)", "language=\(code)"]
        }
        try await copy(file, suffix: String(localized: " (subtitled)"), args)
    }

    /// ffmpeg's -map for the sound tracks it can decode.
    func soundMaps(_ file: URL) async -> [String] {
        let ffprobe = manager.tool("ffprobe")
        return await Task.detached { Converting.soundMaps(file, ffprobe: ffprobe) }.value
    }

    /// How many streams of a kind ("s" subtitles, "d" data) the file has.
    func streamCount(_ file: URL, _ kind: String) async -> Int {
        guard let ffprobe = manager.tool("ffprobe") else { return 0 }
        return await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffprobe)
            p.arguments = ["-v", "error", "-select_streams", kind, "-show_entries", "stream=index", "-of", "csv=p=0", file.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return 0 }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").count
        }.value
    }

    /// A new copy of the video with the subtitles drawn into the picture.
    private func burnIn(_ cues: [Transcript.Cue], design: CaptionDesign, into file: URL, item: DownloadItem) async throws {
        let size = await videoSize(file) ?? (1920, 1080)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-burn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ass = folder.appendingPathComponent("subs.ass")
        try Captions.subtitles(cues, width: size.0, height: size.1, design: design).write(to: ass, atomically: true, encoding: .utf8)
        let output = Converting.outputURL(folder: file.deletingLastPathComponent().path,
                                          name: file.deletingPathExtension().lastPathComponent + String(localized: " (subtitled)"),
                                          fileExtension: "mp4")
        try await ffmpeg(["-y", "-v", "error", "-progress", "pipe:1", "-nostats", "-i", file.path,
                          "-map", "0:v:0"] + (await soundMaps(file)) + ["-vf", await inSDR(Captions.filter(ass), from: file),
                          "-c:v", "libx264", "-preset", "fast", "-crf", "18", "-pix_fmt", "yuv420p",
                          "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", output.path],
                         failure: LocalAI.Failure.noAudio, duration: item.duration, item: item)
    }

    /// Pluck's (or the Mac's) copy of a helper tool like ffmpeg.
    func toolPath(_ name: String) -> String? { manager.tool(name) }

    /// A notification when Pluck is in the background (if the user turned them on).
    func notify(title: String, body: String, files: [URL]) {
        manager.notify(title: title, body: body, files: files)
    }

    /// The picture as it's shown: a phone video stored on its side counts upright, as ffmpeg's
    /// filters get it.
    func videoSize(_ file: URL) async -> (Int, Int)? {
        guard let ffprobe = manager.tool("ffprobe"), let info = await DeliverCopies.probe(file, ffprobe: ffprobe),
              info.width > 0, info.height > 0 else { return nil }
        return (info.width, info.height)
    }

    // MARK: - Running ffmpeg

    struct ToolFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Runs ffmpeg (stopped with the job); with `item`, its progress (from `-progress pipe:1`) shows
    /// in the row. The output (the last argument) is written as "Name.part.ext" and only gets its
    /// name once whole, so a stopped or failed job never leaves a half-made file behind.
    func ffmpeg(_ args: [String], failure: Error, duration: Double? = nil, item: DownloadItem? = nil) async throws {
        guard let ffmpeg = manager.tool("ffmpeg"), let last = args.last else { throw Converting.Failure.noFFmpeg }
        let output = URL(fileURLWithPath: last), partial = EditorExport.partial(output)
        defer { try? FileManager.default.removeItem(at: partial) }
        let outcome = await EditorExport.run(ffmpeg, Array(args.dropLast()) + [partial.path], total: duration ?? 0) { progress in
            guard let item, (duration ?? 0) > 0 else { return }
            Task { @MainActor in item.aiProgress = progress }
        }
        switch outcome {
        case .done:
            // (A file that appeared there meanwhile is never replaced: then this fails and says so.)
            try FileManager.default.moveItem(at: partial, to: output)
        case .stopped: throw CancellationError()
        case .failed(let tail): throw tail.split(separator: "\n").last.map { ToolFailure(message: String($0)) } ?? failure
        }
    }

    /// A filter graph (or chain) for an SDR copy: an HDR source (HLG, PQ) is tone-mapped first, as
    /// Deliver's copies are; 8-bit H.264 made straight from it looks washed out.
    func inSDR(_ graph: String, from file: URL) async -> String {
        await Self.inSDR(graph, from: file, ffmpeg: toolPath("ffmpeg"), ffprobe: toolPath("ffprobe"))
    }

    nonisolated static func inSDR(_ graph: String, from file: URL, ffmpeg: String?, ffprobe: String?) async -> String {
        guard let ffmpeg, let ffprobe, let probe = await DeliverCopies.probe(file, ffprobe: ffprobe), probe.isHDR,
              await DeliverCopies.tools(ffmpeg).tonemap else { return graph }
        let map = DeliverCopies.toneMap(probe) + ","
        return graph.contains("[0:v]") ? graph.replacing("[0:v]", with: "[0:v]" + map, maxReplacements: 1) : map + graph
    }
}
