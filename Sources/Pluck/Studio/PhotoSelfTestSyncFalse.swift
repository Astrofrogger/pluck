import Foundation
import os

extension PhotoSelfTest {
    /// Footage made to fool the sync (-PluckScreenshotOnly syncFalse): the same music under two unrelated recordings, a track
    /// played twice with only the first play recorded, a sting at every walk-on, a soundcheck of the same tracks as the
    /// recorder's longest file, a copy-pasted chorus under short clips, right timecode with a false sound match, a camera
    /// whose one sound check is false, record-run timecode without dates and timecode that's all zeros, a strobe, two phones
    /// in one folder, two days without timecode or a recorder, and timecode that drifts.
    /// Everywhere: no two clips shown as sure that aren't in sync; and what can be synced is.
    /// `hard`: the harder set instead (-PluckScreenshotOnly syncHard): a crowd camera that hears the stage twice, one short take
    /// inside a long clip, flashes without a clock, a drone that saw three flashes; each with one that must not be placed.
    /// `same`: a few of both sets, each synced three times in other orders (see syncSameTest).
    static func syncAdversarialTest(hard: Bool = false, same: Bool = false) async {
        let fm = FileManager.default
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("false: ffmpeg", false, "no ffmpeg")
        }
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncFalse-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let only = UserDefaults.standard.string(forKey: "PluckSyncFalseOnly")

