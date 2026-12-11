import Foundation

extension PhotoSelfTest {
    /// Sound travel delay (-PluckScreenshotOnly syncDelay): cameras whose sound comes 0, 40, 100 and 250 ms after their
    /// picture (34 m from the stage: 0.1 s), all placed by sound against a camera at the stage, the show's light changes in
    /// every picture. Each is moved so its picture lines up to a frame, its delay noted; nothing moves for a camera that saw
    /// no light change, one that saw only a light loop or a strobe, or one 400 ms late (over 100 m: not believed). The same in
    /// any order.
    @MainActor static func syncDelayTest() async {
        let fm = FileManager.default
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("sync delay: ffmpeg", false, "no ffmpeg")
        }
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncDelay-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        func run(_ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-y", "-v", "error"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        // The stage's sound: pink noise that swells and falls, with clicks that never repeat (as syncSpeed's).
        let set = base.appendingPathComponent("set.wav")
        guard run(["-f", "lavfi", "-i", "anoisesrc=d=300:c=pink:r=16000:seed=7,volume='0.15+0.85*abs(sin(t*1.7)*sin(t*0.37+1)*sin(t*0.091+2))':eval=frame",
                   "-f", "lavfi", "-i", "aevalsrc='0.8*lt(mod(t*2.3+sin(t*0.7+0.0013*t*t),1),0.01)*sin(2*PI*900*t)':d=300:s=16000",
                   "-filter_complex", "amix=inputs=2:normalize=0", set.path]) else { return check("sync delay: the stage's sound made", false) }
        // The show's light: its own cues (0.25–0.9 s apart, up and down by turns) to 150 s, a 3.3 s loop to 200 s, a strobe after.
        struct Mix { var state: UInt64; mutating func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) } }
        var mix = Mix(state: 11), show: [(t: Double, level: Double)] = [], at = 0.0
        while at < 150 { show.append((at, show.count % 2 == 0 ? 0.55 + 0.45 * mix.next() : 0.05 + 0.4 * mix.next())); at += 0.25 + 0.65 * mix.next() }
        var loop: [(t: Double, level: Double)] = []
        at = 0
        while at < 3.3 { loop.append((at, loop.count % 2 == 0 ? 0.6 + 0.4 * mix.next() : 0.1 + 0.3 * mix.next())); at += 0.25 + 0.4 * mix.next() }
        for k in 0..<16 { show += loop.map { (t: $0.t + 150 + Double(k) * 3.3, level: $0.level) }.filter { $0.t < 200 } }
        for k in 0..<160 { show += [(t: 200 + Double(k) * 0.25, level: 1.0), (t: 200 + Double(k) * 0.25 + 0.1, level: 0.05)] }
        show.sort { $0.t < $1.t }
        func level(_ t: Double) -> Double {
            var lo = 0, hi = show.count
            while lo < hi { let mid = (lo + hi) / 2; if show[mid].t <= t { lo = mid + 1 } else { hi = mid } }
            return lo == 0 ? 0.3 : show[lo - 1].level
        }
        /// A camera's clip: the picture from show time `from` (`length` s at `fps`), its sound from `delay` earlier (it hears late).
        func make(_ path: String, from: Double, length: Double, fps: Double, delay: Double, dark: Bool = false, seed: Int) -> Bool {
            let file = base.appendingPathComponent(path), raw = file.deletingPathExtension().appendingPathExtension("gray")
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let frames = Int(length * fps)
            var bytes = [UInt8](repeating: 0, count: 64 * 36 * frames), noise = Mix(state: UInt64(seed))
            for k in 0..<frames {
                let time = from + Double(k) / fps, light = dark ? 0.5 : level(time)
                let walker = Int((time * 9).truncatingRemainder(dividingBy: 64))
                for y in 0..<36 {
                    for x in 0..<64 {
                        var value = 30 + 170 * light + Double(y) * 0.4
                        if abs(x - walker) < 6 && y > 12 && y < 30 { value = 220 }
                        bytes[k * 2304 + y * 64 + x] = UInt8(max(0, min(255, value + 4 * (noise.next() - 0.5))))
                    }
                }
            }
            guard fm.createFile(atPath: raw.path, contents: Data(bytes)) else { return false }
            defer { try? fm.removeItem(at: raw) }
            return run(["-f", "rawvideo", "-pix_fmt", "gray", "-s", "64x36", "-r", String(fps), "-i", raw.path,
                        "-ss", String(from - delay), "-t", String(length), "-i", set.path, "-f", "lavfi", "-i", "anoisesrc=d=\(length):c=white:r=16000:a=0.02:seed=\(seed)",
                        "-filter_complex", "[1:a]\(seed % 2 == 0 ? "lowpass=f=3000" : "highpass=f=200")[a];[a][2:a]amix=inputs=2:normalize=0[m]",
                        "-map", "0:v", "-map", "[m]", "-c:v", "mpeg4", "-q:v", "3", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le", "-t", String(length), file.path])
        }
        struct Shot { var path: String; var from: Double; var length: Double; var fps: Double; var delay: Double; var dark = false }
        let shots = [
            Shot(path: "Stage/A001.mov", from: 0, length: 240, fps: 25, delay: 0),
            Shot(path: "Near/B001.mov", from: 5.013, length: 60, fps: 25, delay: 0), Shot(path: "Near/B002.mov", from: 75.021, length: 60, fps: 25, delay: 0),
            Shot(path: "Mid/C001.mov", from: 6.37, length: 60, fps: 25, delay: 0.04), Shot(path: "Mid/C002.mov", from: 74.11, length: 60, fps: 25, delay: 0.04),
            Shot(path: "Hall/D001.mov", from: 4.52, length: 60, fps: 30, delay: 0.1), Shot(path: "Hall/D002.mov", from: 76.9, length: 60, fps: 30, delay: 0.1),
            Shot(path: "Back/E001.mov", from: 8.2, length: 60, fps: 50, delay: 0.25), Shot(path: "Back/E002.mov", from: 72.3, length: 60, fps: 50, delay: 0.25),
            Shot(path: "Dark/F001.mov", from: 10.4, length: 60, fps: 25, delay: 0.1, dark: true), Shot(path: "Dark/F002.mov", from: 80.2, length: 60, fps: 25, delay: 0.1, dark: true),
            Shot(path: "Loop/G001.mov", from: 152.3, length: 45, fps: 25, delay: 0.1),
            Shot(path: "Strobe/H001.mov", from: 201.1, length: 38, fps: 25, delay: 0.1),
            Shot(path: "Far/K001.mov", from: 12.7, length: 60, fps: 25, delay: 0.4), Shot(path: "Far/K002.mov", from: 82.5, length: 60, fps: 25, delay: 0.4),
        ]
        var made = true
        for (n, shot) in shots.enumerated() { made = made && make(shot.path, from: shot.from, length: shot.length, fps: shot.fps, delay: shot.delay, dark: shot.dark, seed: 100 + n) }
        try? fm.removeItem(at: set)
        guard made else { return check("sync delay: clips made", false) }
        let found = CameraSync.files(in: [base])
        var cameras = CameraSync.group(found.compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) })
        for c in cameras.indices { for i in cameras[c].clips.indices { cameras[c].clips[i].slateChecked = true } }
        check("sync delay: nine cameras", cameras.count == 9, cameras.map(\.name).joined(separator: ", "))
        let lines = Lines()
        CameraSync.delayTrace = { lines.add($0) }
        defer { CameraSync.delayTrace = nil }
        let given = cameras, began = Date()
        cameras = await CameraSync.sync(cameras, options: .init(ffmpeg: ffmpeg))
        for line in lines.take() { note("sync delay: piece \(line)") }
        func clip(_ name: String) -> SyncClip? { cameras.flatMap(\.clips).first { $0.name == name } }
        func camera(_ name: String) -> SyncCamera? { cameras.first { $0.clips.contains { $0.name == name } } }
        let anchor = clip("A001.mov")?.start ?? .nan
        func said() -> String {
            cameras.map { camera in
                "\(camera.name) delay \(camera.soundDelay.map { String(format: "%.4f", $0) } ?? "-") sure \(camera.soundDelaySure.map { String(format: "%.2f", $0) } ?? "-"): "
                    + camera.clips.map { "\($0.name) \($0.start.map { String(format: "%.4f", $0 - anchor) } ?? "-") \($0.method?.rawValue ?? "-") \(String(format: "%.2f", $0.confidence))" }.joined(separator: " ")
            }.joined(separator: " | ")
        }
        note(String(format: "sync delay: synced in %.1f s: ", Date().timeIntervalSince(began)) + said())
        /// Every clip of the shot's camera: its picture where the show was (to a frame of its own), or still where its sound put it.
        func placed(_ names: [String], corrected: Bool) -> Bool {
            names.allSatisfy { name in
                guard let shot = shots.first(where: { $0.path.hasSuffix("/" + name) }), let start = clip(name)?.start else { return false }
                return corrected ? abs(start - anchor - shot.from) <= 1 / shot.fps : abs(start - anchor - (shot.from - shot.delay)) <= 0.005
            }
        }
        func delay(_ name: String, _ want: Double) -> Bool { camera(name)?.soundDelay.map { abs($0 - want) <= 0.5 / 25 } ?? false }
        check("sync delay: the stage camera stays where its sound put it", clip("A001.mov")?.soundShift == nil && camera("A001.mov")?.soundDelay == nil, said())
        check("sync delay: a camera as near as the stage's: nothing moved", placed(["B001.mov", "B002.mov"], corrected: true) && camera("B001.mov")?.soundDelay == nil, said())
        check("sync delay: 40 ms late: pictures line up to a frame, its delay noted", placed(["C001.mov", "C002.mov"], corrected: true) && delay("C001.mov", 0.04), said())
        check("sync delay: 100 ms late (30 fps): pictures line up to a frame, its delay noted, sound place kept",
              placed(["D001.mov", "D002.mov"], corrected: true) && delay("D001.mov", 0.1) && clip("D001.mov")?.soundShift == camera("D001.mov")?.soundDelay, said())
        check("sync delay: 250 ms late (50 fps): pictures line up to a frame", placed(["E001.mov", "E002.mov"], corrected: true) && delay("E001.mov", 0.25), said())
        check("sync delay: no light change seen: nothing moved", placed(["F001.mov", "F002.mov"], corrected: false) && camera("F001.mov")?.soundDelay == nil, said())
        check("sync delay: only a light loop seen: nothing moved", placed(["G001.mov"], corrected: false) && camera("G001.mov")?.soundDelay == nil, said())
        check("sync delay: only a strobe seen: nothing moved", placed(["H001.mov"], corrected: false) && camera("H001.mov")?.soundDelay == nil, said())
        check("sync delay: 400 ms late (over 100 m): not believed, nothing moved", placed(["K001.mov", "K002.mov"], corrected: false) && camera("K001.mov")?.soundDelay == nil, said())
        check("sync delay: corrected places stay sure", ["C001.mov", "D001.mov", "E001.mov"].allSatisfy { clip($0)?.quality == .good }, said())
        // A saved sync from before (no delay fields) still opens; a held clip stays where it was, the others still line up.
        let old = (try? JSONEncoder().encode(given)).flatMap { String(data: $0, encoding: .utf8) }
        check("sync delay: a sync saved before the delay was kept opens", old.flatMap { try? JSONDecoder().decode([SyncCamera].self, from: Data($0.utf8)) }?.count == 9)
        var input = cameras
        for c in input.indices { for i in input[c].clips.indices where input[c].clips[i].name == "D001.mov" { input[c].clips[i].locked = true } }
        let again = await CameraSync.sync(input, options: .init(ffmpeg: ffmpeg))
        _ = lines.take()
        let heldStart = again.flatMap(\.clips).first { $0.name == "D001.mov" }?.start, other = again.flatMap(\.clips).first { $0.name == "D002.mov" }?.start
        check("sync delay: synced again with one clip held: it stays as it was, its camera's other clip still lines up",
              heldStart == clip("D001.mov")?.start && other.map { abs($0 - anchor - 76.9) <= 1 / 30 } == true,
              "\(heldStart ?? -1) vs \(clip("D001.mov")?.start ?? -1); D002 \(other.map { $0 - anchor } ?? -1)")
        await checkSame("sound delay", first: cameras, cameras: given) { await CameraSync.sync($0, options: .init(ffmpeg: ffmpeg)) }
    }
}
