import Foundation

extension PhotoSelfTest {
    /// Camera settings as they come (-PluckScreenshotOnly syncScenarios): jam-synced timecode, free-run timecode hours off,
    /// record-run timecode, no timecode with a right clock, a wrong time of day, the wrong date, Tentacle timecode on a sound
    /// channel, cameras without sound (jam-synced, a foreign timecode, nothing at all), sound from another event (with and
    /// without timecode), a 2.5 s clip, a clip inside a looping section, and recorders (timecode, and another day's file).
    /// Every clip is either at its true place (a frame) or not forced: no clip is shown as sure anywhere wrong.
    static func syncScenariosTest() async {
        let fm = FileManager.default
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("scenarios: ffmpeg", false, "no ffmpeg")
        }
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncScenarios-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        var seed: UInt64 = 0xC0FFEE
        func random() -> Double {
            seed &+= 0x9E3779B97F4A7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return Double(z ^ (z >> 31)) / Double(UInt64.max)
        }
        let rate = 16000.0, length = 200.0
        /// An event's sound: beats at its own tempo, random hits and notes, hiss. `loop`: that stretch repeats one 2 s bar exactly.
        func event(tempo: Double, loop: ClosedRange<Double>? = nil) -> [Float] {
            var out = [Float](repeating: 0, count: Int(length * rate))
            func add(at time: Double, seconds: Double, _ sound: (Double) -> Double) {
                let from = Int(time * rate)
                for n in 0..<Int(seconds * rate) where from + n < out.count && from + n >= 0 { out[from + n] += Float(sound(Double(n) / rate)) }
            }
            let beat = 60 / tempo
            var t = 0.0
            while t < length {
                add(at: t, seconds: 0.25) { 0.6 * sin(2 * .pi * (50 + 60 * exp(-$0 * 30)) * $0) * exp(-$0 * 12) }
                if random() < 0.4 { add(at: t + beat * (random() < 0.5 ? 0.25 : 0.75), seconds: 0.12) { 0.3 * (random() * 2 - 1) * exp(-$0 * 25) } }
                if random() < 0.6 { let pitch = 300 + random() * 1200; add(at: t + random() * beat, seconds: 0.2) { 0.2 * sin(2 * .pi * pitch * $0) * exp(-$0 * 10) } }
                t += beat
            }
            for n in out.indices { out[n] += Float(0.02 * (random() * 2 - 1)) }
            if let loop {
                let bar = Int(2 * rate), from = Int(loop.lowerBound * rate), to = Int(loop.upperBound * rate)
                for n in (from + bar)..<min(to, out.count) { out[n] = out[from + (n - from) % bar] }
            }
            return out
        }
        let show = event(tempo: 124, loop: 120...152), other = event(tempo: 97)
        // 19:00:00 UTC on 1 Jan 2026: the time of day a jam-synced timecode carries.
        let day = 1_767_294_000.0, tod = 19.0 * 3600

