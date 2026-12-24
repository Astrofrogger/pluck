import AVFoundation
import CoreImage
import SwiftUI
import Vision

/// A clip on a project's timeline: a stretch of a video (or song) on this Mac, played in turn
/// with the others.
struct ProjectClip: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    /// Where in the file it starts and ends (seconds).
    var start: Double
    var end: Double
    var volume = 1.0
    var fadeIn = 0.0
    var fadeOut = 0.0
    /// What it is in the story, when the story finder put it there.
    var title: String?
    var role: StoryBeat.Role?
    /// Its picture: size, place, turn, crop, opacity, speed (as DaVinci Resolve's inspector).
    var look: ClipLook?
    /// A dip to black or white at its end (into the next clip).
    var dipOut: ProjectDip?
    /// Where it starts on the timeline: only for clips on an extra track (the main line's
    /// follow one another).
    var at: Double?
    /// Clips that move together (a picture and the sound taken off it).
    var link: UUID?
    /// How far after the start of its linked clip an item on a track sits (nil: at its start).
    var linkOffset: Double?
    /// false: its sound was taken off to an audio track (nil: it plays its own).
    var ownAudio: Bool?
    /// A held frame: the file's picture at this time, for the clip's length.
    var freeze: Double?
    /// How the clip before it goes into it.
    var transitionIn: ProjectTransition?
    /// A title from a motion template (an item on a track): drawn, not read from `path`.
    var motion: ProjectMotion?

    var speed: Double { look?.speed ?? 1 }
    /// How long it lasts on the timeline (its part of the file, at its speed).
    var length: Double { max(end - start, 0) / speed }
    var file: URL { URL(fileURLWithPath: path) }
    var name: String { title ?? file.deletingPathExtension().lastPathComponent }
}

extension ProjectClip {
    // Saved before a field existed: it keeps its default (projects never vanish after an update).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        id = value(.id, UUID()); path = try c.decode(String.self, forKey: .path)
        start = value(.start, 0); end = value(.end, 0); volume = value(.volume, 1); fadeIn = value(.fadeIn, 0); fadeOut = value(.fadeOut, 0)
        title = value(.title, nil as String?); role = value(.role, nil as StoryBeat.Role?); look = value(.look, nil as ClipLook?)
        dipOut = value(.dipOut, nil as ProjectDip?)
        at = value(.at, nil as Double?); link = value(.link, nil as UUID?); linkOffset = value(.linkOffset, nil as Double?); ownAudio = value(.ownAudio, nil as Bool?)
        freeze = value(.freeze, nil as Double?); transitionIn = value(.transitionIn, nil as ProjectTransition?)
        motion = value(.motion, nil as ProjectMotion?)
    }
}

/// A dip at an edit: the picture fades to a colour and back up into the next clip, half on each
/// side (the timing stays as it is).
struct ProjectDip: Codable, Hashable, Sendable {
    var white = false
    var length = 0.8

    /// How far into the colour the picture is (0…1) this far into a clip of this length, given the
    /// dips at its start and end.
    static func amount(at t: Double, length: Double, dipIn: ProjectDip?, dipOut: ProjectDip?) -> (Double, Bool)? {
        if let dipOut {
            let half = min(dipOut.length / 2, length / 2)
            if half > 0, t > length - half { return (min((t - (length - half)) / half, 1), dipOut.white) }
        }
        if let dipIn {
            let half = min(dipIn.length / 2, length / 2)
            if half > 0, t < half { return (max(1 - t / half, 0), dipIn.white) }
        }
        return nil
    }
}

/// Music under the clips: a song (or any sound), from a point in the timeline.
struct ProjectMusic: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    /// Where it starts on the timeline, and the part of the song used.
    var at: Double
    var start: Double
    var end: Double
    var volume = 0.35
    var fadeIn = 1.0
    var fadeOut = 2.0
    /// How far the song drops while someone speaks, in dB (negative). nil: it doesn't.
    var duck: Double?

    var length: Double { max(end - start, 0) }
    var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

extension ProjectMusic {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        id = value(.id, UUID()); path = try c.decode(String.self, forKey: .path)
        at = value(.at, 0); start = value(.start, 0); end = value(.end, 0)
        volume = value(.volume, 0.35); fadeIn = value(.fadeIn, 1); fadeOut = value(.fadeOut, 2)
        duck = value(.duck, nil as Double?)
    }
}

/// Words on the picture for a while: a title, a name, a caption.
struct ProjectTitle: Codable, Identifiable, Hashable {
    var id = UUID()
    var text: String
    var start: Double
    var end: Double
}

extension ProjectTitle {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        start = (try? c.decodeIfPresent(Double.self, forKey: .start)) ?? 0
        end = (try? c.decodeIfPresent(Double.self, forKey: .end)) ?? 0
    }
}

/// A project: several clips (from one file or many) on a timeline, with music and titles.
struct Project: Codable, Identifiable {
    var id = UUID()
    var name: String
    /// The folder it's filed in on the Edit page (nil: at the top).
    var folder: UUID?
    /// When it was put in the project manager's Trash (nil: not there). Put Back clears it.
    var trashed: Date?
    var created = Date.now
    var modified = Date.now
    var clips: [ProjectClip] = []
    /// Every file added to the project, also those not on the timeline (now or any more).
    var media: [String]?
    var music: [ProjectMusic] = []
    var titles: [ProjectTitle] = []
    /// Subtitles: made from each clip's transcript (so they follow the clips), with the lines
    /// changed by hand kept here by file and time ("" for a line taken out).
    var subtitlesOn: Bool?
    var subtitleEdits: [String: String]?
    var subtitleStyle: SubtitleStyle?
    /// The language they're in ("" or nil: as spoken), when the transcript has a translation.
    var subtitleLanguage: String?
    /// The frame's shape when it isn't the clips' own ("9:16", "1:1", "4:5").
    var aspect: String?
    /// The file this project was opened from, when it's that file's own edit (a file opened on
    /// the Edit page is a project of its clips). Not listed with the projects made by hand.
    var origin: String?
    /// Lanes over and beside the main line of clips.
    var tracks: [ProjectTrack]?
    var markers: [ProjectMarker]?
    /// A part of the timeline to play, loop or export (timeline seconds).
    var inPoint: Double?
    var outPoint: Double?
    /// Subtitles written or timed by hand, per file in the file's own time (they then replace
    /// the transcript's lines for that file).
    var fileSubtitles: [String: [SubtitleCue]]?
    /// Looks over parts of the timeline, applied in order over everything under them.
    var adjustments: [ProjectAdjustment]?
    /// The DaVinci Resolve timeline it was last sent to (to bring the edit back from).
    var resolveTimeline: ResolveLink?
    var titleStyle: SubtitleStyle = {
        var style = SubtitleStyle()
        style.y = 0.5
        style.scale = 1.6
        style.box = false
        style.shadow = 3
        return style
    }()

    var duration: Double { clips.reduce(0) { $0 + $1.length } }


    /// The project's files: those added, and any on the timeline, each once.
    var files: [String] {
        var seen: Set<String> = []
        return ((media ?? []) + clips.map(\.path)).filter { seen.insert($0).inserted }
    }
}

extension Project {
    // Saved before a field existed: it keeps its default. A clip or title that can't be read is
    // left out rather than losing the whole project.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        func list<T: Decodable>(_ key: CodingKeys) -> [T] {
            (try? c.decodeIfPresent([Lenient<T>].self, forKey: key))?.compactMap(\.value) ?? []
        }
        id = value(.id, UUID()); name = value(.name, String(localized: "Project")); folder = value(.folder, nil as UUID?)
        trashed = value(.trashed, nil as Date?)
        created = value(.created, Date.now); modified = value(.modified, Date.now)
        clips = list(.clips); media = value(.media, nil as [String]?); music = list(.music); titles = list(.titles)
        subtitlesOn = value(.subtitlesOn, nil as Bool?); subtitleEdits = value(.subtitleEdits, nil as [String: String]?)
        subtitleStyle = value(.subtitleStyle, nil as SubtitleStyle?); subtitleLanguage = value(.subtitleLanguage, nil as String?)
        aspect = value(.aspect, nil as String?)
        origin = value(.origin, nil as String?); tracks = value(.tracks, nil as [ProjectTrack]?)
        markers = value(.markers, nil as [ProjectMarker]?)
        inPoint = value(.inPoint, nil as Double?); outPoint = value(.outPoint, nil as Double?)
        fileSubtitles = value(.fileSubtitles, nil as [String: [SubtitleCue]]?)
        adjustments = value(.adjustments, nil as [ProjectAdjustment]?)
        resolveTimeline = value(.resolveTimeline, nil as ResolveLink?)
        if let style = value(.titleStyle, nil as SubtitleStyle?) { titleStyle = style }
    }
}

