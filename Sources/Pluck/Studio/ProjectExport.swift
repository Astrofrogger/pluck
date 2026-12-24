import Foundation
import SwiftUI

/// One export, with everything it needs, as it was when asked for.
struct ExportJob {
    var project: Project
    var settings: EditorRenderSettings
    var audioOnly: Bool
    var size: CGSize
    var fps: Double
    var lengths: [String: Double]

    /// What the Export panel exports: `project` (the whole edit or the in to the out point) with
    /// these settings. The edit is put together at its own size and rate; the settings' resolution
    /// and frame rate are applied when it's encoded.
    @MainActor
    init(_ model: ProjectModel, project: Project, settings: EditorRenderSettings, audioOnly: Bool) {
        self.project = project
        self.settings = settings
        self.audioOnly = audioOnly
        size = model.renderSize
        fps = model.frameRate
        lengths = model.knownLengths
    }
}

/// File ▸ Quick Export: the project with the settings last used in the Export panel, the in to
/// the out point when there is one. Waits its turn behind an export already running.
@MainActor
func quickExport(_ model: ProjectModel, manager: DownloadManager) {
    guard !model.project.clips.isEmpty else { return }
    let defaults = UserDefaults.standard
    let settings = EditorRenderSettings(saved: defaults.string(forKey: "editorRenderSettings") ?? "")
    let project = model.hasRange ? model.project.cut(to: model.range) : model.project
    model.exports.enqueue(ExportJob(model, project: project, settings: settings, audioOnly: defaults.bool(forKey: "projectExportAudio")), manager: manager)
}

/// A project's export: every clip in turn (each fitted to the project's frame), the music mixed
/// under it, the titles drawn in, written with the render settings by ffmpeg from the original
/// files.
@MainActor
@Observable
final class ProjectExports {
    private(set) var progress: Double?
    private(set) var output: URL?
    private(set) var problem: String?
    private(set) var finished: [URL] = []

    /// Exports waiting for the one running.
    private var pending: [(job: ExportJob, manager: DownloadManager)] = []
    /// Exports of this batch that are done (back to none when the queue is empty).
    private(set) var batchDone = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    /// The file being written.
    @ObservationIgnored private var writing: URL?

    /// Pluck quits: ffmpeg ends with it, and leaves no half file.
    private func quit() {
        stopAll()
        if let writing { try? FileManager.default.removeItem(at: EditorExport.partial(writing)) }
    }

    /// How many exports wait behind the one running.
    var queued: Int { pending.count }
    /// The running one and those waiting.
    var jobsLeft: Int { (isRunning ? 1 : 0) + pending.count }

    var isRunning: Bool { progress != nil }

    /// Stops the export running; what was written so far is thrown away. The next one waiting starts.
    func stop() { task?.cancel() }

    /// The Export panel's Stop: this one and those waiting.

    func stopAll() {
        pending = []
        task?.cancel()
    }

    /// Exports it now, or when the ones before it are done. The project is as it is now: editing
    /// afterwards doesn't change it.
    func enqueue(_ job: ExportJob, manager: DownloadManager) {
        pending.append((job, manager))
        startNext()
    }

    private func startNext() {
        while !isRunning, !pending.isEmpty {
            let next = pending.removeFirst()
            run(next.job.project, settings: next.job.settings, audioOnly: next.job.audioOnly, size: next.job.size, fps: next.job.fps,
                lengths: next.job.lengths, manager: next.manager)
            // It couldn't start (files offline, no ffmpeg): the reason stays shown, the rest wait
            // for another go.
            if !isRunning, problem != nil { pending = []; batchDone = 0; break }
        }
    }

    func run(_ project: Project, settings: EditorRenderSettings, audioOnly: Bool, size: CGSize, fps: Double, lengths: [String: Double] = [:],
             manager: DownloadManager) {
        runAll([(project, Folders.sanitize(project.name, fallback: String(localized: "Project")))], settings: settings, audioOnly: audioOnly, size: size, fps: fps, lengths: lengths, manager: manager)
    }

