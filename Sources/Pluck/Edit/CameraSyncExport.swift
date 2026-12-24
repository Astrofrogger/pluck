import Foundation

/// Synced cameras out: a DaVinci Resolve timeline with a track per camera at the synced places
/// (to cut from), and/or a multicam clip (Resolve 21.1 and later: `MediaPool.CreateMulticamClip`, synced by a marker
/// at a moment all its angles film), the same as an FCPXML file, and a Pluck Edit project with a lane per camera.
enum CameraSyncExport {
    /// One synced clip on the timeline, in whole timeline frames from the first clip.
    struct Placement {
        var clip: SyncClip
        var camera: String
        /// 1-based; nil for a sound recorder's (video) or a silent camera's (audio).
        var videoTrack: Int?
        var audioTrack: Int?
        var record: Int
        var frames: Int
        var recorder = false
    }

    /// The timeline's rate: the cameras' most common one (as many of two rates: the lower, every time).
    static func rate(_ cameras: [SyncCamera]) -> Double {
        let rates = cameras.flatMap(\.clips).filter(\.hasVideo).map { standard($0.fps) }.filter { $0 > 0 }
        return Dictionary(grouping: rates, by: { $0 }).max { ($0.value.count, -$0.key) < ($1.value.count, -$1.key) }?.key ?? 25
    }

    /// The standard rate within 1% of `fps` (a phone's variable 29.98 or 29.87 is 30000/1001, exactly), else to 0.001.
    static func standard(_ fps: Double) -> Double {
        let standards: [Double] = [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 48000.0 / 1001, 48, 50, 60000.0 / 1001, 60, 120000.0 / 1001, 120]
        let near = standards.min { abs($0 - fps) < abs($1 - fps) }!
        return abs(near - fps) < fps * 0.01 ? near : (fps * 1000).rounded() / 1000
    }

    /// The timeline's first frame in timecode when the clips sit in timecode (some placed at their
    /// own timecode or slate): the earliest synced place, in frames of `rate`. Nil otherwise.
    static func startFrame(_ cameras: [SyncCamera], rate: Double) -> Int? {
        let clips = cameras.flatMap(\.clips)
        guard clips.contains(where: { ($0.method == .timecode && $0.start == $0.timecode) || ($0.method == .slate && $0.start == $0.slate) }),
              let first = clips.compactMap(\.start).min() else { return nil }
        return Int((first * rate).rounded())
    }

    /// Frames as "HH:MM:SS:FF" (wrapping at a day).
    /// A 29.97/59.94 timeline in drop frame: a clip placed at its own timecode has drop-frame timecode.
    static func dropFrame(_ cameras: [SyncCamera], rate: Double) -> Bool {
        let base = rate.rounded()
        return abs(rate - base) > 0.01 && Int(base) % 30 == 0 && cameras.flatMap(\.clips).contains { $0.dropFrame && $0.method == .timecode }
    }

    /// `drop`: the label drop frame shows for that many frames ("HH:MM:SS;FF", 29.97/59.94 only).
    static func timecode(_ frames: Int, rate: Double, drop: Bool = false) -> String {
        let base = DropFrame.base(rate), drop = drop && base % 30 == 0
        let day = drop ? (base * 600 - base / 15 * 9) * 144 : base * 86400
        return DropFrame.string((frames % day + day) % day, base: base, drop: drop)
    }

    /// How far a camera's next file may start before its last one ends and still follow on (seconds): a split recording's
    /// files (a GoPro's chapters) are back to back, each synced on its own, so they can meet a frame or two over.
    static let joins = 0.2

    /// `recorderFirst`: a sound recorder's sound on the first audio tracks, the cameras' below it (see `muted`).
    static func placements(_ cameras: [SyncCamera], rate: Double, recorderFirst: Bool = false) -> [Placement] {
        let synced = cameras.flatMap(\.clips).compactMap(\.start)
        guard let first = synced.min() else { return [] }
        let active = cameras.filter { $0.clips.contains { $0.start != nil } }
        let heard = (recorderFirst ? active.filter(\.isSoundRecorder) + active.filter { !$0.isSoundRecorder } : active).filter(\.hasAudio)
        let audioTrack = Dictionary(uniqueKeysWithValues: heard.enumerated().map { ($0.element.id, $0.offset + 1) })
        var placements: [Placement] = []
        var video = 0, extraAudio = heard.count
        for camera in active {
            // A camera's clips that overlap (two bodies taken for one, a place to check) go on a track of their own, one more
            // each, so none is written over another. A file that follows on within `joins` (a GoPro's next chapter, a
            // frame over) stays on the track: the one before ends where it starts.
            var lanes: [(end: Int, video: Int?, audio: Int?, last: Int)] = []
            for clip in camera.clips.filter({ $0.start != nil }).sorted(by: { $0.start! < $1.start! }) {
                let record = Int(((clip.start! - first) * rate).rounded()), frames = max(Int((clip.duration * (1 + clip.drift) * rate).rounded()), 1)
                var lane = lanes.firstIndex { $0.end <= record } ?? lanes.firstIndex { $0.end - Int((joins * rate).rounded()) <= record }
                if lane == nil {
                    let v: Int? = camera.isSoundRecorder ? nil : { video += 1; return video }()
                    let a: Int? = lanes.isEmpty ? audioTrack[camera.id] : camera.hasAudio ? { extraAudio += 1; return extraAudio }() : nil
                    lanes.append((0, v, a, 0))
                    lane = lanes.count - 1
                } else if lanes[lane!].end > record {
                    placements[lanes[lane!].last].frames = max(record - placements[lanes[lane!].last].record, 1)
                }
                lanes[lane!].end = record + frames
                lanes[lane!].last = placements.count
                placements.append(Placement(clip: clip, camera: camera.name, videoTrack: lanes[lane!].video,
                                            audioTrack: clip.hasAudio ? lanes[lane!].audio : nil, record: record, frames: frames, recorder: camera.isSoundRecorder))
            }
        }
        return placements
    }