        struct Rand {
            var seed: UInt64
            mutating func next() -> Double {
                seed &+= 0x9E3779B97F4A7C15
                var z = seed
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return Double(z ^ (z >> 31)) / Double(UInt64.max)
            }
        }
        /// Music: a kick on every beat, hits and notes at random, hiss.
        func music(_ seconds: Double, tempo: Double, seed: UInt64, rate: Double = 16000) -> [Float] {
            var r = Rand(seed: seed)
            var out = [Float](repeating: 0, count: Int(seconds * rate))
            func add(at time: Double, seconds: Double, _ sound: (Double) -> Double) {
                let from = Int(time * rate)
                for n in 0..<Int(seconds * rate) where from + n < out.count && from + n >= 0 { out[from + n] += Float(sound(Double(n) / rate)) }
            }
            let beat = 60 / tempo
            var t = 0.0
            while t < seconds {
                add(at: t, seconds: 0.25) { 0.6 * sin(2 * .pi * (50 + 60 * exp(-$0 * 30)) * $0) * exp(-$0 * 12) }
                if r.next() < 0.4 { add(at: t + beat * (r.next() < 0.5 ? 0.25 : 0.75), seconds: 0.12) { 0.3 * (r.next() * 2 - 1) * exp(-$0 * 25) } }
                if r.next() < 0.6 { let pitch = 300 + r.next() * 1200; add(at: t + r.next() * beat, seconds: 0.2) { 0.2 * sin(2 * .pi * pitch * $0) * exp(-$0 * 10) } }
                t += beat
            }
            for n in out.indices { out[n] += Float(0.01 * (r.next() * 2 - 1)) }
            return out
        }
        /// People: syllables of a voice at random lengths and pitches, pauses, room noise. Never the same twice.
        func talk(_ seconds: Double, seed: UInt64, rate: Double = 16000) -> [Float] {
            var r = Rand(seed: seed)
            var out = [Float](repeating: 0, count: Int(seconds * rate))
            var t = 0.0
            while t < seconds {
                let length = 0.06 + r.next() * 0.18, pitch = 90 + r.next() * 160, level = 0.15 + r.next() * 0.35
                let from = Int(t * rate), count = Int(length * rate)
                for n in 0..<count where from + n < out.count {
                    let x = Double(n) / rate, shape = sin(.pi * Double(n) / Double(count))
                    let voice = sin(2 * .pi * pitch * x) + 0.5 * sin(2 * .pi * 2.7 * pitch * x) + 0.3 * sin(2 * .pi * 6.1 * pitch * x) + 0.4 * (r.next() * 2 - 1)
                    out[from + n] += Float(voice * level * shape * 0.5)
                }
                t += length + (r.next() < 0.15 ? 0.3 + r.next() * 0.9 : 0.03 + r.next() * 0.12)
            }
            for n in out.indices { out[n] += Float(0.01 * (r.next() * 2 - 1)) }
            return out
        }
        /// `b` (times `gain`) added into `a` from `at` seconds.
        func mixed(_ a: [Float], _ b: [Float], at: Double, gain: Float = 1, rate: Double = 16000) -> [Float] {
            var out = a
            let from = Int(at * rate)
            for n in b.indices where from + n >= 0 && from + n < out.count { out[from + n] += b[n] * gain }
            return out
        }
        func scaled(_ a: [Float], _ gain: Float) -> [Float] { a.map { $0 * gain } }
        var heardSeed: UInt64 = 900
        /// What a camera there hears of `world` from `at`, `length` seconds: its own level and noise.
        func heard(_ world: [Float], at: Double, length: Double, rate: Double = 16000) -> [Float] {
            heardSeed += 1
            var r = Rand(seed: heardSeed)
            let gain = Float(0.5 + r.next() * 0.4), from = Int(at * rate)
            return (0..<Int(length * rate)).map { n in
                let i = from + n
                return (i >= 0 && i < world.count ? world[i] * gain : 0) + Float(0.01 * (r.next() * 2 - 1))
            }
        }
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
        func wav(_ samples: [Float], rate: Double, to url: URL) {
            var pcm = [Int16](repeating: 0, count: samples.count)
            for i in samples.indices { pcm[i] = Int16(max(-1, min(1, samples[i])) * 32767) }
            var data = Data()
            func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + pcm.count * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
            put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
            data.append(contentsOf: Array("data".utf8)); put(UInt32(pcm.count * 2))
            pcm.withUnsafeBytes { data.append(contentsOf: $0) }
            try? data.write(to: url)
        }
        // 09:00:00 UTC on 1 Jan 2026: the time of day a jam-synced timecode carries.
        let day = 1_767_258_000.0, tod = 9.0 * 3600
        let iso = ISO8601DateFormatter()
        func timecode(_ seconds: Double) -> String {
            let frames = Int((seconds * 25).rounded()), s = frames / 25
            return String(format: "%02d:%02d:%02d:%02d", s / 3600 % 24, s / 60 % 60, s % 60, frames % 25)
        }
        var failed: [String] = []
        /// A camera's clip: grey (white where `light`, an expression of T, is true), its sound, date, timecode and serial number.
        func film(_ path: String, _ sound: [Float]?, length: Double, rate: Double = 16000, created: Double? = nil, tc: Double? = nil,
                  serial: String? = nil, light: String? = nil, fps: Int = 25) {
            let file = base.appendingPathComponent(path)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var arguments = ["-nostdin", "-y", "-f", "lavfi", "-i", "color=c=0x404040:s=64x36:r=\(fps):d=\(length)"]
            let audio = file.appendingPathExtension("wav")
            if let sound {
                wav(sound, rate: rate, to: audio)
                arguments += ["-i", audio.path, "-c:a", "pcm_s16le", "-shortest"]
            }
            if let light { arguments += ["-vf", "geq=lum='if(\(light),235,64)':cb=128:cr=128"] }
            arguments += ["-c:v", "mpeg4", "-q:v", "8"]
            if let created { arguments += ["-metadata", "creation_time=" + iso.string(from: Date(timeIntervalSince1970: created))] }
            if let tc { arguments += ["-timecode", timecode(tc)] }
            if let serial { arguments += ["-metadata", "serial_number=\(serial)", "-movflags", "use_metadata_tags"] }
            if !run(arguments + [file.path]) { failed.append(path) }
            try? fm.removeItem(at: audio)
        }
        /// A sound recorder's file, with its date and (BWF) timecode.
        func tape(_ path: String, _ sound: [Float], rate: Double = 16000, created: Double? = nil, bwf: Double? = nil) {
            let file = base.appendingPathComponent(path)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let raw = file.appendingPathExtension("raw.wav")
            wav(sound, rate: rate, to: raw)
            var arguments = ["-nostdin", "-y", "-i", raw.path, "-c:a", "pcm_s16le", "-write_bext", "1"]
            // (As a recorder writes it: its date and time of day, no zone.)
            if let created {
                let local = DateFormatter()
                local.locale = Locale(identifier: "en_US_POSIX")
                local.dateFormat = "yyyy-MM-dd HH:mm:ss"
                let parts = local.string(from: Date(timeIntervalSince1970: created)).split(separator: " ")
                arguments += ["-metadata", "origination_date=\(parts[0])", "-metadata", "origination_time=\(parts[1])"]
            }
            arguments += ["-metadata", "time_reference=\(bwf.map { Int($0 * rate) } ?? 0)"]
            if !run(arguments + [file.path]) { failed.append(path) }
            try? fm.removeItem(at: raw)
        }
        /// What's in a folder, synced; then judged: no two clips shown as sure (good) that aren't in sync with each other (a
        /// clip without a true place is in sync with nothing), and each group of `together` placed and in sync.
        /// `sure`: clips that must come out good; `nowhere`: clips that must not be placed at all (not even to check).
        func judge(_ name: String, truth: [String: Double], together: [[String]] = [], tolerance: Double = 0.04, sure mustBeSure: [String] = [],
                   nowhere: [String] = []) async {
            let root = base.appendingPathComponent(name, isDirectory: true)
            // (The next scenario's recordings get their noise afresh: each one's files are the same whichever others run before
            // it, so one run on its own with PluckSyncFalseOnly is the run the whole set makes.)
            defer { try? fm.removeItem(at: root); heardSeed = 900 }
            guard failed.isEmpty else { check("false: \(name): clips made", false, failed.joined(separator: ", ")); failed = []; return }
            let probes = CameraSync.files(in: [root]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) }
            let cache = SyncCache()
            defer { cache.clear() }
            // (How each match came out, as notes: -PluckSyncTrace YES.)
            let traced = OSAllocatedUnfairLock(initialState: [String]())
            if UserDefaults.standard.bool(forKey: "PluckSyncTrace") { CameraSync.trace = { line in traced.withLock { $0.append(line) } } }
            defer { CameraSync.trace = nil; for line in traced.withLock({ $0 }) { note("false: \(name): trace: \(line)") } }
            let started = Date()
            let input = CameraSync.group(probes)
            let synced = await CameraSync.sync(input, options: .init(ffmpeg: ffmpeg, cache: cache, ffprobe: ffprobe))
            let clips = synced.flatMap(\.clips)
            note("false: \(name): synced \(clips.count) clips in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            for clip in clips.sorted(by: { $0.name < $1.name }) {
                let place = clip.start.map { String(format: "%.3f", $0) } ?? (clip.rough.map { String(format: "not synced (rough %.1f)", $0) } ?? "not synced")
                note("false: \(name): \(clip.name): \(place), true \(truth[clip.name].map { String(format: "%.3f", $0) } ?? "nowhere"), "
                     + "\(clip.method?.rawValue ?? "-") \(String(format: "%.2f", clip.confidence)) \(clip.quality)")
            }
            if same {
                // (Each run with a sync cache of its own: what the first remembered on disk is read again, as a sync again does.)
                return await checkSame(name, first: synced, cameras: input) { await CameraSync.sync($0, options: .init(ffmpeg: ffmpeg, cache: SyncCache(), ffprobe: ffprobe)) }
            }
            let sure = clips.filter { $0.quality == .good }
            var wrong: [String] = []
            for (n, a) in sure.enumerated() {
                for b in sure.dropFirst(n + 1) {
                    guard let ta = truth[a.name], let tb = truth[b.name] else { wrong.append("\(a.name) + \(b.name): unrelated"); continue }
                    let off = (a.start! - b.start!) - (ta - tb)
                    if abs(off) >= tolerance { wrong.append(String(format: "%@ + %@: %+.3f s", a.name, b.name, off)) }
                }
            }
            check("false: \(name): no clips sure and wrong", wrong.isEmpty, wrong.joined(separator: ", "))
            for group in together {
                let members = group.compactMap { n in clips.first { $0.name == n } }
                var off: [String] = members.count == group.count ? [] : ["missing"]
                for (n, a) in members.enumerated() {
                    for b in members.dropFirst(n + 1) {
                        guard let x = a.start, let y = b.start, let ta = truth[a.name], let tb = truth[b.name] else { off.append("\(a.name) + \(b.name): not placed"); continue }
                        if abs((x - y) - (ta - tb)) >= tolerance { off.append(String(format: "%@ + %@: %+.3f s", a.name, b.name, (x - y) - (ta - tb))) }
                    }
                }
                check("false: \(name): \(group.joined(separator: " + ")) in sync", off.isEmpty, off.joined(separator: ", "))
            }
            if !mustBeSure.isEmpty {
                let unsure = mustBeSure.filter { n in clips.first { $0.name == n }?.quality != .good }
                check("false: \(name): \(mustBeSure.joined(separator: " + ")) sure", unsure.isEmpty, unsure.joined(separator: ", "))
            }
            if !nowhere.isEmpty {
                let placed = nowhere.filter { n in clips.first { $0.name == n }?.start != nil }
                check("false: \(name): \(nowhere.joined(separator: " + ")) not placed", placed.isEmpty, placed.joined(separator: ", "))
            }
        }
        let hardOnes: Set = ["Crowd", "LongShort", "LongShortSting", "FlashesNoClock", "StrobeThree"]
        let sameOnes: Set = ["Twice", "Soundcheck", "TimecodeRight", "Crowd", "LongShort", "FlashesNoClock", "StrobeThree"]
        func wanted(_ name: String) -> Bool { only.map { $0 == name } ?? (same ? sameOnes.contains(name) : hardOnes.contains(name) == hard) }

        // 1. The same minute of music under two recordings that have nothing else in common (with dates three hours apart,
        // and without dates).
        if wanted("Bed") || wanted("BedNoDates") {
            let bed = music(60, tempo: 110, seed: 11)
            let a = mixed(talk(180, seed: 1), bed, at: 60), b = mixed(talk(150, seed: 2), bed, at: 30)
            if wanted("Bed") {
                film("Bed/A/A1.mov", a, length: 180, created: day)
                film("Bed/B/B1.mov", b, length: 150, created: day + 10800)
                await judge("Bed", truth: ["A1.mov": 0])
            }
            if wanted("BedNoDates") {
                film("BedNoDates/A/A1.mov", a, length: 180)
                film("BedNoDates/B/B1.mov", b, length: 150)
                await judge("BedNoDates", truth: ["A1.mov": 0])
            }
        }

        // 2. A track played twice, 40 minutes apart; the recorder ran only through the first. A clip filmed during the
        // second (its clock right) matches the first.
        if wanted("Twice") {
            let track = music(120, tempo: 126, seed: 21)
            let room = mixed(scaled(talk(300, seed: 22), 0.5), track, at: 100)
            tape("Twice/Rec/REC1.wav", room, created: day)
            film("Twice/CamD/D1.mov", heard(room, at: 150, length: 50), length: 50, created: day + 153)
            let second = mixed(scaled(talk(60, seed: 23), 0.5), Array(track[Int(30 * 16000)..<Int(90 * 16000)]), at: 0)
            film("Twice/CamC/C1.mov", heard(second, at: 0, length: 60), length: 60, created: day + 2530)
            await judge("Twice", truth: ["REC1.wav": 0, "D1.mov": 150, "C1.mov": 2530], together: [["REC1.wav", "D1.mov"]])
        }

        // 3. The same 8 s sting at five walk-ons, a speech after each. A clip of sting and speech has one place; a clip of
        // the sting alone has five.
        if wanted("Sting") {
            let sting = music(8, tempo: 140, seed: 31)
            var room = scaled(talk(600, seed: 30), 0.03)
            for k in 0..<5 {
                room = mixed(room, sting, at: 20 + 110 * Double(k))
                room = mixed(room, talk(90, seed: 32 + UInt64(k)), at: 28 + 110 * Double(k))
            }
            tape("Sting/Rec/REC1.wav", room, created: day)
            film("Sting/CamS/S1.mov", heard(room, at: 349, length: 40), length: 40)
            film("Sting/CamT/T1.mov", heard(room, at: 240.5, length: 7), length: 7)
            await judge("Sting", truth: ["REC1.wav": 0, "S1.mov": 349, "T1.mov": 240.5], together: [["REC1.wav", "S1.mov"]])
        }

        // 4. The soundcheck (the same two tracks, two hours before) is the recorder's longest file.
        if wanted("Soundcheck") {
            let a = music(120, tempo: 120, seed: 41), b = music(120, tempo: 128, seed: 42)
            let check = mixed(mixed(scaled(talk(320, seed: 43), 0.4), a, at: 0), b, at: 150)
            let show = mixed(mixed(scaled(talk(260, seed: 44), 0.5), a, at: 20), Array(b[0..<Int(100 * 16000)]), at: 150)
            tape("Soundcheck/Rec/SC.wav", check, created: day - 7200)
            tape("Soundcheck/Rec/SHOW.wav", show, created: day)
            film("Soundcheck/CamA/A1.mov", heard(show, at: 40, length: 70), length: 70, created: day + 42)
            film("Soundcheck/CamB/B1.mov", heard(show, at: 170, length: 60), length: 60, created: day + 166)
            film("Soundcheck/CamB/B2.mov", heard(show, at: 60, length: 40), length: 40, created: day + 56)
            await judge("Soundcheck", truth: ["SHOW.wav": 0, "A1.mov": 40, "B1.mov": 170, "B2.mov": 60, "SC.wav": -7200],
                        together: [["SHOW.wav", "A1.mov", "B1.mov", "B2.mov"]])
        }

        // 5. A song whose chorus is one piece of audio pasted in three times, a line feed of it, and clips of 6 to 10 s
        // inside a chorus; one clip runs from a verse into the chorus (that one has a place).
        if wanted("Chorus") {
            let chorus = music(20, tempo: 118, seed: 59)
            var song = music(240, tempo: 118, seed: 58)
            for (k, at) in [0.0, 60, 120].enumerated() { song.replaceSubrange(Int(at * 16000)..<Int((at + 40) * 16000), with: music(40, tempo: 118, seed: 51 + UInt64(k))) }
            for at in [40.0, 100, 160] { song.replaceSubrange(Int(at * 16000)..<Int((at + 20) * 16000), with: chorus) }
            tape("Chorus/Rec/REC1.wav", song, created: day)
            film("Chorus/CamK1/K1.mov", heard(song, at: 105, length: 8), length: 8)
            film("Chorus/CamK2/K2.mov", heard(song, at: 169, length: 6), length: 6)
            film("Chorus/CamK3/K3.mov", heard(song, at: 44, length: 10), length: 10)
            film("Chorus/CamL/L1.mov", heard(song, at: 95, length: 9), length: 9)
            await judge("Chorus", truth: ["REC1.wav": 0, "K1.mov": 105, "K2.mov": 169, "K3.mov": 44, "L1.mov": 95], together: [["REC1.wav", "L1.mov"]])
        }

        // 6. A jam-synced camera, its timecode right all along; one clip (filmed while the recorder was off, during a track
        // played before) has sound that matches the first play.
        if wanted("TimecodeRight") {
            let track = music(60, tempo: 124, seed: 61)
            let room = mixed(scaled(talk(200, seed: 62), 0.4), track, at: 50)
            tape("TimecodeRight/Rec/REC1.wav", room, created: day, bwf: tod)
            film("TimecodeRight/CamA/A1.mov", heard(room, at: 20, length: 40), length: 40, created: day + 20, tc: tod + 20)
            film("TimecodeRight/CamA/A2.mov", heard(room, at: 120, length: 40), length: 40, created: day + 120, tc: tod + 120)
            let later = mixed(scaled(talk(40, seed: 63), 0.4), Array(track[Int(10 * 16000)..<Int(50 * 16000)]), at: 0)
            film("TimecodeRight/CamA/A3.mov", heard(later, at: 0, length: 40), length: 40, created: day + 260, tc: tod + 260)
            await judge("TimecodeRight", truth: ["REC1.wav": 0, "A1.mov": 20, "A2.mov": 120, "A3.mov": 260], together: [["REC1.wav", "A1.mov", "A2.mov"]])
        }

        // 7. A camera on its own timecode (three hours off): the one clip of it with sound matches a track played 40 minutes
        // before, the rest have none. Nothing of it may be shown as sure.
        if wanted("OneFalseCheck") {
            let track = music(60, tempo: 124, seed: 71)
            let room = mixed(scaled(talk(200, seed: 72), 0.4), track, at: 50)
            tape("OneFalseCheck/Rec/REC1.wav", room, created: day, bwf: tod)
            let later = mixed(scaled(talk(40, seed: 73), 0.4), Array(track[Int(10 * 16000)..<Int(50 * 16000)]), at: 0)
            film("OneFalseCheck/CamF/F1.mov", heard(later, at: 0, length: 40), length: 40, created: day + 2460, tc: tod - 10800 + 2460)
            film("OneFalseCheck/CamF/F2.mov", nil, length: 30, created: day + 2520, tc: tod - 10800 + 2520)
            film("OneFalseCheck/CamF/F3.mov", nil, length: 30, created: day + 2580, tc: tod - 10800 + 2580)
            await judge("OneFalseCheck", truth: ["REC1.wav": 0, "F1.mov": 2460, "F2.mov": 2520, "F3.mov": 2580])
        }

        // 8. Record-run timecode (each take carries on where the last stopped) and timecode that's 00:00:00:00 on every
        // take, no dates in the files; one take of each has sound.
        if wanted("RecordRun") {
            let room = talk(300, seed: 81)
            tape("RecordRun/Rec/REC1.wav", room, created: day)
            film("RecordRun/CamR/R1.mov", heard(room, at: 20, length: 30), length: 30, tc: 3600)
            film("RecordRun/CamR/R2.mov", nil, length: 30, tc: 3630)
            film("RecordRun/CamR/R3.mov", nil, length: 30, tc: 3660)
            film("RecordRun/CamZ/Z1.mov", heard(room, at: 40, length: 30), length: 30, tc: 0, serial: "Z-77")
            film("RecordRun/CamZ/Z2.mov", nil, length: 30, tc: 0, serial: "Z-77")
            film("RecordRun/CamZ/Z3.mov", nil, length: 30, tc: 0, serial: "Z-77")
            await judge("RecordRun", truth: ["REC1.wav": 0, "R1.mov": 20, "R2.mov": 100, "R3.mov": 200, "Z1.mov": 40, "Z2.mov": 150, "Z3.mov": 220],
                        together: [["REC1.wav", "R1.mov", "Z1.mov"]])
        }

        // 9. A strobe at 5 Hz: a drone clip (no sound) that saw its last three flashes fits one period early as well. Five
        // flashes apart further on place its next clip.
        if wanted("Strobe") {
            let room = talk(70, seed: 91)
            func light(_ s0: Double) -> String {
                let w = "(\(s0)+T)"
                return "between(\(w),20.013,20.8)*lt(mod(\(w)-20.013,0.2),0.08)+" + [44.0, 47.3, 52.9, 55.4, 58.1].map { "between(\(w),\($0),\($0 + 0.2))" }.joined(separator: "+")
            }
            film("Strobe/CamA/A1.mov", heard(room, at: 0, length: 60), length: 60, created: day, light: light(0))
            film("Strobe/CamB/B1.mov", heard(room, at: 5, length: 60), length: 60, created: day + 5, light: light(5))
            film("Strobe/Drone/DJI_0001.MP4", nil, length: 20, created: day + 20.1, light: light(20.1), fps: 30)
            film("Strobe/Drone/DJI_0002.MP4", nil, length: 20, created: day + 40, light: light(40), fps: 30)
            await judge("Strobe", truth: ["A1.mov": 0, "B1.mov": 5, "DJI_0001.MP4": 20.1, "DJI_0002.MP4": 40], together: [["A1.mov", "B1.mov"], ["A1.mov", "DJI_0002.MP4"]])
        }

        // 10. Two phones' clips in one folder, filming at the same time.
        if wanted("Phones") {
            let room = talk(200, seed: 101)
            tape("Phones/Rec/REC1.wav", room, created: day)
            film("Phones/Phones/IMG_0001.MOV", heard(room, at: 10, length: 60), length: 60, created: day + 10)
            film("Phones/Phones/IMG_0002.MOV", heard(room, at: 30, length: 60), length: 60, created: day + 32)
            film("Phones/Phones/IMG_0003.MOV", heard(room, at: 100, length: 40), length: 40, created: day + 100)
            film("Phones/Phones/IMG_0004.MOV", heard(room, at: 110, length: 50), length: 50, created: day + 112)
            await judge("Phones", truth: ["REC1.wav": 0, "IMG_0001.MOV": 10, "IMG_0002.MOV": 30, "IMG_0003.MOV": 100, "IMG_0004.MOV": 110],
                        together: [["REC1.wav", "IMG_0001.MOV", "IMG_0002.MOV", "IMG_0003.MOV", "IMG_0004.MOV"]])
        }

        // 11. Two days, two cameras, no timecode, no recorder: each day in sync with itself.
        if wanted("TwoDays") {
            let first = talk(130, seed: 111), second = talk(110, seed: 112)
            film("TwoDays/CamX/X1.mov", heard(first, at: 0, length: 120), length: 120, created: day)
            film("TwoDays/CamY/Y1.mov", heard(first, at: 20, length: 80), length: 80, created: day + 25)
            film("TwoDays/CamX/X2.mov", heard(second, at: 0, length: 100), length: 100, created: day + 86400)
            film("TwoDays/CamY/Y2.mov", heard(second, at: 15, length: 70), length: 70, created: day + 86420)
            await judge("TwoDays", truth: ["X1.mov": 0, "Y1.mov": 20, "X2.mov": 86400, "Y2.mov": 86415], together: [["X1.mov", "Y1.mov"], ["X2.mov", "Y2.mov"]])
        }

        // 12. A camera's timecode running a frame fast every 20 minutes, checked by sound three times in the first hour; a
        // clip without sound eight hours on is a second out by then.
        if wanted("TimecodeDrift") {
            let rate = 8000.0
            var r = Rand(seed: 120)
            var room = (0..<Int(2460 * rate)).map { _ in Float(0.002 * (r.next() * 2 - 1)) }
            for (k, at) in [0.0, 1195, 2395].enumerated() { room = mixed(room, talk(60, seed: 121 + UInt64(k), rate: rate), at: at, rate: rate) }
            tape("TimecodeDrift/Rec/REC1.wav", room, rate: rate, created: day, bwf: tod)
            for (name, s0) in [("D1.mov", 5.0), ("D2.mov", 1205), ("D3.mov", 2405), ("D4.mov", 28805)] {
                let fast = 0.04 * (s0 / 1200).rounded(.down)
                film("TimecodeDrift/CamD/\(name)", s0 < 3000 ? heard(room, at: s0, length: 40, rate: rate) : nil, length: 40, rate: rate, created: day + s0, tc: tod + s0 + fast)
            }
            await judge("TimecodeDrift", truth: ["REC1.wav": 0, "D1.mov": 5, "D2.mov": 1205, "D3.mov": 2405, "D4.mov": 28805],
                        together: [["REC1.wav", "D1.mov", "D2.mov", "D3.mov"]], tolerance: 0.045)
        }

        // 13. A camera in the crowd: it hears the stage twice (the main stacks, then a delay tower 19 ms later, nearly as loud)
        // under loud cheering. It's one recording of the show all along: sure. The same track played again later under other
        // cheering (the recorder had stopped) must not be put on the first play as sure.
        if wanted("Crowd") {
            let show = music(240, tempo: 128, seed: 131)
            let room = mixed(scaled(talk(260, seed: 132), 0.2), show, at: 10)
            tape("Crowd/Rec/REC1.wav", room, created: day)
            let near = heard(room, at: 30, length: 200)
            let crowd = mixed(mixed(scaled(near, 0.8), scaled(near, 0.7), at: 0.019), scaled(mixed(talk(200, seed: 133), talk(200, seed: 134), at: 0.3), 0.9), at: 0)
            film("Crowd/CamC/C1.mov", crowd, length: 200, created: day + 30)
            let again = mixed(scaled(talk(90, seed: 135), 0.9), Array(show[Int(60 * 16000)..<Int(140 * 16000)]), at: 5)
            film("Crowd/CamE/E1.mov", heard(again, at: 0, length: 90), length: 90, created: day + 5400)
            await judge("Crowd", truth: ["REC1.wav": 0, "C1.mov": 30, "E1.mov": 5400], together: [["REC1.wav", "C1.mov"]], sure: ["C1.mov"])
        }

        // 14. A recorder with one 30 s take (an interview's first answer), a camera that rolled 20 minutes through it: that half
        // minute is all they share, between the pieces a long clip is first listened to at. Found. A camera that rolled as
        // long somewhere else is placed nowhere.
        if wanted("LongShort") {
            let long = talk(1200, seed: 141)
            tape("LongShort/Rec/REC1.wav", heard(long, at: 520, length: 30), created: day + 520)
            film("LongShort/CamL/L1.mov", heard(long, at: 0, length: 1200), length: 1200, created: day)
            film("LongShort/CamM/M1.mov", talk(1200, seed: 142), length: 1200, created: day + 7200)
            await judge("LongShort", truth: ["REC1.wav": 520, "L1.mov": 0], together: [["REC1.wav", "L1.mov"]], nowhere: ["M1.mov"])
        }

        // 15. The same, but the take is a sting that's heard twice in the long clip, ten minutes apart: it can't tell which.
        if wanted("LongShortSting") {
            let sting = music(30, tempo: 132, seed: 151)
            let long = mixed(mixed(talk(1200, seed: 152), sting, at: 300), sting, at: 900)
            tape("LongShortSting/Rec/REC1.wav", heard(mixed(scaled(talk(30, seed: 153), 0.02), sting, at: 0), at: 0, length: 30))
            film("LongShortSting/CamL/L1.mov", heard(long, at: 0, length: 1200), length: 1200)
            await judge("LongShortSting", truth: ["REC1.wav": 300, "L1.mov": 0])
        }

        // 16. A drone clip with no date at all (no clock to say where to look) that saw seven flashes the cameras saw: placed,
        // to check. One whose flashes the cameras never saw: nowhere.
        if wanted("FlashesNoClock") {
            let room = talk(130, seed: 161)
            let cues = [12.0, 15.3, 21.9, 24.4, 31.1, 33.6, 38.7, 47.2, 52.8, 61.5]
            func light(_ s0: Double, _ at: [Double]) -> String { at.map { "between(\(s0)+T,\($0),\($0 + 0.2))" }.joined(separator: "+") }
            film("FlashesNoClock/CamA/A1.mov", heard(room, at: 0, length: 120), length: 120, created: day, light: light(0, cues))
            film("FlashesNoClock/CamB/B1.mov", heard(room, at: 4, length: 110), length: 110, created: day + 4, light: light(4, cues))
            film("FlashesNoClock/Drone/DJI_0001.MP4", nil, length: 40, light: light(14, cues), fps: 30)
            film("FlashesNoClock/Drone2/DJI_0101.MP4", nil, length: 40, light: light(0, [3.2, 8.9, 11.0, 17.7, 22.1, 29.6, 34.4]), fps: 30)
            await judge("FlashesNoClock", truth: ["A1.mov": 0, "B1.mov": 4, "DJI_0001.MP4": 14], together: [["A1.mov", "B1.mov", "DJI_0001.MP4"]],
                        nowhere: ["DJI_0101.MP4"])
        }

        // 17. The strobe of 9 with a drone clip that saw three flashes on their own (and none of the strobe): to check, at its
        // place. One that saw three flashes at gaps the cameras never saw: nowhere.
        if wanted("StrobeThree") {
            let room = talk(70, seed: 171)
            func light(_ s0: Double, _ at: [Double]) -> String {
                let w = "(\(s0)+T)"
                return (["between(\(w),20.013,20.8)*lt(mod(\(w)-20.013,0.2),0.08)"] + at.map { "between(\(w),\($0),\($0 + 0.2))" }).joined(separator: "+")
            }
            let cues = [44.0, 47.3, 52.9]
            film("StrobeThree/CamA/A1.mov", heard(room, at: 0, length: 60), length: 60, created: day, light: light(0, cues))
            film("StrobeThree/CamB/B1.mov", heard(room, at: 5, length: 60), length: 60, created: day + 5, light: light(5, cues))
            film("StrobeThree/Drone/DJI_0002.MP4", nil, length: 20, created: day + 40, light: light(40, cues), fps: 30)
            film("StrobeThree/Drone2/DJI_0102.MP4", nil, length: 20, created: day + 41, light: [42.6, 49.4, 51.0].map { "between(41+T,\($0),\($0 + 0.2))" }.joined(separator: "+"), fps: 30)
            // (Three flashes fit a second place two thirds as well: left to place by hand, never guessed. Placed, it must be right.)
            await judge("StrobeThree", truth: ["A1.mov": 0, "B1.mov": 5, "DJI_0002.MP4": 40], nowhere: ["DJI_0102.MP4"])
        }
    }
}
