import Foundation

extension PhotoSelfTest {
    /// Drones, round two: DJI's metadata track (serial, how long the drone had been on) and a GoPro's GPS time read; one
    /// power-on's clips (every lens, uneven gaps) on one clock, another power-on never joined to it without a flight log; a
    /// clock that jumped split into runs; two drones in one folder kept apart; and clips placed by every change of light the
    /// synced camera saw too, never by a strobe, a light loop, a show played twice, another show or another day's.
    @MainActor static func syncDrone2Test() async {
        let fm = FileManager.default
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("sync drone 2: ffmpeg", false, "no ffmpeg")
        }
        // Real footage, when a folder is given (-PluckSyncDroneFolder): what its metadata tracks say, to look at by hand.
        if let folder = UserDefaults.standard.string(forKey: "PluckSyncDroneFolder") {
            let probes = CameraSync.files(in: [URL(fileURLWithPath: folder, isDirectory: true)]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) }
            for camera in CameraSync.group(probes) {
                for clip in camera.clips {
                    note("sync drone 2: \(camera.name) [\(camera.key)] \(clip.name) uptime \(clip.uptime.map { String(format: "%.6f", $0) } ?? "-") wall \(clip.clockWall.map { String(format: "%.3f", $0) } ?? "-") power-on only \(clip.powerOn != nil)")
                }
            }
        }

        // 1. DJI's metadata track: the clip's header (field 1 of field 1): serial 5, µs since power-on 9, name 10.
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value, out: [UInt8] = []
            repeat { out.append(UInt8(value & 0x7f) | (value >= 0x80 ? 0x80 : 0)); value >>= 7 } while value > 0
            return out
        }
        func field(_ n: Int, _ bytes: [UInt8]) -> [UInt8] { varint(UInt64(n << 3 | 2)) + varint(UInt64(bytes.count)) + bytes }
        func number(_ n: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(n << 3)) + varint(value) }
        let header = field(1, Array("dvtm_test.proto".utf8)) + field(5, Array("1581TESTSERIAL01".utf8)) + number(9, 209_171_633) + field(10, Array("Test Drone".utf8))
        let sample = Data(field(1, field(1, header) + field(2, number(1, 1))) + field(3, field(1, number(2, 209_171_633))))
        let meta = CameraSync.djiMeta(sample)
        check("sync drone 2: DJI's metadata track read: serial, name, how long it had been on",
              meta?.serial == "1581TESTSERIAL01" && meta?.name == "Test Drone" && meta?.uptime == 209.171633, "\(String(describing: meta))")
        check("sync drone 2: not a metadata track, or one without a counter, gives no clock",
              CameraSync.djiMeta(Data([0xff, 0xff, 0xff])) == nil && CameraSync.djiMeta(Data(field(1, field(1, field(5, Array("X1".utf8))))))?.uptime == nil)

        // 2. A GoPro's GPMF: GPSU with a fix, GPS9 by its own TYPE and SCAL.
        func klv(_ key: String, _ type: Character, _ size: Int, _ count: Int, _ body: [UInt8]) -> [UInt8] {
            let padded = body + [UInt8](repeating: 0, count: (4 - body.count % 4) % 4)
            return Array(key.utf8) + [type.asciiValue ?? 0, UInt8(size), UInt8(count >> 8), UInt8(count & 0xff)] + padded
        }
        func nest(_ key: String, _ body: [UInt8]) -> [UInt8] { Array(key.utf8) + [0, 1, UInt8(body.count >> 8), UInt8(body.count & 0xff)] + body }
        func be(_ value: Int64, _ size: Int) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * Int64(size - 1 - $0))) } }
        let gpsu = { (fix: Int64) in Data(nest("DEVC", nest("STRM", klv("GPSF", "L", 4, 1, be(fix, 4)) + klv("GPSU", "U", 16, 1, Array("260110090004.320".utf8))))) }
        let t = 1_768_035_604.0
        check("sync drone 2: a GoPro's GPS time (GPSU) read, only with a fix",
              CameraSync.goProTime(gpsu(3)).map { abs($0 - (t + 0.32)) < 1e-6 } == true && CameraSync.goProTime(gpsu(0)) == nil,
              "\(CameraSync.goProTime(gpsu(3)) ?? -1)")
        let days = Int64(((t - 946_684_800) / 86400).rounded(.down)), seconds = Int64(((t + 0.32 - 946_684_800).truncatingRemainder(dividingBy: 86400) * 1000).rounded())
        let gps9 = { (fix: Int64) -> Data in
            let scal = [10_000_000, 10_000_000, 1000, 1000, 100, 1, 1000, 100, 1].flatMap { be(Int64($0), 4) }
            let row = be(509_950_360, 4) + be(55_387_000, 4) + be(48_910, 4) + be(0, 4) + be(0, 4) + be(days, 4) + be(seconds, 4) + be(120, 2) + be(fix, 2)
            return Data(nest("DEVC", nest("STRM", klv("SCAL", "l", 4, 9, scal) + klv("TYPE", "c", 1, 9, Array("lllllllSS".utf8)) + klv("GPS9", "?", 32, 1, row))))
        }
        check("sync drone 2: a newer GoPro's GPS time (GPS9) read by its own TYPE and SCAL, only with a fix",
              CameraSync.goProTime(gps9(3)).map { abs($0 - (t + 0.32)) < 1e-6 } == true && CameraSync.goProTime(gps9(0)) == nil,
              "\(CameraSync.goProTime(gps9(3)) ?? -1)")

        // 3. One power-on, three lenses (other names, sizes and rates), uneven gaps, no flight log: one clip placed places
        // the others to the µs; never by a gap assumed between files.
        func lens(_ name: String, _ uptime: Double, length: Double, size: (Int, Int), fps: Double, created: Double, wall: Double? = nil) -> SyncClip {
            var clip = SyncClip(path: "/d/\(name).MP4")
            (clip.hasVideo, clip.fps, clip.duration, clip.uptime, clip.width, clip.height) = (true, fps, length, uptime, size.0, size.1)
            clip.created = Date(timeIntervalSince1970: created)
            clip.clockWall = wall
            return clip
        }
        func placed(_ clip: SyncClip, _ start: Double, _ method: SyncClip.Method = .manual, _ confidence: Double = 1, locked: Bool = true) -> SyncClip {
            var clip = clip
            (clip.start, clip.method, clip.confidence, clip.locked) = (start, method, confidence, locked)
            return clip
        }
        func near(_ a: Double?, _ b: Double, _ within: Double = 1e-6) -> Bool { a.map { abs($0 - b) <= within } ?? false }
        // (Power-on at t - 100.4; the dates in the files whole seconds, a second late as DJI's often are.)
        let on = t - 100.4
        let wide = lens("DJI_20260110090004_0001_D", 104.32, length: 30, size: (3840, 2160), fps: 25, created: (on + 104.32).rounded(.down) + 1)
        let mid = lens("DJI_20260110090036_0002_D", 135.71, length: 20, size: (3840, 2160), fps: 50, created: (on + 135.71).rounded(.down))
        let tele = lens("DJI_20260110090059_0003_D", 158.06, length: 25, size: (1920, 1080), fps: 30, created: (on + 158.06).rounded(.down) + 1)
        var drone = [SyncCamera(name: "Drone", key: "serial:1581TESTSERIAL01", clips: [wide, mid, tele])]
        CameraSync.sessionClocks(&drone)
        let session = drone
        CameraSync.sessionClocks(&drone)
        check("sync drone 2: one power-on's clips on one clock (from its counter), marked as its own; run again the same",
              drone[0].clips.allSatisfy { $0.clockWall != nil && $0.powerOn != nil && $0.powerOn == drone[0].clips[0].powerOn } && drone == session
              && near(drone[0].clips[1].clockWall! - drone[0].clips[0].clockWall!, 31.39) && near(drone[0].clips[2].clockWall! - drone[0].clips[1].clockWall!, 22.35))
        drone[0].clips[1] = placed(drone[0].clips[1], 500)
        CameraSync.placeByClock(&drone)
        check("sync drone 2: one lens's clip placed places the other lenses' by the counter (uneven gaps), to check, from it",
              near(drone[0].clips[0].start, 500 - 31.39) && near(drone[0].clips[2].start, 500 + 22.35) && drone[0].clips[0].quality == .fair
              && drone[0].clips[2].method == .clock && drone[0].clips[2].clockFrom == "DJI_20260110090036_0002_D",
              drone[0].clips.map { "\($0.start ?? -1)" }.joined(separator: " "))
        // (By the names' or dates' seconds the gaps would be 32 and 23 s: a gap read off them, or one assumed, is a second out.)
        check("sync drone 2: not by the gap the file names or dates give",
              abs((drone[0].clips[2].start ?? 0) - (500 + 23)) > 0.5 && abs((drone[0].clips[0].start ?? 0) - (500 - 32)) > 0.5)
        // In the window: a clip set by hand places the others at once (no Sync Again); nudged again, they move with it; Undo.
        let model = CameraSyncModel()
        model.cameras = session
        let moved = Int(model.rate.rounded()), second = Double(moved) / model.rate
        model.nudge(session[0].clips[1].id, frames: moved)
        let set = model.cameras[0].clips
        model.nudge(session[0].clips[1].id, frames: moved)
        let again = model.cameras[0].clips
        model.undo()
        check("sync drone 2: in the window, a clip placed by hand places its other lenses' clips at once, they follow a nudge, Undo takes it back",
              set[1].method == .manual && near(set[0].start, set[1].start! - 31.39) && near(set[2].start, set[1].start! + 22.35) && set[2].method == .clock
              && near(again[1].start, set[1].start! + second) && near(again[0].start, again[1].start! - 31.39) && near(again[2].start, again[1].start! + 22.35)
              && model.cameras[0].clips == set, [set, again].map { $0.map { "\($0.start ?? -1)" }.joined(separator: " ") }.joined(separator: " / "))
        // A lens switch right after the last frame (same clock, a 20 ms gap): not a split take; another size or rate never is.
        var next = lens("DJI_0004", 104.32 + 30.02, length: 10, size: (1920, 1080), fps: 30, created: t)
        var same = lens("DJI_0005", 104.32 + 30.02, length: 10, size: (3840, 2160), fps: 25, created: t)
        next.clockWall = on + next.uptime!
        same.clockWall = on + same.uptime!
        var first = wide
        first.clockWall = on + wide.uptime!
        check("sync drone 2: a lens switch isn't joined as a split take (another size or rate); the same settings at once are",
              !CameraSync.rollsOver(first, next) && CameraSync.rollsOver(first, same))
        // Their clips over each other by the clock (a camera doesn't film two at once): the overlap check takes the less sure out.
        var overlapping = [SyncCamera(name: "Drone", key: "serial:1581TESTSERIAL01", clips: [placed(wide, 0, .flashes, 0.9, locked: false), placed(tele, 20, .clock, 0.5, locked: false)])]
        CameraSync.checkOverlaps(&overlapping)
        check("sync drone 2: two lenses' clips over each other: the less sure is taken out", overlapping[0].clips[1].confidence < 0.4 && overlapping[0].clips[0].confidence == 0.9)

        // 4. Another power-on (a battery change): without a flight log, not placed from the first; its own clip places it.
        let later = lens("DJI_20260110093004_0006_D", 64.5, length: 20, size: (3840, 2160), fps: 25, created: t + 1800 + 1)
        let later2 = lens("DJI_20260110093104_0007_D", 124.75, length: 20, size: (3840, 2160), fps: 25, created: t + 1860 + 1)
        var swapped = [SyncCamera(name: "Drone", key: "serial:1581TESTSERIAL01", clips: [wide, mid, later, later2])]
        CameraSync.sessionClocks(&swapped)
        swapped[0].clips[0] = placed(swapped[0].clips[0], 400)
        var a = swapped
        CameraSync.placeByClock(&a)
        check("sync drone 2: a battery change without a flight log: the other power-on isn't placed from this one",
              near(a[0].clips[1].start, 431.39) && a[0].clips[2].start == nil && a[0].clips[3].start == nil && a[0].clips[2].powerOn != a[0].clips[0].powerOn)
        a = swapped
        a[0].clips[3] = placed(a[0].clips[3], 2200)
        CameraSync.placeByClock(&a)
        check("sync drone 2: …a clip of that power-on places it", near(a[0].clips[2].start, 2200 - 60.25) && near(a[0].clips[1].start, 431.39))
        // With flight logs in both power-ons (the drone's own clock, which a battery change doesn't reset): one places both.
        var logged = [wide, mid, later, later2]
        let zone = 3600.0
        logged[0].clockWall = on + 104.32 + zone + 0.012
        logged[2].clockWall = t + 1800 - 64.5 + 64.5 + zone - 0.4 + 0.009
        var both = [SyncCamera(name: "Drone", key: "serial:1581TESTSERIAL01", clips: logged)]
        CameraSync.sessionClocks(&both)
        both[0].clips[1] = placed(both[0].clips[1], 431.39)
        CameraSync.placeByClock(&both)
        let gap = (both[0].clips[2].clockWall ?? 0) - (both[0].clips[1].clockWall ?? 0)
        check("sync drone 2: with flight logs, the counter's power-on set from them (to the log's ms), one clip places the other power-on too",
              both[0].clips.allSatisfy { $0.powerOn == nil } && near(both[0].clips[0].start, 400, 0.02) && near(both[0].clips[2].start, 431.39 + gap)
              && near(both[0].clips[3].start, 431.39 + gap + 60.25), both[0].clips.map { "\($0.start ?? -1)" }.joined(separator: " "))
        // Two of one power-on's clips placed where its counter says they can't both be: nothing from them.
        a = swapped
        a[0].clips[0] = placed(a[0].clips[0], 400)
        a[0].clips[1] = placed(a[0].clips[1], 433)
        var torn = [SyncCamera(name: "Drone", key: "serial:1581TESTSERIAL01", clips: [a[0].clips[0], a[0].clips[1], tele])]
        CameraSync.sessionClocks(&torn)
        CameraSync.placeByClock(&torn)
        check("sync drone 2: one power-on's clips placed 1.6 s apart from what its counter says: nothing placed from them", torn[0].clips[2].start == nil)

        // 5. A clock that jumped (a flight log's clock, no counter): runs of sure clips that agree.
        func logClip(_ name: String, _ wall: Double) -> SyncClip { lens(name, 0, length: 10, size: (3840, 2160), fps: 25, created: wall).with { $0.uptime = nil; $0.clockWall = wall } }
        let w = 1_768_042_804.0
        let runA = [placed(logClip("A1", w), 100), placed(logClip("A2", w + 100), 200.02)]
        let runB = [placed(logClip("B1", w + 300), 407.5), placed(logClip("B2", w + 400), 507.51)]
        let inA = logClip("C1", w + 50), between = logClip("C2", w + 200), inB = logClip("C3", w + 350), after = logClip("C4", w + 500), before = logClip("C5", w - 50)
        var jumped = [SyncCamera(name: "Drone", key: "d", clips: runA + runB + [inA, between, inB, after, before])]
        CameraSync.placeByClock(&jumped)
        func start(_ cameras: [SyncCamera], _ name: String) -> Double? { cameras.flatMap(\.clips).first { $0.file.deletingPathExtension().lastPathComponent == name }?.start }
        check("sync drone 2: a clock that jumped: each run of agreeing clips places what's in it or beyond it; nothing between the runs",
              near(start(jumped, "C1"), 150.01, 1e-6) && near(start(jumped, "C3"), 457.505, 1e-6) && near(start(jumped, "C4"), 607.51, 1e-6)
              && near(start(jumped, "C5"), 50, 1e-6) && start(jumped, "C2") == nil,
              ["C1", "C2", "C3", "C4", "C5"].map { "\(start(jumped, $0) ?? -1)" }.joined(separator: " "))
        // One clip alone that disagrees: maybe the one placed wrong. Nothing past it, nothing between.
        var odd = [SyncCamera(name: "Drone", key: "d", clips: runA + [placed(logClip("B1", w + 300), 407.5), between, after, before, inA])]
        CameraSync.placeByClock(&odd)
        check("sync drone 2: one clip alone off from the rest places nothing past it; the run of two still places its own",
              start(odd, "C2") == nil && start(odd, "C4") == nil && near(start(odd, "C5"), 50, 1e-6) && near(start(odd, "C1"), 150.01, 1e-6))

        // 6. Two drones of one model in one folder, their files named alike: by their serials, two cameras.
        func probe(_ name: String, serial: String?, wall: Double) -> CameraSync.Probe {
            var clip = SyncClip(path: "/show/drones/\(name).MP4")
            (clip.hasVideo, clip.fps, clip.duration, clip.clockWall) = (true, 25, 60, wall)
            clip.created = Date(timeIntervalSince1970: wall)
            return CameraSync.Probe(clip: clip, root: URL(fileURLWithPath: "/show", isDirectory: true), serial: serial, model: serial == nil ? nil : "Test Drone")
        }
        let pair = CameraSync.group([probe("DJI_20260110090004_0001_D", serial: "1581AAAA", wall: w), probe("DJI_20260110090010_0001_D", serial: "1581BBBB", wall: w + 6),
                                     probe("DJI_20260110090204_0002_D", serial: "1581AAAA", wall: w + 120)])
        check("sync drone 2: two drones of one model in one folder: two cameras by their serials", pair.count == 2 && pair.map(\.clips.count).sorted() == [1, 2], pair.map(\.name).joined(separator: ", "))
        // Without serials (one lane): their clips over each other by their clocks: no clock place at all.
        var mixed = CameraSync.group([probe("DJI_0001", serial: nil, wall: w), probe("DJI_0002", serial: nil, wall: w + 6), probe("DJI_0003", serial: nil, wall: w + 120)])
        if mixed.count == 1 {
            mixed[0].clips[0] = placed(mixed[0].clips[0], 100)
            CameraSync.placeByClock(&mixed)
        }
        check("sync drone 2: two drones in one lane (clips over each other by their clocks): nothing placed by the clock",
              mixed.count == 1 && mixed[0].clips.dropFirst().allSatisfy { $0.start == nil })

        // 7. Light changes: a camera with sound filmed a show; drones (no sound) filmed parts of it.
        await lightShow(ffmpeg: ffmpeg, ffprobe: ffprobe)
        await lightBudget(ffmpeg: ffmpeg, ffprobe: ffprobe)
    }

    /// A long show (over an hour from one camera with sound) and a drone with flight logs: more picture than the budget for
    /// light affords. It used to be all or nothing (nothing then: no drone clip placed at all in a large project); now the
    /// clips it affords are looked at (of a fine clock none of whose clips is placed yet, first its longest), one placed surely
    /// places the rest by the drone's clock, and what's left of the budget looks at those within seconds of there.
    @MainActor static func lightBudget(ffmpeg: String, ffprobe: String) async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncDrone2b-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        struct Mix { var state: UInt64; mutating func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) } }
        // Cues every 1–4 s (the stage lights through a set), as in the large project.
        var mix = Mix(state: 5), cues: [(t: Double, level: Double)] = [], at = 0.0
        while at < 4700 { cues.append((at, 0.1 + 0.9 * mix.next())); at += 1 + 3 * mix.next() }
        func level(_ t: Double) -> Double {
            var lo = 0, hi = cues.count
            while lo < hi { let mid = (lo + hi) / 2; if cues[mid].t <= t { lo = mid + 1 } else { hi = mid } }
            return lo == 0 ? 0.3 : cues[lo - 1].level
        }
        let iso = ISO8601DateFormatter(), stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(identifier: "UTC")
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let t0 = 1_768_035_604.0, zone = 7200.0, late = 0.8
        func make(_ path: String, from: Double, length: Double, fps: Double, ground: Bool) -> Bool {
            let file = base.appendingPathComponent(path), raw = file.deletingPathExtension().appendingPathExtension("gray")
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var noise = Mix(state: UInt64(from * 1000) &+ 3)
            var bytes = [UInt8](repeating: 0, count: 576 * Int(length * fps))
            for k in 0..<Int(length * fps) {
                let time = from + Double(k) / fps, light = level(time), walker = Int((time * 4).truncatingRemainder(dividingBy: 32))
                for y in 0..<18 {
                    for x in 0..<32 {
                        var value = ground ? 30 + 170 * light : (x < 16 ? 20 + 120 * light : 25 + 35 * light) + 25 * sin(time / 7) + Double(y)
                        if ground, abs(x - walker) < 3, y > 6, y < 15 { value = 220 }
                        bytes[k * 576 + y * 32 + x] = UInt8(max(0, min(255, value + 4 * (noise.next() - 0.5))))
                    }
                }
            }
            guard fm.createFile(atPath: raw.path, contents: Data(bytes)) else { return false }
            defer { try? fm.removeItem(at: raw) }
            // (The drone as DJI's: its date local time written as UTC, to the second; its flight log to the ms, 0.8 s off.)
            let created = ground ? t0 : (t0 + from + zone + late).rounded(.down)
            var arguments = ["-nostdin", "-y", "-v", "error", "-f", "rawvideo", "-pix_fmt", "gray", "-s", "32x18", "-r", String(fps), "-i", raw.path]
            if ground { arguments += ["-f", "lavfi", "-i", "anoisesrc=d=\(length):c=pink:a=0.3:seed=7", "-c:a", "pcm_s16le", "-shortest"] }
            arguments += ["-c:v", "mpeg4", "-q:v", "3", "-pix_fmt", "yuv420p", "-metadata", "creation_time=" + iso.string(from: Date(timeIntervalSince1970: created)), file.path]
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return false }
            if !ground {
                // (The file's own date the true end, kept when copied: the date's two hours come off by it.)
                try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: t0 + from + length)], ofItemAtPath: file.path)
                let log = "1\n00:00:00,000 --> 00:00:00,033\n<font size=\"28\">FrameCnt: 1, DiffTime: 33ms\n\(stamp.string(from: Date(timeIntervalSince1970: t0 + from + zone + late)))\n[iso: 100]</font>\n\n"
                try? log.write(to: file.deletingPathExtension().appendingPathExtension("SRT"), atomically: true, encoding: .utf8)
            }
            return true
        }
        let flights = [("DJI_0001.MP4", 700.37), ("DJI_0002.MP4", 2305.12), ("DJI_0003.MP4", 3901.64)]
        var made = make("Long/Cam/A001.mov", from: 0, length: 4700, fps: 25, ground: true)
        for (name, from) in flights { made = made && make("Long/Fly/\(name)", from: from, length: 80, fps: 30, ground: false) }
        guard made else { return check("sync drone 2: long show made", false) }
        let found = CameraSync.files(in: [base.appendingPathComponent("Long", isDirectory: true)])
        var given = CameraSync.group(found.compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) })
        for c in given.indices { for i in given[c].clips.indices { given[c].clips[i].slateChecked = true } }
        let lines = Lines()
        CameraSync.lightTrace = { lines.add($0) }
        let budget = CameraSync.lightBudget
        defer { CameraSync.lightTrace = nil; CameraSync.lightBudget = budget }
        func said(_ cameras: [SyncCamera]) -> String {
            cameras.flatMap(\.clips).map { "\($0.name) \($0.start.map { String(format: "%.3f", $0) } ?? "-") \($0.method?.rawValue ?? "-") \(String(format: "%.2f", $0.confidence))" }.joined(separator: ", ")
        }
        func drone(_ cameras: [SyncCamera]) -> [SyncClip] { flights.compactMap { f in cameras.flatMap(\.clips).first { $0.name == f.0 } } }
        func inPlace(_ cameras: [SyncCamera]) -> Bool { zip(flights, drone(cameras)).allSatisfy { f, clip in clip.start.map { abs($0 - f.1) <= 0.04 } ?? false } }
        // (32×18 pictures: a twentieth of HD each. A drone clip with the stretch of the show its clock reaches costs about 76 s
        // of HD, all three about 228 s; the other two within a minute of their fine clock's place about 14 s each.)
        CameraSync.lightBudget = 80
        let tight = await CameraSync.sync(given, options: .init(ffmpeg: ffmpeg))
        for line in lines.take() { note("sync drone 2: budget 80: \(line)") }
        note("sync drone 2: budget 80: \(said(tight))")
        let byLight: Set<SyncClip.Method> = [.light, .flashes]
        let lit = drone(tight).filter { $0.method.map(byLight.contains) == true && $0.quality == .good }
        check("sync drone 2: more picture than the budget affords: the clip it affords placed surely by its light, the rest by the drone's clock, to check, all in place",
              inPlace(tight) && lit.count == 1 && drone(tight).filter { $0.method == .clock && $0.quality == .fair }.count == 2, said(tight))
        CameraSync.lightBudget = 110
        let more = await CameraSync.sync(given, options: .init(ffmpeg: ffmpeg))
        for line in lines.take() { note("sync drone 2: budget 110: \(line)") }
        note("sync drone 2: budget 110: \(said(more))")
        check("sync drone 2: …with enough for a short look each within seconds of where the drone's clock puts them: all sure by their light, in place",
              inPlace(more) && drone(more).allSatisfy { $0.method.map(byLight.contains) == true && $0.quality == .good }, said(more))
    }

    /// A show of 240 s: its own cues, a cue list (40 s) played twice, a 3.3 s light loop, a strobe. A busy show: up and down by
    /// turns, 0.10–0.22 s apart (no flash on its own: the flashes don't place these, the changes of light have to). Drones see
    /// it with their own framing (a stage half, a crowd half), drift as they fly, other rates, and lights of their own as they
    /// turn (changes the camera on the ground never saw).
    /// `same`: only the first sync, then twice more in other orders (see syncSameTest).
    @MainActor static func lightShow(ffmpeg: String, ffprobe: String, same: Bool = false) async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncDrone2-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        struct Mix { var state: UInt64; mutating func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) } }
        func cues(_ seed: UInt64, from: Double, to: Double, shift: Double = 0) -> [(t: Double, level: Double)] {
            var mix = Mix(state: seed), out: [(t: Double, level: Double)] = [], at = from
            while at < to { out.append((t: at + shift, level: out.count % 2 == 0 ? 0.55 + 0.45 * mix.next() : 0.05 + 0.4 * mix.next())); at += 0.10 + 0.12 * mix.next() }
            return out
        }
        let list = cues(2, from: 30, to: 70)
        var show = cues(1, from: 0, to: 30) + list + cues(3, from: 70, to: 130) + list.map { (t: $0.t + 100, level: $0.level) }
        let loop = cues(4, from: 0, to: 3.3)
        for k in 0..<11 { show += loop.map { (t: $0.t + 170 + Double(k) * 3.3, level: $0.level) }.filter { $0.t < 205 } }
        for k in 0..<140 { show += [(t: 205 + Double(k) * 0.25, level: 1.0), (t: 205 + Double(k) * 0.25 + 0.1, level: 0.05)] }
        show.sort { $0.t < $1.t }
        let other = cues(9, from: 0, to: 300)
        func level(_ cues: [(t: Double, level: Double)], _ t: Double) -> Double {
            var lo = 0, hi = cues.count
            while lo < hi { let mid = (lo + hi) / 2; if cues[mid].t <= t { lo = mid + 1 } else { hi = mid } }
            return lo == 0 ? 0.3 : cues[lo - 1].level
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
        let iso = ISO8601DateFormatter()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = TimeZone(identifier: "UTC")
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func log(_ wall: Double) -> String {
            let whole = wall.rounded(.down), ms = String(format: "%03d", Int(((wall - whole) * 1000).rounded()))
            return "1\n00:00:00,000 --> 00:00:00,020\n<font size=\"28\">FrameCnt: 1, DiffTime: 20ms\n\(stamp.string(from: Date(timeIntervalSince1970: whole))).\(ms)\n[iso: 100]</font>\n\n"
        }
        let t0 = 1_768_035_604.0
        /// A clip of the show (or `cues`) from show time `from`, `length` s at `fps`: the ground camera's whole picture follows
        /// the light with someone walking past; a drone's stage half strongly, its crowd half weakly, and it drifts as it flies.
        @discardableResult func make(_ path: String, from: Double, length: Double, fps: Double, ground: Bool = false, cues: [(t: Double, level: Double)]? = nil,
                                     created: Double?, log text: String? = nil) -> Bool {
            let file = base.appendingPathComponent(path)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let raw = file.deletingPathExtension().appendingPathExtension("gray")
            var bytes = [UInt8](repeating: 0, count: 64 * 36 * Int(length * fps))
            var noise = Mix(state: UInt64(from * 1000) &+ (ground ? 1 : 2))
            for k in 0..<Int(length * fps) {
                let time = from + Double(k) / fps, light = level(cues ?? show, time)
                let walker = Int((time * 9).truncatingRemainder(dividingBy: 64))
                for y in 0..<36 {
                    for x in 0..<64 {
                        var value: Double
                        if ground {
                            value = 30 + 170 * light
                            if abs(x - walker) < 6 && y > 12 && y < 30 { value = 220 }
                        } else {
                            value = (x < 32 ? 20 + 120 * light : 25 + 35 * light) + 25 * sin(time / 7) + Double(y) * 0.5
                            // (A light of its own coming into a corner of the frame for a second every 2.7 s as it turns.)
                            if time.truncatingRemainder(dividingBy: 2.7) < 1, x >= 48, y < 12 { value += 90 }
                        }
                        bytes[k * 2304 + y * 64 + x] = UInt8(max(0, min(255, value + 4 * (noise.next() - 0.5))))
                    }
                }
            }
            guard fm.createFile(atPath: raw.path, contents: Data(bytes)) else { return false }
            defer { try? fm.removeItem(at: raw) }
            var arguments = ["-nostdin", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", "64x36", "-r", String(fps), "-i", raw.path]
            if ground { arguments += ["-f", "lavfi", "-i", "anoisesrc=d=\(length):c=pink:a=0.3:seed=7", "-c:a", "pcm_s16le", "-shortest"] }
            arguments += ["-c:v", "mpeg4", "-q:v", "3", "-pix_fmt", "yuv420p"]
            if let created { arguments += ["-metadata", "creation_time=" + iso.string(from: Date(timeIntervalSince1970: created))] }
            guard run(arguments + [file.path]) else { return false }
            if let text { try? text.write(to: file.deletingPathExtension().appendingPathExtension("SRT"), atomically: true, encoding: .utf8) }
            return true
        }
        let zone = 7200.0
        var made = make("Show/Cam/A001.mov", from: 0, length: 240, fps: 25, ground: true, created: t0)
        // The drone with flight logs: one clip to place by hand, one in the show's own cues, one in the second playing of the list.
        made = made && make("Show/Fly/DJI_0001.MP4", from: 2, length: 26, fps: 30, created: t0 + 2, log: log(t0 + 2 + zone))
        made = made && make("Show/Fly/DJI_0002.MP4", from: 72.37, length: 38, fps: 30, created: t0 + 72.37, log: log(t0 + 72.37 + zone))
        made = made && make("Show/Fly/DJI_0003.MP4", from: 131.21, length: 37, fps: 30, created: t0 + 131.21, log: log(t0 + 131.21 + zone))
        // Another drone, no logs (its date to the second): the same stretch; the list's second playing; the loop; the strobe;
        // another show; another day's; and one with no date at all.
        made = made && make("Show/Wide/DJI_0101.MOV", from: 75.53, length: 36, fps: 50, created: t0 + 75)
        made = made && make("Show/Wide/DJI_0102.MOV", from: 132.11, length: 36, fps: 50, created: t0 + 132)
        made = made && make("Show/Wide/DJI_0103.MOV", from: 171.07, length: 33, fps: 50, created: t0 + 171)
        made = made && make("Show/Wide/DJI_0104.MOV", from: 206.3, length: 33, fps: 50, created: t0 + 206)
        made = made && make("Show/Wide/DJI_0105.MOV", from: 90, length: 35, fps: 50, cues: other, created: t0 + 90)
        made = made && make("Show/Wide/DJI_0106.MOV", from: 75.53, length: 36, fps: 50, created: t0 + 75 + 86400)
        made = made && make("Show/Wide/DJI_0107.MOV", from: 100.46, length: 21, fps: 50, created: t0 + 100)
        made = made && make("Show/Loose/DJI_0201.MP4", from: 80.71, length: 32, fps: 25, created: nil)
        guard made else { return check("sync drone 2: light show made", false) }
        let found = CameraSync.files(in: [base.appendingPathComponent("Show", isDirectory: true)])
        var cameras = CameraSync.group(found.compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) })
        for c in cameras.indices { for i in cameras[c].clips.indices { cameras[c].clips[i].slateChecked = true } }
        let lines = Lines()
        CameraSync.lightTrace = { lines.add($0) }
        defer { CameraSync.lightTrace = nil }
        func clip(_ cameras: [SyncCamera], _ name: String) -> SyncClip? { cameras.flatMap(\.clips).first { $0.name == name } }
        func said(_ cameras: [SyncCamera]) -> String {
            cameras.flatMap(\.clips).map { "\($0.name) \($0.start.map { String(format: "%.3f", $0) } ?? "-") \($0.method?.rawValue ?? "-") \(String(format: "%.2f", $0.confidence))" }.joined(separator: ", ")
        }
        func at(_ name: String, _ start: Double, in cameras: [SyncCamera], within: Double = 0.04) -> Bool { clip(cameras, name)?.start.map { abs($0 - start) <= within } ?? false }
        let began = Date()
        let given = cameras
        cameras = await CameraSync.sync(cameras, options: .init(ffmpeg: ffmpeg))
        if same { return await checkSame("light show", first: cameras, cameras: given) { await CameraSync.sync($0, options: .init(ffmpeg: ffmpeg)) } }
        for line in lines.take() { note("sync drone 2: light \(line)") }
        note("sync drone 2: first sync \(String(format: "%.1f", Date().timeIntervalSince(began))) s: \(said(cameras))")
        check("sync drone 2: the camera placed by its sound", clip(cameras, "A001.mov")?.start == 0, said(cameras))
        check("sync drone 2: by its changes of light, with only a clock to the second: in place to a frame, to check (a repeat may lie where nothing was filmed)",
              at("DJI_0101.MOV", 75.53, in: cameras) && clip(cameras, "DJI_0101.MOV")?.quality == .fair && clip(cameras, "DJI_0101.MOV")?.method == .light, said(cameras))
        check("sync drone 2: …a clip of 21 s (two pieces only): in place, to check", at("DJI_0107.MOV", 100.46, in: cameras) && clip(cameras, "DJI_0107.MOV")?.quality == .fair, said(cameras))
        check("sync drone 2: …and with no clock at all, looked for along everything: in place, to check",
              at("DJI_0201.MP4", 80.71, in: cameras) && clip(cameras, "DJI_0201.MP4")?.quality == .fair, said(cameras))
        check("sync drone 2: a cue list played twice within its clock's reach isn't guessed", clip(cameras, "DJI_0102.MOV")?.start == nil, said(cameras))
        check("sync drone 2: a light loop isn't placed", clip(cameras, "DJI_0103.MOV")?.start == nil, said(cameras))
        check("sync drone 2: a strobe isn't placed", clip(cameras, "DJI_0104.MOV")?.start == nil, said(cameras))
        check("sync drone 2: another show isn't placed", clip(cameras, "DJI_0105.MOV")?.start == nil, said(cameras))
        check("sync drone 2: another day's clip isn't placed (only shown at its rough place)",
              clip(cameras, "DJI_0106.MOV")?.start == nil && clip(cameras, "DJI_0106.MOV")?.quality == .rough, said(cameras))
        // The logged drone's first clip placed by hand, then Sync Again (the sure clips stay, as the window does it).
        guard let fly = cameras.firstIndex(where: { $0.clips.contains { $0.name == "DJI_0001.MP4" } }), let one = cameras[fly].clips.firstIndex(where: { $0.name == "DJI_0001.MP4" }) else {
            return check("sync drone 2: drone grouped", false)
        }
        (cameras[fly].clips[one].start, cameras[fly].clips[one].method, cameras[fly].clips[one].locked) = (2, .manual, true)
        var input = cameras
        let stay = CameraSyncModel.held(cameras.flatMap(\.clips), only: nil, fresh: [])
        for c in input.indices { for i in input[c].clips.indices where stay.contains(input[c].clips[i].id) { input[c].clips[i].locked = true } }
        var again = await CameraSync.sync(input, options: .init(ffmpeg: ffmpeg))
        for c in again.indices { for i in again[c].clips.indices where stay.contains(again[c].clips[i].id) { again[c].clips[i].locked = false } }
        for line in lines.take() { note("sync drone 2: light \(line)") }
        note("sync drone 2: again: \(said(again))")
        check("sync drone 2: with its fine clock, by its changes of light: in place to a frame, and sure",
              at("DJI_0002.MP4", 72.37, in: again) && clip(again, "DJI_0002.MP4")?.quality == .good, said(again))
        check("sync drone 2: with its fine clock, even in the list's second playing: in place (only one place within seconds)",
              at("DJI_0003.MP4", 131.21, in: again) && clip(again, "DJI_0003.MP4")?.start != nil, said(again))
        check("sync drone 2: the clips that mustn't be placed still aren't",
              ["DJI_0102.MOV", "DJI_0103.MOV", "DJI_0104.MOV", "DJI_0105.MOV", "DJI_0106.MOV"].allSatisfy { clip(again, $0)?.start == nil }, said(again))
        check("sync drone 2: a clip without sound or timecode not placed says why and what to do",
              clip(again, "DJI_0106.MOV").flatMap(CameraSyncView.silentReason) != nil && clip(again, "A001.mov").flatMap(CameraSyncView.silentReason) == nil)
    }

    /// Lines collected from several threads.
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        func take() -> [String] { lock.withLock { defer { lines = [] }; return lines } }
    }
}

private extension SyncClip {
    func with(_ change: (inout SyncClip) -> Void) -> SyncClip { var copy = self; change(&copy); return copy }
}
