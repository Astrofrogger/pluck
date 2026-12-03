import AVFoundation
import Foundation

extension PhotoSelfTest {
    /// LTC made here (the bits as the standard lays them out), read back: at every frame rate, inverted, with noise and a
    /// level change; music isn't taken for it; a camera file with LTC on one channel and its sound on the other gets that
    /// timecode, and its sound is read without the timecode channel.
    static func ltcTest() async {
        // 1. Each rate, from 13:45:10:05 (29.97 drop frame from 13:45:10;05), starting 0.3 s into a frame.
        for (fps, drop) in [(24000.0 / 1001, false), (24.0, false), (25.0, false), (30000.0 / 1001, true), (30.0, false)] {
            let signal = ltcSignal(h: 13, m: 45, s: 10, f: 5, fps: fps, drop: drop, seconds: 3, rate: 48000, offset: 0.3 / fps)
            let read = LTC.decode(signal, rate: 48000, fps: fps)
            let text = String(format: "13:45:10%@05", drop ? ";" : ":")
            let expected = (CameraSync.seconds(timecode: text, fps: fps) ?? 0) + 0.3 / fps
            check("ltc: reads \(fps.formatted(.number.precision(.fractionLength(3)))) fps", read.map { abs($0.seconds - expected) < 0.0005 && abs($0.fps - fps) < 0.001 && $0.drop == drop } ?? false,
                  "read \(read.map { "\($0.seconds) at \($0.fps) drop \($0.drop)" } ?? "nothing"), expected \(expected)")
        }
        // 2. Upside down, quiet, with hiss: still read.
        var rough = ltcSignal(h: 1, m: 2, s: 3, f: 4, fps: 25, drop: false, seconds: 2, rate: 48000, offset: 0).map { -$0 * 0.05 }
        var seed: UInt64 = 7
        for i in rough.indices {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            rough[i] += (Float(seed >> 40) / Float(1 << 24) - 0.5) * 0.01
        }
        let roughRead = LTC.decode(rough, rate: 48000, fps: 25)
        check("ltc: inverted, quiet, with hiss", roughRead.map { abs($0.seconds - 3723.16) < 0.0005 } ?? false, "\(roughRead?.seconds ?? -1)")
        // 3. Not LTC: a beat with a melody, and silence.
        let music = (0..<96000).map { i -> Float in
            let t = Float(i) / 48000
            return 0.3 * sin(2 * .pi * 440 * t) * (t.truncatingRemainder(dividingBy: 0.5) < 0.1 ? 1 : 0.2) + 0.2 * sin(2 * .pi * 1000 * t)
        }
        check("ltc: music and silence aren't timecode", LTC.decode(music, rate: 48000) == nil && LTC.decode([Float](repeating: 0, count: 96000), rate: 48000) == nil)

        // 4. A camera file: sound on the left, LTC on the right.
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("ltc: ffmpeg", false, "no ffmpeg")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-ltc-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("camera.wav")
        let ltc = ltcSignal(h: 19, m: 39, s: 42, f: 15, fps: 25, drop: false, seconds: 8, rate: 48000, offset: 0).map { $0 * 0.5 }
        let left = (0..<ltc.count).map { i in Float(0.4 * sin(2 * Double.pi * 220 * Double(i) / 48000)) }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(ltc.count)),
              let out = try? AVAudioFile(forWriting: file, settings: format.settings) else { return check("ltc: test file", false) }
        buffer.frameLength = AVAudioFrameCount(ltc.count)
        for i in ltc.indices { buffer.floatChannelData![0][i] = left[i]; buffer.floatChannelData![1][i] = ltc[i] }
        try? out.write(from: buffer)
        let layout = LTC.layout(file, ffprobe: ffprobe)
        let found = await LTC.find(in: file, layout: layout, fps: 25, audioOffset: 0, ffmpeg: ffmpeg)
        check("ltc: found on the second channel of a camera file", found.map { $0.channel == 1 && abs($0.reading.seconds - (19 * 3600 + 39 * 60 + 42 + 0.6)) < 0.002 } ?? false,
              "layout \(layout), \(found.map { "ch \($0.channel) \($0.reading.seconds)" } ?? "nothing")")
        // A real clip to try (its path in ~/.pluck-test/ltc-real.txt): what's found is noted, not checked.
        if let real = try? String(contentsOfFile: NSHomeDirectory() + "/../ltc-real.txt", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !real.isEmpty {
            let url = URL(fileURLWithPath: real)
            let layout = LTC.layout(url, ffprobe: ffprobe)
            let started = Date.now
            let got = await LTC.find(in: url, layout: layout, fps: 25, audioOffset: 0, ffmpeg: ffmpeg)
            let tc = got.map { r -> String in
                let t = r.reading.seconds
                return String(format: "%02d:%02d:%05.2f at %.3f fps, stream %d channel %d, rest %@", Int(t) / 3600, Int(t) / 60 % 60, t.truncatingRemainder(dividingBy: 60),
                              r.reading.fps, r.stream, r.channel, (r.soundMap ?? []).joined(separator: " "))
            }
            note("ltc real: \(url.lastPathComponent) layout \(layout): \(tc ?? "no LTC") (\(Date.now.timeIntervalSince(started)) s)")
        }
        var clip = SyncClip(path: file.path)
        clip.hasAudio = true; clip.timecode = 41538.28; clip.audioLayout = layout
        if let found { CameraSync.useLTC(found, on: &clip) }
        // Its sound without the timecode: the left channel's tone alone (no LTC's square edges: no sample near ±0.5).
        let rest = (try? await AudioFeatures.samples(of: file, ffmpeg: ffmpeg, duration: 1, rate: 48000, map: clip.soundMap)) ?? []
        let peak = rest.map { abs($0) }.max() ?? 0
        check("ltc: the clip takes it as its timecode, its sound read without it",
              clip.timecodeFromSound == true && abs((clip.timecode ?? 0) - (19 * 3600 + 39 * 60 + 42.6)) < 0.002 && clip.hasAudio && !rest.isEmpty && abs(peak - 0.4) < 0.02,
              "tc \(clip.timecode ?? -1), map \(clip.soundMap ?? []), peak \(peak)")
        // Resolve is told to leave that channel out: the second of the file's (and of a later stream: counted on).
        let placement = CameraSyncExport.Placement(clip: clip, camera: "A", videoTrack: 1, audioTrack: 1, record: 0, frames: 25)
        var later = clip; later.audioLayout = [2, 2]
        if let found { var moved = found; moved.stream = 1; moved.channel = 0; CameraSync.useLTC(moved, on: &later) }
        var silent = placement; silent.audioTrack = nil
        let told = CameraSyncExport.ltcChannels([placement, placement, silent])
        check("ltc: its channel is left out in Resolve", clip.ltcChannel == 2 && later.ltcChannel == 3 && told.count == 1 && told.first?.last as? Int == 2,
              "channel \(clip.ltcChannel ?? -1), later \(later.ltcChannel ?? -1), told \(told)")
    }

