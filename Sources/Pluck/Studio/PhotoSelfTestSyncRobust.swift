import Foundation

extension PhotoSelfTest {
    /// Sync Cameras when the footage isn't tidy (run with the proxies test): sound on a clip's or a proxy's second track
    /// (the first silent, as Resolve writes a RED clip's proxy), a proxy without sound, a clip that can't be read (its
    /// proxy stays), a silent clip and one from elsewhere (said why, never forced), record-run timecode that stood still
    /// between takes, and a clip that isn't synced still showing at its clock's rough place.
    @MainActor static func syncRobustTest(ffmpeg: String) async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncRobust-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)

        // 1. Timecode that didn't run through (pure): a Canon's record run, a time-of-day clock, a camera dating takes at their end.
        func clip(_ name: String, tc: Double, length: Double, at date: Double, fromFile: Bool = false) -> SyncClip {
            var clip = SyncClip(path: "/x/\(name).mov")
            (clip.hasVideo, clip.hasAudio, clip.fps, clip.duration, clip.timecode) = (true, true, 25, length, tc)
            (clip.created, clip.clockFromFile) = (Date(timeIntervalSince1970: 1_767_294_000 + date), fromFile)
            return clip
        }
        func runs(_ clips: [SyncClip]) -> Int { Set(CameraSync.clockRuns(clips).values).count }
        check("sync robust: record-run timecode (takes end to end in timecode, minutes apart by the clock) is told from a clock",
              runs([clip("a", tc: 3600, length: 100, at: 0), clip("b", tc: 3700, length: 50, at: 220)]) == 2
              && runs([clip("a", tc: 3600, length: 100, at: 0), clip("b", tc: 3820, length: 50, at: 220)]) == 1
              // (Dated at the take's end.)
              && runs([clip("a", tc: 3600, length: 100, at: 100), clip("b", tc: 3820, length: 50, at: 270)]) == 1
              // (Past midnight, and dates off the file: not judged.)
              && runs([clip("a", tc: 86000, length: 100, at: 0), clip("b", tc: 200, length: 50, at: 600)]) == 1
              && runs([clip("a", tc: 3600, length: 100, at: 0, fromFile: true), clip("b", tc: 3700, length: 50, at: 220, fromFile: true)]) == 1)
        // A take the sound didn't place, after a gap the timecode didn't count: not put end to end with the one it did.
        func placedByTimecode(gap: Double) -> Double? {
            var first = clip("x1", tc: 3600, length: 100, at: 0), second = clip("x2", tc: 3700, length: 50, at: gap), other = clip("y1", tc: 3650, length: 300, at: 50)
            let cameras = [SyncCamera(name: "X", key: "x", clips: [first, second]), SyncCamera(name: "Y", key: "y", clips: [other])]
            (first.start, first.method, first.confidence) = (7600, .audio, 0.9)
            (other.start, other.method, other.confidence) = (7650, .audio, 0.9)
            second.start = nil
            let sound = [SyncCamera(name: "X", key: "x", clips: [first, second]), SyncCamera(name: "Y", key: "y", clips: [other])]
            return CameraSync.byTimecode(cameras, sound: sound)?[0].clips[1].start
        }
        check("sync robust: a take isn't placed by timecode that stood still before it, and is by timecode that ran on",
              placedByTimecode(gap: 220) == nil && placedByTimecode(gap: 100) == 3700, "\(placedByTimecode(gap: 220) ?? -1) \(placedByTimecode(gap: 100) ?? -1)")

        // A take nothing placed, in a camera one take of which its sound placed (not surely enough to make its timecode the clock).
        func ownTimecode(gap: Double) -> SyncClip {
            var quiet = clip("q1", tc: 3600, length: 60, at: 0), heard = clip("q2", tc: 3700, length: 500, at: gap)
            (heard.start, heard.method, heard.confidence) = (9000, .audio, 0.66)
            quiet.start = nil
            var cameras = [SyncCamera(name: "Q", key: "q", clips: [quiet, heard])]
            CameraSync.placeByOwnTimecode(&cameras)
            return cameras[0].clips[0]
        }
        check("sync robust: a take nothing placed goes by its camera's timecode from a take its sound placed (to check), not across a gap it stood still",
              ownTimecode(gap: 100).start == 8900 && ownTimecode(gap: 100).confidence == 0.55 && ownTimecode(gap: 100).method == .timecodeOffset
              && ownTimecode(gap: 400).start == nil, "\(ownTimecode(gap: 100).start ?? -1) \(ownTimecode(gap: 400).start ?? -1)")

        // 2. A clip that isn't synced shows where it's drawn (its clock's rough place).
        var loose = clip("loose", tc: 0, length: 40, at: 0)
        loose.rough = 500
        let angle = SyncCamera(name: "L", key: "l", clips: [loose])
        check("sync robust: a clip that isn't synced still shows at its rough place", SyncAngleViewer.clip(of: angle, at: 510)?.start == 500
              && SyncAngleViewer.clip(of: angle, at: 100) == nil)

        // 3. Real files. One event's sound (beats, hits and notes at random), and another's.
        func event(_ name: String, seed: UInt64) -> URL {
            var state = seed
            func random() -> Double {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return Double(z ^ (z >> 31)) / Double(UInt64.max)
            }
            let rate = 16000.0
            var out = [Float](repeating: 0, count: Int(60 * rate))
            func add(at time: Double, seconds: Double, _ sound: (Double) -> Double) {
                let from = Int(time * rate)
                for n in 0..<Int(seconds * rate) where from + n < out.count { out[from + n] += Float(sound(Double(n) / rate)) }
            }
            var t = 0.0
            while t < 60 {
                add(at: t, seconds: 0.25) { 0.5 * sin(2 * .pi * (50 + 60 * exp(-$0 * 30)) * $0) * exp(-$0 * 12) }
                if random() < 0.5 { add(at: t + 0.12 + random() * 0.3, seconds: 0.12) { 0.3 * (random() * 2 - 1) * exp(-$0 * 25) } }
                if random() < 0.7 { let pitch = 300 + random() * 1200; add(at: t + random() * 0.45, seconds: 0.2) { 0.2 * sin(2 * .pi * pitch * $0) * exp(-$0 * 10) } }
                t += 0.3 + random() * 0.4
            }
            for n in out.indices { out[n] += Float(0.01 * (random() * 2 - 1)) }
            var data = Data()
            func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + out.count * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
            put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
            data.append(contentsOf: Array("data".utf8)); put(UInt32(out.count * 2))
            for sample in out { put(Int16(max(-1, min(1, sample)) * 32000)) }
            let url = base.appendingPathComponent(name)
            try? data.write(to: url)
            return url
        }
        let show = event("show.wav", seed: 0xC0FFEE), elsewhere = event("elsewhere.wav", seed: 0xBEEF)
        /// A clip `length` seconds long; each sound track either a stretch of an event's sound from `from`, or silence (nil).
        func make(_ path: String, size: String, length: Double, tracks: [(URL, Double)?], timecode: String? = nil, at date: Double = 0) -> Bool {
            let file = base.appendingPathComponent(path)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var arguments = ["-nostdin", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc=s=\(size):r=25:d=\(length)"]
            for track in tracks {
                if let (sound, from) = track { arguments += ["-ss", String(from), "-t", String(length), "-i", sound.path] }
                else { arguments += ["-f", "lavfi", "-t", String(length), "-i", "anullsrc=r=48000:cl=mono"] }
            }
            arguments += ["-map", "0:v"] + tracks.indices.flatMap { ["-map", "\($0 + 1):a"] }
            if let timecode { arguments += ["-timecode", timecode, "-metadata", "creation_time=" + ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_767_294_000 + date))] }
            arguments += ["-c:v", "mpeg4", "-q:v", "10", "-c:a", "pcm_s16le", "-ar", "48000", "-t", String(length), file.path]
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let made = make("A-cam/A001.mov", size: "640x360", length: 50, tracks: [(show, 0)])
            // Sound on the second track only, the first silent: the clip itself, and a clip's proxy (as Resolve writes a RED clip's).
            && make("B-cam/B001.mov", size: "640x360", length: 30, tracks: [nil, (show, 10)])
            && make("D-cam/D001.mov", size: "640x360", length: 30, tracks: [(show, 5)])
            && make("D-cam/Proxy/D001.mov", size: "320x180", length: 30, tracks: [nil, nil, (show, 5), (show, 5)])
            // A proxy with no sound at all: the clip itself is listened to.
            && make("C-cam/C001.mov", size: "640x360", length: 30, tracks: [(show, 15)])
            && make("C-cam/Proxy/C001.mov", size: "320x180", length: 30, tracks: [nil])
            // Nothing to hear, and sound from somewhere else.
            && make("E-cam/E001.mov", size: "640x360", length: 20, tracks: [nil])
            && make("F-cam/F001.mov", size: "640x360", length: 20, tracks: [(elsewhere, 20)])
            // A silent take before one with sound, the camera's timecode a clock that ran on between them (and one where it stood still).
            && make("H-cam/H001.mov", size: "640x360", length: 10, tracks: [nil], timecode: "10:00:00:00", at: 0)
            && make("H-cam/H002.mov", size: "640x360", length: 20, tracks: [(show, 30)], timecode: "10:00:30:00", at: 30)
            && make("I-cam/I001.mov", size: "640x360", length: 10, tracks: [nil], timecode: "10:00:00:00", at: 0)
            && make("I-cam/I002.mov", size: "640x360", length: 20, tracks: [(show, 30)], timecode: "10:00:10:00", at: 30)
            // A clip that can't be read, with a proxy that can.
            && make("G-cam/Proxy/G001.mov", size: "320x180", length: 20, tracks: [(show, 20)])
        guard made else { return check("sync robust: test clips made", false) }
        try? Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 131) }).write(to: base.appendingPathComponent("G-cam/G001.mov"))
        try? fm.removeItem(at: show)
        try? fm.removeItem(at: elsewhere)

        let model = CameraSyncModel()
        model.add([base])
        for _ in 0..<300 where model.running { try? await Task.sleep(for: .milliseconds(100)) }
        func found(_ path: String) -> SyncClip? { model.clips.first { $0.path.hasSuffix("/" + path) } }
        check("sync robust: a clip that can't be read is said, and its proxy stays as the clip",
              model.problem?.contains("G001.mov") == true && found("G-cam/Proxy/G001.mov")?.isProxy == true && found("G-cam/G001.mov") == nil
              && model.proxiesLeftOut.count == 2, "\(model.problem ?? "-"), \(model.proxiesLeftOut.count) left out, \(model.clips.count) clips")
        model.sync()
        for _ in 0..<1200 where model.running { try? await Task.sleep(for: .milliseconds(100)) }
        /// Where a clip sits after the first camera's (which starts with the event's sound).
        func after(_ path: String) -> Double? {
            guard let zero = found("A-cam/A001.mov")?.start, let start = found(path)?.start else { return nil }
            return start - zero
        }
        func at(_ path: String, _ seconds: Double) -> Bool { after(path).map { abs($0 - seconds) < 0.04 } ?? false }
        let places = model.clips.map { "\($0.name) \(after($0.path.replacingOccurrences(of: base.path + "/", with: "")).map { String(format: "%.3f", $0) } ?? "-") \($0.missed?.rawValue ?? "")" }.joined(separator: ", ")
        check("sync robust: sound on a clip's second track (the first silent) is heard", at("B-cam/B001.mov", 10), places)
        check("sync robust: sound on a proxy's later tracks (the first two silent) is heard", at("D-cam/D001.mov", 5) && found("D-cam/D001.mov")?.proxy != nil, places)
        check("sync robust: a proxy without sound: the clip itself is listened to", at("C-cam/C001.mov", 15) && found("C-cam/C001.mov")?.proxy != nil, places)
        check("sync robust: a proxy standing in for a clip that can't be read is synced", at("G-cam/Proxy/G001.mov", 20), places)
        check("sync robust: a silent take is placed by its camera's timecode from a take its sound placed, not where it stood still",
              at("H-cam/H002.mov", 30) && at("H-cam/H001.mov", 0)
              && at("I-cam/I002.mov", 30) && found("I-cam/I001.mov")?.start == nil && found("I-cam/I001.mov")?.missed == .silent, places)
        check("sync robust: a silent clip and one from elsewhere aren't forced, and say why",
              found("E-cam/E001.mov")?.start == nil && found("E-cam/E001.mov")?.missed == .silent
              && (found("F-cam/F001.mov")?.start == nil ? found("F-cam/F001.mov")?.missed == .unmatched : (found("F-cam/F001.mov")?.confidence ?? 1) < 0.7)
              && model.problem?.contains("E001.mov") == true, places + " · " + (model.problem ?? "-").replacingOccurrences(of: "\n", with: " / "))
        model.clear()
    }
}
