import AVFoundation
import SwiftUI

/// Sends a project to DaVinci Resolve: its files go into the open Resolve project (only those
/// not there yet), and the edit becomes a new timeline there, with each clip's Inspector
/// settings, a marker per story passage, and the subtitles on a subtitle track.
@MainActor
enum ProjectResolve {
    static var isAvailable: Bool { Resolve.isInstalled }

    struct Result {
        var timeline: String
        var subtitles: String
        /// Where it went, to bring the edit back from.
        var link: ResolveLink?
        /// What isn't in it, in words ("2 songs", "colour", a file's name).
        var left: [String] = []
    }

    /// What Send to DaVinci doesn't send, in words.
    /// (`levels`: whether Resolve took the volumes and fades.)
    static func leftBehind(_ project: Project, unread: [String] = [], levels: Bool = true) -> [String] {
        let tracks = project.tracks ?? []
        let clips = project.clips + tracks.filter { $0.kind == .video }.flatMap(\.items)
        var left: [String] = []
        if !levels { left.append(String(localized: "volume and fades")) }
        if (project.clips + tracks.flatMap(\.items)).contains(where: { $0.ownAudio != false && $0.look?.keyframes(.volume).isEmpty == false }) {
            left.append(String(localized: "volume keyframes"))
        }
        if project.music.contains(where: { $0.duck != nil }) { left.append(String(localized: "lowering the music under speech")) }
        if project.adjustments?.isEmpty == false || clips.contains(where: { $0.look?.color.isDefault == false }) { left.append(String(localized: "colour")) }
        return left + unread.map { ($0 as NSString).lastPathComponent }.sorted()
    }