    /// LTC as the standard writes it: 80 bits a frame, each bit a level change at its start, a 1 one more in its middle;
    /// BCD timecode, the drop-frame flag, the sync word last. `offset`: seconds of the first frame already gone at sample 0.
    static func ltcSignal(h: Int, m: Int, s: Int, f: Int, fps: Double, drop: Bool, seconds: Double, rate: Double, offset: Double) -> [Float] {
        let base = Int(fps.rounded())
        var frame = ((h * 60 + m) * 60 + s) * base + f
        if drop {
            // Drop-frame numbering: frame labels to frame count (labels 0 and 1 skipped each minute, not each tenth).
            let minutes = h * 60 + m
            frame -= 2 * (minutes - minutes / 10)
        }
        var bits: [UInt8] = []
        let frames = Int(seconds * fps) + 2
        for n in 0..<frames {
            var count = frame + n
            if drop {
                // Back to a label: add the skipped numbers.
                let perTen = 17982, perMinute = 1798
                let tens = count / perTen, rest = count % perTen
                count += 18 * tens + (rest > 1 ? 2 * ((rest - 2) / perMinute) : 0)
            }
            let ff = count % base, ss = count / base % 60, mm = count / base / 60 % 60, hh = count / base / 3600 % 24
            var f80 = [UInt8](repeating: 0, count: 80)
            func put(_ value: Int, _ at: Int, _ width: Int) { for b in 0..<width { f80[at + b] = UInt8((value >> b) & 1) } }
            put(ff % 10, 0, 4); put(ff / 10, 8, 2); f80[10] = drop ? 1 : 0
            put(ss % 10, 16, 4); put(ss / 10, 24, 3); put(mm % 10, 32, 4); put(mm / 10, 40, 3); put(hh % 10, 48, 4); put(hh / 10, 56, 2)
            for (k, b) in LTC.sync.enumerated() { f80[64 + k] = b }
            bits += f80
        }
        let bitLength = rate / (fps * 80)
        let total = Int(seconds * rate)
        var out = [Float](repeating: 0, count: total)
        // Ones before each bit (each a flip more), so the level at any moment is a sum, not a count each time.
        var ones = [Int](repeating: 0, count: bits.count + 1)
        for (k, b) in bits.enumerated() { ones[k + 1] = ones[k] + Int(b) }
        let skip = offset * rate
        for i in 0..<total {
            let t = Double(i) + skip
            let index = Int(t / bitLength), within = t / bitLength - Double(index)
            guard index < bits.count else { break }
            // The level at this moment: flipped at each bit's start, and halfway through a 1.
            let flips = 1 + index + ones[index] + (bits[index] == 1 && within >= 0.5 ? 1 : 0)
            out[i] = flips % 2 == 0 ? 0.8 : -0.8
        }
        return out
    }
}
