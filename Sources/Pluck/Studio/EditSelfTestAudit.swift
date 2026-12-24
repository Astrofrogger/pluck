import AVFoundation

/// One check per fix of the Edit page's audit (the frame-exact ones are in EditSelfTestFrames).
extension EditSelfTest {
    static func auditFixes(_ manager: DownloadManager) async {
        await snappedCuts()
        await undoKeeps()
        await detachedSounds()
        trackSwitches()
        await resolveLeftBehind()
        await lutFiles()
        await cutShortCopies(manager)
        await remadeFile(manager)
    }

    /// Cuts and trims on whole frames; keyframes trimmed off come back when the edge is dragged back.
    private static func snappedCuts() async {
        let model = await project(["a.mp4"])
        await builtProject(model)
        model.split(at: 1.013)
        check("blade cuts on a whole frame", model.project.clips.count == 2 && near(model.project.clips[0].end, 1.0, 0.0001), "1.0; got \(model.project.clips.map(\.end))")
        guard let id = model.project.clips.last?.id else { return }
        model.trim(id, start: 3.013, record: true)
        check("a trim moves by whole frames", near(model.project.clips.last?.start ?? 0, 3.0, 0.0001), "3.0; got \(model.project.clips.last?.start ?? -1)")

        let keyed = await project(["a.mp4"])
        guard let only = keyed.project.clips.first?.id else { return }
        keyed.changeKeys(only) { $0.setKeyframes(.zoom, [Keyframe(time: 0, value: 1), Keyframe(time: 1, value: 2), Keyframe(time: 6, value: 1)]) }
        let before = keyed.project.clips[0].look?.keyframes(.zoom)
        keyed.dragging()
        keyed.trim(only, start: 4, record: false)
        keyed.trim(only, start: 0, record: false)
        check("keyframes come back when a trim is dragged back", keyed.project.clips[0].look?.keyframes(.zoom) == before,
              "\(before?.count ?? 0) keyframes; got \(keyed.project.clips[0].look?.keyframes(.zoom).count ?? 0)")
    }

    /// Undo steps through the titles' look, and leaves the project's name alone.
    private static func undoKeeps() async {
        let model = await project(["a.mp4"])
        let was = model.project.titleStyle
        var style = was
        for scale in [1.5, 1.6, 1.7] { style.scale = scale; model.setTitleStyle(style) }
        model.rename("Renamed")
        model.undo()
        check("the titles' look is one undo step", model.project.titleStyle == was && model.project.clips.count == 1,
              "the look back, the clip still there; got scale \(model.project.titleStyle.scale), \(model.project.clips.count) clips")
        check("undo keeps the project's name", model.project.name == "Renamed", model.project.name)
        model.rename("Self Test")
    }

    /// A sound taken off and moved: back in its clip once, and never lost for good.
    private static func detachedSounds() async {
        func moved() async -> (ProjectModel, UUID, UUID)? {
            let model = await project(["a.mp4"])
            guard let clip = model.project.clips.first?.id else { return nil }
            model.detachAudio([clip])
            guard let sound = model.project.tracks?.first(where: { $0.kind == .audio })?.items.first?.id else { return nil }
            // As the timeline does when it's dragged by itself.
            model.setItem(sound) { $0.at = ($0.at ?? 0) + 1; $0.link = nil }
            return (model, clip, sound)
        }
        guard let (model, clip, _) = await moved(), let (other, _, sound) = await moved() else { return check("detached sound", false, "nothing taken off") }
        model.attachAudio([clip])
        let left = (model.project.tracks ?? []).filter { $0.kind == .audio }.flatMap(\.items).count
        check("attaching a moved sound doesn't double it", left == 0 && model.project.clips[0].ownAudio != false, "no sound beside it; got \(left), own \(String(describing: model.project.clips[0].ownAudio))")
        other.removeItems([sound])
        check("a moved sound taken out: the clip has its own again", other.project.clips[0].ownAudio != false, "own \(String(describing: other.project.clips[0].ownAudio))")
    }