    /// With a recorder's sound as the main sound: the cameras' sound tracks, turned off (still there to switch on).
    static func muted(_ placements: [Placement]) -> [Int] {
        guard placements.contains(where: { $0.recorder && $0.audioTrack != nil }) else { return [] }
        return Array(Set(placements.filter { !$0.recorder }.compactMap(\.audioTrack))).sorted()
    }

    // MARK: - Sets

    /// The synced cameras in sets, one timeline each: a new set after a gap over `gap` seconds (3 h). Only the gap
    /// counts, not the clips' dates: a show past midnight, or a camera whose clock has the wrong day, stays one set
    /// (the day only names it, see `setNames`). Clips not synced are left out.
    static func sets(_ cameras: [SyncCamera], gap: Double = 3 * 3600) -> [[SyncCamera]] {
        let placed = cameras.flatMap(\.clips).filter { $0.start != nil }.sorted { $0.start! < $1.start! }
        var groups: [Set<UUID>] = [], end = -Double.infinity
        for clip in placed {
            if groups.isEmpty || clip.start! - end > gap { groups.append([]) }
            groups[groups.count - 1].insert(clip.id)
            end = max(end, clip.end!)
        }
        return groups.map { ids in
            cameras.compactMap { camera in
                var camera = camera
                camera.clips = camera.clips.filter { ids.contains($0.id) }
                return camera.clips.isEmpty ? nil : camera
            }
        }
    }

    /// A set's name: its day ("2026-05-01", a second set that day "2026-05-01 2"), else "Set 2".
    static func setNames(_ sets: [[SyncCamera]]) -> [String] {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        var seen: [String: Int] = [:]
        return sets.enumerated().map { n, set in
            let first = set.flatMap(\.clips).min { $0.start! < $1.start! }
            let base = first?.created.map(format.string) ?? String(localized: "Set \(n + 1)")
            seen[base, default: 0] += 1
            return seen[base]! > 1 ? "\(base) \(seen[base]!)" : base
        }
    }

    // MARK: - FCPXML

    /// A time on a rate's frame grid as FCPXML writes it ("1001/30000s" steps for 29.97).
    static func time(_ frames: Int, rate: Double) -> String {
        guard frames != 0 else { return "0s" }
        let whole = Int(rate.rounded())
        if abs(rate - Double(whole)) > 0.01 { return "\(frames * 1001)/\(whole * 1000)s" }
        return "\(frames)/\(whole)s"
    }