    static func send(_ project: Project, size: CGSize) async throws -> Result {
        let clips = project.clips.filter { $0.length > 0 }
        guard !clips.isEmpty else { throw ResolveBridge.Failure(message: String(localized: "There are no clips on the timeline.")) }
        // The pictures laid over the main line go on V2 and up, a lane each (hidden ones switched off).
        let lanes = (project.tracks ?? []).filter { $0.kind == .video }
        let files = Array(Set(clips.map(\.path) + (project.tracks ?? []).flatMap(\.items).map(\.path) + project.music.map(\.path))).sorted()
        let imported = try await ResolveBridge.run(["action": "import", "paths": files, "bin": project.name])
        // Each file's rate as Resolve counts its frames ("29.97 DF" too), else as the file says.
        var rates: [String: Double] = [:], channels: [String: Int] = [:]
        for entry in imported["clips"] as? [[String: Any]] ?? [] {
            guard let path = entry["path"] as? String else { continue }
            let text = (entry["fps"] as? String) ?? (entry["fps"] as? NSNumber)?.stringValue ?? ""
            if let fps = Double(text.split(separator: " ").first ?? ""), fps > 0 { rates[path] = fps }
            channels[path] = (entry["channels"] as? String).flatMap(Int.init) ?? (entry["channels"] as? NSNumber)?.intValue
        }
        for path in files where rates[path] == nil {
            let track = try? await AVURLAsset(url: URL(fileURLWithPath: path)).loadTracks(withMediaType: .video).first
            let rate = Double((try? await track?.load(.nominalFrameRate)) ?? 0)
            rates[path] = rate > 0 ? rate : 25
        }
        let made = try await ResolveBridge.createTimeline(project.name, frameRate: rates[clips[0].path] ?? 25, shape: size)
        // Places and crops are in pixels of the timeline there (HD, say, for a 4K edit).
        let rate = made.rate, name = made.name, size = made.size ?? size
        /// The transition into clip `index` (a dissolve or a dip).
        func transitionInto(_ index: Int) -> ProjectTransition? {
            clips[index].transitionIn ?? clips[index - 1].dipOut.map { ProjectTransition(kind: $0.white ? .dipWhite : .dipBlack, length: $0.length) }
        }
        var items: [[String: Any]] = [], markers: [[String: Any]] = []
        var record = 0
        // Where each linked clip starts there, so what's laid over it keeps its place on it.
        var linkedAt: [UUID: Int] = [:]
        var ownMarkers: [[String: Any]] = []
        var end = 0.0
        for (index, clip) in clips.enumerated() {
            let clipRate = rates[clip.path] ?? 25
            // Whole timeline frames first, the source length from those (no gaps between rates).
            // Speed changes can't be set through Resolve's scripting: a sped-up clip goes in at
            // normal speed for the same length, so everything after it (and the subtitles) lines up.
            // (Counted from the start of the edit: rounded clip by clip, later cuts would slide.)
            end += clip.length
            let frames = Int((end * rate).rounded()) - record
            // A held frame: its footage from that frame, set to 0% speed there (Resolve 21.2's SetSpeed);
            // where Resolve can't, it stays running and a marker says to freeze it. No sound of its own.
            let sourceIn = Int(((clip.freeze ?? clip.start) * clipRate).rounded())
            let sourceOut = sourceIn + Int((Double(frames) * clipRate / rate).rounded())
            guard frames > 0, sourceOut > sourceIn else { continue }
            if let link = clip.link { linkedAt[link] = record }
            if clip.freeze != nil {
                ownMarkers.append(["frame": record, "color": "Cream", "name": String(localized: "Freeze Frame"),
                                   "note": String(localized: "Held in Pluck: set a freeze frame here (Retime Controls)."),
                                   "duration": frames, "customData": ProjectResolveRead.ownMarker, "freezeOf": clip.id.uuidString])
            }
            // Resolve's scripting can't set keyframes: the values at the clip's start, and a marker naming what moves.
            let properties = self.properties(clip.look?.resolved(at: 0), size: size)
            if let marker = keyMarker(clip, at: record, frames: frames) { ownMarkers.append(marker) }
            if let marker = speedMarker(clip, at: record, frames: frames) { ownMarkers.append(marker) }
            // (Its sound taken off in Pluck: not back in there.)
            for mediaType in clip.freeze == nil && clip.ownAudio != false ? [1, 2] : [1] {
                var item: [String: Any] = ["path": clip.path, "track": 1, "recordIn": record, "sourceIn": sourceIn,
                                           "sourceOut": sourceOut, "mediaType": mediaType]
                if mediaType == 1 { item["key"] = clip.id.uuidString }
                if mediaType == 1, clip.freeze != nil { item["freeze"] = true }
                if mediaType == 1, !properties.isEmpty { item["properties"] = properties }
                if mediaType == 1, clip.look?.hasDynamicZoom == true { item["zoom"] = "inOut" }
                if mediaType == 1, let transition = index > 0 ? transitionInto(index) : nil {
                    // Resolve's own transition at the cut: the same one where Resolve has it, else the nearest and a marker naming Pluck's.
                    let resolve = transition.kind.resolve
                    item["transition"] = ["type": resolve.name, "category": resolve.category, "frames": max(Int((transition.length * rate).rounded()), 2),
                                          "name": String(localized: "Transition: \(transition.label)"), "marked": !resolve.exact]
                    if !resolve.exact {
                        ownMarkers.append(["frame": record, "color": "Sky", "name": String(localized: "Transition: \(transition.label)"),
                                           "note": String(localized: "Pluck’s \(transition.label) (here \(resolve.name))."), "customData": ProjectResolveRead.ownMarker])
                    }
                }
                if mediaType == 2 { item.merge(levels(clip, rate: rate)) { $1 } }
                if let role = clip.role { item["clipColor"] = colour(role) }
                items.append(item)
            }
            if let title = clip.title {
                ownMarkers.append(["frame": record, "color": clip.role.map(colour) ?? "Blue", "name": String(title.prefix(40)), "note": title,
                                   "customData": ProjectResolveRead.ownMarker])
            }
            record += frames
        }
        var laneOf: [UUID: UUID] = [:]
        for (number, lane) in lanes.enumerated() {
            for item in lane.items {
                let itemRate = rates[item.path] ?? 25
                let frames = Int((item.length * rate).rounded())
                let sourceIn = Int((item.start * itemRate).rounded())
                let sourceOut = sourceIn + Int((Double(frames) * itemRate / rate).rounded())
                guard frames > 0, sourceOut > sourceIn else { continue }
                let at = item.link.flatMap { linkedAt[$0] }.map { $0 + Int(((item.linkOffset ?? 0) * rate).rounded()) }
                    ?? Int(((item.at ?? 0) * rate).rounded())
                var entry: [String: Any] = ["path": item.path, "track": number + 2, "recordIn": at,
                                            "sourceIn": sourceIn, "sourceOut": sourceOut, "mediaType": 1, "key": item.id.uuidString]
                let properties = self.properties(item.look?.resolved(at: 0), size: size)
                if let marker = keyMarker(item, at: at, frames: frames) { ownMarkers.append(marker) }
                if let marker = speedMarker(item, at: at, frames: frames) { ownMarkers.append(marker) }
                if !properties.isEmpty { entry["properties"] = properties }
                items.append(entry)
                laneOf[item.id] = lane.id
            }
        }
        let sounds = self.sounds(project, linkedAt: linkedAt, rate: rate, rates: rates, channels: channels)
        items += sounds.items
        for title in project.titles {
            ownMarkers.append(["frame": Int((title.start * rate).rounded()), "color": "Purple", "name": String(title.text.prefix(40)),
                               "note": title.text, "duration": max(Int(((title.end - title.start) * rate).rounded()), 1),
                               "customData": ProjectResolveRead.ownMarker])
        }
        // The project's own markers first (they come back when the edit does, by their id), then
        // Pluck's: Resolve keeps one marker per frame, so a later one moves to the next free frame.
        var taken: Set<Int> = []
        let projectMarkers: [[String: Any]] = (project.markers ?? []).map { marker in
            ["frame": Int((marker.time * rate).rounded()), "color": ProjectResolveRead.resolveColour(marker.color),
             "name": marker.title, "note": "", "duration": max(Int(((marker.length ?? 0) * rate).rounded()), 1),
             "customData": ProjectResolveRead.markerPrefix + marker.id.uuidString]
        }
        for var marker in projectMarkers + ownMarkers {
            var frame = marker["frame"] as? Int ?? 0
            while taken.contains(frame) { frame += 1 }
            taken.insert(frame)
            marker["frame"] = frame
            markers.append(marker)
        }
        var instruction: [String: Any] = ["action": "buildTimeline", "name": name, "videoTracks": 1 + lanes.count, "items": items, "markers": markers,
                                          "soundTracks": sounds.tracks, "disabledTracks": lanes.indices.filter { lanes[$0].hidden }.map { $0 + 2 }]
        // The subtitles as an .srt Resolve imports (kept in Pluck's folder, so Resolve can find it later).
        let cues = project.subtitleCues
        if !cues.isEmpty {
            let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Pluck/Resolve Subtitles", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(Folders.sanitize(name, fallback: String(localized: "Project"))).srt")
            if (try? EditorSubtitleFiles.srt(cues).write(to: file, atomically: true, encoding: .utf8)) != nil { instruction["subtitles"] = file.path }
        }
        let answer = try await ResolveBridge.run(instruction)
        let timeline = (answer["timeline"] as? String) ?? name
        let paths = Dictionary((clips + lanes.flatMap(\.items)).map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
        let sent: [ResolveLink.Sent] = (answer["sent"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let key = (entry["key"] as? String).flatMap(UUID.init(uuidString:)), let path = paths[key],
                  let start = (entry["start"] as? NSNumber)?.intValue, let end = (entry["end"] as? NSNumber)?.intValue,
                  let sourceStart = (entry["sourceStart"] as? NSNumber)?.doubleValue, let sourceEnd = (entry["sourceEnd"] as? NSNumber)?.doubleValue
            else { return nil }
            return ResolveLink.Sent(id: key, track: (entry["track"] as? NSNumber)?.intValue ?? 1, lane: laneOf[key], path: path,
                                    start: start, end: end, sourceStart: sourceStart, sourceEnd: sourceEnd, fps: rates[path] ?? rate)
        }
        let placed = (answer["sounds"] as? [[String: Any]] ?? []).compactMap { entry -> ResolveTimelineRead.Sound? in
            guard let track = (entry["track"] as? NSNumber)?.intValue, let start = (entry["start"] as? NSNumber)?.intValue,
                  let end = (entry["end"] as? NSNumber)?.intValue else { return nil }
            return ResolveTimelineRead.Sound(track: track, start: start, end: end)
        }
        let known = Set((imported["clips"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String })
        return Result(timeline: timeline, subtitles: (answer["subtitles"] as? String) ?? "none",
                      link: (answer["project"] as? String).map { ResolveLink(project: $0, timeline: timeline, rate: rate, sent: sent, sounds: placed) },
                      left: leftBehind(project, unread: files.filter { !known.contains($0) }, levels: answer["levels"] as? Bool ?? true))
    }

    /// The sounds beside the clips' own, as items for audio track 2 and down: what's laid over the clips and the sound tracks
    /// (a track each), then the music (songs that overlap on tracks of their own).
    static func sounds(_ project: Project, linkedAt: [UUID: Int], rate: Double, rates: [String: Double], channels: [String: Int])
        -> (items: [[String: Any]], tracks: [[String: Any]]) {
        var items: [[String: Any]] = [], tracks: [[String: Any]] = []
        /// (Frames from its place to its end, so sounds that touch don't overlap by a rounded frame.)
        func item(_ path: String, at: Int, frames: Int, start: Double, levels: [String: Any]) -> [String: Any]? {
            let own = rates[path] ?? rate, sourceIn = Int((start * own).rounded()), length = Int((Double(frames) * own / rate).rounded())
            guard frames > 0, length > 0, channels[path] != 0 else { return nil }
            return ["path": path, "track": tracks.count + 2, "recordIn": at, "sourceIn": sourceIn, "sourceOut": sourceIn + length, "mediaType": 2]
                .merging(levels) { $1 }
        }
        /// (`kind` is for before Resolve 21, where mono files play on the left of a stereo track.)
        func add(_ found: [[String: Any]], name: String, on: Bool) {
            guard !found.isEmpty else { return }
            let mono = found.allSatisfy { channels[$0["path"] as? String ?? ""] == 1 }
            items += found
            tracks.append(["name": name, "on": on, "kind": mono ? "mono" : "stereo"])
        }
        let all = project.tracks ?? []
        for lane in all.filter({ $0.kind == .video }) + all.filter({ $0.kind == .audio }) {
            add(lane.items.compactMap { sound in
                guard sound.ownAudio != false, sound.freeze == nil, sound.motion == nil else { return nil }
                let at = sound.link.flatMap { linkedAt[$0] }.map { $0 + Int(((sound.linkOffset ?? 0) * rate).rounded()) } ?? Int(((sound.at ?? 0) * rate).rounded())
                return item(sound.path, at: at, frames: Int((sound.length * rate).rounded()), start: sound.start, levels: levels(sound, rate: rate))
            }, name: lane.name ?? String(localized: "Sound"), on: !lane.muted && !lane.hidden)
        }
        var songs = project.music.sorted { $0.at < $1.at }
        while !songs.isEmpty {
            var row: [[String: Any]] = [], over: [ProjectMusic] = [], end = 0
            for song in songs {
                // (It stops where the edit does.)
                let length = min(song.length, max(project.duration - song.at, 0)), at = Int((song.at * rate).rounded())
                if at < end { over.append(song); continue }
                let until = Int(((song.at + length) * rate).rounded()), fade = fades(song.fadeIn, song.fadeOut, over: length)
                if let placed = item(song.path, at: at, frames: until - at, start: song.start,
                                     levels: levels(song.volume, fadeIn: fade.in, fadeOut: fade.out, rate: rate)) { row.append(placed); end = until }
            }
            add(row, name: String(localized: "Music"), on: true)
            songs = over
        }
        return (items, tracks)
    }

    /// A clip's volume (its first keyframe's, when it has those) and fades, for its sound there.
    private static func levels(_ clip: ProjectClip, rate: Double) -> [String: Any] {
        let fade = fades(clip.fadeIn, clip.fadeOut, over: clip.length)
        return levels(clip.gainPoints(offset: 0, length: clip.length).first?.gain ?? clip.volume, fadeIn: fade.in, fadeOut: fade.out, rate: rate)
    }

    /// Volume in dB (-100 to 30) and fades in frames; only what isn't as it is.
    private static func levels(_ volume: Double, fadeIn: Double, fadeOut: Double, rate: Double) -> [String: Any] {
        var found: [String: Any] = [:]
        if volume != 1 { found["volume"] = volume > 0 ? min(max(20 * log10(volume), -100), 30) : -100 }
        if fadeIn > 0 || fadeOut > 0 { found["fades"] = [Int((fadeIn * rate).rounded()), Int((fadeOut * rate).rounded())] }
        return found
    }

    /// A marker over a sped clip: scripting can't change its speed there.
    static func speedMarker(_ clip: ProjectClip, at frame: Int, frames: Int) -> [String: Any]? {
        guard clip.speed != 1, clip.freeze == nil else { return nil }
        return ["frame": frame, "color": "Lemon", "name": String(localized: "Speed \(Int((clip.speed * 100).rounded())) %"),
                "note": String(localized: "At normal speed here: change its speed to match."), "duration": max(frames, 1),
                "customData": ProjectResolveRead.ownMarker]
    }

    /// A marker over a keyframed clip: "Pluck keyframes on Zoom, Position X".
    static func keyMarker(_ clip: ProjectClip, at frame: Int, frames: Int) -> [String: Any]? {
        guard let keyed = clip.look?.keyedProperties, !keyed.isEmpty else { return nil }
        let names = keyed.map(\.label).formatted(.list(type: .and))
        return ["frame": frame, "color": "Lemon", "name": String(localized: "Pluck keyframes on \(names)"),
                "note": String(localized: "Set in Pluck at the clip’s start; keyframe it here to match."), "duration": max(frames, 1),
                "customData": ProjectResolveRead.ownMarker]
    }

    /// The look as Resolve's Inspector settings (places in pixels of the timeline's frame, crops as parts of the picture).
    static func properties(_ look: ClipLook?, size: CGSize) -> [String: Any] {
        // (Fit said out loud: a project there can be set to fill or crop other shapes.)
        var p: [String: Any] = ["Scaling": 2]
        guard let look, !look.isDefault else { return p }
        switch look.scaling {
        case .fit: break
        case .fill: p["Scaling"] = 3
        case .stretch: p["Scaling"] = 4
        }
        if look.zoom != 1 { p["ZoomX"] = look.zoom; p["ZoomY"] = look.zoom }
        if look.x != 0 { p["Pan"] = look.x * size.width }
        if look.y != 0 { p["Tilt"] = look.y * size.height }
        if look.rotation != 0 { p["RotationAngle"] = look.rotation }
        if look.flipH { p["FlipX"] = true }
        if look.flipV { p["FlipY"] = true }
        if look.cropLeft > 0 { p["CropLeft"] = look.cropLeft }
        if look.cropRight > 0 { p["CropRight"] = look.cropRight }
        if look.cropTop > 0 { p["CropTop"] = look.cropTop }
        if look.cropBottom > 0 { p["CropBottom"] = look.cropBottom }
        if look.opacity < 1 { p["Opacity"] = look.opacity * 100 }
        return p
    }

    private static func colour(_ role: StoryBeat.Role) -> String {
        switch role {
        case .hook: "Pink"
        case .context: "Blue"
        case .point: "Green"
        case .emotion: "Orange"
        case .ending: "Purple"
        }
    }

    /// Sends it and brings Resolve forward, or says what went wrong.
    static func sendAndShow(_ model: ProjectModel) {
        model.sendingToResolve = true
        Task {
            defer { model.sendingToResolve = false }
            do {
                // The titles as videos (rendered once, kept).
                var project = model.project
                if let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") {
                    project = try await ProjectMotion.rendered(project, size: model.renderSize, fps: model.frameRate, ffmpeg: ffmpeg)
                }
                let result = try await send(project, size: model.renderSize)
                if let link = result.link { model.setUp { $0.resolveTimeline = link } }
                if let resolve = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.blackmagic-design.DaVinciResolve") {
                    _ = try? await NSWorkspace.shared.openApplication(at: resolve, configuration: NSWorkspace.OpenConfiguration())
                }
                var words: [String] = []
                if !result.left.isEmpty { words.append(String(localized: "Not sent: \(result.left.formatted(.list(type: .and))).")) }
                if result.subtitles == "failed" || result.subtitles == "imported" {
                    words.append(String(localized: "The subtitles are in its media pool: drag them onto the subtitle track."))
                }
                if !words.isEmpty {
                    let alert = NSAlert()
                    alert.messageText = String(localized: "The timeline is in DaVinci Resolve")
                    alert.informativeText = words.joined(separator: "\n")
                    alert.runModal()
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = String(localized: "Couldn’t send to DaVinci Resolve")
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}

extension ProjectResolve {
    /// Brings the edit back from the timeline it was sent to, and says what came back.
    static func updateAndShow(_ model: ProjectModel) {
        model.sendingToResolve = true
        Task {
            defer { model.sendingToResolve = false }
            let alert = NSAlert()
            do {
                let summary = try await model.updateFromResolve()
                alert.messageText = String(localized: "Updated from DaVinci")
                var lines = [String(localized: "^[\(summary.markers) marker](inflect: true), ^[\(summary.trimmed) trim](inflect: true), ^[\(summary.moved) clip](inflect: true) moved, \(summary.added) added, \(summary.removed) removed.")]
                if summary.transitions > 0 { lines.append(String(localized: "^[\(summary.transitions) transition](inflect: true) from DaVinci.")) }
                if !summary.skipped.isEmpty {
                    lines.append(String(localized: "Not brought back: \(summary.skipped.joined(separator: ", "))."))
                }
                alert.informativeText = lines.joined(separator: "\n")
            } catch {
                alert.messageText = String(localized: "Couldn’t update from DaVinci")
                alert.informativeText = error.localizedDescription
            }
            alert.runModal()
        }
    }
}

/// File ▸ Update from DaVinci: the edit back from the timeline the open project was sent to.
struct UpdateFromResolveCommand: View {
    @State private var nav = StudioNavigator.shared

    var body: some View {
        if ProjectResolve.isAvailable {
            Button("Update from DaVinci") {
                if let project = nav.current?.project { ProjectResolve.updateAndShow(project) }
            }
            .disabled(nav.current?.project?.project.resolveTimeline == nil || nav.current?.project?.sendingToResolve == true)
        }
    }
}

/// File ▸ Send to DaVinci Resolve: the open project as a timeline in Resolve.
struct SendToResolveCommand: View {
    @State private var nav = StudioNavigator.shared

    var body: some View {
        if ProjectResolve.isAvailable {
            Button("Send to DaVinci") {
                if let project = nav.current?.project { ProjectResolve.sendAndShow(project) }
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(nav.current == nil || nav.current?.project?.sendingToResolve == true)
        }
    }
}
