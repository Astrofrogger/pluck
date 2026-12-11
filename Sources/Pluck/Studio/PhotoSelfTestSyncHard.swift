import AVFoundation
import Foundation

extension PhotoSelfTest {
    /// The harder sync cases (-PluckScreenshotOnly syncHard), each with one that must not be placed: footage (see
    /// syncAdversarialTest), timecode across midnight, and LTC that only starts once the camera is rolling.
    static func syncHardTest() async {
        await syncAdversarialTest(hard: true)
        syncMidnightTest()
        await ltcLateTest()
    }

    /// A camera's timecode running through midnight (sound first): its takes either side are one clock, a take without
    /// sound goes on the right day. Offsets that differ by other than whole days still aren't one clock.
    static func syncMidnightTest() {
        func take(_ name: String, tc: Double, heard: Double?) -> SyncClip {
            var clip = SyncClip(path: "/midnight/\(name)")
            clip.timecode = tc; clip.hasVideo = true; clip.hasAudio = heard != nil; clip.fps = 25; clip.duration = 60
            if let heard { clip.start = heard; clip.method = .audio; clip.confidence = 0.9 }
            return clip
        }
        var cameras = [
            SyncCamera(name: "A", key: "a", clips: [take("A1.mov", tc: 86400 - 100, heard: 1000), take("A2.mov", tc: 50, heard: 1150),
                                                     take("A3.mov", tc: 200, heard: nil), take("A4.mov", tc: 86400 - 30, heard: nil)]),
            SyncCamera(name: "B", key: "b", clips: [take("B1.mov", tc: 3600, heard: 5000), take("B2.mov", tc: 3700, heard: 91700),
                                                     take("B3.mov", tc: 3800, heard: nil)]),
        ]
        CameraSync.placeByTimecode(&cameras)
        let a3 = cameras[0].clips[2], a4 = cameras[0].clips[3], b3 = cameras[1].clips[2]
        check("hard: midnight: takes after midnight on the clock of those before", abs((a3.start ?? 0) - 1300) < 0.001 && abs((a4.start ?? 0) - 1070) < 0.001
              && a3.confidence >= 0.85, "A3 \(a3.start ?? -1) (1300), A4 \(a4.start ?? -1) (1070), \(a3.confidence)")
        check("hard: midnight: offsets a day and 200 s apart aren't one clock", b3.start == nil, "B3 at \(b3.start ?? -1)")
    }

    /// LTC that starts ten seconds in (the timecode box plugged in once rolling): found further on, the timecode at the first
    /// frame worked back. A channel silent at the start and then speech, or with sound from the start, isn't timecode.
    static func ltcLateTest() async {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("hard: ltc late: ffmpeg", false, "no ffmpeg")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-ltc-late-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rate = 48000.0, seconds = 40.0, total = Int(seconds * rate), late = Int(10 * rate)
        func write(_ name: String, right: [Float]) -> URL? {
            let file = folder.appendingPathComponent(name)
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)),
                  let out = try? AVAudioFile(forWriting: file, settings: format.settings) else { return nil }
            buffer.frameLength = AVAudioFrameCount(total)
            for i in 0..<total {
                buffer.floatChannelData![0][i] = Float(0.4 * sin(2 * Double.pi * 220 * Double(i) / rate))
                buffer.floatChannelData![1][i] = right[i]
            }
            try? out.write(from: buffer)
            return file
        }
        let hiss = (0..<total).map { Float(0.002 * sin(Double($0) * 12.9898).truncatingRemainder(dividingBy: 1)) }
        var withLTC = hiss
        let ltc = ltcSignal(h: 10, m: 0, s: 0, f: 0, fps: 25, drop: false, seconds: seconds - 10, rate: rate, offset: 0)
        for i in 0..<min(ltc.count, total - late) { withLTC[late + i] = ltc[i] * 0.5 }
        var speech = hiss
        for i in late..<total { speech[i] = Float(0.3 * sin(2 * Double.pi * (180 + 60 * sin(Double(i) / 4000)) * Double(i) / rate)) }
        guard let a = write("late.wav", right: withLTC), let b = write("speech.wav", right: speech) else { return check("hard: ltc late: test files", false) }
        let layout = LTC.layout(a, ffprobe: ffprobe)
        let found = await LTC.find(in: a, layout: layout, fps: 25, audioOffset: 0, ffmpeg: ffmpeg, duration: seconds)
        check("hard: ltc late: found ten seconds in, the first frame's timecode worked back",
              found.map { $0.channel == 1 && abs($0.reading.seconds - (36000 - 10)) < 0.002 } ?? false,
              found.map { "ch \($0.channel) \($0.reading.seconds)" } ?? "nothing")
        let none = await LTC.find(in: b, layout: LTC.layout(b, ffprobe: ffprobe), fps: 25, audioOffset: 0, ffmpeg: ffmpeg, duration: seconds)
        check("hard: ltc late: silence then speech isn't timecode", none == nil, none.map { "\($0.reading.seconds)" } ?? "")
    }
}