    static func fcpxml(_ cameras: [SyncCamera], name: String) -> String {
        let rate = rate(cameras)
        let placements = placements(cameras, rate: rate)
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let total = placements.map { $0.record + $0.frames }.max() ?? 0
        // The sequence starts at the earliest clip's timecode when the clips sit in timecode.
        let tcStart = time(startFrame(cameras, rate: rate) ?? 0, rate: rate)
        var resources = ["    <format id=\"r0\" frameDuration=\"\(time(1, rate: rate))\" name=\"FFVideoFormat\"/>"]
        var clips: [String] = []
        for (number, placement) in placements.enumerated() {
            let clip = placement.clip, id = "a\(number + 1)"
            // The clip's own timecode is where its media starts (as Resolve reads it).
            let ownRate = clip.fps > 0 ? standard(clip.fps) : rate
            let start = time(Int(((clip.timecode ?? 0) * ownRate).rounded()), rate: ownRate)
            resources.append("    <asset id=\"\(id)\" name=\"\(escaped(clip.name))\" start=\"\(start)\" duration=\"\(time(placement.frames, rate: rate))\" "
                             + "hasVideo=\"\(clip.hasVideo ? 1 : 0)\" hasAudio=\"\(clip.hasAudio ? 1 : 0)\"\(clip.hasVideo ? " format=\"r0\"" : "")>"
                             + "<media-rep kind=\"original-media\" src=\"\(escaped(clip.file.absoluteString))\"/></asset>")
            // Cameras on lanes above, a sound recorder below.
            let lane = placement.videoTrack ?? -(placement.audioTrack ?? 1)
            clips.append("            <asset-clip ref=\"\(id)\" lane=\"\(lane)\" offset=\"\(time(placement.record, rate: rate))\" start=\"\(start)\" "
                         + "duration=\"\(time(placement.frames, rate: rate))\" name=\"\(escaped(placement.camera + " · " + clip.name))\"/>")
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.10">
          <resources>
        \(resources.joined(separator: "\n"))
          </resources>
          <library>
            <event name="\(escaped(name))">
              <project name="\(escaped(name))">
                <sequence format="r0" duration="\(time(total, rate: rate))" tcStart="\(tcStart)" tcFormat="\(dropFrame(cameras, rate: rate) ? "DF" : "NDF")">
                  <spine>
                    <gap name="Gap" offset="\(tcStart)" start="0s" duration="\(time(total, rate: rate))">
        \(clips.joined(separator: "\n"))
                    </gap>
                  </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>

        """
    }

    // MARK: - DaVinci Resolve

    /// What the Resolve script places: a video item and a sound item per clip, at whole frames;
    /// source frames in each clip's own rate (`sourceRates`, as Resolve counts them).
    static func resolveItems(_ placements: [Placement], rate: Double, sourceRates: [String: Double] = [:]) -> [[String: Any]] {
        var items: [[String: Any]] = []
        for placement in placements {
            let clip = placement.clip
            // shortcut: a sound-only file's frames are counted at the timeline's rate; check on a real recorder file in Resolve.
            let own = sourceRates[clip.path] ?? (clip.fps > 0 ? clip.fps : rate)
            // (Shorter where the next file of its camera follows on: see `placements`.)
            let length = min(Int((clip.duration * own).rounded()), Int((Double(placement.frames) / rate / (1 + clip.drift) * own).rounded()))
            for (track, kind) in [(placement.videoTrack, 1), (placement.audioTrack, 2)] {
                guard let track else { continue }
                items.append(["path": clip.path, "track": track, "mediaType": kind, "recordIn": placement.record, "sourceIn": 0, "sourceOut": length])
            }
        }
        return items
    }

    /// What each clip is told in Resolve: its camera and angle (Resolve's multicam angle detection by Camera # or Angle).
    /// shortcut: "Camera #" and "Angle" as written by SetMetadata; check in real Resolve that Create Multicam Clip picks them up.
    static func angles(_ placements: [Placement]) -> [[Any]] {
        // (A recorder's sound isn't an angle: its name only.)
        placements.map { placement in
            var meta = ["Camera #": placement.camera]
            if let track = placement.videoTrack { meta["Angle"] = String(track) }
            return [placement.clip.path, meta] as [Any]
        }
    }

    /// A marker for each clip the sync isn't sure of (to check by eye): its place, its name, how it was placed.
    /// (Also one where a clip's drift adds up to a frame or more by its end: Resolve plays it at its own speed, so its end is
    /// that much off however well its start is synced.)
    static func markers(_ placements: [Placement]) -> [[Any]] {
        placements.compactMap { placement in
            let clip = placement.clip
            let drifted = Int((abs(clip.drift) * Double(placement.frames)).rounded())
            if clip.quality != .good {
                return [placement.record, placement.camera + " · " + clip.name,
                        methodName(clip) + " · " + clip.confidence.formatted(.percent.precision(.fractionLength(0)))] as [Any]
            }
            guard drifted >= 1 else { return nil }
            return [placement.record + placement.frames - 1, placement.camera + " · " + clip.name,
                    String(localized: "Drifts \(drifted) frames by its end")] as [Any]
        }
    }

    /// The clips with timecode on a sound channel: that channel (from 1), to take out of their sound in Resolve.
    static func ltcChannels(_ placements: [Placement]) -> [[Any]] {
        var seen = Set<String>()
        return placements.compactMap { placement in
            guard placement.audioTrack != nil, let channel = placement.clip.ltcChannel, seen.insert(placement.clip.path).inserted else { return nil }
            return [placement.clip.path, channel] as [Any]
        }
    }

    /// Where a clip's rushes go under the rushes bin, by the layout chosen (none: flat, in the rushes bin itself).
    static func rushesParts(camera: String, day: String, layout: ResolveSendOptions.Layout) -> [String] {
        switch layout {
        case .dayCamera: [day, camera]
        case .camera: [camera]
        case .flat: []
        }
    }

    /// A bin path as typed ("01 Edit / Timelines") in its parts (Resolve's bin names can't hold a slash).
    static func binParts(_ path: String) -> [String] {
        path.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// What the Resolve script is told to sort and finish one set's timeline.
    static func timelineInstruction(name: String, used: [Placement], label: String, rate: Double, start: String?, rates: [String: Double],
                                    options: ResolveSendOptions, rushes: String) -> [String: Any] {
        // Every track a clip is on, named by its camera (a camera with clips on two tracks: both; counted by track, not
        // by camera, or a camera's second track wasn't made and its clips landed on another camera's).
        var videoNames: [Int: String] = [:], audioNames: [Int: String] = [:]
        for placement in used {
            if let track = placement.videoTrack { videoNames[track] = placement.camera }
            if let track = placement.audioTrack { audioNames[track] = placement.camera }
        }
        return ["action": "syncTimeline", "name": name,
                "items": resolveItems(used, rate: rate, sourceRates: rates),
                "videoTracks": videoNames.keys.max() ?? 1, "audioTracks": audioNames.keys.max() ?? 1,
                "videoNames": videoNames.map { [$0.key, $0.value] as [Any] },
                "audioNames": audioNames.map { [$0.key, $0.value] as [Any] },
                "startTimecode": start ?? "", "bin": rushes,
                "bins": used.map { [$0.clip.path, rushesParts(camera: $0.camera, day: label, layout: options.layout)] as [Any] },
                "leave": options.leaveKnown, "timelineBin": binParts(options.timelineBin),
                "metadata": angles(used), "markers": options.markToCheck ? markers(used) : [], "ltc": ltcChannels(used),
                "muted": options.recorderFirst ? muted(used) : []]
    }

    /// What the Resolve script is told to make one set's multicam clip: every clip at its place, as frames of the set's rate from
    /// midnight (`first`: the multicam's own first frame, see `startFrame`), its camera the angle. `timeline`: a timeline to put it in.
    /// `sound`: a recorder's clips, for that timeline's tracks under the multicam (its sound follows the angle cut to: a
    /// recorder, no picture, is never heard in it). `onTimeline`: the places in that timeline, whose rate can be another one.
    static func multicamInstruction(name: String, used: [Placement], label: String, rate: Double, first: Int, drop: Bool, timeline: String?,
                                    options: ResolveSendOptions, rushes: String, rates: [String: Double] = [:],
                                    onTimeline: [Placement]? = nil, timelineRate: Double? = nil, timelineStart: String? = nil) -> [String: Any] {
        let there = timeline == nil ? used : onTimeline ?? used
        let recorder = there.filter { $0.recorder && $0.audioTrack != nil }
        let tracks = Array(Set(recorder.compactMap(\.audioTrack))).sorted()
        let sound = zip(recorder, resolveItems(recorder, rate: timelineRate ?? rate, sourceRates: rates)).map { placement, item in
            item.merging(["track": tracks.firstIndex(of: placement.audioTrack!)! + 2, "name": placement.camera]) { $1 }
        }
        return ["action": "multicam", "name": name, "clips": used.map { [$0.clip.path, first + $0.record, $0.camera] as [Any] },
                "frameRate": rate, "startTimecode": timecode(first, rate: rate, drop: drop), "timeline": timeline ?? "",
                "timelineStart": timelineStart ?? "", "bin": rushes, "markers": options.markToCheck ? markers(there) : [], "ltc": ltcChannels(used),
                "bins": used.map { [$0.clip.path, rushesParts(camera: $0.camera, day: label, layout: options.layout)] as [Any] },
                "leave": options.leaveKnown, "timelineBin": binParts(options.timelineBin), "metadata": angles(used),
                "sound": timeline == nil ? [] : sound]
    }

    /// What Resolve says of itself: the open project, its bins ("A / B"), the other projects, the version.
    static func resolveInfo() async throws -> ResolveInfo {
        let answer = try await ResolveBridge.run(["action": "info"], script: ResolveBridge.preamble + script)
        return ResolveInfo(project: answer["project"] as? String, bins: answer["bins"] as? [String] ?? [],
                           projects: answer["projects"] as? [String] ?? [], version: answer["version"] as? [Int] ?? [])
    }

    /// The multicam's own first frame: the earliest clip's timecode, or 01:00:00:00 when the clips aren't in timecode, or when
    /// they don't all fit in one day of it (a show past midnight: its angles are synced by timecode, which starts over there).
    static func multicamStart(_ set: [SyncCamera], used: [Placement], rate: Double) -> (first: Int, drop: Bool) {
        let end = used.map { $0.record + $0.frames }.max() ?? 0
        if let first = startFrame(set, rate: rate), first >= 0, Double(first + end) / rate <= 86400 { return (first, dropFrame(set, rate: rate)) }
        return (Int(3600 * rate.rounded()), false)
    }

    /// Two cameras given the same name, the second numbered: in Resolve a camera is known by its name (its angle in a multicam).
    static func distinctNames(_ cameras: [SyncCamera]) -> [SyncCamera] {
        var taken = Set<String>()
        return cameras.map { camera in
            var camera = camera, number = 2
            let name = camera.name
            while !taken.insert(camera.name).inserted { camera.name = "\(name) \(number)"; number += 1 }
            return camera
        }
    }

    /// What a send made. `oneCamera`: the sets without a multicam clip as only one camera filmed them; `failed`: those Resolve didn't make one of.
    struct Sent {
        var timelines: [String] = [], multicams: [String] = [], placed = 0, asked = 0, oneCamera: [String] = [], failed: [String] = []
    }

    /// Runs an instruction with a script in Resolve (the tests' stand-in runs it elsewhere). A stopped send ends the script.
    nonisolated(unsafe) static var bridge: ([String: Any], String) async throws -> [String: Any] = { try await ResolveBridge.run($0, script: $1, stoppable: true) }

    /// One step of a send: none starts once it is stopped.
    private static func ask(_ instruction: [String: Any], _ script: String) async throws -> [String: Any] {
        try Task.checkCancellation()
        return try await bridge(instruction, script)
    }

    /// Imports the footage into the project open in Resolve (or a new one) under the rushes bin, laid out as chosen, and
    /// builds a timeline and/or a multicam clip per set (see `sets`). Returns their names.
    static func sendToResolve(_ cameras: [SyncCamera], name: String, options: ResolveSendOptions = ResolveSendOptions(), newProject: String? = nil,
                              gap: Double = 3 * 3600) async throws -> Sent {
        let sets = sets(distinctNames(cameras), gap: gap)
        guard !sets.isEmpty else { throw ResolveBridge.Failure(message: String(localized: "No clip is synced yet.")) }
        // A new project first, at the rate of the cameras (its timelines then take it).
        if let newProject {
            let rate = rate(cameras)
            _ = try await ask(["action": "newProject", "name": newProject, "frameRate": rate, "drop": dropFrame(cameras, rate: rate)], ResolveBridge.preamble + script)
        }
        let bin = binParts(options.rushesBin).first ?? String(localized: "Sync Cameras")
        let paths = Array(Set(sets.flatMap { $0.flatMap(\.clips).map(\.path) })).sorted()
        let imported = try await ask(["action": "import", "paths": paths, "bin": bin], ResolveBridge.script)
        guard !(imported["clips"] as? [Any] ?? []).isEmpty else {
            throw ResolveBridge.Failure(message: String(localized: "DaVinci Resolve couldn’t import the footage."))
        }
        var rates: [String: Double] = [:]
        for entry in imported["clips"] as? [[String: Any]] ?? [] {
            guard let path = entry["path"] as? String else { continue }
            let text = (entry["fps"] as? String) ?? (entry["fps"] as? NSNumber)?.stringValue ?? ""
            if let fps = Double(text.split(separator: " ").first ?? ""), fps > 0 { rates[path] = fps }
        }
        var sent = Sent()
        for (set, label) in zip(sets, setNames(sets)) {
            let setName = sets.count == 1 ? name : name + " " + label
            let rate = rate(set), used = placements(set, rate: rate, recorderFirst: options.recorderFirst)
            let multicam = options.make != .timeline && Set(used.map(\.camera)).count >= 2
            if options.make != .timeline, !multicam { sent.oneCamera.append(setName) }
            // (Both, filmed by one camera: its timeline all the same.)
            if options.make == .multicam, !multicam { continue }
            // Both: the timeline is the multicam clip in a timeline (not the cameras stacked).
            var timeline: (rate: Double, name: String)?
            if options.make != .multicam {
                let made = try await ResolveBridge.createTimeline(setName, frameRate: rate, drop: dropFrame(set, rate: rate)) { try await ask($0, ResolveBridge.script) }
                // Resolve kept another rate: the places in that one. (Its 29.97 is 30000/1001.)
                timeline = (abs(made.rate - rate) > 0.01 ? standard(made.rate) : rate, made.name)
            }
            let timelineRate = timeline?.rate ?? rate
            let onTimeline = placements(set, rate: timelineRate, recorderFirst: options.recorderFirst)
            let start = startFrame(set, rate: timelineRate).map { timecode($0, rate: timelineRate, drop: dropFrame(set, rate: timelineRate)) }
            let instruction: [String: Any]
            if multicam {
                let own = multicamStart(set, used: used, rate: rate)
                instruction = multicamInstruction(name: setName + " " + String(localized: "Multicam"), used: used, label: label, rate: rate, first: own.first, drop: own.drop,
                                                  timeline: timeline?.name, options: options, rushes: bin, rates: rates,
                                                  onTimeline: onTimeline, timelineRate: timelineRate, timelineStart: start)
            } else {
                instruction = timelineInstruction(name: timeline?.name ?? setName, used: onTimeline, label: label, rate: timelineRate, start: start, rates: rates,
                                                  options: options, rushes: bin)
            }
            let answer = try await ask(instruction, ResolveBridge.preamble + script)
            sent.asked += answer["asked"] as? Int ?? used.count
            if multicam {
                guard let made = answer["multicam"] as? String else { sent.failed.append(setName); continue }
                sent.multicams.append(made)
            }
            if let made = answer["timeline"] as? String { sent.timelines.append(made) }
            sent.placed += answer["placed"] as? Int ?? answer["count"] as? Int ?? 0
        }
        if sent.timelines.isEmpty && sent.multicams.isEmpty {
            throw ResolveBridge.Failure(message: sent.failed.isEmpty ? oneCameraText(sent.oneCamera)
                : String(localized: "DaVinci Resolve didn’t make a multicam clip. Send it as a timeline instead."))
        }
        return sent
    }

    static func oneCameraText(_ sets: [String]) -> String {
        String(localized: "Only one camera filmed \(sets.formatted(.list(type: .and))): no multicam clip.")
    }

    static let script = #"""
def clips_in(folder):
    # (Not the copies made for a multicam: those aren't sorted into the rushes, nor put in a timeline. Asked for their own bin, they are given.)
    found = list(folder.GetClipList() or [])
    for sub in folder.GetSubFolderList() or []:
        if sub.GetName() != "Multicam sources":
            found += clips_in(sub)
    return found

if action == "info":
    current = pm.GetCurrentProject()
    tree = []
    def walk(folder, prefix):
        for f in folder.GetSubFolderList() or []:
            path = prefix + [f.GetName()]
            tree.append(" / ".join(path))
            walk(f, path)
    if current:
        walk(current.GetMediaPool().GetRootFolder(), [])
    version = [v for v in (resolve.GetVersion() or [])[:3] if isinstance(v, int)]
    out({"project": current.GetName() if current else None, "bins": tree, "version": version, "projects": pm.GetProjectListInCurrentFolder() or []})

if action == "newProject":
    # A project that isn't there yet (never one that is: that would put the footage in someone's other work). The open one is
    # saved first, and only if it has a name (the empty placeholder would open a dialog). Its timelines then take the cameras' rate.
    names = pm.GetProjectListInCurrentFolder() or []
    if cmd["name"] in names:
        out({"error": "A project named " + cmd["name"] + " is in DaVinci Resolve already."})
    current = pm.GetCurrentProject()
    if current and current.GetName() in names:
        pm.SaveProject()
    created = pm.CreateProject(cmd["name"])
    if created is None:
        out({"error": "Couldn't create the project " + cmd["name"]})
    if cmd.get("frameRate"):
        text = ("%.3f" % cmd["frameRate"]).rstrip("0").rstrip(".")
        any(created.SetSetting("timelineFrameRate", t) for t in ([text + " DF", text] if cmd.get("drop") else [text]))
    out({"project": created.GetName()})

project = pm.GetCurrentProject()
if project is None:
    out({"error": "No project is open in DaVinci Resolve."})
pool = project.GetMediaPool()

def sub(parent, name):
    return next((f for f in parent.GetSubFolderList() or [] if f.GetName() == name), None) or pool.AddSubFolder(parent, name)

def folder_at(parts, folder=None):
    folder = folder if folder is not None else pool.GetRootFolder()
    for part in parts:
        folder = sub(folder, part)
    return folder

def sort_rushes(known):
    # The rushes in the layout asked under the import's bin, each clip's camera and angle for multicam (older Resolve: skipped).
    # Only the clips in the sync's own bin (what it imported) unless "leave" is off: the editor's own clips of the same files
    # stay where they're sorted.
    top = next((f for f in pool.GetRootFolder().GetSubFolderList() or [] if f.GetName() == cmd.get("bin")), None)
    mine = Paths(clips_in(top)) if top and cmd.get("leave", True) else known
    moves = {}
    for path, parts in cmd.get("bins", []):
        if path in mine and parts and top:
            moves.setdefault(tuple(parts), []).append(mine[path])
    for parts, clips in moves.items():
        try:
            pool.MoveClips(clips, folder_at(list(parts), top))
        except Exception:
            pass
    for path, meta in cmd.get("metadata", []):
        try:
            if path in known:
                known[path].SetMetadata(meta)
        except Exception:
            pass

def go_to(timeline):
    # Clips are added to whichever timeline is open: never to another one than asked.
    project.SetCurrentTimeline(timeline)
    current = project.GetCurrentTimeline()
    if current is None or current.GetName() != timeline.GetName():
        out({"error": "DaVinci Resolve didn't open the timeline " + timeline.GetName() + ". Is it locked?"})

def mute_ltc(clips):
    # Timecode recorded as sound (LTC) isn't heard: in each of the clip's tracks that channel is replaced by the track's
    # other channel, a track of LTC only is muted. Before placing, so the timeline's items take it.
    # shortcut: channels counted over all embedded streams as Resolve's docs show for one; check a two-stream file in real Resolve.
    for path, channel in cmd.get("ltc", []):
        clip = clips.get(path)
        if clip is None:
            continue
        try:
            tracks = json.loads(clip.GetAudioMapping() or "{}").get("track_mapping", {})
            changed = False
            for track in tracks.values():
                idx = track.get("channel_idx", [])
                if channel not in idx:
                    continue
                rest = [i for i in idx if i and i != channel]
                if rest:
                    track["channel_idx"] = [rest[0] if i == channel else i for i in idx]
                else:
                    track["mute"] = True
                changed = True
            if changed:
                clip.SetAudioMapping(json.dumps({"track_mapping": tracks}))
        except Exception:
            pass

def add_markers(target):
    for frame, name, note in cmd.get("markers", []):
        try:
            target.AddMarker(frame, "Yellow", name, note, 1)
        except Exception:
            pass

if action == "syncTimeline":
    timeline = None
    for index in range(1, project.GetTimelineCount() + 1):
        found = project.GetTimelineByIndex(index)
        if found and found.GetName() == cmd["name"]:
            timeline = found
    if timeline is None:
        out({"error": "Couldn't find the timeline " + cmd["name"]})
    go_to(timeline)
    # (A track Resolve won't add, a locked timeline, ends here: asking again would wait forever.)
    while timeline.GetTrackCount("video") < cmd["videoTracks"]:
        if not timeline.AddTrack("video"):
            out({"error": "DaVinci Resolve didn't add a track to the timeline " + cmd["name"] + ". Is it locked?"})
    while timeline.GetTrackCount("audio") < cmd["audioTracks"]:
        if not timeline.AddTrack("audio", "stereo"):
            out({"error": "DaVinci Resolve didn't add a track to the timeline " + cmd["name"] + ". Is it locked?"})
    for index, name in cmd.get("videoNames", []):
        timeline.SetTrackName("video", index, name)
    for index, name in cmd.get("audioNames", []):
        timeline.SetTrackName("audio", index, name)
    known = Paths(clips_in(pool.GetRootFolder()))
    # The timeline starts at the earliest clip's timecode (the places are counted from its start frame).
    if cmd.get("startTimecode"):
        timeline.SetStartTimecode(cmd["startTimecode"])
    start = timeline.GetStartFrame()
    mute_ltc(known)
    infos = []
    for item in cmd["items"]:
        clip = known.get(item["path"])
        if clip is None:
            continue
        infos.append({"mediaPoolItem": clip, "startFrame": item["sourceIn"], "endFrame": item["sourceOut"],
                      "trackIndex": item["track"], "recordFrame": start + item["recordIn"], "mediaType": item["mediaType"]})
    placed = [p for p in (pool.AppendToTimeline(infos) or []) if p]
    sort_rushes(known)
    # The timeline in the bin asked for (made, if it isn't there).
    if cmd.get("timelineBin"):
        try:
            item = timeline.GetMediaPoolItem()
            if item:
                pool.MoveClips([item], folder_at(cmd["timelineBin"]))
        except Exception:
            pass
    # shortcut: markers by frame from the timeline's start, tracks turned off as "muted"; check both in real Resolve.
    add_markers(timeline)
    for index in cmd.get("muted", []):
        try:
            timeline.SetTrackEnable("audio", index, False)
        except Exception:
            pass
    out({"timeline": timeline.GetName(), "placed": len(placed), "asked": len(cmd["items"])})

if action == "multicam":
    # Every clip of each camera at its synced place, the angles synced by timecode: a copy of each clip (in a bin of its own under
    # the rushes) gets its place as its start timecode; the editor's own clips keep theirs. (A multicam clip keeps reading its
    # clips' timecode: changed back, it would show other frames.) Resolve reads a clip's timecode as frames of its real rate
    # (a 29.97 clip's 01:00:00:00 is 3603.6 s), so each copy's is counted that way, rounded up (Resolve rounds a place down).
    def real(fps):
        return round(fps) * 1000 / 1001.0 if abs(fps - round(fps)) > 0.001 else fps
    def label(frames, fps, drop):
        base = int(round(fps))
        frames = frames % (base * 86400)
        drop = drop and base % 30 == 0
        if drop:
            d = base // 15
            tens, rest = divmod(frames, base * 600 - d * 9)
            frames += d * 9 * tens + (d * ((rest - d) // (base * 60 - d)) if rest > d else 0)
        return "%02d:%02d:%02d%s%02d" % (frames // (base * 3600), frames // (base * 60) % 60, frames // base % 60, ";" if drop else ":", frames % base)
    known = Paths(clips_in(pool.GetRootFolder()))
    sort_rushes(known)
    top = folder_at([cmd["bin"]]) if cmd.get("bin") else pool.GetRootFolder()
    # A bin of its own each time: an earlier multicam goes on reading its copies' timecode.
    earlier = folder_at(["Multicam sources"], top)
    taken = set(f.GetName() for f in earlier.GetSubFolderList() or [])
    title, number = cmd["name"], 2
    while title in taken:
        title = "%s %d" % (cmd["name"], number)
        number += 1
    sources = pool.AddSubFolder(earlier, title)
    pool.SetCurrentFolder(sources)
    pool.ImportMedia(sorted(set(path for path, _, _ in cmd["clips"])))
    copies = Paths(clips_in(sources))
    mute_ltc(copies)
    picked = []
    for path, frames, camera in cmd["clips"]:
        clip = copies.get(path)
        if clip is None:
            continue
        try:
            fps = float(str(clip.GetClipProperty("FPS") or "0").split()[0])
        except Exception:
            fps = 0
        fps = fps if fps > 0 else cmd["frameRate"]
        seconds = frames / real(cmd["frameRate"])
        own = int(seconds * real(fps) - 0.001)
        own = own + 1 if own < seconds * real(fps) - 0.001 else own
        clip.SetClipProperty("Start TC", label(own, fps, ";" in (clip.GetClipProperty("Start TC") or "")))
        clip.SetMetadata({"Camera #": camera})
        picked.append(clip)
    holder = None
    for index in range(1, project.GetTimelineCount() + 1):
        found = project.GetTimelineByIndex(index)
        if cmd.get("timeline") and found and found.GetName() == cmd["timeline"]:
            holder = found
    made = []
    if len(set(c.GetMetadata("Camera #") for c in picked)) >= 2:
        # (Else it lands in whichever bin was sorted last.)
        pool.SetCurrentFolder(folder_at(cmd["timelineBin"]) if cmd.get("timelineBin") else top)
        try:
            made = pool.CreateMulticamClip(picked, {"name": title, "startTimecode": cmd["startTimecode"], "frameRate": cmd["frameRate"],
                                                    "angleSyncMode": resolve.MULTICAM_ANGLE_SYNC_TIMECODE,
                                                    "angleNameMode": resolve.MULTICAM_ANGLE_NAME_CAMERA,
                                                    "detectSameCameraClipsMode": resolve.MULTICAM_DETECT_BY_CAMERA_NUMBER,
                                                    "useFullClipExtents": True, "multicamAudioMode": resolve.MULTICAM_AUDIO_ADAPTIVE,
                                                    "createBinForSourceClips": False}) or []
        except Exception:
            made = []
    if not made:
        if holder:
            pool.DeleteTimelines([holder])
        out({"multicam": None, "count": len(picked)})
    answer = {"multicam": made[0].GetName(), "count": len(picked)}
    if not holder:
        add_markers(made[0])
    else:
        go_to(holder)
        holder.SetStartTimecode(cmd.get("timelineStart") or cmd["startTimecode"])
        put = [p for p in (pool.AppendToTimeline([{"mediaPoolItem": made[0], "recordFrame": holder.GetStartFrame()}]) or []) if p]
        # The recorder's own clips on the tracks under it, at their places.
        sound = [item for item in cmd.get("sound", []) if known.get(item["path"]) is not None]
        while sound and holder.GetTrackCount("audio") < max(item["track"] for item in sound):
            if not holder.AddTrack("audio", "stereo"):
                break
        mute_ltc(Paths([known[item["path"]] for item in sound]))
        for item in sound:
            holder.SetTrackName("audio", item["track"], item["name"])
        heard = [p for p in (pool.AppendToTimeline([{"mediaPoolItem": known.get(item["path"]), "startFrame": item["sourceIn"], "endFrame": item["sourceOut"],
                                                     "trackIndex": item["track"], "recordFrame": holder.GetStartFrame() + item["recordIn"],
                                                     "mediaType": 2} for item in sound]) or []) if p] if sound else []
        if cmd.get("timelineBin"):
            try:
                item = holder.GetMediaPoolItem()
                if item:
                    pool.MoveClips([item], folder_at(cmd["timelineBin"]))
            except Exception:
                pass
        add_markers(holder)
        answer.update({"timeline": holder.GetName(), "placed": (len(picked) if put else 0) + len(heard), "asked": len(cmd["clips"]) + len(cmd.get("sound", []))})
    out(answer)

out({"error": "Unknown action " + action})
"""#

    // MARK: - Report

    static func methodName(_ clip: SyncClip) -> String {
        switch clip.method {
        case .audio: String(localized: "By sound")
        case .timecode: String(localized: "By timecode")
        case .timecodeOffset: String(localized: "Timecode + sound offset")
        case .slate: String(localized: "By timecode slate")
        case .flashes: String(localized: "By light flashes")
        case .light: String(localized: "By light changes")
        case .manual: String(localized: "Set by hand")
        case .clock: clip.clockFrom.map { String(localized: "By its clock, from \($0)") } ?? String(localized: "By its clock")
        case nil: clip.rough != nil ? String(localized: "Rough: from clock time") : String(localized: "Not synced")
        }
    }

    /// The sync report (HTML, saved beside the export): per angle, every clip with how it was placed, how sure, its drift; the ones not synced.
    static func report(_ cameras: [SyncCamera], name: String) -> String {
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let rate = rate(cameras)
        var html = "<!doctype html><html><head><meta charset=\"utf-8\"><title>\(escaped(name))</title><style>"
            + "body{font:14px -apple-system,sans-serif;margin:32px;color:#222}h2{margin-top:28px;font-size:16px}"
            + "table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:4px 10px;border-bottom:1px solid #ddd}"
            + ".check{color:#a15c00}.none{color:#999}</style></head><body><h1>\(escaped(name))</h1>"
        for camera in cameras {
            let synced = camera.clips.filter { $0.start != nil }.count
            html += "<h2>\(escaped(camera.name))</h2><p>\(escaped(String(localized: "\(synced) of \(camera.clips.count) synced")))</p><table><tr>"
                + [String(localized: "Clip"), String(localized: "Method"), String(localized: "Confidence"), String(localized: "Drift")].map { "<th>\(escaped($0))</th>" }.joined() + "</tr>"
            for clip in camera.clips {
                let kind = clip.start == nil ? " class=\"none\"" : clip.quality != .good ? " class=\"check\"" : ""
                let sure = clip.start == nil ? "" : clip.confidence.formatted(.percent.precision(.fractionLength(0)))
                let drift = clip.drift == 0 ? "" : String(localized: "Drifts \((clip.drift * 3600 * rate).formatted(.number.precision(.fractionLength(1)))) frames an hour")
                html += "<tr\(kind)><td>\(escaped(clip.name))</td><td>\(escaped(methodName(clip)))</td><td>\(sure)</td><td>\(escaped(drift))</td></tr>"
            }
            html += "</table>"
        }
        return html + "</body></html>\n"
    }

    // MARK: - Pluck Edit

    /// A project with a picture lane per camera at the synced places (sound recorders on sound lanes).
    /// `first`: the timeline's start when it isn't the earliest place here (clips are added to it later, see CameraSyncModel.editSure).
    static func project(_ cameras: [SyncCamera], name: String, first: Double? = nil) -> Project {
        var project = Project(name: name)
        let first = first ?? cameras.flatMap(\.clips).compactMap(\.start).min() ?? 0
        project.media = cameras.flatMap(\.clips).filter { $0.start != nil }.map(\.path)
        project.tracks = cameras.compactMap { camera in
            let items = camera.clips.compactMap { clip -> ProjectClip? in
                guard let start = clip.start else { return nil }
                var item = ProjectClip(path: clip.path, start: 0, end: clip.duration)
                item.at = start - first
                return item
            }
            guard !items.isEmpty else { return nil }
            var track = ProjectTrack(kind: camera.isSoundRecorder ? .audio : .video, name: camera.name)
            track.items = items
            return track
        }
        return project
    }
}