    /// Each clip of the main line as a file of its own (the music and titles under it come
    /// along), numbered in order; only those in `range` when there's one.
    func runEach(_ project: Project, range: ClosedRange<Double>? = nil, settings: EditorRenderSettings, audioOnly: Bool, size: CGSize,
                 fps: Double, lengths: [String: Double] = [:], manager: DownloadManager) {
        var at = 0.0
        var parts: [(Project, String)] = []
        for clip in project.clips {
            defer { at += clip.length }
            var span = at...(at + clip.length)
            if let range {
                guard span.upperBound > range.lowerBound + 0.01, span.lowerBound < range.upperBound - 0.01 else { continue }
                span = max(span.lowerBound, range.lowerBound)...min(span.upperBound, range.upperBound)
            }
            var part = project.cut(to: span)
            // On its own: no dissolve into the clip before or after.
            for index in part.clips.indices { part.clips[index].transitionIn = nil }
            parts.append((part, String(format: "%@ %02d", Folders.sanitize(project.name, fallback: String(localized: "Project")), parts.count + 1)))
        }
        runAll(parts, settings: settings, audioOnly: audioOnly, size: size, fps: fps, lengths: lengths, manager: manager)
    }

    private func runAll(_ jobs: [(project: Project, name: String)], settings: EditorRenderSettings, audioOnly: Bool, size: CGSize, fps: Double,
                        lengths: [String: Double], manager: DownloadManager) {
        let jobs = jobs.filter { !$0.project.clips.isEmpty }
        guard !jobs.isEmpty else { return }
        guard let ffmpeg = manager.tool("ffmpeg"), let ffprobe = manager.tool("ffprobe") else {
            problem = Converting.Failure.noFFmpeg.localizedDescription
            return
        }
        output = nil
        problem = nil
        let missing = jobs.reduce(into: Set<String>()) { $0.formUnion(ProjectModel.missingFiles(in: $1.project)) }
            // (The sound alone needs no LUT.)
            .filter { !audioOnly || !$0.lowercased().hasSuffix(".cube") }
        guard missing.isEmpty else {
            let names = missing.map { ($0 as NSString).lastPathComponent }.sorted()
            problem = String(localized: "Offline: \(names.prefix(3).formatted(.list(type: .and)))\(names.count > 3 ? "…" : "")")
            return
        }
        progress = 0
        let folder = UserDefaults.standard.string(forKey: Prefs.downloadPath) ?? NSHomeDirectory() + "/Downloads"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // (Quitting asks first, by this.)
        let work = "projectExport-\(ObjectIdentifier(self).hashValue)"
        AppDelegate.runningWork[work] = String(localized: "A video is being exported. It won’t be finished.")
        let quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.quit() }
        }
        task = Task {
            var made: [URL] = []
            for (number, job) in jobs.enumerated() {
                guard !Task.isCancelled else { break }
                let output = EditorExport.reserve(folder: folder, name: job.name,
                                                  fileExtension: audioOnly ? settings.audioFile.rawValue : settings.container.fileExtension)
                writing = output
                let done = await render(job.project, to: output, settings: settings, audioOnly: audioOnly, size: size, fps: fps,
                                        lengths: lengths, ffmpeg: ffmpeg, ffprobe: ffprobe) { value in
                    self.progress = (Double(number) + value) / Double(jobs.count)
                }
                // Stopped before ffmpeg ran (a title render failed, cancelled): its reserved part file goes too.
                guard done else { try? FileManager.default.removeItem(at: EditorExport.partial(output)); break }
                self.output = output
                finished.insert(output, at: 0)
                made.append(output)
                _ = manager.addLocalFiles([output])
            }
            manager.saveHistory()
            Self.announce(made, total: jobs.count, problem: problem, cancelled: Task.isCancelled, manager: manager)
            AppDelegate.runningWork[work] = nil
            NotificationCenter.default.removeObserver(quitting)
            writing = nil
            progress = nil
            task = nil
            batchDone += 1
            if pending.isEmpty { batchDone = 0 }
            startNext()
        }
    }

    /// Word that an export is done (or why not), for when Pluck is in the background.
    static func announce(_ made: [URL], total: Int, problem: String?, cancelled: Bool, manager: DownloadManager) {
        guard !cancelled else { return }
        if made.count == total, let first = made.first {
            manager.notify(title: String(localized: "Export done"),
                           body: made.count == 1 ? first.lastPathComponent : String(localized: "\(made.count) files"), files: made)
        } else {
            manager.notify(title: String(localized: "Export stopped"), body: problem ?? String(localized: "\(made.count) of \(total) files were made."), files: made)
        }
    }

    /// One file of the project; true when it's written.
    private func render(_ project: Project, to output: URL, settings: EditorRenderSettings, audioOnly: Bool, size: CGSize, fps: Double,
                        lengths: [String: Double], ffmpeg: String, ffprobe: String, progress: @escaping @MainActor (Double) -> Void) async -> Bool {
        // The titles' videos (rendered once, kept).
        var project = project
        if !audioOnly {
            do {
                project = try await ProjectMotion.rendered(project, size: size, fps: fps, ffmpeg: ffmpeg)
            } catch {
                problem = error.localizedDescription
                return false
            }
        } else {
            for t in (project.tracks ?? []).indices { project.tracks![t].items.removeAll { $0.motion != nil } }
        }
        // What each file has: a picture, sound or both.
        var streams: [String: Set<String>] = [:]
        let items = (project.tracks ?? []).flatMap(\.items).map(\.path)
        for path in Set(project.clips.map(\.path) + project.music.map(\.path) + items) {
            streams[path] = await Self.streams(of: path, ffprobe: ffprobe)
        }
        var subtitleFile: URL?
        let cues = project.subtitlesOn == true ? project.subtitleCues : []
        if !audioOnly, !cues.isEmpty {
            let ass = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-project-\(UUID().uuidString)-subtitles.ass")
            let text = EditorSubtitleFiles.ass(cues, style: project.subtitleLook, width: Int(size.width), height: Int(size.height))
            if (try? text.write(to: ass, atomically: true, encoding: .utf8)) != nil { subtitleFile = ass }
        }
        var assFile: URL?
        if !audioOnly, !project.titles.isEmpty {
            let ass = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-project-\(UUID().uuidString).ass")
            let titles = project.titles.map { SubtitleCue(start: $0.start, end: $0.end, text: $0.text) }
            let text = EditorSubtitleFiles.ass(titles, style: project.titleStyle, width: Int(size.width), height: Int(size.height))
            if (try? text.write(to: ass, atomically: true, encoding: .utf8)) != nil { assFile = ass }
        }
        // Where the music is lowered.
        var speech: [ClosedRange<Double>] = []
        if project.music.contains(where: { $0.duck != nil }) {
            var found: [String: [ClosedRange<Double>]] = [:]
            for path in Set(project.clips.map(\.path) + items) where streams[path]?.contains("audio") == true {
                guard !Task.isCancelled else { return false }
                if let spans = await SpeechFinder.shared.spans(of: path, ffmpeg: ffmpeg) { found[path] = spans }
            }
            speech = Ducking.speech(in: project, fileSpans: { found[$0] })
        }
        // The transitions ffmpeg can't draw, drawn as the viewer draws them.
        let transitionFolder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-transitions-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: transitionFolder) }
        var blended: [Int: URL] = [:]
        var keyed: [UUID: URL] = [:]
        if !audioOnly {
            try? FileManager.default.createDirectory(at: transitionFolder, withIntermediateDirectories: true)
            let even = CGSize(width: Int(size.width) / 2 * 2, height: Int(size.height) / 2 * 2)
            // Keyframed clips, placed frame by frame as the viewer places them.
            let placed = await ProjectKeyframeRender.render(project, streams: streams, lengths: lengths, size: even, fps: fps,
                                                           ffmpeg: ffmpeg, folder: transitionFolder)
            if let failure = placed.problem { problem = failure; return false }
            guard !Task.isCancelled else { return false }
            keyed = placed.files
            let drawn = await ProjectTransitionRender.render(project, streams: streams, lengths: lengths, settings: settings, size: even, fps: fps,
                                                            ffmpeg: ffmpeg, folder: transitionFolder, keyed: keyed)
            if let failure = drawn.problem { problem = failure; return false }
            guard !Task.isCancelled else { return false }
            blended = drawn.files
        }
        // Written as "Name.part.ext", named once whole.
        var made: [[String]] = []
        let arguments = { (hardware: Bool) -> [String] in
            let arguments = Self.arguments(project, streams: streams, lengths: lengths, settings: settings, audioOnly: audioOnly, size: size, fps: fps,
                                           titles: assFile, subtitles: subtitleFile, hardware: hardware, output: EditorExport.partial(output), speech: speech,
                                           blended: blended, keyed: keyed)
            made.append(arguments)
            return arguments
        }
        defer {
            // A long graph's file.
            for arguments in made {
                if let flag = arguments.firstIndex(of: "-/filter_complex") { try? FileManager.default.removeItem(atPath: arguments[flag + 1]) }
            }
        }
        let report: @Sendable (Double) -> Void = { value in Task { @MainActor in progress(value) } }
        let hardware = !audioOnly && settings.hardware && !settings.codec.isProRes
        var outcome = EditorExport.Outcome.stopped
        if !Task.isCancelled { outcome = await EditorExport.run(ffmpeg, arguments(hardware), total: project.duration, progress: report) }
        if outcome.isFailed, hardware, !Task.isCancelled {
            report(0)
            outcome = await EditorExport.run(ffmpeg, arguments(false), total: project.duration, progress: report)
        }
        if outcome.isFailed, ScreenshotMode.scene != nil {
            // Tests: the command, to run by hand.
            let tail = if case .failed(let lines) = outcome { lines } else { "" }
            try? ([ffmpeg] + arguments(false) + ["", tail]).joined(separator: "\n")
                .write(to: FileManager.default.temporaryDirectory.appendingPathComponent("pluck-project-export.txt"), atomically: true, encoding: .utf8)
        }
        if let assFile { try? FileManager.default.removeItem(at: assFile) }
        if let subtitleFile { try? FileManager.default.removeItem(at: subtitleFile) }
        if outcome.isDone, EditorExport.finish(output) {
            // The subtitles as a file too, next to the video.
            if !cues.isEmpty {
                try? EditorSubtitleFiles.srt(cues).write(to: output.deletingPathExtension().appendingPathExtension("srt"), atomically: true, encoding: .utf8)
            }
            return true
        }
        try? FileManager.default.removeItem(at: EditorExport.partial(output))
        // Done but not renamed (its drive went away): couldn't be written.
        problem = outcome.isDone ? String(localized: "The export couldn’t be written.") : EditorExport.readable(outcome)
        return false
    }

    nonisolated private static func streams(of path: String, ffprobe: String) async -> Set<String> {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffprobe)
            process.arguments = ["-v", "error", "-show_entries", "stream=codec_type:stream_disposition=attached_pic", "-of", "csv=p=0", path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            var kinds: Set<String> = []
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let fields = line.split(separator: ",")
                guard let kind = fields.first else { continue }
                // Cover art isn't a picture to show.
                if kind == "video", fields.count > 1, fields[1] == "1" { continue }
                kinds.insert(String(kind))
            }
            // Read here, off the main thread, so the picture chain finds it known.
            if kinds.contains("video") { _ = EditorRenderSettings.transfer(path) }
            return kinds
        }.value
    }

    /// atempo steps that multiply to this speed.
    nonisolated static func tempo(_ speed: Double) -> String {
        var left = speed, steps: [String] = []
        while left > 2 { steps.append("atempo=2"); left /= 2 }
        while left < 0.5 { steps.append("atempo=0.5"); left /= 0.5 }
        steps.append(String(format: "atempo=%.5f", left))
        return steps.joined(separator: ",")
    }

    /// A keyframed clip's frames (drawn by `ProjectKeyframeRender`), untagged like the clips' own (else
    /// ffmpeg converts them from 709 to meet them, shifting their colours).
    nonisolated static func keyedSteps(rate: String, width: Int, height: Int, frames: Int) -> [String] {
        ["setparams=range=unknown:color_primaries=unknown:color_trc=unknown:colorspace=unknown", "fps=\(rate)",
         "scale=\(width):\(height)", "setsar=1", "setpts=PTS-STARTPTS", exactly(frames)]
    }

    /// This many frames, the last one again if there's one too few.
    nonisolated private static func exactly(_ frames: Int) -> String { "tpad=stop=1:stop_mode=clone,trim=end_frame=\(frames)" }

    /// Volume keyframes as an envelope on the sound (after its speed change: the stream's time is
    /// the timeline's, `offset` seconds before the clip's start).
    nonisolated static func volumeKeys(_ clip: ProjectClip, offset: Double) -> String {
        let points = clip.gainPoints(offset: offset, length: clip.length)
        guard !points.isEmpty else { return "" }
        return "," + Ducking.smallFrames + "," + Ducking.ffmpegExpression(points.map { ($0.time, $0.gain) })
    }

    nonisolated static func videoChain(input: String, clip: ProjectClip, k: Int, width: Int, height: Int, rate: String) -> [String] {
        ClipLook.ffmpegChain(input: input, start: clip.start, end: clip.end, length: clip.length, look: clip.look, k: k,
                             width: width, height: height, rate: rate, path: clip.path)
    }

    nonisolated static func arguments(_ project: Project, streams: [String: Set<String>], lengths: [String: Double] = [:], settings: EditorRenderSettings,
                                              audioOnly: Bool, size: CGSize, fps: Double, titles: URL?, subtitles: URL?, hardware: Bool,
                                              output: URL, speech: [ClosedRange<Double>] = [], taps: ProjectTransitionRender.Taps? = nil,
                                              blended: [Int: URL] = [:], keyed: [UUID: URL] = [:]) -> [String] {
        let width = Int(size.width) / 2 * 2, height = Int(size.height) / 2 * 2
        let rate = EditorRenderSettings.rate(fps), pixelFormat = settings.pixelFormat
        func number(_ value: Double) -> String { String(format: "%.6f", value) }
        // The files, each opened where it's first needed. A clip earlier in a file than the one
        // before it opens the file again (seeking there), so ffmpeg never holds the frames in between.
        // (A clip's picture and sound share one. Opened a hair early: a file's own times are rounded, to a millisecond in some.)
        var opened: [(path: String, from: Double, to: Double, last: Double)] = []
        func input(_ path: String, _ start: Double, _ end: Double) -> (index: Int, from: Double) {
            if let i = opened.lastIndex(where: { $0.path == path && ($0.to <= start + 0.001 || $0.last == start) }) {
                opened[i].to = max(opened[i].to, end)
                opened[i].last = start
                return (i, opened[i].from)
            }
            opened.append((path, max(start - ClipLook.early, 0), end, start))
            return (opened.count - 1, opened[opened.count - 1].from)
        }
        var graph: [String] = []
        let clips = project.clips
        // Dissolves take frames from either side of the cut (as the preview does).
        let frames = ProjectFrames(clips, lengths: lengths, fps: fps), overlap = frames.overlap
        // The picture in whole frames, the sound to the sample: each on its own, so neither waits for the other.
        func sample(_ seconds: Double) -> Int { Int((seconds * 48_000).rounded()) }
        var segments: [(video: String, audio: String)] = []
        var clipStart = 0.0
        for (k, clip) in clips.enumerated() {
            let at = clipStart
            clipStart += clip.length
            // The frames either side of one cut only: its two clips' pictures.
            if let taps, k != taps.into - 1, k != taps.into { segments.append(("", "")); continue }
            let kinds = streams[clip.path] ?? []
            let before = overlap[k], after = k + 1 < clips.count ? overlap[k + 1] : 0
            let start = clip.start - before * clip.speed, end = clip.end + after * clip.speed
            let part = frames.segments[k]
            // (A clip shorter than a frame can fall between two: no picture.)
            if !audioOnly, part.count > 0 {
                if kinds.contains("video") {
                    // Stabilized clips' pictures come from their steadied copies.
                    let copy = clip.look?.stabilize == true ? Stabilizer.copy(for: clip.path)?.path : nil
                    // Dips to black or white at the edits, as the preview draws them.
                    var finish: [String] = []
                    if k > 0, let dip = clips[k - 1].dipOut {
                        let half = min(dip.length / 2, clip.length / 2)
                        finish.append("fade=t=in:st=\(number(max(part.before, 0))):d=\(number(half)):color=\(dip.white ? "white" : "black")")
                    }
                    if let dip = clip.dipOut {
                        let half = min(dip.length / 2, clip.length / 2)
                        finish.append("fade=t=out:st=\(number(max(part.before + clip.length - half, 0))):d=\(number(half)):color=\(dip.white ? "white" : "black")")
                    }
                    if let file = keyed[clip.id] {
                        // Placed frame by frame (keyframes), at the export's size already.
                        let (v, _) = input(file.path, 0, Double(part.count) / frames.fps)
                        graph.append("[\(v):v:0]" + (Self.keyedSteps(rate: rate, width: width, height: height, frames: part.count) + finish + ["format=\(pixelFormat)"]).joined(separator: ",") + "[v\(k)]")
                    } else if let freeze = clip.freeze {
                        // One frame, held for the clip's length.
                        let (v, from) = input(copy ?? clip.path, freeze, freeze + 1)
                        graph += ClipLook.ffmpegChain(input: "[\(v):v:0]", start: freeze - from, end: freeze - from + 1, length: Double(part.count) / frames.fps, frames: part.count,
                                                      look: clip.look, k: k, width: width, height: height, rate: rate,
                                                      steadied: copy != nil, finish: finish, hold: Double(part.count) / frames.fps, path: clip.path, pixelFormat: pixelFormat)
                    } else {
                        let (v, from) = input(copy ?? clip.path, max(start, 0), end)
                        graph += ClipLook.ffmpegChain(input: "[\(v):v:0]", start: clip.start - part.before * clip.speed - from, end: end - from,
                                                      length: Double(part.count) / frames.fps, frames: part.count, look: clip.look, k: k, width: width, height: height, rate: rate,
                                                      steadied: copy != nil, finish: finish, path: clip.path, pixelFormat: pixelFormat)
                    }
                } else {
                    graph.append("color=black:s=\(width)x\(height):r=\(rate),trim=end_frame=\(part.count),format=\(pixelFormat)[v\(k)]")
                }
            }
            if taps != nil { segments.append(("[v\(k)]", "")); continue }
            var audio: String
            // Its own sound, unless it was taken off to a track of its own or it's a held frame.
            if kinds.contains("audio"), clip.ownAudio != false, clip.freeze == nil {
                let (i, from) = input(clip.path, max(start, 0), end)
                audio = "[\(i):a:0]atrim=start=\(number(start - from)):end=\(number(end - from)),asetpts=PTS-STARTPTS,volume=\(number(clip.look?.isKeyed(.volume) == true ? 1 : clip.volume))"
                // Faster or slower, at the same pitch (atempo goes from half to double speed per step).
                if clip.speed != 1 { audio += "," + tempo(clip.speed) }
                audio += Self.volumeKeys(clip, offset: before)
            } else {
                audio = "anullsrc=r=48000:cl=stereo"
            }
            let fade = fades(clip.fadeIn, clip.fadeOut, over: clip.length)
            if fade.in > 0 { audio += ",afade=t=in:st=\(number(before)):d=\(number(fade.in))" }
            if fade.out > 0 { audio += ",afade=t=out:st=\(number(before + max(clip.length - fade.out, 0))):d=\(number(fade.out))" }
            // A transition's sound cut at the cut: silent on the far side of it (the two then added, unfaded).
            if before > 0, clip.transitionIn?.sound == .cut { audio += ",volume=0:enable='lt(t,\(number(before)))'" }
            if after > 0, clips[k + 1].transitionIn?.sound == .cut { audio += ",volume=0:enable='gte(t,\(number(before + clip.length)))'" }
            let samples = sample(at + clip.length + after) - sample(at - before)
            graph.append(audio + ",aformat=sample_rates=48000:channel_layouts=stereo,apad,atrim=end_sample=\(samples)[a\(k)]")
            segments.append((audioOnly || part.count == 0 ? "" : "[v\(k)]", "[a\(k)]"))
        }
        if let taps {
            // The outgoing clip's last frames and the incoming one's first, for `blend`.
            let blend = frames.segments[taps.into].blend, tail = frames.segments[taps.into - 1].count
            let tag = "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709"
            graph.append("[v\(taps.into - 1)]trim=start_frame=\(max(tail - blend, 0)),setpts=PTS-STARTPTS,\(tag)[ta]")
            graph.append("[v\(taps.into)]trim=end_frame=\(blend),setpts=PTS-STARTPTS,\(tag)[tb]")
            var inputs: [String] = []
            for file in opened {
                if file.from > 0 { inputs += ["-ss", number(file.from)] }
                inputs += ["-t", number(file.to - file.from + 1), "-i", file.path]
            }
            let prores = ["-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", "-color_primaries", "bt709", "-color_trc", "bt709",
                          "-colorspace", "bt709", "-an"]
            return ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1"] + inputs + ["-filter_complex", graph.joined(separator: ";"),
                    "-map", "[ta]"] + prores + [taps.a.path, "-map", "[tb]"] + prores + [taps.b.path]
        }
        // Runs of clips cut together, joined to the next run by a dissolve.
        var runs: [(video: String, audio: String, first: Int, frames: Int)] = []
        var start = 0
        for k in 1...clips.count where k == clips.count || overlap[k] > 0 {
            let run = segments[start..<k], pictures = run.map(\.video).filter { !$0.isEmpty }
            let label = "r\(runs.count)"
            // Picture and sound joined each on its own: together, the shorter of the two waits at every cut.
            if pictures.count > 1 { graph.append("\(pictures.joined())concat=n=\(pictures.count):v=1:a=0,fps=\(rate)[\(label)v]") }
            if run.count > 1 { graph.append("\(run.map(\.audio).joined())concat=n=\(run.count):v=0:a=1[\(label)a]") }
            runs.append((pictures.count > 1 ? "[\(label)v]" : pictures.first ?? "", run.count > 1 ? "[\(label)a]" : run.first!.audio,
                         start, frames.segments[start..<k].reduce(0) { $0 + $1.count }))
            start = k
        }
        var video = runs[0].video, audio = runs[0].audio, made = runs[0].frames
        for (r, run) in runs.enumerated().dropFirst() {
            // The run's first clip has the transition into it.
            let blend = frames.segments[run.first].blend, seconds = Double(blend) / frames.fps
            if !audioOnly {
                let transition = clips[run.first].transitionIn ?? ProjectTransition(kind: .dissolve, length: seconds)
                let offset = max(made - blend, 0)
                if let file = blended[run.first] {
                    // Drawn by `blend` (as the viewer draws it): A up to the overlap, those frames, then the rest of B.
                    let (i, _) = input(file.path, 0, seconds)
                    graph.append("\(video)trim=end_frame=\(offset),setpts=PTS-STARTPTS[xp\(r)]")
                    // Untagged like the clips' frames (else ffmpeg converts it from 709 to meet them, shifting its colours).
                    graph.append("[\(i):v:0]setparams=range=unknown:color_primaries=unknown:color_trc=unknown:colorspace=unknown,fps=\(rate),"
                                 + "scale=\(width):\(height),setsar=1,format=\(pixelFormat),setpts=PTS-STARTPTS,\(Self.exactly(blend))[xm\(r)]")
                    graph.append("\(run.video)trim=start_frame=\(blend),setpts=PTS-STARTPTS[xn\(r)]")
                    graph.append("[xp\(r)][xm\(r)][xn\(r)]concat=n=3:v=1:a=0,fps=\(rate)[x\(r)v]")
                } else {
                    graph.append("\(video)\(run.video)xfade=transition=\(ProjectTransitions.native(transition) ?? "fade"):duration=\(number(seconds)):offset=\(number(Double(offset) / frames.fps))[x\(r)v]")
                }
                video = "[x\(r)v]"
            }
            let cut = clips[run.first].transitionIn?.sound == .cut ? ":c1=nofade:c2=nofade" : ""
            let at = clips[..<run.first].reduce(0) { $0 + $1.length }
            graph.append("\(audio)\(run.audio)acrossfade=ns=\(sample(at + overlap[run.first]) - sample(at - overlap[run.first]))\(cut)[x\(r)a]")
            audio = "[x\(r)a]"
            made += run.frames - blend
        }
        // The picture so far (each layer laid over it gives a new one).
        var picture = video
        graph.append("\(audio)anull[ac]")
        // Pictures laid over the main line, each from its moment on, see-through around it.
        if !audioOnly {
            var layer = 0
            for track in project.tracks ?? [] where track.kind == .video && !track.hidden {
                for item in track.items where streams[item.path]?.contains("video") == true {
                    let k = 10_000 + layer
                    let at = item.at ?? 0
                    let part = frames.segment(from: at, to: at + item.length)
                    guard part.count > 0 else { continue }
                    var finish: [String] = []
                    if item.fadeIn > 0 { finish.append("fade=t=in:st=0:d=\(number(item.fadeIn)):alpha=1") }
                    if item.fadeOut > 0 { finish.append("fade=t=out:st=\(number(max(part.before + item.length - item.fadeOut, 0))):d=\(number(item.fadeOut)):alpha=1") }
                    if let file = keyed[item.id] {
                        let (v, _) = input(file.path, 0, Double(part.count) / frames.fps)
                        let clearFormat = pixelFormat.hasPrefix("yuva") ? pixelFormat : "yuva" + pixelFormat.dropFirst(3)
                        graph.append("[\(v):v:0]" + (Self.keyedSteps(rate: rate, width: width, height: height, frames: part.count) + ["format=\(clearFormat)"] + finish).joined(separator: ",") + "[v\(k)]")
                    } else {
                        let (v, from) = input(item.path, item.start, item.end)
                        graph += ClipLook.ffmpegChain(input: "[\(v):v:0]", start: item.start - part.before * item.speed - from, end: item.end - from,
                                                      length: Double(part.count) / frames.fps, frames: part.count,
                                                      look: item.look, k: k, width: width, height: height, rate: rate, finish: finish, clear: true, path: item.path,
                                                      pixelFormat: pixelFormat)
                    }
                    graph.append("[v\(k)]setpts='round(PTS+\(part.first)/(\(rate))/TB)'[o\(layer)]")
                    // On from half a frame before its first frame to half a frame before the one after its last (never on a rounding).
                    let on = (Double(part.first) - 0.5) / frames.fps, off = (Double(part.first + part.count) - 0.5) / frames.fps
                    graph.append("\(picture)[o\(layer)]overlay=x=0:y=0:eof_action=pass\(pixelFormat == "yuv420p" ? "" : ":format=auto"):enable='between(t,\(number(on)),\(number(off)))'[l\(layer)]")
                    picture = "[l\(layer)]"
                    layer += 1
                }
            }
        }
        // The music under the clips.
        var mixed = "[ac]"
        for (m, song) in project.music.enumerated() {
            let length = min(song.length, max(project.duration - song.at, 0))
            guard length > 0, streams[song.path]?.contains("audio") == true else { continue }
            let (i, from) = input(song.path, song.start, song.start + length)
            let delay = Int(song.at * 1000)
            let songFade = fades(max(song.fadeIn, 0.01), max(song.fadeOut, 0.01), over: length)
            // Lowered under speech: after the delay, so the stream's time is the timeline's.
            var ducked = ""
            if let duck = song.duck {
                let env = Ducking.envelope(Ducking.spans(speech, near: song.at, length: length), amountDB: duck)
                if !env.isEmpty { ducked = "," + Ducking.smallFrames + "," + Ducking.ffmpegExpression(env.map { ($0.time, $0.gain) }) }
            }
            graph.append("[\(i):a:0]atrim=start=\(number(song.start - from)):end=\(number(song.start + length - from)),asetpts=PTS-STARTPTS,"
                         + "volume=\(number(song.volume)),afade=t=in:d=\(number(songFade.in)),"
                         + "afade=t=out:st=\(number(max(length - songFade.out, 0))):d=\(number(songFade.out)),"
                         + "adelay=\(delay)|\(delay),aformat=sample_rates=48000:channel_layouts=stereo\(ducked)[m\(m)]")
            mixed += "[m\(m)]"
        }
        var sound = 0
        for track in project.tracks ?? [] where !track.muted && !track.hidden {
            for item in track.items where item.ownAudio != false && streams[item.path]?.contains("audio") == true {
                let (i, from) = input(item.path, item.start, item.end)
                let delay = Int((item.at ?? 0) * 1000)
                var chain = "[\(i):a:0]atrim=start=\(number(item.start - from)):end=\(number(item.end - from)),asetpts=PTS-STARTPTS,volume=\(number(item.look?.isKeyed(.volume) == true ? 1 : item.volume))"
                if item.speed != 1 { chain += "," + tempo(item.speed) }
                chain += Self.volumeKeys(item, offset: 0)
                let fade = fades(item.fadeIn, item.fadeOut, over: item.length)
                if fade.in > 0 { chain += ",afade=t=in:d=\(number(fade.in))" }
                if fade.out > 0 { chain += ",afade=t=out:st=\(number(max(item.length - fade.out, 0))):d=\(number(fade.out))" }
                graph.append(chain + ",adelay=\(delay)|\(delay),aformat=sample_rates=48000:channel_layouts=stereo[s\(sound)]")
                mixed += "[s\(sound)]"
                sound += 1
            }
        }
        let pieces = mixed.components(separatedBy: "][").count
        graph.append(pieces > 1 ? "\(mixed)amix=inputs=\(pieces):normalize=0:duration=first[aout]" : "[ac]anull[aout]")
        if !audioOnly {
            // Looks over parts of the timeline, on everything under them (not the titles).
            var chain = ProjectAdjustment.ffmpegSteps(project.adjustments ?? [])
            if let subtitles { chain.append("ass=\(EditorSubtitleFiles.filterPath(subtitles))") }
            if let titles { chain.append("ass=\(EditorSubtitleFiles.filterPath(titles))") }
            chain += settings.filters
            graph.append(picture + (chain.isEmpty ? "null" : chain.joined(separator: ",")) + "[v]")
        }
        var inputs: [String] = []
        for file in opened {
            // Many files open at once: fewer decoding threads each (only one decodes at a time).
            if opened.count > 24 { inputs += ["-threads", "2"] }
            if file.from > 0 { inputs += ["-ss", number(file.from)] }
            inputs += ["-t", number(file.to - file.from + 1), "-i", file.path]
        }
        // A long graph (a long talk's ducking) goes in a file: the command line has a limit.
        var filter = ["-filter_complex", graph.joined(separator: ";")]
        if filter[1].utf8.count > 100_000 {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-graph-\(UUID().uuidString).txt")
            if (try? filter[1].write(to: file, atomically: true, encoding: .utf8)) != nil { filter = ["-/filter_complex", file.path] }
        }
        var arguments = ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1"] + inputs + filter
        if !audioOnly {
            arguments += ["-map", "[v]"] + settings.videoArguments(source: CGSize(width: width, height: height), sourceFPS: fps,
                                                                    length: project.duration, hardware: hardware)
        }
        arguments += ["-map", "[aout]"] + (audioOnly ? settings.audioOnlyArguments : settings.audioArguments)
        if ["mp4", "mov", "m4a"].contains(output.pathExtension.lowercased()) { arguments += ["-movflags", "+faststart"] }
        return arguments + [output.path]
    }
}