    private static func trackSwitches() {
        var project = Project(name: "Self Test")
        var picture = ProjectTrack(kind: .video), sound = ProjectTrack(kind: .audio)
        picture.items = [ProjectClip(path: "/nonexistent/a.mp4", start: 0, end: 1)]
        sound.items = [ProjectClip(path: "/nonexistent/b.m4a", start: 0, end: 1)]
        project.tracks = [picture, sound]
        let model = ProjectModel(project: project)
        model.toggleTrack(picture.id)
        model.toggleTrack(sound.id)
        let off = model.project.tracks?[0].hidden == true && model.project.tracks?[1].muted == true
        model.undo()
        check("a track is hidden or muted in one undo step", off && model.project.tracks?[0].hidden == true && model.project.tracks?[1].muted == false,
              "\(model.project.tracks?.map { "\($0.hidden) \($0.muted)" } ?? [])")
    }

    /// The sound tracks and the music as audio tracks there: places, volumes in dB, fades in frames, overlapping songs apart.
    private static func resolveSounds() {
        var project = Project(name: "Self Test"), voice = ProjectTrack(kind: .audio, name: "Voice"), over = ProjectTrack(kind: .video)
        project.clips = [ProjectClip(path: "/x/a.mp4", start: 0, end: 20)]
        var said = ProjectClip(path: "/x/voice.wav", start: 1, end: 5)
        said.at = 2; said.volume = 0.5; said.fadeIn = 1
        voice.items = [said]
        voice.muted = true
        var silent = ProjectClip(path: "/x/silent.mp4", start: 0, end: 2), laid = ProjectClip(path: "/x/b.mp4", start: 0, end: 2)
        silent.at = 4; laid.at = 8
        over.items = [silent, laid]
        project.tracks = [voice, over]
        func song(_ at: Double, _ end: Double) -> ProjectMusic {
            ProjectMusic(path: "/x/song.mp3", at: at, start: 0, end: end, volume: 1, fadeIn: 0, fadeOut: 2)
        }
        // The second starts under the first; the third runs past the end of the edit.
        project.music = [song(0, 10), song(8, 4), song(12, 30)]
        let (items, tracks) = ProjectResolve.sounds(project, linkedAt: [:], rate: 25, rates: ["/x/b.mp4": 50], channels: ["/x/voice.wav": 1, "/x/silent.mp4": 0])
        let places = items.map { "\($0["track"] ?? 0):\($0["recordIn"] ?? 0):\($0["sourceIn"] ?? 0)-\($0["sourceOut"] ?? 0)" }
        check("send to DaVinci places every sound", places == ["2:200:0-100", "3:50:25-125", "4:0:0-250", "4:300:0-200", "5:200:0-100"], "\(places)")
        let named = tracks.map { "\($0["name"] ?? "") \($0["kind"] ?? "") \($0["on"] ?? "")" }
        check("send to DaVinci names, mutes and shapes the sound tracks", named.count == 4 && named[1] == "Voice mono false" && named[0].hasSuffix("stereo true")
              && named[2] == named[3], "\(named)")
        let volume = items[1]["volume"] as? Double ?? 0
        check("send to DaVinci gives volume in dB and fades in frames", abs(volume + 6.02) < 0.01 && items[1]["fades"] as? [Int] == [25, 0]
              && items[2]["volume"] == nil && items[3]["fades"] as? [Int] == [0, 50], "\(volume) \(items[1]["fades"] ?? "-") \(items[3]["fades"] ?? "-")")
    }

    /// Send to DaVinci says what it leaves behind, and marks sped clips.
    private static func resolveLeftBehind() async {
        let model = await project(["a.mp4", "b.mp4"])
        guard model.project.clips.count == 2 else { return }
        check("send to DaVinci: a plain edit leaves nothing behind", ProjectResolve.leftBehind(model.project).isEmpty, "\(ProjectResolve.leftBehind(model.project))")
        model.detachAudio([model.project.clips[0].id])
        model.set(model.project.clips[1].id) { $0.volume = 0.5; $0.look = { var look = ClipLook(); look.speed = 2; look.color.saturation = 20; return look }() }
        let left = ProjectResolve.leftBehind(model.project, unread: ["/x/raw.mxf"])
        check("send to DaVinci says what stays behind", left.count == 2 && left.last == "raw.mxf"
              && ProjectResolve.leftBehind(model.project, levels: false).count == 2, "\(left)")
        resolveSounds()
        let marker = ProjectResolve.speedMarker(model.project.clips[1], at: 10, frames: 50)
        check("send to DaVinci marks a sped clip", (marker?["name"] as? String)?.contains("200") == true && marker?["duration"] as? Int == 50
              && ProjectResolve.speedMarker(model.project.clips[0], at: 0, frames: 50) == nil, "\(String(describing: marker))")
    }