        enum TC { case none, jam, offset(Double), recordRun(Double) }
        struct Shot {
            var camera: String; var name: String; var s0: Double; var length: Double
            var tc = TC.none; var clock: Double? = 0; var audio = true; var foreign = false; var ltc = false
            /// What must happen: placed at its true place, or not forced (not synced, or not shown as sure).
            var mustPlace = true
            var recorder = false; var bwf: Double?
        }
        let shots: [Shot] = [
            Shot(camera: "Main", name: "M1.mov", s0: 5, length: 60, tc: .jam), Shot(camera: "Main", name: "M2.mov", s0: 100, length: 70, tc: .jam),
            Shot(camera: "Jam2", name: "J1.mov", s0: 20.37, length: 60, tc: .jam), Shot(camera: "Jam2", name: "J2.mov", s0: 121.11, length: 58, tc: .jam),
            Shot(camera: "NoTC", name: "N1.mov", s0: 30.52, length: 40), Shot(camera: "NoTC", name: "N2.mov", s0: 158.3, length: 30),
            Shot(camera: "WrongTOD", name: "W1.mov", s0: 40.21, length: 50, clock: 3 * 3600 + 17 * 60), Shot(camera: "WrongTOD", name: "W2.mov", s0: 170.4, length: 25, clock: 3 * 3600 + 17 * 60),
            Shot(camera: "WrongDay", name: "D1.mov", s0: 60.88, length: 40, clock: -2 * 86400),
            Shot(camera: "FreeRun", name: "F1.mov", s0: 10.6, length: 40, tc: .offset(-(8 * 3600 + 8 * 60 + 15.57))),
            Shot(camera: "FreeRun", name: "F2.mov", s0: 110.24, length: 45, tc: .offset(-(8 * 3600 + 8 * 60 + 15.57))),
            Shot(camera: "RecRun", name: "R1.mov", s0: 15.3, length: 30, tc: .recordRun(3600)), Shot(camera: "RecRun", name: "R2.mov", s0: 75.9, length: 30, tc: .recordRun(3630)),
            Shot(camera: "RecRun", name: "R3.mov", s0: 160.7, length: 30, tc: .recordRun(3660)),
            Shot(camera: "Tentacle", name: "L1.mov", s0: 50.44, length: 60, tc: .offset(-5 * 3600), ltc: true),
            Shot(camera: "Tentacle", name: "L2.mov", s0: 165.2, length: 30, tc: .offset(-5 * 3600), ltc: true),
            Shot(camera: "MuteJam", name: "Q1.mov", s0: 70, length: 30, tc: .jam, audio: false),
            Shot(camera: "MuteForeignTC", name: "X1.mov", s0: 80, length: 30, tc: .offset(2 * 3600 + 13 * 60), audio: false, mustPlace: false),
            Shot(camera: "MuteNothing", name: "Z1.mov", s0: 90, length: 30, audio: false, mustPlace: false),
            Shot(camera: "OtherEvent", name: "O1.mov", s0: 50, length: 40, foreign: true, mustPlace: false),
            Shot(camera: "OtherEventTC", name: "P1.mov", s0: 140, length: 40, tc: .jam, foreign: true, mustPlace: false),
            Shot(camera: "Short", name: "S1.mov", s0: 95.3, length: 2.5, mustPlace: false),
            Shot(camera: "Loop", name: "LP1.mov", s0: 126.5, length: 20, mustPlace: false),
            Shot(camera: "Recorder", name: "REC1.wav", s0: 0, length: 200, recorder: true, bwf: 0),
            Shot(camera: "Recorder", name: "REC0.wav", s0: 0, length: 120, clock: -86400, foreign: true, mustPlace: false, recorder: true, bwf: -1),
        ]