/// A fade in and out over a length, never overlapping (shared out when they'd add up to more).
func fades(_ fadeIn: Double, _ fadeOut: Double, over length: Double) -> (in: Double, out: Double) {
    let a = min(max(fadeIn, 0), length), b = min(max(fadeOut, 0), length)
    guard a + b > length, a + b > 0 else { return (a, b) }
    return (length * a / (a + b), length * b / (a + b))
}

/// One item of a list that may not read (it's then nil, and the rest still do).
private struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// A project's subtitle line: where it is on the timeline, and which line of which file it is.
struct ProjectSubtitle: Identifiable, Hashable {
    // A line can show twice (its file used in two clips): the key is shared, the place isn't.
    var id: String { "\(key)@\(String(format: "%.3f", start))" }
    let key: String
    var start: Double
    var end: Double
    var text: String
    var edited: Bool
}

extension Project {
    /// The subtitles as they fall on the timeline now: each clip's transcript lines, cut to the
    /// part used, at its speed, with the changes made by hand.
    @MainActor func subtitles(includingRemoved: Bool = false) -> [ProjectSubtitle] {
        var result: [ProjectSubtitle] = []
        var at = 0.0
        var transcripts: [String: Transcript] = [:]
        let edits = subtitleEdits ?? [:]
        for clip in clips {
            defer { at += clip.length }
            // A held frame says nothing (its start and end aren't the file's time).
            guard clip.freeze == nil else { continue }
            var lines: [(start: Double, end: Double, text: String)]
            if let cues = fileSubtitles?[clip.path] {
                // Lines written or timed by hand for the file.
                lines = cues.map { ($0.start, $0.end, $0.text) }
            } else if let transcript = transcripts[clip.path] ?? TranscriptStore.find(forFile: clip.path) {
                transcripts[clip.path] = transcript
                lines = Self.transcriptLines(transcript, language: subtitleLanguage)
            } else {
                continue
            }
            lines = lines.filter { $0.end > clip.start + 0.05 && $0.start < clip.end - 0.05 }
            for line in lines {
                let key = "\(clip.path)|\(String(format: "%.2f", line.start))"
                let start = at + (max(line.start, clip.start) - clip.start) / clip.speed
                let end = at + (min(line.end, clip.end) - clip.start) / clip.speed
                guard end - start > 0.15 else { continue }
                let edit = edits[key]
                if edit == "", !includingRemoved { continue }
                result.append(ProjectSubtitle(key: key, start: start, end: end,
                                              text: edit ?? Glossary.correct(line.text, terms: Glossary.shared.terms), edited: edit != nil))
            }
        }
        return result
    }

    /// A transcript's lines as subtitles (in a translation, when one is chosen and there).
    @MainActor static func transcriptLines(_ transcript: Transcript, language: String?) -> [(start: Double, end: Double, text: String)] {
        if let language, !language.isEmpty, let translation = transcript.translations?[language] {
            return translation.lines.map { ($0.s, $0.e, Transcript.twoLines($0.t)) }
        }
        return transcript.cues(maxCharacters: 84, maxDuration: 6).map { ($0.start, $0.end, Transcript.twoLines($0.text)) }
    }

    @MainActor var subtitleCues: [SubtitleCue] { subtitles().map { SubtitleCue(start: $0.start, end: $0.end, text: $0.text) } }

    var subtitleLook: SubtitleStyle { subtitleStyle ?? SubtitleStyle() }
}

/// Where projects are kept: one file each, in Pluck's folder.
enum ProjectStore {
    /// (Settable for tests, which use a folder of their own.)
    static var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Pluck/Projects", isDirectory: true)

    static func url(for id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).pluckproject") }

    /// The still the project manager shows: the frame at the playhead when it was last saved or closed.
    static func thumbnail(for id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).jpg") }

    /// The project, or nil. A file that can't be read at all is put aside (".broken") rather than
    /// left to vanish from the list without a trace.
    static func load(_ id: UUID) -> Project? {
        let file = url(for: id)
        guard let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(Project.self, from: data)
        } catch {
            // (Its own name each time: an earlier one is never written over.)
            let aside = file.appendingPathExtension("\(Int(Date.now.timeIntervalSince1970 * 1000)).broken")
            try? FileManager.default.moveItem(at: file, to: aside)
            return nil
        }
    }

    /// Writes the project (atomic: the last good file stays until the new one is complete).
    static func write(_ project: Project) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(project).write(to: url(for: project.id), options: .atomic)
    }

    static func save(_ project: Project) { try? write(project) }

    /// Folders to keep projects in order.
    struct Folder: Codable, Identifiable, Hashable {
        var id = UUID()
        var name: String
        /// The folder it's in (nil: at the top).
        var parent: UUID?
    }

    private static var foldersFile: URL { folder.appendingPathComponent("folders.json") }

    static func folders() -> [Folder] {
        guard let data = try? Data(contentsOf: foldersFile) else { return [] }
        return (try? JSONDecoder().decode([Folder].self, from: data)) ?? []
    }

    static func saveFolders(_ folders: [Folder]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(folders).write(to: foldersFile, options: .atomic)
    }

    /// Changes a project that isn't open (an open one changes through its model).
    static func update(_ id: UUID, _ body: (inout Project) -> Void) {
        guard var project = load(id) else { return }
        body(&project)
        save(project)
    }

    /// Moves the project's file (and its still) to the Trash on the Mac; where the file went, or nil.
    @discardableResult
    static func trash(_ id: UUID) -> URL? {
        try? FileManager.default.trashItem(at: thumbnail(for: id), resultingItemURL: nil)
        var moved: NSURL?
        try? FileManager.default.trashItem(at: url(for: id), resultingItemURL: &moved)
        return moved as URL?
    }

    static func all() -> [Project] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "pluckproject" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent).flatMap(load) }
            .sorted { $0.modified > $1.modified }
    }
}

/// A project being edited: the timeline, a player for it (an AVFoundation composition of the
/// clips, music and their volumes, rebuilt after every change), what's selected, and undo.
@MainActor
@Observable
final class ProjectModel {
    /// The story being laid out (kept here, so leaving the project and coming back shows it).
    var storyFinding = false
    var storyProgress = 0.0
    var storyProblem: String?
    var storyPassages: [ProjectStory.Passage] = []
    var sendingToResolve = false
    /// Each file's picture size (turned upright), for the viewer's on-screen controls.
    var pictureSizes: [String: CGSize] = [:]

    private(set) var project: Project
    let player = AVPlayer()
    let exports = ProjectExports()

    private(set) var time: Double = 0
    private(set) var rate: Float = 0
    var isPlaying: Bool { rate != 0 }
    /// Choosing another clip drops the keyframes chosen on the lane.
    var selected: Set<UUID> = [] { didSet { if selected != oldValue { selectedKeys = [] } } }
    var selectedTitle: UUID?
    /// Keyframes chosen on the timeline's keyframe lane (of the selected clip).
    var selectedKeys: Set<UUID> = []
    /// What went wrong putting something from a library into the edit (a title that couldn't be drawn).
    var libraryProblem: String?
    var tool: EditTool = .select
    var snapping = true
    /// The picture's size (from the first clip).
    private(set) var renderSize = CGSize(width: 1920, height: 1080)
    private(set) var frameRate: Double = 25
    /// Small pictures of each clip's file, by path, for the timeline.
    private(set) var thumbnails: [String: [NSImage]] = [:]
    /// How long each file is (for trimming).
    private(set) var fileLengths: [String: Double] = [:]
    private(set) var preparing: String?
    /// The files the project uses that aren't there (moved, or on a drive that isn't connected).
    private(set) var missing: Set<String> = []
    /// Each file's sound as peaks across the whole file (by path), for the clips' waveforms.
    private(set) var peaks: [String: [Float]] = [:]
    @ObservationIgnored private var loadingPeaks: Set<String> = []
    /// Each song's beats and bars (by path), found in the background.
    private(set) var beatMaps: [String: MusicMap] = [:]
    @ObservationIgnored private var findingBeats: Set<String> = []
    /// Speech on the timeline, while a song is set to lower under it (for the preview and the lane).
    private(set) var speech: [ClosedRange<Double>] = []
    /// Speech found from the sound of files without a transcript (by path, in the file's seconds).
    @ObservationIgnored private var speechInFiles: [String: [ClosedRange<Double>]] = [:]
    @ObservationIgnored private var findingSpeech: Set<String> = []

    @ObservationIgnored private var history: [Project] = []
    @ObservationIgnored private var future: [Project] = []
    /// The project as it was when a drag began (sliders, handles): what undo goes back to once
    /// the drag ends, rather than its last step.
    @ObservationIgnored private(set) var beforeDrag: Project?
    /// The titles' videos being rendered in the background.
    @ObservationIgnored var titleRender: Task<Void, Never>?
    /// A title's typing or colour picking, made one undo step once it pauses.
    @ObservationIgnored var motionCommit: Task<Void, Never>?
    /// The same for a plain title's words.
    @ObservationIgnored var titleCommit: Task<Void, Never>?
    /// The same for the titles' and subtitles' look.
    @ObservationIgnored private var styleCommit: Task<Void, Never>?
    /// Closed (its tab gone): nothing more is changed or saved.
    @ObservationIgnored private(set) var closed = false
    /// Each file seen in its own time (for the transcript and AI panels), kept while it's open.
    @ObservationIgnored private var focuses: [String: FileFocus] = [:]