    /// A LUT made again is read again, one with an accent in its title reads, and one that's gone counts as missing.
    private static func lutFiles() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-lut-\(UUID().uuidString).cube")
        defer { try? FileManager.default.removeItem(at: file) }
        func write(_ top: String) {
            let rows = (0..<8).map { k in "\(k & 1 == 1 ? top : "0") \(k & 2 == 2 ? top : "0") \(k & 4 == 4 ? top : "0")" }.joined(separator: "\n")
            try? "TITLE \"Été\"\nLUT_3D_SIZE 2\n\(rows)\n".data(using: .isoLatin1)?.write(to: file)
        }
        write("1")
        let first = LUTFile.read(file.path)
        check("a LUT in an older text encoding reads", first?.size == 2)
        write("0.5")
        try? await Task.sleep(for: .milliseconds(1200))
        check("a LUT made again is read again", LUTFile.read(file.path)?.values.last == 0.5, "0.5; got \(LUTFile.read(file.path)?.values.last ?? -1)")
        var project = Project(name: "Self Test")
        var clip = ProjectClip(path: URL(fileURLWithPath: media).appendingPathComponent("a.mp4").path, start: 0, end: 2)
        var look = ClipLook()
        look.color.lut = "/nonexistent/look.cube"
        clip.look = look
        project.clips = [clip]
        check("a LUT that's gone counts as missing", ProjectModel.missingFiles(in: project) == ["/nonexistent/look.cube"], "\(ProjectModel.missingFiles(in: project))")
    }

    /// A damaged file: no steadied copy that stops halfway.
    private static func cutShortCopies(_ manager: DownloadManager) async {
        guard let ffmpeg = manager.tool("ffmpeg") else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-short-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        await make(ffmpeg, ["-f", "lavfi", "-i", "testsrc2=s=640x360:r=25:d=6", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", file.path])
        if let handle = try? FileHandle(forWritingTo: file), let size = try? handle.seekToEnd() {
            try? handle.truncate(atOffset: size / 2)
            try? handle.close()
        }
        let failed: Bool
        do { try await Stabilizer.make(file.path) { _ in }; failed = false } catch { failed = true }
        let copy = Stabilizer.copyURL(for: file.path)
        let part = copy.deletingPathExtension().appendingPathExtension("part.mov")
        check("steadying a damaged file leaves no short copy", failed && Stabilizer.copy(for: file.path) == nil && !FileManager.default.fileExists(atPath: part.path),
              "an error, no copy; got \(failed ? "an error" : "a copy")")
        try? FileManager.default.removeItem(at: copy)
    }

    /// A file made again under the same name, never edited here: its new length.
    private static func remadeFile(_ manager: DownloadManager) async {
        guard let ffmpeg = manager.tool("ffmpeg") else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-remade-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        func record(_ seconds: Int) async {
            await make(ffmpeg, ["-y", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=25:d=\(seconds)", "-c:v", "libx264", "-pix_fmt", "yuv420p", file.path])
        }
        await record(2)
        var project = Project(name: "Self Test")
        project.origin = file.path
        let first = ProjectModel(project: project)
        await first.prepareFile()
        var saved = first.project
        // A moment later (whole seconds are kept on disk).
        saved.created = .now.addingTimeInterval(-60)
        saved.modified = .now.addingTimeInterval(-59)
        await record(4)
        let again = ProjectModel(project: saved)
        await again.prepareFile()
        check("a file made again opens whole", near(again.project.clips.first?.end ?? 0, 4, 0.05), "4 s; got \(again.project.clips.first?.end ?? 0)")
        saved.clips[0].end = 1
        saved.modified = .now.addingTimeInterval(-20)
        let edited = ProjectModel(project: saved)
        await edited.prepareFile()
        check("one that was edited stays as it was", near(edited.project.clips.first?.end ?? 0, 1), "1 s; got \(edited.project.clips.first?.end ?? 0)")
    }

    private static func make(_ ffmpeg: String, _ arguments: [String]) async {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-v", "error"] + arguments
            try? process.run()
            process.waitUntilExit()
        }.value
    }
}
