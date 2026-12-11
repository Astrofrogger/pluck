import Foundation

/// Screenshot mode's scenes for the review, the Send panel and the syncing page (-PluckScreenshot syncreview, syncsend, syncing, syncedit):
/// a model set up by hand over a few small files (-PluckScreenshotFile <folder>: A001…D003.mov and ZOOM0001.wav made by ffmpeg), never
/// synced and never in touch with DaVinci Resolve.
@MainActor
enum CameraSyncScene {
    private static func clip(_ folder: URL, _ name: String, _ ext: String = "mov", start: Double?, rough: Double? = nil, duration: Double, audio: Bool = true,
                             video: Bool = true, confidence: Double = 0.9, method: SyncClip.Method? = .audio, slateOff: Int? = nil) -> SyncClip {
        var clip = SyncClip(path: folder.appendingPathComponent(name + "." + ext).path, duration: duration, fps: video ? 25 : 0, hasAudio: audio, hasVideo: video)
        clip.start = start
        clip.rough = rough
        clip.method = start != nil ? method : nil
        clip.confidence = start != nil ? confidence : 0
        clip.slateOff = slateOff
        clip.width = 640
        clip.height = 360
        return clip
    }

    /// The cameras of the agreed renders (a recorder named Sound).
    static func cameras(_ folder: URL, onlyChecked: Bool = false) -> [SyncCamera] {
        func camera(_ name: String, _ clips: [SyncClip]) -> SyncCamera { SyncCamera(name: name, key: "scene:" + name, clips: clips) }
        var d002 = clip(folder, "D002", start: 48, duration: 24, confidence: 0.65)
        d002.created = Date(timeIntervalSince1970: 1_777_636_800)
        if onlyChecked { d002.confirmed = true; d002.locked = true }
        return [
            camera("CamA", [clip(folder, "A001", start: 1, duration: 38), clip(folder, "A002", start: 44, duration: 40)]),
            camera("CamB", [clip(folder, "B001", start: 9, duration: 44)]),
            camera("CamC", [clip(folder, "C001", start: nil, rough: 26, duration: 31, audio: false, slateOff: 3)]),
            camera("Drone", [clip(folder, "DJI_0001", start: nil, rough: 38, duration: 20, audio: false)]),
            camera("Sound", [clip(folder, "ZOOM0001", "wav", start: 0, duration: 100, video: false)]),
            camera("CamD", [d002, clip(folder, "D003", start: nil, rough: 66, duration: 24, audio: false)]),
        ]
    }

    /// Small real files for the scene's clips where there are none (a folder from -PluckScreenshotFile has them already): colour bars
    /// and a tone, made by ffmpeg once into the home, so the Edit page has footage to show instead of offline clips.
    private static func makeFiles(in folder: URL, for cameras: [SyncCamera]) {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for clip in cameras.flatMap(\.clips) where !FileManager.default.fileExists(atPath: clip.path) {
            var args = ["-v", "error", "-y"]
            if clip.hasVideo { args += ["-f", "lavfi", "-i", "smptebars=size=640x360:rate=25:duration=\(clip.duration)"] }
            if clip.hasAudio { args += ["-f", "lavfi", "-i", "aevalsrc=sin(2*PI*220*t)*abs(sin(2*PI*1.3*t))*(0.4+0.6*abs(sin(2*PI*0.37*t))):s=48000:d=\(clip.duration)"] }
            args += clip.hasVideo ? ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"] : []
            args += clip.hasAudio ? ["-c:a", clip.hasVideo ? "aac" : "pcm_s16le"] : []
            args.append(clip.path)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = args
            try? process.run()
            process.waitUntilExit()
        }
    }