    func focus(_ path: String) -> FileFocus {
        if let focus = focuses[path] { return focus }
        let focus = FileFocus(path: path, model: self)
        focuses[path] = focus
        return focus
    }

    /// A change while dragging: shown at once, remembered for undo when the drag ends.
    func dragging() { if beforeDrag == nil { beforeDrag = project } }
    /// A drag ended without changing anything: nothing to remember for undo.
    func endDrag() { beforeDrag = nil }
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var playable: [String: URL] = [:]

    init(project: Project) {
        self.project = project
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                // An item not ready yet reports no time (NaN): keep the last one.
                guard let self, time.seconds.isFinite else { return }
                self.time = min(max(time.seconds, 0), self.duration)
                self.rate = self.player.rate
            }
        }
        rebuild()
        // A drive connected or gone, or back from another app: look for the files again.
        let center = NSWorkspace.shared.notificationCenter
        driveObservers = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkMissing() }
            }
        }
        driveObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMissing() }
        })
        // Whatever's waiting is written when Pluck quits.
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    @ObservationIgnored private var quitObserver: Any?
    @ObservationIgnored private var driveObservers: [Any] = []

    var duration: Double { project.duration }
    /// What the timeline is drawn across: the main line, or further where the tracks reach (a project of only tracks, as Sync Cameras makes).
    var span: Double { max(duration, (project.tracks ?? []).flatMap(\.items).map { ($0.at ?? 0) + $0.length }.max() ?? 0) }
    /// (Exact for the NTSC rates too: an hour of 29.97 is a tenth of a millisecond off otherwise, enough for the frame before.)
    var frame: Double { MediaFile.frameDuration(frameRate).seconds }

    /// A moment as Core Media counts it: to 1/120000 s, whole for a frame of every rate (600 isn't for 23.976, 29.97 and 59.94),
    /// and rounded (made from seconds, Core Media cuts off, and that is the frame before).
    nonisolated static func cmTime(_ seconds: Double) -> CMTime {
        seconds.isFinite ? CMTime(value: Int64((seconds * 120_000).rounded()), timescale: 120_000) : .zero
    }
    var canUndo: Bool { !history.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    /// Where each clip starts on the timeline.
    var offsets: [Double] {
        var at = 0.0
        return project.clips.map { clip in defer { at += clip.length }; return at }
    }

    /// The clip at a time on the timeline, and how far into it.
    func clip(at seconds: Double) -> (index: Int, into: Double)? {
        var at = 0.0
        for (index, clip) in project.clips.enumerated() {
            if seconds < at + clip.length || index == project.clips.count - 1 { return (index, min(max(seconds - at, 0), clip.length)) }
            at += clip.length
        }
        return nil
    }

    func close() {
        flush()
        // (Saved just now: a late title commit or render mustn't write it again once it's closed.)
        motionCommit?.cancel()
        titleCommit?.cancel()
        styleCommit?.cancel()
        titleRender?.cancel()
        rebuildTask?.cancel()
        // Edits still on their way (a file being read) mustn't write it again once it's closed.
        closed = true
        saveThumbnail(force: true)
        pruneTitleRenders()
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        quitObserver = nil
        for observer in driveObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        driveObservers = []
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - Changing (all undoable)

    /// Every change goes through here: remembered for undo, saved, and played back.
    func change(_ body: (inout Project) -> Void) {
        guard !closed else { return }
        remember(beforeDrag ?? project)
        beforeDrag = nil
        future = []
        body(&project)
        Self.followLinks(&project)
        project.modified = .now
        save()
        rebuild()
    }

    /// A step of a drag: shown at once, remembered for undo when the drag ends.
    func changeWhileDragging(_ body: (inout Project) -> Void) {
        dragging()
        body(&project)
        Self.followLinks(&project)
        rebuildSoon()
    }

    /// Not an edit (setting a file's project up): not undoable.
    func setUp(_ body: (inout Project) -> Void) {
        body(&project)
        project.modified = .now
        save()
        rebuild()
    }

    /// A step to undo; the last 100 are kept.
    private func remember(_ step: Project) {
        history.append(step)
        if history.count > 100 { history.removeFirst() }
    }

    func undo() {
        settleStyle()
        guard let last = history.popLast() else { return }
        beforeDrag = nil
        future.append(project)
        step(to: last)
        save()
        rebuild()
    }

    func redo() {
        guard let next = future.popLast() else { return }
        beforeDrag = nil
        remember(project)
        step(to: next)
        save()
        rebuild()
    }

    /// Its name and folder aren't edits either: they stay as they are now.
    private func step(to other: Project) {
        var other = other
        other.name = project.name
        other.folder = project.folder
        other.resolveTimeline = Self.link(keeping: project.resolveTimeline, stepping: other.resolveTimeline)
        project = other
    }

    /// Sending to DaVinci isn't an edit: undo and redo keep the timeline it went to. What came back
    /// from that same timeline is part of the merge, though, so it steps with it.
    private static func link(keeping current: ResolveLink?, stepping other: ResolveLink?) -> ResolveLink? {
        guard let current, let other, other.id == current.id else { return current }
        return other
    }

    func rename(_ name: String) {
        project.name = name
        save()
    }

    func file(in folder: UUID?) {
        project.folder = folder
        save()
    }

    // MARK: - Saving

    /// Why the last save didn't work (shown in the project), nil when it did.
    private(set) var saveProblem: String?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailMade = Date.distantPast

    /// Saves a moment later (a drag is one write), or straight away with `now`.
    func save(now: Bool = false) {
        saveTask?.cancel()
        guard !closed else { return }
        guard !now else { flush(); return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Writes what's waiting now (on closing, and when Pluck quits).
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        do {
            try ProjectStore.write(project)
            saveProblem = nil
            saveThumbnail()
        } catch {
            saveProblem = String(localized: "The project couldn’t be saved: \(error.localizedDescription)")
        }
    }

    /// The frame at the playhead, small, next to the project's file (the project manager's card);
    /// at most every 30 s while editing, always on closing. Made off the main thread.
    func saveThumbnail(force: Bool = false) {
        guard force || Date.now.timeIntervalSince(thumbnailMade) > 30, !project.clips.isEmpty, let item = player.currentItem else { return }
        thumbnailMade = .now
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.videoComposition = item.videoComposition
        generator.maximumSize = CGSize(width: 640, height: 640)
        let at = Self.cmTime(time), file = ProjectStore.thumbnail(for: project.id)
        Task.detached(priority: .utility) {
            guard let image = try? await generator.image(at: at).image,
                  let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return }
            try? jpeg.write(to: file, options: .atomic)
            await MainActor.run { StudioNavigator.shared.projectsChanged += 1 }
        }
    }

    /// Adds whole files at the end (or at a place in the line of clips).
    func add(_ files: [URL], at index: Int? = nil) async {
        var clips: [ProjectClip] = []
        for file in files where EditorTarget.canOpen(file) {
            let length = await self.length(of: file)
            guard length > 0 else { continue }
            // A moment (a search hit): "#t=start,end" on the file's URL, as media fragments do.
            if let span = Self.fragmentRange(file), span.lowerBound < length {
                clips.append(ProjectClip(path: file.path, start: span.lowerBound, end: min(span.upperBound, length)))
            } else {
                clips.append(ProjectClip(path: file.path, start: 0, end: length))
            }
        }
        guard !clips.isEmpty else { return }
        change { project in
            let at = min(index ?? project.clips.count, project.clips.count)
            project.clips.insert(contentsOf: clips, at: at)
            project.media = project.files
        }
    }

    /// The stretch a URL points at ("…/file.mov#t=12.5,18"), if it does.
    nonisolated static func fragmentRange(_ url: URL) -> ClosedRange<Double>? {
        guard let fragment = url.fragment, fragment.hasPrefix("t=") else { return nil }
        let times = fragment.dropFirst(2).split(separator: ",").compactMap { Double($0) }
        guard times.count == 2, times[1] > times[0], times[0] >= 0 else { return nil }
        return times[0]...times[1]
    }

    /// A file's URL pointing at a stretch of it, to drag onto a project.
    nonisolated static func moment(_ path: String, _ span: ClosedRange<Double>) -> URL {
        let file = URL(fileURLWithPath: path)
        return URL(string: file.absoluteString + String(format: "#t=%.3f,%.3f", span.lowerBound, span.upperBound)) ?? file
    }

    /// Replaces the timeline with these clips (a story laid out).
    func lay(_ clips: [ProjectClip]) {
        change { project in
            project.media = project.files
            project.clips = clips
        }
        selected = []
        seek(to: 0)
    }

    func move(_ id: UUID, to index: Int) {
        guard let from = project.clips.firstIndex(where: { $0.id == id }) else { return }
        change { project in
            let clip = project.clips.remove(at: from)
            project.clips.insert(clip, at: min(max(from < index ? index - 1 : index, 0), project.clips.count))
        }
    }

    /// Splits the clip under a time in two.
    func split(at seconds: Double) {
        // On a whole frame of the timeline.
        guard let (index, exact) = clip(at: seconds) else { return }
        let into = exact + TrimMath.frames(seconds, frame) - seconds
        guard into > frame * 0.99, into < project.clips[index].length - frame * 0.99 else { return }
        change { $0.splitClip(index, into: into) }
    }

    /// Takes clips out; the ones after move up (nothing is left empty).
    func delete(_ ids: Set<UUID>) {
        guard project.clips.contains(where: { ids.contains($0.id) }) || project.adjustments?.contains(where: { ids.contains($0.id) }) == true else { return }
        change { project in
            project.clips.removeAll { ids.contains($0.id) }
            // Looks over the timeline go with them.
            project.adjustments?.removeAll { ids.contains($0.id) }
            if project.adjustments?.isEmpty == true { project.adjustments = nil }
        }
        selected = []
    }

    func duplicate(_ ids: Set<UUID>) {
        change { project in
            var result: [ProjectClip] = []
            for clip in project.clips {
                result.append(clip)
                if ids.contains(clip.id) { result.append(project.copyWithLinks(clip)) }
            }
            project.clips = result
        }
    }

    /// Moves a clip's start or end within its file (trimming) by whole frames, keeping it at least a frame long.
    func trim(_ id: UUID, start: Double? = nil, end: Double? = nil, record: Bool) {
        guard let index = project.clips.firstIndex(where: { $0.id == id }) else { return }
        if !record { dragging() }
        // From the clip as the drag began: keyframes trimmed off come back when it's dragged back.
        let from = (record ? nil : beforeDrag?.clips.first { $0.id == id }) ?? project.clips[index]
        let apply: (inout Project) -> Void = { project in
            var clip = from
            let fileLength = self.fileLengths[clip.path] ?? clip.end
            if let start {
                let old = clip.start
                clip.start = min(max(old + TrimMath.frames((start - old) / clip.speed, self.frame) * clip.speed, 0), clip.end - self.frame)
                let shift = (clip.start - old) / clip.speed
                clip.look?.shiftKeys(by: shift)
            }
            if let end {
                let whole = clip.start + TrimMath.frames((end - clip.start) / clip.speed, self.frame) * clip.speed
                clip.end = max(min(end >= fileLength ? fileLength : whole, fileLength), clip.start + self.frame)
            }
            project.setClip(clip)
            Self.followLinks(&project)
        }
        if record { change(apply) } else { apply(&project); rebuildSoon() }
    }

    /// Puts these versions of main-line clips in place of the ones with their ids (trims).
    func replace(_ clips: [ProjectClip], record: Bool) {
        let apply: (inout Project) -> Void = { project in
            for clip in clips { project.setClip(clip) }
            Self.followLinks(&project)
        }
        if record { change(apply) } else { apply(&project); rebuildSoon() }
    }

    /// Sets something on a clip (volume, fades); `record` false while a slider moves.
    func set(_ id: UUID, record: Bool = true, _ body: @escaping (inout ProjectClip) -> Void) {
        guard let index = project.clips.firstIndex(where: { $0.id == id }) else { return }
        let old = project.clips[index]
        var new = old
        body(&new)
        // Only the picture changed: shown straight away, without building the edit again.
        var same = new
        same.look = old.look
        if !record { dragging() }
        if same == old, new.speed == old.speed, new.look?.keyframes(.volume) == old.look?.keyframes(.volume) {
            if record { remember(beforeDrag ?? project); beforeDrag = nil; future = [] }
            project.clips[index] = new
            project.modified = .now
            if record { save() }
            layers.setLook(new.id, new.look)
            redraw()
            return
        }
        // Through setClip, so a detached sound takes the new part and speed too.
        let apply: (inout Project) -> Void = { project in
            var clip = project.clips[index]
            body(&clip)
            project.setClip(clip)
        }
        if record { change(apply) } else { apply(&project); Self.followLinks(&project); rebuildSoon() }
    }

    /// Changes a look; `record` false while a slider or drag moves (only the picture is drawn again).
    func setAdjustment(_ id: UUID, record: Bool, _ body: (inout ProjectAdjustment) -> Void) {
        guard let index = project.adjustments?.firstIndex(where: { $0.id == id }) else { return }
        // Only the picture changes: drawn again, without building the edit again.
        if !record { dragging() }
        let start = beforeDrag ?? project
        body(&project.adjustments![index])
        layers.setAdjustments(project.adjustments ?? [])
        redraw()
        guard record else { return }
        beforeDrag = nil
        // A slider let go where it was: no step.
        guard start.adjustments != project.adjustments else { return }
        remember(start)
        future = []
        project.modified = .now
        save()
    }

    /// Changes a title's words, colours or plate: shown at once; `record` false while typing or
    /// picking (one undo step when it's committed).
    func setMotion(_ id: UUID, record: Bool, _ body: (inout ProjectMotion) -> Void) {
        guard let (t, i) = trackItem(id), var motion = project.tracks![t].items[i].motion else { return }
        if !record { dragging() }
        let start = beforeDrag ?? project
        body(&motion)
        project.tracks![t].items[i].motion = motion
        project.tracks![t].items[i].path = titleFile(project.tracks![t].items[i])?.path ?? ""
        layers.setMotion(id, motion.timed(project.tracks![t].items[i]))
        redraw()
        renderTitlesSoon()
        motionCommit?.cancel()
        guard record else {
            motionCommit = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                self?.setMotion(id, record: true) { _ in }
            }
            return
        }
        endDrag()
        guard start.tracks != project.tracks else { return }
        commit(from: start)
    }

    /// The looks the picture is drawn with, read while it plays (so a change shows at once).
    /// What's on screen when, read by the compositor while the edit plays.
    @ObservationIgnored let layers = ProjectLayers()

    /// Draws the frame again (when paused, the player keeps the last one otherwise).
    func redraw() {
        guard let item = player.currentItem, let composition = item.videoComposition?.mutableCopy() as? AVMutableVideoComposition else { return }
        item.videoComposition = composition
    }

    func addMusic(_ file: URL) async {
        let length = await self.length(of: file)
        guard length > 0 else { return }
        change { $0.music.append(ProjectMusic(path: file.path, at: 0, start: 0, end: min(length, max($0.duration, 1)))) }
    }

    func setMusic(_ id: UUID, record: Bool = true, _ body: @escaping (inout ProjectMusic) -> Void) {
        guard let index = project.music.firstIndex(where: { $0.id == id }) else { return }
        if !record { dragging() }
        if record { change { body(&$0.music[index]) } } else { body(&project.music[index]); rebuildSoon() }
    }

    func removeMusic(_ id: UUID) { change { $0.music.removeAll { $0.id == id } } }

    @discardableResult
    func addTitle(at seconds: Double) -> UUID {
        let title = ProjectTitle(text: String(localized: "Title"), start: seconds, end: min(seconds + 3, max(duration, seconds + 3)))
        change { $0.titles.append(title) }
        selectedTitle = title.id
        return title.id
    }

    func setTitle(_ id: UUID, record: Bool = true, _ body: @escaping (inout ProjectTitle) -> Void) {
        guard let index = project.titles.firstIndex(where: { $0.id == id }) else { return }
        if !record { dragging() }
        titleCommit?.cancel()
        if record { change { body(&$0.titles[index]) } } else {
            body(&project.titles[index])
            save()
            // Typing is one undo step once it pauses (else it'd join the next edit's).
            titleCommit = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled, self?.beforeDrag != nil else { return }
                self?.setTitle(id) { _ in }
            }
        }
    }

    func removeTitle(_ id: UUID) {
        change { $0.titles.removeAll { $0.id == id } }
        if selectedTitle == id { selectedTitle = nil }
    }

    // MARK: - Subtitles

    /// The subtitles now (kept until the project changes: the transcripts are read once).
    @ObservationIgnored private var subtitleCache: (project: Project, lines: [ProjectSubtitle])?

    var subtitles: [ProjectSubtitle] {
        if let cache = subtitleCache, cache.project.clips == project.clips, cache.project.subtitleEdits == project.subtitleEdits,
           cache.project.fileSubtitles == project.fileSubtitles,
           cache.project.subtitleLanguage == project.subtitleLanguage {
            return cache.lines
        }
        let lines = project.subtitles()
        subtitleCache = (project, lines)
        return lines
    }

    func subtitle(at seconds: Double) -> ProjectSubtitle? {
        subtitles.first { $0.start <= seconds && seconds < $0.end }
    }

    /// Transcripts changed (made, renamed speakers, fixed names): read again.
    func transcriptsChanged() { subtitleCache = nil }

    func setSubtitles(on: Bool) { change { $0.subtitlesOn = on } }

    /// A file's own subtitle lines (its time). `record`: a step to undo (a line let go, not
    /// each letter typed).
    func setFileSubtitles(_ path: String, _ cues: [SubtitleCue], record: Bool) {
        if record {
            change { $0.fileSubtitles = ($0.fileSubtitles ?? [:]).merging([path: cues]) { $1 } }
        } else {
            dragging()
            project.fileSubtitles = (project.fileSubtitles ?? [:]).merging([path: cues]) { $1 }
        }
        subtitleCache = nil
    }

    func editSubtitle(_ key: String, text: String?) {
        change { project in
            var edits = project.subtitleEdits ?? [:]
            edits[key] = text
            project.subtitleEdits = edits.isEmpty ? nil : edits
        }
    }

    func setSubtitleStyle(_ style: SubtitleStyle) {
        restyle { $0.subtitleStyle = style }
    }

    /// The titles' or subtitles' look: one undo step once it pauses (a slider changes it many times a second).
    private func restyle(_ body: (inout Project) -> Void) {
        guard !closed else { return }
        dragging()
        body(&project)
        save()
        styleCommit?.cancel()
        styleCommit = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            self?.settleStyle()
        }
    }

    private func settleStyle() {
        guard styleCommit != nil else { return }
        styleCommit?.cancel()
        styleCommit = nil
        // (Nothing waiting: another change took it into its own step.)
        if let beforeDrag { commit(from: beforeDrag) }
    }

    func setSubtitleLanguage(_ language: String) {
        change { $0.subtitleLanguage = language.isEmpty ? nil : language }
    }

    func setTitleStyle(_ style: SubtitleStyle) {
        restyle { $0.titleStyle = style }
    }

    /// Saves changes made a little at a time (a drag), as one step to undo.
    func commit(from before: Project) {
        remember(before)
        beforeDrag = nil
        future = []
        project.modified = .now
        save()
        rebuild()
    }

    func title(at seconds: Double) -> ProjectTitle? {
        project.titles.first { $0.start <= seconds && seconds < $0.end }
    }

    // MARK: - Playing

    func togglePlay() {
        if isPlaying { player.pause() } else {
            if time >= duration - 0.05 { seek(to: 0) }
            player.play()
        }
        rate = player.rate
    }

    func seek(to seconds: Double) {
        let target = min(max(seconds, 0), duration)
        time = target
        player.seek(to: Self.cmTime(target), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(frames: Int) {
        player.pause()
        seek(to: ((time / frame).rounded() + Double(frames)) * frame)
    }

    /// J K L, as in the Editor: faster each press, K stops.
    func shuttle(_ direction: Int) {
        guard direction != 0 else { player.pause(); rate = 0; return }
        let current = player.rate
        let next: Float = direction > 0 ? (current > 0 ? min(current * 2, 8) : 1) : (current < 0 ? max(current * 2, -8) : -1)
        // Not every composition plays backwards: then a second back at a time.
        if next < 0, player.currentItem?.canPlayReverse != true {
            player.pause()
            seek(to: time - 1)
            rate = 0
            return
        }
        player.rate = next
        rate = next
    }

    /// The edit (a cut between clips) before or after the playhead.
    func jumpToEdit(forward: Bool) {
        player.pause()
        let edits = offsets + [duration]
        let target = forward ? edits.first { $0 > time + frame / 2 } : edits.last { $0 < time - frame / 2 }
        seek(to: target ?? (forward ? duration : 0))
    }

    /// `full`: always hours:minutes:seconds:frames, as editors write it.
    func timecode(_ seconds: Double, full: Bool = false) -> String {
        // Frames counted at the real rate (29.97 has 29.97 a second), labelled in whole seconds
        // of the nominal rate, as non-drop timecode is.
        let fps = max(Int(frameRate.rounded()), 1)
        let total = seconds.isFinite ? Int((seconds * max(frameRate, 1)).rounded()) : 0
        let f = total % fps, s = total / fps % 60, m = total / fps / 60 % 60, h = total / fps / 3600
        return full || h > 0 ? String(format: "%02d:%02d:%02d:%02d", h, m, s, f) : String(format: "%02d:%02d:%02d", m, s, f)
    }

    /// Snaps to clip edges, the playhead and the music's beats when close.
    func snapped(_ seconds: Double, tolerance: Double) -> Double {
        guard snapping else { return seconds }
        let edges = offsets + [duration, time] + timelineBeats.map(\.time)
        return edges.min { abs($0 - seconds) < abs($1 - seconds) }.flatMap { abs($0 - seconds) <= tolerance ? $0 : nil } ?? seconds
    }

    /// Snaps a moving cut to the music's beats and the playhead (not to clip edges, which move
    /// with it).
    func snappedToBeat(_ seconds: Double, tolerance: Double) -> Double {
        guard snapping else { return seconds }
        let marks = timelineBeats.map(\.time) + [time]
        return marks.min { abs($0 - seconds) < abs($1 - seconds) }.flatMap { abs($0 - seconds) <= tolerance ? $0 : nil } ?? seconds
    }

    // MARK: - Frame shape

    /// The shapes a project can have besides its clips' own.
    static let aspects = ["9:16", "1:1", "4:5"]

    /// The frame for a shape: as sharp as the clips' short side allows (1080 × 1920 from HD).
    nonisolated static func frame(_ source: CGSize, aspect: String?) -> CGSize {
        let parts = (aspect ?? "").split(separator: ":").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return source }
        let short = Double(min(source.width, source.height))
        let width = parts[0] <= parts[1] ? short : short * parts[0] / parts[1]
        let height = parts[0] <= parts[1] ? short * parts[1] / parts[0] : short
        return CGSize(width: (width / 2).rounded() * 2, height: (height / 2).rounded() * 2)
    }

    /// Changes the frame's shape and frames every clip for it (filled, on its face, person or main
    /// subject); one undo step. Clips placed by hand keep their place.
    func setAspect(_ aspect: String?) async {
        let source = pictureSizes[project.clips.first?.path ?? ""] ?? renderSize
        let size = Self.frame(source, aspect: aspect)
        var placed: [UUID: ClipLook] = [:]
        if aspect != nil {
            for clip in project.clips where clip.look == nil || clip.look?.reframed == true || clip.look == ClipLook() {
                guard let picture = pictureSizes[clip.path], picture.width > 0 else { continue }
                let subject = await Self.subject(in: clip)
                var look = clip.look ?? ClipLook()
                look.scaling = .fill
                // The subject (0…1 across the picture) in the middle of the frame, never past an edge.
                let scale = max(size.width / picture.width, size.height / picture.height)
                let shown = picture.width * scale
                let room = max((shown - size.width) / 2 / size.width, 0)
                look.x = min(max(-(subject - 0.5) * shown / size.width, -room), room)
                look.reframed = true
                placed[clip.id] = look
            }
        }
        change { project in
            project.aspect = aspect
            for index in project.clips.indices {
                if let look = placed[project.clips[index].id] {
                    project.clips[index].look = look
                } else if aspect == nil, project.clips[index].look?.reframed == true {
                    // Back to the clips' own shape: as it was before.
                    project.clips[index].look = nil
                }
            }
        }
    }

    /// Where the clip's subject is across the picture (0 left … 1 right): faces, then people, then
    /// what draws the eye, at three moments of the clip.
    nonisolated private static func subject(in clip: ProjectClip) async -> Double {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: clip.file))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        var found: [Double] = []
        for share in [0.2, 0.5, 0.8] {
            let at = cmTime(clip.start + (clip.end - clip.start) * share)
            guard let image = try? await generator.image(at: at).image else { continue }
            let handler = VNImageRequestHandler(cgImage: image)
            let faces = VNDetectFaceRectanglesRequest(), people = VNDetectHumanRectanglesRequest()
            let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
            try? handler.perform([faces, people, saliency])
            if let face = faces.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
                found.append(face.boundingBox.midX)
            } else if let person = people.results?.filter({ $0.confidence > 0.5 }).max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
                found.append(person.boundingBox.midX)
            } else if let object = (saliency.results?.first)?.salientObjects?.first {
                found.append(object.boundingBox.midX)
            }
        }
        return found.isEmpty ? 0.5 : found.sorted()[found.count / 2]
    }

    // MARK: - Beats

    /// The songs' beats where they fall on the timeline (bars marked), in order.
    var timelineBeats: [(time: Double, bar: Bool)] {
        var all: [(time: Double, bar: Bool)] = []
        for song in project.music {
            guard let map = beatMaps[song.path] else { continue }
            let bars = Set(map.bars.map { ($0.start * 100).rounded() })
            for beat in map.beats where beat >= song.start && beat <= song.end {
                let time = song.at + beat - song.start
                if time >= 0, time <= duration { all.append((time, bars.contains((beat * 100).rounded()))) }
            }
        }
        return all.sorted { $0.time < $1.time }
    }

    /// Finds the beats of songs not looked at yet.
    private func findBeats() {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return }
        for path in Set(project.music.map(\.path)) where beatMaps[path] == nil && !findingBeats.contains(path) && !missing.contains(path) {
            findingBeats.insert(path)
            Task {
                let map = await Task.detached(priority: .utility) { () -> MusicMap? in
                    guard let samples = try? await AudioFeatures.samples(of: URL(fileURLWithPath: path), ffmpeg: ffmpeg) else { return nil }
                    let features = AudioFeatures(samples: samples)
                    // Most music, not only dance tempos.
                    let map = MusicMap(features: features, tempoRange: 70...180)
                    return map.beats.count >= 8 ? map : nil
                }.value
                findingBeats.remove(path)
                if let map { beatMaps[path] = map }
            }
        }
    }

    /// Finds speech in the sound of files that have no transcript, then builds again with it.
    private func findSpeech() {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return }
        let paths = Set(project.clips.map(\.path) + (project.tracks ?? []).flatMap(\.items).map(\.path))
        for path in paths where speechInFiles[path] == nil && !findingSpeech.contains(path) && !missing.contains(path)
            && TranscriptStore.find(forFile: path) == nil {
            findingSpeech.insert(path)
            Task {
                let found = await SpeechFinder.shared.spans(of: path, ffmpeg: ffmpeg)
                findingSpeech.remove(path)
                speechInFiles[path] = found ?? []
                // Several files finishing close together build once.
                rebuildSoon()
            }
        }
    }

    /// Moves every cut between clips onto the nearest bar (or beat) of the music, trimming the clip
    /// before it; one undo step. How many cuts moved.
    @discardableResult
    func fitToBeat() -> Int {
        let beats = timelineBeats
        guard beats.count >= 4, project.clips.count >= 2 else { return 0 }
        let gaps = zip(beats.dropFirst(), beats).map { $0.time - $1.time }.sorted()
        let period = gaps[gaps.count / 2]
        var moved = 0
        change { project in
            var at = 0.0
            for index in project.clips.indices.dropLast() {
                let clip = project.clips[index]
                let cut = at + clip.length
                // A bar within a beat, or else the nearest beat within half a beat.
                let bar = beats.filter { $0.bar && abs($0.time - cut) <= period }.min { abs($0.time - cut) < abs($1.time - cut) }
                let beat = beats.filter { abs($0.time - cut) <= period / 2 }.min { abs($0.time - cut) < abs($1.time - cut) }
                var target = (bar ?? beat).map { TrimMath.frames($0.time, frame) } ?? cut
                // Not longer than the file has, not shorter than half a second.
                let available = (fileLengths[clip.path] ?? clip.end)
                if clip.start + (target - at) * clip.speed > available + 0.001 || target - at < 0.5 { target = cut }
                if abs(target - cut) > 0.001 {
                    project.clips[index].end = clip.start + (target - at) * clip.speed
                    moved += 1
                }
                at = target
            }
        }
        return moved
    }

    // MARK: - The composition

    private func rebuildSoon() {
        guard !holdingBuilds else { buildWaiting = true; return }
        rebuildTask?.cancel()
        rebuildTask = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            await build()
        }
    }

    /// A file's asset and what's in it, loaded once (the picture is built again on every change).
    private struct Media {
        var asset: AVURLAsset
        var video: AVAssetTrack?
        var audio: AVAssetTrack?
        /// Upright.
        var size: CGSize?
        var fps: Double?
        /// How its picture is turned (phones filmed upright).
        var transform: CGAffineTransform = .identity
    }

    @ObservationIgnored private var media: [String: Media] = [:]

    private func loaded(_ url: URL) async -> Media {
        if let known = media[url.path] { return known }
        let asset = AVURLAsset(url: url)
        var found = Media(asset: asset)
        found.video = try? await asset.loadTracks(withMediaType: .video).first
        found.audio = try? await asset.loadTracks(withMediaType: .audio).first
        if let track = found.video, let natural = try? await track.load(.naturalSize), let turn = try? await track.load(.preferredTransform) {
            let turned = natural.applying(turn)
            found.size = CGSize(width: abs(turned.width), height: abs(turned.height))
            found.transform = turn
            if let fps = try? await track.load(.nominalFrameRate), fps > 0 { found.fps = Double(fps) }
        }
        // Not kept while the file isn't there (it can come back).
        if FileManager.default.fileExists(atPath: url.path) { media[url.path] = found }
        return found
    }

    /// Builds the picture again (a steadied copy is ready, transcripts changed…), reading the
    /// files afresh.
    func refresh() {
        media = [:]
        rebuild()
    }

    func rebuild() {
        guard !holdingBuilds else { buildWaiting = true; return }
        rebuildTask?.cancel()
        rebuildTask = Task { await build() }
    }

    /// While a voice-over is recorded: builds wait, and one happens after.
    @ObservationIgnored var holdingBuilds = false {
        didSet { if !holdingBuilds, buildWaiting { buildWaiting = false; rebuild() } }
    }
    @ObservationIgnored private var buildWaiting = false

    private func build() async {
        let clips = project.clips, music = project.music, tracks = (project.tracks ?? []).filter { !$0.items.isEmpty }
        missing = Self.missingFiles(in: project)
        findBeats()
        loadPeaks()
        // Where the music is lowered: from the transcripts, or the sound of clips without one.
        if music.contains(where: { $0.duck != nil }) {
            findSpeech()
            // Once per file (a long talk is many clips of few files), its words joined into stretches.
            var perFile: [String: [ClosedRange<Double>]?] = [:]
            speech = Ducking.speech(in: project, fileSpans: { path in
                if let known = perFile[path] { return known }
                let found = TranscriptStore.find(forFile: path).map { Ducking.merged($0.words.map { $0.s...max($0.e, $0.s) }) } ?? speechInFiles[path]
                perFile[path] = found
                return found
            })
        } else if !speech.isEmpty {
            speech = []
        }
        let composition = AVMutableComposition()
        // The main line on two tracks of each, turn about: a dissolve has both pictures (and both
        // sounds) at once.
        func track(_ kind: AVMediaType) -> AVMutableCompositionTrack? {
            composition.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid)
        }
        guard let videoA = track(.video), let videoB = track(.video), let audioA = track(.audio), let audioB = track(.audio) else { return }
        let voices = [AVMutableAudioMixInputParameters(track: audioA), AVMutableAudioMixInputParameters(track: audioB)]
        for voice in voices { voice.setVolume(0, at: .zero) }
        var firstSize: CGSize?
        var spans: [ProjectLayers.Span] = []
        var mainEntries: [(start: Double, end: Double)] = []
        let offsets = project.clips.indices.map { index in clips[..<index].reduce(0) { $0 + $1.length } }
        func cm(_ seconds: Double) -> CMTime { Self.cmTime(seconds) }

        for clip in clips where clip.transitionIn != nil { _ = await length(of: clip.file) }
        for index in clips.indices.dropFirst() where clips[index].transitionIn != nil { _ = await length(of: clips[index - 1].file) }
        let overlap = Self.dissolveOverlaps(clips, lengths: fileLengths)

        for (index, clip) in clips.enumerated() {
            if Task.isCancelled { return }
            let video = index % 2 == 0 ? videoA : videoB, audio = index % 2 == 0 ? audioA : audioB, voice = voices[index % 2]
            let main = await loaded(await playableURL(for: clip.file))
            var pictures = main
            if clip.look?.stabilize == true, let steadied = Stabilizer.copy(for: clip.path) { pictures = await loaded(steadied) }
            let at = offsets[index]
            // With a dissolve's extra frames at either end.
            let before = overlap[index], after = index + 1 < clips.count ? overlap[index + 1] : 0
            let start = at - before, length = clip.length + before + after
            mainEntries.append((at, at + clip.length))
            if let picture = pictures.video {
                if let freeze = clip.freeze {
                    // One frame, held.
                    let one = MediaFile.frameDuration(pictures.fps ?? frameRate)
                    try? video.insertTimeRange(CMTimeRange(start: cm(freeze), duration: one), of: picture, at: cm(start))
                    video.scaleTimeRange(CMTimeRange(start: cm(start), duration: one), toDuration: cm(length))
                } else {
                    let source = CMTimeRange(start: cm(clip.start - before * clip.speed), duration: cm(length * clip.speed))
                    try? video.insertTimeRange(source, of: picture, at: cm(start))
                    if clip.speed != 1 { video.scaleTimeRange(CMTimeRange(start: cm(start), duration: source.duration), toDuration: cm(length)) }
                }
                if let size = pictures.size {
                    pictureSizes[clip.path] = size
                    if firstSize == nil {
                        firstSize = size
                        if let fps = pictures.fps { frameRate = fps }
                    }
                }
                spans.append(ProjectLayers.Span(clip: clip.id, trackID: video.trackID, path: clip.path, start: start, end: start + length,
                                                clipStart: at, clipEnd: at + clip.length, look: clip.look,
                                                orientation: CGImagePropertyOrientation(pictures.transform), main: true,
                                                fadeIn: index > 0 && before > 0 ? before * 2 : 0,
                                                transition: before > 0 ? clip.transitionIn : nil))
            }
            // Its sound, unless it was taken off to an audio track or it's a held frame.
            if clip.ownAudio != false, clip.freeze == nil, let sound = main.audio {
                let source = CMTimeRange(start: cm(clip.start - before * clip.speed), duration: cm(length * clip.speed))
                try? audio.insertTimeRange(source, of: sound, at: cm(start))
                if clip.speed != 1 { audio.scaleTimeRange(CMTimeRange(start: cm(start), duration: source.duration), toDuration: cm(length)) }
                // A transition's sound cut at the cut: this clip's sound only from it (and to the next one).
                let cutIn = clip.transitionIn?.sound == .cut ? before : 0
                let cutOut = index + 1 < clips.count && clips[index + 1].transitionIn?.sound == .cut ? after : 0
                let fade = fades(max(clip.fadeIn, cutIn > 0 ? 0 : before * 2), max(clip.fadeOut, cutOut > 0 ? 0 : after * 2), over: length - cutIn - cutOut)
                // Volume keyframes: its level along them (a curve in short straight pieces).
                let keyed = clip.gainPoints(offset: at, length: clip.length)
                Self.ramp(voice, volume: keyed.isEmpty ? clip.volume : 1, start: start + cutIn, length: length - cutIn - cutOut, fadeIn: fade.in, fadeOut: fade.out,
                          ducking: keyed)
            }
        }

        var mixes = voices
        // The extra tracks: pictures laid over the main line, and sound beside it.
        for lane in tracks where !lane.hidden {
            let video = lane.kind == .video ? track(.video) : nil
            let audio = lane.muted ? nil : track(.audio)
            let voice = audio.map { AVMutableAudioMixInputParameters(track: $0) }
            voice?.setVolume(0, at: .zero)
            for item in lane.items.sorted(by: { ($0.at ?? 0) < ($1.at ?? 0) }) {
                if Task.isCancelled { return }
                if let motion = item.motion {
                    // A title: drawn by the compositor, no file to read.
                    if lane.kind == .video {
                        let at = item.at ?? 0
                        var span = ProjectLayers.Span(clip: item.id, trackID: kCMPersistentTrackID_Invalid, start: at, end: at + item.length,
                                                      clipStart: at, clipEnd: at + item.length, look: item.look, orientation: .up, main: false,
                                                      fadeIn: item.fadeIn, fadeOut: item.fadeOut)
                        span.motion = motion.timed(item)
                        span.sourceStart = item.start
                        spans.append(span)
                    }
                    continue
                }
                let media = await loaded(await playableURL(for: item.file))
                _ = await length(of: item.file)
                let at = item.at ?? 0
                let source = CMTimeRange(start: cm(item.freeze ?? item.start), duration: cm(max(item.end - item.start, 0)))
                if let video, let picture = media.video {
                    try? video.insertTimeRange(source, of: picture, at: cm(at))
                    if item.speed != 1 { video.scaleTimeRange(CMTimeRange(start: cm(at), duration: source.duration), toDuration: cm(item.length)) }
                    spans.append(ProjectLayers.Span(clip: item.id, trackID: video.trackID, path: item.path, start: at, end: at + item.length,
                                                    clipStart: at, clipEnd: at + item.length, look: item.look,
                                                    orientation: CGImagePropertyOrientation(media.transform), main: false,
                                                    fadeIn: item.fadeIn, fadeOut: item.fadeOut))
                }
                if let audio, let voice, item.ownAudio != false, let sound = media.audio {
                    try? audio.insertTimeRange(source, of: sound, at: cm(at))
                    if item.speed != 1 { audio.scaleTimeRange(CMTimeRange(start: cm(at), duration: source.duration), toDuration: cm(item.length)) }
                    let fade = fades(item.fadeIn, item.fadeOut, over: item.length)
                    let keyed = item.gainPoints(offset: at, length: item.length)
                    Self.ramp(voice, volume: keyed.isEmpty ? item.volume : 1, start: at, length: item.length, fadeIn: fade.in, fadeOut: fade.out, ducking: keyed)
                }
            }
            if let voice { mixes.append(voice) }
        }

        for song in music {
            // (Known from here on: a drag of its end stops where the song does.)
            _ = await length(of: URL(fileURLWithPath: song.path))
            guard let track = track(.audio),
                  let source = try? await AVURLAsset(url: await playableURL(for: URL(fileURLWithPath: song.path))).loadTracks(withMediaType: .audio).first else { continue }
            let length = min(song.length, max(project.duration - song.at, 0))
            guard length > 0 else { continue }
            try? track.insertTimeRange(CMTimeRange(start: cm(song.start), duration: cm(length)), of: source, at: cm(song.at))
            let params = AVMutableAudioMixInputParameters(track: track)
            let songFade = fades(max(song.fadeIn, 0.01), max(song.fadeOut, 0.01), over: length)
            if let duck = song.duck {
                let env = Ducking.envelope(Ducking.spans(speech, near: song.at, length: length), amountDB: duck)
                Self.ramp(params, volume: song.volume, start: song.at, length: length, fadeIn: songFade.in, fadeOut: songFade.out, ducking: env)
            } else {
                Self.ramp(params, volume: song.volume, start: song.at, length: length, fadeIn: songFade.in, fadeOut: songFade.out)
            }
            mixes.append(params)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = mixes
        let size = Self.frame(firstSize ?? CGSize(width: 1920, height: 1080), aspect: project.aspect)
        renderSize = size
        // The titles' videos at this size and rate (those already made are kept).
        if tracks.contains(where: { $0.items.contains { $0.motion != nil } }) { renderTitlesSoon() }

        let item = AVPlayerItem(asset: composition)
        item.audioMix = mix
        // Faster or slower clips keep their voices' pitch.
        item.audioTimePitchAlgorithm = .spectral
        // Plays to the end of the main line, as the export does (items past it are cut off there too).
        if project.duration > 0 { item.forwardPlaybackEndTime = cm(project.duration) }
        let total = max(composition.duration.seconds, project.duration, spans.map(\.end).max() ?? 0)
        if !spans.isEmpty, total > 0 {
            let dips = clips.indices.map { (index: Int) -> (in: ProjectDip?, out: ProjectDip?) in
                (index > 0 ? clips[index - 1].dipOut : nil, clips[index].dipOut)
            }
            layers.replace(spans, main: mainEntries, dips: dips)
            layers.setAdjustments(project.adjustments ?? [])
            let videoTracks = composition.tracks(withMediaType: .video).filter { !$0.segments.isEmpty }.map(\.trackID)
            let videoComposition = AVMutableVideoComposition()
            videoComposition.customVideoCompositorClass = ProjectCompositor.self
            videoComposition.instructions = [ProjectInstruction(timeRange: CMTimeRange(start: .zero, duration: cm(total)),
                                                                tracks: videoTracks, layers: layers, size: size)]
            videoComposition.renderSize = size
            videoComposition.frameDuration = MediaFile.frameDuration(frameRate)
            item.videoComposition = videoComposition
        }
        guard !Task.isCancelled else { return }
        let keep = time, wasPlaying = isPlaying
        player.replaceCurrentItem(with: item)
        await player.seek(to: Self.cmTime(min(keep, project.duration)), toleranceBefore: .zero, toleranceAfter: .zero)
        if wasPlaying { player.play() }
        await loadThumbnails()
    }

    /// Each cut's dissolve: half its length taken from each side (centred on the cut, so the
    /// timing stays), as far as the files reach. Per clip, how much of it comes before its start.
    nonisolated static func dissolveOverlaps(_ clips: [ProjectClip], lengths: [String: Double]) -> [Double] {
        var overlap = [Double](repeating: 0, count: clips.count)
        for index in clips.indices.dropFirst() {
            guard let transition = clips[index].transitionIn, transition.kind.overlaps,
                  clips[index].freeze == nil, clips[index - 1].freeze == nil else { continue }
            let before = clips[index - 1], after = clips[index]
            let tail = ((lengths[before.path] ?? before.end) - before.end) / before.speed, head = after.start / after.speed
            overlap[index] = max(min(transition.length / 2, tail, head, before.length / 2, after.length / 2), 0)
        }
        return overlap
    }

    /// The files' lengths found so far.
    var knownLengths: [String: Double] { fileLengths }

    /// A sound's volume over a stretch of the timeline, faded in and out (silent elsewhere).
    nonisolated private static func ramp(_ params: AVMutableAudioMixInputParameters, volume: Double, start: Double, length: Double,
                                         fadeIn: Double, fadeOut: Double, ducking: [(time: Double, gain: Double)] = []) {
        func time(_ seconds: Double) -> CMTime { cmTime(seconds) }
        if !ducking.isEmpty {
            // Straight pieces between the corners of the fades and of the ducking (no two overlap).
            let end = start + length
            func level(_ t: Double) -> Float {
                let up = fadeIn > 0 ? min((t - start) / fadeIn, 1) : 1, down = fadeOut > 0 ? min((end - t) / fadeOut, 1) : 1
                return Float(volume * max(min(up, down), 0) * Ducking.gain(at: t, in: ducking))
            }
            var corners = [start, start + fadeIn, end - fadeOut, end] + ducking.map(\.time)
            corners = corners.filter { $0 >= start && $0 <= end }.sorted()
            var points: [Double] = []
            for corner in corners where points.last.map({ corner - $0 > 0.001 }) ?? true { points.append(corner) }
            for (a, b) in zip(points, points.dropFirst()) {
                params.setVolumeRamp(fromStartVolume: level(a), toEndVolume: level(b), timeRange: CMTimeRange(start: time(a), end: time(b)))
            }
            params.setVolume(0, at: time(end))
            return
        }
        let level = Float(volume)
        if fadeIn > 0 {
            params.setVolumeRamp(fromStartVolume: 0, toEndVolume: level, timeRange: CMTimeRange(start: time(start), duration: time(fadeIn)))
        } else {
            params.setVolume(level, at: time(start))
        }
        if fadeOut > 0 {
            params.setVolumeRamp(fromStartVolume: level, toEndVolume: 0, timeRange: CMTimeRange(start: time(start + length - fadeOut), duration: time(fadeOut)))
        } else {
            params.setVolume(0, at: time(start + length))
        }
    }

    /// The file itself, or a copy macOS can play (WebM, MKV), made once like the Editor does.
    private func playableURL(for file: URL) async -> URL {
        if let known = playable[file.path] { return known }
        guard FileManager.default.fileExists(atPath: file.path) else { return file }
        var url = file
        let asset = AVURLAsset(url: file)
        if (try? await asset.load(.isPlayable)) != true, let manager = AppDelegate.shared?.manager,
           let ffmpeg = manager.tool("ffmpeg") {
            preparing = String(localized: "Making a copy Pluck can play…")
            let hasVideo = ((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty == false || Converting.isVideo(file)
            if let copy = await MediaFile.playableCopy(of: file, video: hasVideo, ffmpeg: ffmpeg) { url = copy }
            preparing = nil
        }
        playable[file.path] = url
        return url
    }

    func length(of file: URL) async -> Double {
        if let known = fileLengths[file.path] { return known }
        // Not known while it's missing (not 0 for good).
        guard FileManager.default.fileExists(atPath: file.path) else { return 0 }
        var seconds = (try? await AVURLAsset(url: file).load(.duration).seconds) ?? 0
        if !(seconds > 0), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe"),
           let probe = await MediaFile.probe(file, ffprobe: ffprobe) {
            seconds = probe.duration
        }
        let value = seconds.isFinite ? max(seconds, 0) : 0
        fileLengths[file.path] = value
        return value
    }

    // MARK: - Missing files

    nonisolated static func missingFiles(in project: Project) -> Set<String> {
        let items = (project.tracks ?? []).flatMap(\.items).filter { $0.motion == nil }
        // LUTs too: without its file, a clip's look is quietly left out.
        let luts = (project.clips + items).compactMap { $0.look?.color.lut } + (project.adjustments ?? []).compactMap(\.color.lut)
        return Set((project.clips.map(\.path) + project.music.map(\.path) + items.map(\.path) + luts).filter { !FileManager.default.fileExists(atPath: $0) })
    }

    /// Looks again for the missing files (a drive connected); plays them once they're back.
    func checkMissing() {
        let now = Self.missingFiles(in: project)
        guard now != missing else { return }
        missing = now
        rebuild()
    }

    /// Finds the missing files in a folder (and the folders in it): the same name, at least as long
    /// as the clips need. Undoable. How many were found.
    func relink(in folder: URL) async -> Int {
        let wanted = missing
        guard !wanted.isEmpty else { return 0 }
        let names = Set(wanted.map { ($0 as NSString).lastPathComponent.lowercased() })
        let candidates: [String: [URL]] = await Task.detached(priority: .userInitiated) {
            var found: [String: [URL]] = [:]
            let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let url = walker?.nextObject() as? URL {
                let name = url.lastPathComponent.lowercased()
                if names.contains(name) { found[name, default: []].append(url) }
            }
            return found
        }.value
        var moves: [String: String] = [:]
        for old in wanted {
            let items = (project.tracks ?? []).flatMap(\.items).filter { $0.path == old && $0.motion == nil }.map { $0.freeze ?? $0.end }
            let need = (project.clips.filter { $0.path == old }.map { $0.freeze ?? $0.end } + project.music.filter { $0.path == old }.map(\.end) + items).max() ?? 0
            for url in candidates[(old as NSString).lastPathComponent.lowercased()] ?? [] {
                if await length(of: url) >= need - 0.1 {
                    moves[old] = url.path
                    break
                }
            }
        }
        guard !moves.isEmpty else { return 0 }
        change { project in
            func relook(_ look: inout ClipLook?) { if let new = look?.color.lut.flatMap({ moves[$0] }) { look?.color.lut = new } }
            for i in project.clips.indices {
                if let new = moves[project.clips[i].path] { project.clips[i].path = new }
                relook(&project.clips[i].look)
            }
            for i in (project.adjustments ?? []).indices {
                if let new = project.adjustments![i].color.lut.flatMap({ moves[$0] }) { project.adjustments![i].color.lut = new }
            }
            for i in project.music.indices { if let new = moves[project.music[i].path] { project.music[i].path = new } }
            for t in (project.tracks ?? []).indices {
                for i in project.tracks![t].items.indices {
                    if let new = moves[project.tracks![t].items[i].path] { project.tracks![t].items[i].path = new }
                    relook(&project.tracks![t].items[i].look)
                }
            }
            project.media = project.media?.map { moves[$0] ?? $0 }
        }
        return moves.count
    }

    /// Reads the sound of files not read yet.
    private func loadPeaks() {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return }
        for path in Set(project.clips.map(\.path)) where peaks[path] == nil && !loadingPeaks.contains(path) && !missing.contains(path) {
            loadingPeaks.insert(path)
            Task {
                let length = await self.length(of: URL(fileURLWithPath: path))
                let found = await MediaFile.peaks(of: URL(fileURLWithPath: path), duration: length, ffmpeg: ffmpeg)
                loadingPeaks.remove(path)
                peaks[path] = found
            }
        }
    }

    /// A clip's part of its file's peaks.
    func peaks(for clip: ProjectClip) -> ArraySlice<Float> {
        guard let all = peaks[clip.path], !all.isEmpty, let length = fileLengths[clip.path], length > 0 else { return [] }
        let a = min(max(Int(clip.start / length * Double(all.count)), 0), all.count - 1)
        let b = min(max(Int((clip.end / length * Double(all.count)).rounded(.up)), a + 1), all.count)
        return all[a..<b]
    }

    /// The pictures for a clip: from its own part of the file (in steps of 2 seconds, so trimming
    /// doesn't make them again on every move).
    nonisolated static func thumbnailKey(_ clip: ProjectClip) -> String {
        // (Made again when the camera's log is chosen otherwise.)
        let camera = clip.look?.color.camera.map { "~\($0)" } ?? ""
        if let freeze = clip.freeze { return "\(clip.path)#\(freeze)\(camera)" }
        let a = (clip.start / 2).rounded(.down) * 2, b = (clip.end / 2).rounded(.up) * 2
        return "\(clip.path)@\(a)-\(b)\(camera)"
    }

    /// A few pictures per clip, for the timeline.
    private func loadThumbnails() async {
        let overlays = (project.tracks ?? []).filter { $0.kind == .video }.flatMap(\.items).filter { $0.motion == nil }
        for clip in project.clips + overlays where thumbnails[Self.thumbnailKey(clip)] == nil && !missing.contains(clip.path) {
            let key = Self.thumbnailKey(clip)
            let file = await playableURL(for: clip.file)
            let length = await self.length(of: clip.file)
            let hasPicture = ((try? await AVURLAsset(url: file).loadTracks(withMediaType: .video)) ?? []).isEmpty == false
            guard length > 0, hasPicture else {
                thumbnails[key] = []
                continue
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 200, height: 120)
            // A held frame: that one frame.
            let from = clip.freeze ?? max((clip.start / 2).rounded(.down) * 2, 0), to = clip.freeze ?? min((clip.end / 2).rounded(.up) * 2, length)
            let count = clip.freeze == nil ? min(max(Int((to - from) / 0.5), 1), 12) : 1
            let camera = CameraLog.resolve(clip.look?.color.camera, path: clip.path)
            var images: [NSImage] = []
            for step in 0..<count {
                let at = Self.cmTime(from + (to - from) * (Double(step) + 0.5) / Double(count))
                if let image = try? await generator.image(at: at).image { images.append(NSImage(cgImage: camera?.apply(image) ?? image, size: .zero)) }
            }
            thumbnails[key] = images
        }
    }
}