        func run(_ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        /// 16-bit PCM, `channels` interleaved.
        func wav(_ channels: [[Float]], rate: Double, to url: URL) {
            var data = Data()
            func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            let n = channels[0].count, k = channels.count
            data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + n * 2 * k)); data.append(contentsOf: Array("WAVEfmt ".utf8))
            put(UInt32(16)); put(UInt16(1)); put(UInt16(k)); put(UInt32(rate)); put(UInt32(rate * 2 * Double(k))); put(UInt16(2 * k)); put(UInt16(16))
            data.append(contentsOf: Array("data".utf8)); put(UInt32(n * 2 * k))
            for i in 0..<n { for c in 0..<k { put(Int16(max(-1, min(1, channels[c][i])) * 32767)) } }
            try? data.write(to: url)
        }
        func timecode(_ seconds: Double) -> String {
            let frames = Int((seconds * 25).rounded()), s = frames / 25
            return String(format: "%02d:%02d:%02d:%02d", s / 3600 % 24, s / 60 % 60, s % 60, frames % 25)
        }
        for shot in shots {
            let folder = base.appendingPathComponent(shot.camera, isDirectory: true)
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(shot.name)
            let source = shot.foreign ? other : show
            let gain = Float(0.5 + random() * 0.6)
            let sound = (0..<Int(shot.length * rate)).map { n -> Float in
                let i = Int(shot.s0 * rate) + n
                return (i < source.count ? source[i] * gain : 0) + Float(0.01 * (random() * 2 - 1))
            }
            let when = Date(timeIntervalSince1970: day + shot.s0 + (shot.clock ?? 0))
            if shot.recorder {
                var arguments = ["-nostdin", "-y"]
                let raw = folder.appendingPathComponent(shot.name + ".raw.wav")
                wav([sound], rate: rate, to: raw)
                arguments += ["-i", raw.path, "-c:a", "pcm_s16le", "-write_bext", "1", "-metadata", "creation_time=" + ISO8601DateFormatter().string(from: when)]
                // A recorder's timecode (samples since midnight); -1: none (it writes 0).
                if let bwf = shot.bwf { arguments += ["-metadata", "time_reference=\(bwf < 0 ? 0 : Int((tod + shot.s0 + bwf) * rate))"] }
                let ok = run(arguments + [file.path])
                try? fm.removeItem(at: raw)
                guard ok else { return check("scenarios: clips made", false, shot.name) }
                continue
            }
            var arguments = ["-nostdin", "-y", "-f", "lavfi", "-i", "color=c=0x404040:s=64x36:r=25:d=\(shot.length)"]
            if shot.audio {
                let audio = folder.appendingPathComponent(shot.name + ".wav")
                if shot.ltc {
                    // Tentacle timecode into the right channel (48 kHz), the camera's sound on the left.
                    let fast = 48000.0
                    let left = (0..<Int(shot.length * fast)).map { n in sound[min(n / 3, sound.count - 1)] }
                    // (Frames counted with a little slack: 165.2 × 25 isn't exactly a whole number in floating point.)
                    let frames = ((tod + shot.s0) * 25 + 1e-6).rounded(.down), whole = Int(frames) / 25
                    let gone = max(0, (tod + shot.s0) * 25 - frames) / 25
                    let ltc = ltcSignal(h: whole / 3600, m: whole / 60 % 60, s: whole % 60, f: Int(frames) % 25, fps: 25, drop: false,
                                        seconds: shot.length, rate: fast, offset: gone).map { $0 * 0.5 }
                    wav([left, Array(ltc.prefix(left.count))], rate: fast, to: audio)
                } else {
                    wav([sound], rate: rate, to: audio)
                }
                arguments += ["-i", audio.path, "-c:a", "pcm_s16le", "-shortest"]
            }
            arguments += ["-c:v", "mpeg4", "-q:v", "8"]
            if shot.clock != nil { arguments += ["-metadata", "creation_time=" + ISO8601DateFormatter().string(from: when)] }
            switch shot.tc {
            case .none: break
            case .jam: arguments += ["-timecode", timecode(tod + shot.s0)]
            case .offset(let by): arguments += ["-timecode", timecode(tod + shot.s0 + by)]
            case .recordRun(let at): arguments += ["-timecode", timecode(at)]
            }
            let ok = run(arguments + [file.path])
            try? fm.removeItem(at: folder.appendingPathComponent(shot.name + ".wav"))
            guard ok else { return check("scenarios: clips made", false, shot.name) }
        }

        let probes = CameraSync.files(in: [base]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) }
        var cameras = CameraSync.group(probes)
        let cache = SyncCache()
        defer { cache.clear() }
        let started = Date()
        cameras = await CameraSync.sync(cameras, options: .init(ffmpeg: ffmpeg, cache: cache, ffprobe: ffprobe))
        note("scenarios: synced \(probes.count) clips in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        let clips = cameras.flatMap(\.clips)
        guard let anchor = clips.first(where: { $0.name == "M1.mov" })?.start else { return check("scenarios: M1 placed", false) }
        func error(_ clip: SyncClip) -> Double? {
            guard let start = clip.start, let shot = shots.first(where: { $0.name == clip.name }) else { return nil }
            return (start - anchor) - (shot.s0 - 5)
        }
        for clip in clips.sorted(by: { $0.name < $1.name }) {
            guard let shot = shots.first(where: { $0.name == clip.name }) else { continue }
            let off = error(clip)
            let place = off.map { String(format: "%+.1f ms", $0 * 1000) } ?? (clip.rough != nil ? "not synced (rough place)" : "not synced")
            let how = "\(clip.method?.rawValue ?? "-") \(String(format: "%.2f", clip.confidence)) \(String(describing: clip.quality))"
            note("scenarios: \(shot.camera) \(clip.name): \(place), \(how)")
            if shot.mustPlace {
                check("scenarios: \(shot.camera) \(clip.name) at its place", off.map { abs($0) < 0.04 } ?? false, "\(place), \(how)")
            } else {
                // Not forced: not synced; or (a clip that may be found) right, never anywhere else.
                let fine = clip.start == nil || (off.map { abs($0) < 0.04 } ?? false) && ["S1.mov", "LP1.mov"].contains(clip.name)
                check("scenarios: \(shot.camera) \(clip.name) not forced", fine, "\(place), \(how)")
            }
        }
        // Never shown as sure anywhere wrong.
        let wrong = clips.filter { $0.quality == .good && (error($0).map { abs($0) >= 0.04 } ?? false) }
        check("scenarios: no clip sure and wrong", wrong.isEmpty, wrong.map { "\($0.name) \(error($0) ?? 0)" }.joined(separator: ", "))
        let tentacle = clips.filter { $0.name.hasPrefix("L") && !$0.name.hasPrefix("LP") }
        check("scenarios: Tentacle timecode read off the sound", tentacle.allSatisfy { $0.timecodeFromSound == true }, "\(tentacle.map { $0.timecodeFromSound ?? false })")
    }
}
