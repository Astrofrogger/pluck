import AVFoundation

/// Whole frames: cuts, transitions and tracks land on the same frame in the viewer and in a real export, at
/// 25 fps and at the NTSC rates, and what's laid over the picture is see-through in both. The clips are made
/// here by ffmpeg: one whose every frame shows its own number, plain colours, and one with see-through parts.
extension EditSelfTest {
    static func frames(_ manager: DownloadManager) async {
        guard let ffmpeg = manager.tool("ffmpeg") else { return check("frames: ffmpeg", false) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-frames-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        await bladeCuts(manager, ffmpeg, folder)
        for rate in ["24000/1001", "30000/1001", "60000/1001"] { await ntsc(rate, manager, ffmpeg, folder) }
        await seeThrough(manager, ffmpeg, folder)
    }

    // MARK: - Test clips

    /// Each frame's number in the picture (16 squares, bright for 1), with a tone.
    private static func counter(_ name: String, rate: String, seconds: Double, tone: Int, _ ffmpeg: String, _ folder: URL) async -> URL {
        let file = folder.appendingPathComponent(name)
        _ = await tool(ffmpeg, ["-y", "-v", "error", "-f", "lavfi", "-i",
                                "nullsrc=s=8x2:r=\(rate):d=\(seconds),format=gray,geq=lum='if(bitand(N\\,pow(2\\,X+8*Y))\\,235\\,16)',scale=320:180:flags=neighbor,setsar=1,format=yuv420p",
                                "-f", "lavfi", "-i", "sine=frequency=\(tone):sample_rate=48000:duration=\(seconds)",
                                "-c:v", "libx264", "-preset", "veryfast", "-crf", "14", "-g", "12", "-c:a", "pcm_s16le", file.path])
        return file
    }

    private static func tool(_ path: String, _ arguments: [String]) async -> Data {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-nostdin"] + arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            guard (try? process.run()) != nil else { return Data() }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }.value
    }

    /// The number each frame of a file shows.
    private static func numbers(_ file: URL, _ ffmpeg: String) async -> [Int] {
        let data = [UInt8](await tool(ffmpeg, ["-v", "error", "-i", file.path, "-an", "-fps_mode", "passthrough", "-vf", "scale=8:2:flags=area,format=gray", "-f", "rawvideo", "-"]))
        return stride(from: 0, to: data.count - 15, by: 16).map { at in (0..<16).reduce(0) { $0 + (data[at + $1] > 126 ? 1 << $1 : 0) } }
    }

    /// The number the viewer shows at a time (−1: no picture).
    private static func number(_ model: ProjectModel, at time: CMTime) async -> Int {
        let cells = await previewCells(model, at: time)
        guard cells.count == 192 else { return -1 }
        return (0..<16).reduce(0) { sum, bit in
            let x = bit % 8, y = bit / 8 * 4 + 2
            return sum + (cells[(y * 8 + x) * 3 + 1] > 126 ? 1 << bit : 0)
        }
    }

    private static func sound(_ file: URL, _ ffmpeg: String) async -> [Float] {
        await tool(ffmpeg, ["-v", "error", "-i", file.path, "-vn", "-ac", "1", "-ar", "48000", "-f", "f32le", "-"]).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// Exported as the Export panel would (the file, or nil).
    private static func export(_ model: ProjectModel, _ manager: DownloadManager, _ folder: URL) async -> URL? {
        let defaults = UserDefaults.standard
        defaults.set(folder.path, forKey: Prefs.downloadPath)
        defaults.set(false, forKey: Prefs.askLocation)
        var settings = EditorRenderSettings()
        settings.codec = .prores422
        settings.container = .mov
        let done = model.exports.finished.count
        model.exports.enqueue(ExportJob(model, project: model.project, settings: settings, audioOnly: false), manager: manager)
        func asks() -> Bool { AppDelegate.runningWork.keys.contains { $0.hasPrefix("projectExport") } }
        let asked = asks()
        for _ in 0..<1200 where model.exports.isRunning || model.exports.finished.count <= done {
            guard model.exports.isRunning || model.exports.problem == nil else { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if model.exports.finished.count <= done { check("frames: export", false, model.exports.problem ?? "no file") }
        if !asked || asks() { check("frames: quitting asks while an export runs, not after", false, "\(asked), \(asks())") }
        return model.exports.finished.count > done ? model.exports.output : nil
    }

    // MARK: - Cuts off the frame grid

    /// One file cut into 40 pieces of 1.013 s, then another: the export runs on as if never cut, and the last cut is where the timeline says.
    private static func bladeCuts(_ manager: DownloadManager, _ ffmpeg: String, _ folder: URL) async {
        let long = await counter("long.mov", rate: "25", seconds: 42, tone: 440, ffmpeg, folder)
        let last = await counter("last.mov", rate: "25", seconds: 3, tone: 2000, ffmpeg, folder)
        let model = ProjectModel(project: Project(name: "Self Test"))
        await model.add([long, last])
        guard model.project.clips.count == 2 else { return check("frames: blade clips", false) }
        model.change { project in
            let end = project.clips[1]
            project.clips = (0..<40).map { ProjectClip(path: long.path, start: Double($0) * 1.013, end: Double($0 + 1) * 1.013) } + [end]
        }
        await builtProject(model)
        guard let file = await export(model, manager, folder) else { return }
        let shown = await numbers(file, ffmpeg), heard = await sound(file, ffmpeg)
        let cut = 40 * 1.013
        // The last clip's first frame (numbers start again at 0), and where its tone starts (crossings per 10 ms: 440 Hz has ~9, 2 kHz 40).
        let picture = shown.indices.first { $0 > 500 && shown[$0] < 100 } ?? -1
        let crossings = stride(from: 0, to: heard.count - 480, by: 480).map { at in (at + 1..<at + 480).filter { (heard[$0] >= 0) != (heard[$0 - 1] >= 0) }.count }
        let tone = Double(crossings.firstIndex { $0 > 24 } ?? -100) * 0.01
        // Milliseconds with (almost) no sound before the last cut.
        let quiet = stride(from: 48, to: min(Int((cut - 0.05) * 48_000), heard.count - 48), by: 48).filter { at in (at..<at + 48).allSatisfy { abs(heard[$0]) < 0.004 } }.count
        let detail = "last cut at \(cut) s: picture at \(Double(picture) / 25), sound at \(tone); \(quiet) ms silent before it; \(shown.count) frames for \(model.project.duration * 25)"
        check("frames: 40 off-frame cuts don't push the last one later", abs(Double(picture) / 25 - cut) <= 0.041 && abs(tone - cut) <= 0.021, detail)
        check("frames: no silence at the cuts", quiet == 0, detail)
        check("frames: the export is as long as the timeline", abs(Double(shown.count) - model.project.duration * 25) <= 1, detail)
        let off = (0..<max(picture, 0)).filter { abs(shown[$0] - $0) > 1 }.count
        check("frames: a file cut in pieces runs on", picture > 0 && off == 0, "\(off) of \(picture) frames more than one off")
    }

    // MARK: - NTSC rates

    /// Cuts on exact frames: the viewer and the export show exactly those, and the arrow keys go one frame at a time.
    private static func ntsc(_ rate: String, _ manager: DownloadManager, _ ffmpeg: String, _ folder: URL) async {
        let file = await counter("n\(rate.prefix(5)).mov", rate: rate, seconds: 8, tone: 440, ffmpeg, folder)
        let model = ProjectModel(project: Project(name: "Self Test"))
        await model.add([file])
        guard model.project.clips.count == 1 else { return check("frames: \(rate) clip", false) }
        await builtProject(model)
        let parts = rate.split(separator: "/").compactMap { Double($0) }, frame = parts[1] / parts[0]
        let starts = [7, 31, 50, 77, 98, 101, 122, 131, 140, 163], length = 11
        model.change { project in
            project.clips = starts.map { ProjectClip(path: file.path, start: Double($0) * frame, end: Double($0 + length) * frame) }
        }
        try? await Task.sleep(for: .milliseconds(300))
        await builtProject(model)
        let expected = starts.flatMap { start in (0..<length).map { start + $0 } }
        // The viewer, sought to each frame as the timeline does it.
        var viewer: [Int] = []
        for k in expected.indices {
            model.seek(to: Double(k) * frame)
            try? await Task.sleep(for: .milliseconds(25))
            viewer.append(await number(model, at: model.player.currentTime()))
        }
        let wrong = zip(viewer, expected).filter { $0 != $1 }.count
        check("frames: \(rate): the viewer shows the frame it's on", wrong == 0, "\(wrong) of \(expected.count) show another frame")
        model.seek(to: 0)
        var stepped: [Int] = []
        for _ in expected.indices.dropLast() {
            model.step(frames: 1)
            try? await Task.sleep(for: .milliseconds(25))
            stepped.append(await number(model, at: model.player.currentTime()))
        }
        let missed = zip(stepped, expected.dropFirst()).filter { $0 != $1 }.count
        check("frames: \(rate): an arrow key is one frame", missed == 0, "\(missed) of \(stepped.count) off")
        guard let out = await export(model, manager, folder) else { return }
        let shown = await numbers(out, ffmpeg)
        let bad = zip(shown, expected).filter { $0 != $1 }.count
        check("frames: \(rate): the export cuts on the same frames", shown.count == expected.count && bad == 0,
              "\(bad) wrong, \(shown.count) of \(expected.count) frames; first frames \(stride(from: 0, to: shown.count, by: length).map { shown[$0] }) for \(starts)")
    }

    // MARK: - See-through

    private static func colour(_ name: String, _ source: String, tagged: Bool = true, _ ffmpeg: String, _ folder: URL) async -> URL {
        let file = folder.appendingPathComponent(name), tag = tagged ? "bt709" : "unknown"
        _ = await tool(ffmpeg, ["-y", "-v", "error", "-f", "lavfi", "-i", "\(source)", "-vf",
                                "scale=out_color_matrix=bt709:out_range=tv,format=yuva444p10le,setparams=color_primaries=\(tag):color_trc=\(tag):colorspace=\(tag)",
                                "-c:v", "prores_ks", "-profile:v", "4", file.path])
        return file
    }

    /// Cropped, turned and faded overlays over a green picture: green shows around and through them, alike in the viewer and the export.
    private static func seeThrough(_ manager: DownloadManager, _ ffmpeg: String, _ folder: URL) async {
        let green = await colour("green.mov", "color=0x20A040:s=640x360:r=25:d=2,format=rgb24", ffmpeg, folder)
        let plain = await colour("plain.mov", "color=0xE08040:s=640x360:r=25:d=2,format=rgb24", ffmpeg, folder)
        // A logo: an orange square in the middle, nothing around it.
        let logo = await colour("logo.mov", "color=black@0.0:s=640x360:r=25:d=2,format=rgba,drawbox=x=240:y=90:w=160:h=180:color=0xE08040@1:t=fill:replace=1", ffmpeg, folder)
        let model = ProjectModel(project: Project(name: "Self Test"))
        await model.add([green])
        guard model.project.clips.count == 1 else { return check("overlay: clip", false) }
        func compare(_ name: String, _ file: URL?, main: Bool = false, _ wanted: ([Int]) -> String?, item change: (inout ProjectClip) -> Void = { _ in }, _ body: (inout ClipLook) -> Void = { _ in }) async {
            var look = ClipLook()
            body(&look)
            model.change { project in
                project.clips[0].look = main ? look : nil
                project.tracks = nil
                guard let file else { return }
                var item = ProjectClip(path: file.path, start: 0, end: 2)
                item.at = 0
                item.look = look
                change(&item)
                var track = ProjectTrack(kind: .video)
                track.items = [item]
                project.tracks = [track]
            }
            try? await Task.sleep(for: .milliseconds(300))
            await builtProject(model)
            let viewer = await previewCells(model, at: 1)
            guard let out = await export(model, manager, folder) else { return }
            let exported = exportCells(out, at: 1, ffmpeg: ffmpeg)
            let worst = zip(viewer, exported).map { abs($0 - $1) }.max() ?? 999
            check("overlay: \(name), viewer and export alike", viewer.count == 192 && worst <= 10, "largest difference \(worst)/255")   // (a pixel along a slanted edge)
            check("overlay: \(name), viewer", wanted(viewer) == nil, wanted(viewer) ?? "")
            check("overlay: \(name), export", wanted(exported) == nil, wanted(exported) ?? "")
        }
        /// The cell (0…7 across and down) has this colour.
        func cell(_ cells: [Int], _ x: Int, _ y: Int, _ rgb: [Int]) -> String? {
            guard cells.count == 192 else { return "no picture" }
            let got = Array(cells[(y * 8 + x) * 3..<(y * 8 + x) * 3 + 3])
            return zip(got, rgb).allSatisfy { abs($0 - $1) <= 6 } ? nil : "cell \(x),\(y): \(got) for \(rgb)"
        }
        let back = [0x20, 0xA0, 0x40], front = [0xE0, 0x80, 0x40]
        await compare("cropped and turned", plain, { cell($0, 0, 0, back) ?? cell($0, 1, 4, back) ?? cell($0, 7, 7, back) ?? cell($0, 5, 4, front) }) {
            $0.cropLeft = 0.4; $0.rotation = 20
        }
        await compare("half see-through", plain, { cell($0, 4, 4, [128, 144, 64]) ?? cell($0, 0, 0, [128, 144, 64]) }) { $0.opacity = 0.5 }
        // (HD: macOS guesses other colours for a small one.)
        let untagged = await colour("untagged.mov", "color=0xE08040:s=1280x720:r=25:d=2,format=rgb24", tagged: false, ffmpeg, folder)
        await compare("a clip without colour tags", untagged, { cell($0, 4, 4, front) ?? cell($0, 0, 0, back) }) { $0.cropLeft = 0.2 }
        await compare("a logo with a colour change", logo, { cell($0, 0, 0, back) ?? cell($0, 7, 4, back) }) { $0.color.contrast = 5 }
        await compare("a logo at 50 %", logo, { cell($0, 0, 0, back) ?? cell($0, 3, 3, [128, 144, 64]) }) { $0.opacity = 0.5 }
        await compare("keyframed to 50 %", plain, { cell($0, 4, 4, [128, 144, 64]) }) { $0.setKey(.opacity, 0.5, at: 0); $0.setKey(.opacity, 0.5, at: 2) }
        await compare("faded in halfway", plain, { cell($0, 4, 4, [128, 144, 64]) }, item: { $0.fadeIn = 2 })
        await compare("moved and zoomed at 50 %", plain, { cell($0, 0, 4, back) ?? cell($0, 7, 6, [128, 144, 64]) ?? cell($0, 7, 0, back) }) {
            $0.opacity = 0.5; $0.zoom = 0.5; $0.x = 0.25; $0.y = -0.25
        }
        await compare("the main picture at 50 % is on black", nil, main: true, { cell($0, 4, 4, [16, 80, 32]) }) { $0.opacity = 0.5 }
    }
}
