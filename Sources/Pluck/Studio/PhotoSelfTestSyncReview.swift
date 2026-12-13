import Foundation

extension PhotoSelfTest {
    /// The fast review and the Send options: a clip confirmed (and old saves still open), Return confirming and moving on,
    /// the nudge keys acting on the selected clip, the progress that never goes back, the Send choices remembered and what they ask of Resolve.
    @MainActor
    static func syncReviewTest() {
        func clip(_ name: String, start: Double?, confidence: Double = 0.9, video: Bool = true) -> SyncClip {
            var clip = SyncClip(path: "/m/\(name)", duration: 20, fps: video ? 25 : 0, hasAudio: true, hasVideo: video)
            clip.start = start
            clip.method = start != nil ? .audio : nil
            clip.confidence = start != nil ? confidence : 0
            return clip
        }
        // Confirmed: counts as sure, keeps its method, reads from an old save that never had it.
        var one = clip("a.mov", start: 5, confidence: 0.5)
        check("sync review: a clip it isn't sure of is to check", one.quality != .good)
        one.confirmed = true
        check("sync review: confirmed counts as sure and keeps its method", one.quality == .good && one.method == .audio)
        let saved = (try? JSONEncoder().encode(clip("b.mov", start: 1))).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("sync review: an old save (no confirmed) opens", !saved.contains("confirmedMark")
              && (try? JSONDecoder().decode(SyncClip.self, from: Data(saved.utf8)))?.confirmed == false)
        let again = (try? JSONEncoder().encode(one)).flatMap { try? JSONDecoder().decode(SyncClip.self, from: $0) }
        check("sync review: confirmed survives a save", again?.confirmed == true)
        var locked = clip("c.mov", start: 5, confidence: 0.5)
        locked.locked = true
        check("sync review: a locked clip is no longer left amber", locked.quality == .good)

        // Return confirms the selected clip and goes on to the next one to check; the nudge keys move the selected clip only.
        let model = CameraSyncModel()
        let a = clip("a.mov", start: 10, confidence: 0.5), b = clip("b.mov", start: 40, confidence: 0.4), under = clip("c.mov", start: 70)
        model.cameras = [SyncCamera(name: "A", key: "a", clips: [a, b]), SyncCamera(name: "B", key: "b", clips: [under])]
        check("sync review: the queue holds the clips to check, by place", model.toCheck.map(\.id) == [a.id, b.id] && model.reviewSet.count == 2)
        model.select(a.id, cue: false)
        model.playhead = 75
        model.nudgeSelected(3)
        let moved = model.clips.first { $0.id == a.id }!.start!, still = model.clips.first { $0.id == under.id }!.start!
        check("sync review: the nudge keys move the selected clip, not the one under the playhead", abs(moved - (10 + 3 / model.rate)) < 0.001 && still == 70, "\(moved) \(still)")
        model.confirmSelected()
        let after = model.clips.first { $0.id == a.id }!
        check("sync review: Return confirms and moves on to the next to check", after.confirmed && after.quality == .good && model.selected == b.id && model.toCheck.map(\.id) == [b.id])
        check("sync review: the review queue counts the clips done", model.reviewSet.count == 2 && model.reviewPosition == 2)
        model.confirmSelected()
        check("sync review: all checked leaves nothing in the queue", model.toCheck.isEmpty)

        // A rough clip starts its first nudge from its rough place.
        var rough = clip("r.mov", start: nil)
        rough.rough = 100
        let cam = SyncCamera(name: "R", key: "r", clips: [rough])
        model.cameras.append(cam)
        model.nudge(rough.id, frames: 25)
        check("sync review: a rough clip's first nudge starts from its rough place", abs((model.clips.first { $0.id == rough.id }?.start ?? 0) - 101) < 0.001, "\(String(describing: model.clips.first { $0.id == rough.id }?.start))")

        // The one bar never goes back.
        var bar = 0.0, backwards = false
        for value in [0.1, 0.3, 0.2, 0.5, 0.0, 0.45, 0.8, 0.79, 1.4] { let next = CameraSyncModel.grown(bar, value); backwards = backwards || next < bar; bar = next }
        check("sync progress: never goes backwards, never past the end", !backwards && bar == 1)

        // The Send choices: remembered, and what they ask of Resolve.
        let suite = "PluckSyncSendTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        check("sync send: the first time, the safe defaults", ResolveSendOptions.load(defaults) == ResolveSendOptions() && ResolveSendOptions().make == .timeline)
        var options = ResolveSendOptions(make: .both, layout: .camera, rushesBin: "02 Rushes", timelineBin: "01 Edit / Timelines", leaveKnown: false, recorderFirst: false, markToCheck: false)
        options.save(defaults)
        check("sync send: the choices are remembered", ResolveSendOptions.load(defaults) == options)
        let placements = CameraSyncExport.placements(model.cameras, rate: 25, recorderFirst: true)
        let timeline = CameraSyncExport.timelineInstruction(name: "T", used: placements, label: "2026-05-01", rate: 25, start: nil, rates: [:], options: options, rushes: "02 Rushes")
        check("sync send: the timeline asks for its bin, the layout, leaving known clips, no markers",
              timeline["timelineBin"] as? [String] == ["01 Edit", "Timelines"] && timeline["leave"] as? Bool == false && (timeline["markers"] as? [[Any]])?.isEmpty == true
              && (timeline["bins"] as? [[Any]])?.first?[1] as? [String] == ["A"] && (timeline["muted"] as? [Any])?.isEmpty == true)
        options.layout = .dayCamera
        check("sync send: the rushes by day and camera, by camera, or flat",
              CameraSyncExport.rushesParts(camera: "A", day: "D", layout: .dayCamera) == ["D", "A"] && CameraSyncExport.rushesParts(camera: "A", day: "D", layout: .camera) == ["A"]
              && CameraSyncExport.rushesParts(camera: "A", day: "D", layout: .flat).isEmpty)
        let multicam = CameraSyncExport.multicamInstruction(name: "M", used: placements, label: "D", rate: 25, first: 90000, drop: false, timeline: "T",
                                                            options: options, rushes: "02 Rushes")
        let asked = multicam["clips"] as? [[Any]] ?? []
        check("sync send: a multicam clip is asked for with every clip at its place, in a timeline", multicam["action"] as? String == "multicam"
              && asked.count == placements.count && asked.first?[1] as? Int == 90000 + placements[0].record
              && multicam["startTimecode"] as? String == "01:00:00:00" && multicam["timeline"] as? String == "T", "\(asked.prefix(3))")
        let recorder = CameraSyncExport.Placement(clip: clip("s.wav", start: 0, video: false), camera: "S", videoTrack: nil, audioTrack: 3, record: 0, frames: 2500, recorder: true)
        let withSound = CameraSyncExport.multicamInstruction(name: "M", used: placements + [recorder], label: "D", rate: 25, first: 90000, drop: false,
                                                             timeline: "T", options: options, rushes: "02 Rushes")
        let sound = withSound["sound"] as? [[String: Any]] ?? []
        let alone = CameraSyncExport.multicamInstruction(name: "M", used: placements + [recorder], label: "D", rate: 25, first: 90000, drop: false,
                                                         timeline: nil, options: options, rushes: "02 Rushes")
        check("sync send: in a timeline, the recorder's sound goes under the multicam (its own track 2), not in a multicam alone",
              sound.count == 1 && sound.first?["track"] as? Int == 2 && sound.first?["mediaType"] as? Int == 2 && sound.first?["path"] as? String == "/m/s.wav"
              && (alone["sound"] as? [Any])?.isEmpty == true && (multicam["sound"] as? [Any])?.isEmpty == true, "\(sound)")
        check("sync send: a multicam clip needs DaVinci Resolve 21.1", !ResolveInfo(version: [21, 0, 5]).supportsMulticam && ResolveInfo(version: [21, 1, 0]).supportsMulticam && ResolveInfo(version: [22, 0]).supportsMulticam)
    }
}