    static func show(_ scene: String, folder: String?) {
        let model = CameraSyncModel.shared
        model.proxyOfferClosed = true
        let media = URL(fileURLWithPath: folder ?? NSHomeDirectory() + "/SyncScene")
        if folder == nil, ["syncreview", "syncsend", "syncedit"].contains(scene) { makeFiles(in: media, for: cameras(media)) }
        if scene != "syncedit" { StudioNavigator.shared.open(windowID: "syncCameras") }
        switch scene {
        case "syncreview":
            model.cameras = cameras(media)
            model.playhead = 59
            model.hear = .sound
            model.select(model.clips.first { $0.name == "D002.mov" }?.id)
        case "syncsend":
            var cameras = cameras(media, onlyChecked: true).filter { $0.name != "CamC" && $0.name != "Drone" }
            cameras[2].clips.removeAll { $0.name == "D003.mov" }
            cameras.append(cameras.remove(at: 1))
            for c in cameras.indices { for i in cameras[c].clips.indices { cameras[c].clips[i].created = Date(timeIntervalSince1970: 1_777_636_800) } }
            model.cameras = cameras
            model.angle = cameras[0].id
            model.playhead = 59
            // A neutral set of bins as Resolve would list them: nothing is asked of Resolve here.
            model.resolveInfo = ResolveInfo(project: "Spring Gala", bins: ["01 Edit", "01 Edit / Timelines", "02 Rushes", "03 Sound"], projects: ["Spring Gala"], version: [21, 2, 0])
            model.resolveOptions = ResolveSendOptions(make: .both, layout: .dayCamera, rushesBin: "02 Rushes", timelineBin: "01 Edit / Timelines")
            CameraSyncView.sendName = "Spring Gala 2026-05-01"
            model.sendOpen = true
        case "syncing":
            let names = ["CamA": 24, "CamB": 19, "CamC": 22, "CamD": 27, "Drone": 16]
            var cameras: [SyncCamera] = []
            // How far each camera is: the sure and to-check clips so far, the ones being listened to, the rest not yet.
            let done: [String: [Int]] = ["CamA": [1, 1, 1, 1, 2, 1, 0, 0, 0], "CamB": [1, 1, 1, 0, 0, 0], "CamC": [1, 2, 1, 1, 0, 0, 0, 0], "CamD": [1, 1, 2, 1, 2, 0, 0, 0]]
            var listening: Set<UUID> = []
            for name in ["CamA", "CamB", "CamC", "CamD", "Drone"] {
                var clips: [SyncClip] = []
                let letter = name == "Drone" ? "DJI_" : String(name.last!)
                if name == "Drone" {
                    for (n, at) in [12.0, 22, 44, 61].enumerated() {
                        clips.append(clip(media, "DJI_01\(String(format: "%02d", n + 1))", start: nil, rough: at, duration: at == 44 ? 6 : 5, audio: false))
                    }
                } else {
                    var at = 1.0
                    for (n, kind) in done[name]!.enumerated() {
                        let length = [9.0, 7, 11, 8, 6, 12, 8, 9, 10][n % 9]
                        var c = clip(media, "\(letter)\(String(format: "%03d", n + 1))", start: kind == 0 ? nil : at, duration: length, confidence: kind == 2 ? 0.5 : 0.9)
                        if kind == 0 { c.rough = nil }
                        clips.append(c)
                        if kind == 0, clips.filter({ $0.start == nil }).count == 1 { listening.insert(c.id) }
                        at += length + 1
                    }
                }
                _ = names
                cameras.append(SyncCamera(name: name, key: "scene:" + name, clips: clips))
            }
            cameras.insert(SyncCamera(name: "Sound", key: "scene:Sound", clips: [
                clip(media, "ZOOM0001", "wav", start: 0, duration: 33, video: false), clip(media, "ZOOM0002", "wav", start: 34, duration: 33, video: false),
                clip(media, "ZOOM0003", "wav", start: 68, duration: 32, video: false)]), at: 4)
            // As a real run has it: nothing placed in the cameras yet, the places found so far in `live`.
            var found: [UUID: SyncClip] = [:]
            for c in cameras.indices { for i in cameras[c].clips.indices where cameras[c].clips[i].start != nil {
                found[cameras[c].clips[i].id] = cameras[c].clips[i]
                cameras[c].clips[i].start = nil
                cameras[c].clips[i].method = nil
            } }
            model.cameras = cameras
            model.live = found
            model.listening = listening
            model.status = String(localized: "Matching")
            model.stage = .matching
            model.syncing = true
            model.progress = 0.41
            model.runStart = Date.now.addingTimeInterval(-150)
            model.liveLine = CameraSyncModel.stageWord(.matching) + " CamD · D017"
            model.task = Task { try? await Task.sleep(for: .seconds(3600)) }
        case "syncedit":
            // The Edit page's media panel with the clips placed since "Edit Sure Clips": the project holds the first sure ones.
            let all = cameras(media, onlyChecked: true)
            model.cameras = all
            let early = all.map { camera -> SyncCamera in var camera = camera; camera.clips = camera.clips.filter { $0.start != nil && $0.name != "D002.mov" }; return camera }
                .filter { !$0.clips.isEmpty }
            let first = early.flatMap(\.clips).compactMap(\.start).min() ?? 0
            var project = CameraSyncExport.project(early, name: String(localized: "Synced Cameras"), first: first)
            // (Debug builds abort on the Edit page with these lanes in an off-screen snapshot; release builds are fine. PluckSceneNoTracks drops them.)
            if UserDefaults.standard.bool(forKey: "PluckSceneNoTracks") { project.tracks = nil }
            ProjectStore.save(project)
            model.editLink = .init(project: project.id, first: first)
            StudioNavigator.shared.open(project)
        default: break
        }
    }
}
