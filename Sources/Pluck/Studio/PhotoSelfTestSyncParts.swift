import Foundation

extension PhotoSelfTest {
    /// Long clips listened to in parts (a minute every five, as for clips on a share): three cameras over a 40-minute set
    /// (clips of 15 to 35 minutes, AAC in MP4 and PCM in MOV) land within a frame of the truth without a full listen, and a
    /// 20-minute clip from another event isn't synced.
    @MainActor static func syncPartsTest() async {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("sync parts: ffmpeg", false)
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("pluck-sync-parts-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        @Sendable func run(_ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-y", "-v", "error"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let made = Date()
        // A set that never repeats (pink noise swelling and falling, drifting clicks), and another event's.
        func sound(_ name: String, seconds: Int, seed: Int, rate: Double) -> URL? {
            let url = base.appendingPathComponent(name)
            return run(["-f", "lavfi", "-i", "anoisesrc=d=\(seconds):c=pink:r=16000:seed=\(seed),volume='0.15+0.85*abs(sin(t*1.7)*sin(t*0.37+1)*sin(t*0.091+2))':eval=frame",
                        "-f", "lavfi", "-i", "aevalsrc='0.8*lt(mod(t*\(rate)+sin(t*0.7+0.0013*t*t),1),0.01)*sin(2*PI*900*t)':d=\(seconds):s=16000",
                        "-filter_complex", "amix=inputs=2:normalize=0", url.path]) ? url : nil
        }
        guard let set = sound("set.wav", seconds: 2400, seed: 7, rate: 2.3), let other = sound("other.wav", seconds: 1200, seed: 99, rate: 1.9) else {
            return check("sync parts: the sound made", false)
        }
        struct Shot { var name: String; var start: Double; var length: Double; var source: URL; var mov: Bool }
        let shots = [Shot(name: "A/A001.MP4", start: 10.4, length: 2100, source: set, mov: false),
                     Shot(name: "B/B001.MOV", start: 303.7, length: 2040, source: set, mov: true),
                     Shot(name: "C/C001.MP4", start: 905.2, length: 900, source: set, mov: false),
                     Shot(name: "D/D001.MP4", start: 0, length: 1200, source: other, mov: false)]
        var ok = true
        for (k, shot) in shots.enumerated() {
            let out = base.appendingPathComponent(shot.name)
            try? fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            ok = ok && run(["-ss", String(shot.start), "-t", String(shot.length), "-i", shot.source.path,
                            "-f", "lavfi", "-i", "anoisesrc=d=\(Int(shot.length)):c=white:r=16000:a=0.02:seed=\(300 + k)",
                            "-f", "lavfi", "-i", "color=c=0x404040:s=64x36:r=25:d=\(Int(shot.length))",
                            "-filter_complex", "[0:a]\(k % 2 == 0 ? "lowpass=f=3000" : "highpass=f=200")[a];[a][1:a]amix=inputs=2:normalize=0[m]",
                            "-map", "2:v", "-map", "[m]", "-c:v", "mpeg4", "-q:v", "31", "-c:a", shot.mov ? "pcm_s16le" : "aac", "-shortest", out.path])
        }
        guard ok else { return check("sync parts: clips made", false) }
        note("sync parts: clips made in \(String(format: "%.0f", Date().timeIntervalSince(made))) s")
        let probes = CameraSync.files(in: [base]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) }
        let cameras = CameraSync.group(probes).filter { !$0.clips.isEmpty && $0.clips.allSatisfy { $0.hasVideo } }
        try? fm.removeItem(at: SyncCache.rememberedFolder)
        let before = (CameraSync.partsHeard, CameraSync.partsRelistened)
        let cache = SyncCache()
        defer { cache.clear() }
        let started = Date()
        var options = CameraSync.Options(ffmpeg: ffmpeg, sound: { cache.sound($0) }, piece: { cache.piece($0) }, cache: cache, ffprobe: ffprobe)
        options.inParts = { _ in true }
        let synced = await CameraSync.sync(cameras, options: options)
        let clips = synced.flatMap(\.clips)
        func found(_ name: String) -> SyncClip? { clips.first { $0.path.hasSuffix(name) } }
        let heard = CameraSync.partsHeard - before.0, full = CameraSync.partsRelistened - before.1
        guard let a = found("A001.MP4")?.start else { return check("sync parts: the first clip placed", false, clips.map { "\($0.name) \($0.start ?? -1)" }.joined(separator: ", ")) }
        let errors = shots.prefix(3).map { shot in found(shot.name.components(separatedBy: "/").last!)?.start.map { abs(($0 - a) - (shot.start - shots[0].start)) } ?? .infinity }
        note("sync parts: synced in \(String(format: "%.1f", Date().timeIntervalSince(started))) s, \(heard) heard in parts, \(full) then in full; errors \(errors.map { String(format: "%.4f", $0) }); "
             + clips.map { "\($0.name) \($0.method?.rawValue ?? "-") \(String(format: "%.2f", $0.confidence))" }.joined(separator: ", "))
        check("sync parts: long clips heard in parts land within a frame", heard >= 3 && errors.allSatisfy { $0 < 0.04 }, "errors \(errors), heard \(heard), full \(full)")
        check("sync parts: another event's clip isn't synced", found("D001.MP4")?.start == nil, "\(found("D001.MP4")?.start ?? -1)")
    }
}
