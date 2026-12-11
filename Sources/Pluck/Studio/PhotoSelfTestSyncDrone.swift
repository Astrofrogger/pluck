import Foundation

extension PhotoSelfTest {
    /// A drone without sound or timecode: its flight log's clock read to the ms (its zone from the date in the file, else this
    /// Mac's), DJI's whole-hour date mended only on a clean gap, one clip placed surely placing its camera's others (to check,
    /// never sure), nothing placed by clips that disagree or by a clock in whole seconds, flashes looked for only where the
    /// fine clock says, and a split take's files joined.
    @MainActor static func syncDroneTest() async {
        let fm = FileManager.default
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("sync drone: ffmpeg", false, "no ffmpeg")
        }
        // Real footage, when a folder is given (-PluckSyncDroneFolder): what its clocks read, to look at by hand.
        if let folder = UserDefaults.standard.string(forKey: "PluckSyncDroneFolder") {
            let local = DateFormatter()
            local.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS zzz"
            let real = CameraSync.files(in: [URL(fileURLWithPath: folder, isDirectory: true)]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe)?.clip }
            for (n, clip) in real.enumerated() {
                note("sync drone: \(clip.name) created \(clip.created.map(local.string) ?? "-"), fine \(clip.clockFine), from the file's date \(clip.clockFromFile)"
                     + (n > 0 && CameraSync.rollsOver(real[n - 1], clip) ? ", continues \(real[n - 1].name)" : ""))
            }
        }
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("SyncDrone-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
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
        /// A DJI flight log's first cue, its first frame at `wall` as the drone's clock reads (the newer and the older wording).
        func log(_ wall: Double, comma: Bool = false) -> String {
            let whole = wall.rounded(.down), ms = String(format: "%03d", Int(((wall - whole) * 1000).rounded()))
            let time = stamp.string(from: Date(timeIntervalSince1970: whole))
            return comma ? "1\n00:00:00,000 --> 00:00:00,033\n<font size=\"28\">SrtCnt : 1, DiffTime : 33ms\n\(time),\(ms)\n[iso : 100] [shutter : 1/100.0]</font>\n\n"
                : "1\n00:00:00,000 --> 00:00:00,020\n<font size=\"28\">FrameCnt: 1, DiffTime: 20ms\n\(time).\(ms)\n[iso: 100] [shutter: 1/100.0] </font>\n\n"
        }
        /// A clip (no sound unless asked): grey, white for 0.2 s at each of `flashes`, with a date in it and a flight log beside it.
        @discardableResult func make(_ path: String, length: Double = 2, flashes: [Double] = [], created: Double? = nil, sound: Bool = false, log text: String? = nil,
                                     changed: Double? = nil) -> Bool {
            let file = base.appendingPathComponent(path)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var arguments = ["-nostdin", "-y", "-f", "lavfi", "-i", "color=c=0x404040:s=64x36:r=25:d=\(length)"]
            if sound { arguments += ["-f", "lavfi", "-i", "anoisesrc=d=\(length):c=pink:a=0.3:seed=7", "-c:a", "pcm_s16le", "-shortest"] }
            if !flashes.isEmpty {
                arguments += ["-vf", "geq=lum='if(\(flashes.map { "between(T,\($0),\($0 + 0.2))" }.joined(separator: "+")),235,64)':cb=128:cr=128"]
            }
            arguments += ["-c:v", "mpeg4", "-q:v", "8"]
            if let created { arguments += ["-metadata", "creation_time=" + iso.string(from: Date(timeIntervalSince1970: created))] }
            guard run(arguments + [file.path]) else { return false }
            if let text { try? text.write(to: file.deletingPathExtension().appendingPathExtension("SRT"), atomically: true, encoding: .utf8) }
            if let changed { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: changed)], ofItemAtPath: file.path) }
            return true
        }
        func read(_ folder: String) -> [String: SyncClip] {
            let found = CameraSync.files(in: [base.appendingPathComponent(folder, isDirectory: true)])
            return Dictionary(found.compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe)?.clip }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        }
        func near(_ a: Double?, _ b: Double, _ within: Double = 0.0005) -> Bool { a.map { abs($0 - b) <= within } ?? false }
        func seconds(_ date: Date?) -> Double? { date?.timeIntervalSince1970 }

        // 1. The clock read. (2026-01-10 09:00:04 UTC; the drone's clock two hours, then five and a half, ahead of UTC.)
        let t = 1_768_035_604.0
        make("Read/DJI_0001.MP4", created: t, log: log(t + 7200 + 0.32))
        make("Read/DJI_0002.MP4", created: t + 100, log: log(t + 100 + 19800 + 0.5))
        // (A split take's next file: the date in it a few seconds late.)
        make("Read/DJI_0003.MP4", created: t + 203, log: log(t + 200 + 7200 + 0.677))
        make("Read/DJI_0004.MP4", log: log(t + 0.123, comma: true))
        make("Read/DJI_0005.MP4", created: t + 300, log: "1\n00:00:00,000 --> 00:00:01,000\nHOME(5.5379,50.9944) 2026.01.10 11:05:04\n\n")
        make("Read/DJI_0006.MP4", created: t + 400)
        // (A log whose first cue isn't the first frame.)
        make("Read/DJI_0007.MP4", created: t + 500, log: log(t + 500 + 7200 + 0.9).replacingOccurrences(of: "00:00:00,000 -->", with: "00:00:00,400 -->"))
        let readClips = read("Read")
        guard readClips.count == 7 else { return check("sync drone: test clips made", false, "\(readClips.count)") }
        let one = readClips["DJI_0001.MP4"]
        check("sync drone: a flight log's time read to the ms, its zone from the date in the file",
              near(one?.clockWall, t + 7200 + 0.32) && near(seconds(one?.created), t + 0.32) && one?.clockFine == true && one?.clockFromFile == false
              && near(seconds(readClips["DJI_0002.MP4"]?.created), t + 100.5) && near(seconds(readClips["DJI_0003.MP4"]?.created), t + 200.677)
              && near(seconds(readClips["DJI_0007.MP4"]?.created), t + 500.5),
              "\(seconds(one?.created) ?? -1) \(seconds(readClips["DJI_0002.MP4"]?.created) ?? -1) \(seconds(readClips["DJI_0003.MP4"]?.created) ?? -1)")
        let here = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: t)))
        check("sync drone: the older wording (a comma) read too; without a date in the file, this Mac's zone",
              near(readClips["DJI_0004.MP4"]?.clockWall, t + 0.123) && near(seconds(readClips["DJI_0004.MP4"]?.created), t + 0.123 - here)
              && readClips["DJI_0004.MP4"]?.clockFromFile == false, "\(seconds(readClips["DJI_0004.MP4"]?.created) ?? -1)")
        check("sync drone: a log in whole seconds, or no log, is no fine clock",
              readClips["DJI_0005.MP4"]?.clockFine == false && near(seconds(readClips["DJI_0005.MP4"]?.created), t + 300)
              && readClips["DJI_0006.MP4"]?.clockFine == false && near(seconds(readClips["DJI_0006.MP4"]?.created), t + 400))

        // 2. DJI's date a whole hour off, the file's own date right.
        make("Hour/DJI_0018.MOV", created: t + 3600, changed: t + 2 + 0.7)
        make("Hour/C0018.MOV", created: t + 3600, changed: t + 2 + 0.7)
        // (Copied since, its date reset: not a clean gap; a clean one a day long; none.)
        make("Hour/DJI_0019.MOV", created: t + 3600, changed: t + 2 + 5 * 3600 + 400)
        make("Hour/DJI_0020.MOV", created: t + 3600, changed: t + 3600 + 2 + 86400)
        make("Hour/DJI_0021.MOV", created: t + 3600, changed: t + 3600 + 2 + 1)
        // (Three quarters of an hour, and with a log: the zone then from the mended date.)
        make("Hour/DJI_0022.MP4", created: t + 2700, log: log(t + 7200 + 0.25), changed: t + 2 + 2)
        let hour = read("Hour")
        check("sync drone: a DJI date whole quarter hours from the file's own is mended",
              near(seconds(hour["DJI_0018.MOV"]?.created), t) && hour["DJI_0018.MOV"]?.clockFine == false && near(seconds(hour["DJI_0022.MP4"]?.created), t + 0.25),
              "\(seconds(hour["DJI_0018.MOV"]?.created).map { $0 - t } ?? -1) \(seconds(hour["DJI_0022.MP4"]?.created).map { $0 - t } ?? -1)")
        check("sync drone: not another maker's, not on a gap that isn't clean, a day long, or none",
              near(seconds(hour["C0018.MOV"]?.created), t + 3600) && near(seconds(hour["DJI_0019.MOV"]?.created), t + 3600)
              && near(seconds(hour["DJI_0020.MOV"]?.created), t + 3600) && near(seconds(hour["DJI_0021.MOV"]?.created), t + 3600),
              hour.keys.sorted().map { "\($0) \(seconds(hour[$0]?.created).map { $0 - t } ?? -1)" }.joined(separator: ", "))

        // 3. One clip placed surely places its camera's others (pure).
        let w = 1_768_042_804.32
        func drone(_ name: String, _ wall: Double?, length: Double = 20) -> SyncClip {
            var clip = SyncClip(path: "/d/\(name).MP4")
            (clip.hasVideo, clip.fps, clip.duration, clip.clockWall) = (true, 50, length, wall)
            clip.created = Date(timeIntervalSince1970: ((wall ?? w) - 7200).rounded(.down))
            return clip
        }
        func placed(_ clip: SyncClip, _ start: Double, _ method: SyncClip.Method = .flashes, _ confidence: Double = 0.9, locked: Bool = false) -> SyncClip {
            var clip = clip
            (clip.start, clip.method, clip.confidence, clip.locked) = (start, method, confidence, locked)
            return clip
        }
        func byClock(_ clips: [SyncClip], and others: [SyncCamera] = []) -> [SyncClip] {
            var cameras = [SyncCamera(name: "Drone", key: "d", clips: clips)] + others
            CameraSync.placeByClock(&cameras)
            return cameras[0].clips
        }
        let a = drone("DJI_0001", w), b = drone("DJI_0002", w + 300.5), c = drone("DJI_0003", w - 120.25), far = drone("DJI_0009", w + 4 * 3600)
        var result = byClock([placed(a, 1000.24), b, c, far])
        check("sync drone: one clip placed surely places its camera's others by their clocks, to check, saying from which",
              near(result[1].start, 1300.74, 1e-6) && near(result[2].start, 879.99, 1e-6) && result[1].method == .clock && result[1].quality == .fair
              && result[2].quality == .fair && result[1].clockFrom == "DJI_0001" && result[0].method == .flashes && result[0].start == 1000.24,
              "\(result[1].start ?? -1) \(result[2].start ?? -1)")
        check("sync drone: not a clip over three hours from it", result[3].start == nil)
        result = byClock([placed(a, 1000.24, .manual, 0, locked: true), b])
        check("sync drone: a clip placed by hand places them too", near(result[1].start, 1300.74, 1e-6) && result[1].quality == .fair)
        // (Sure clips that disagree by half a second: nothing. By a frame: between them, their offsets drawn through.)
        let d = drone("DJI_0004", w + 600)
        result = byClock([placed(a, 1000.24), b, placed(d, 1600.74)])
        check("sync drone: sure clips that disagree place nothing", result[1].start == nil && result[1].method == nil)
        result = byClock([placed(a, 1000.24), b, placed(d, 1600.28)])
        check("sync drone: sure clips that agree place what's between them", near(result[1].start, 1300.74 + 0.04 * 300.5 / 600, 1e-6), "\(result[1].start ?? -1)")
        check("sync drone: a clock in whole seconds places nothing, nor is placed from",
              byClock([placed(a, 1000.24), drone("DJI_0002", nil)])[1].start == nil && byClock([placed(drone("DJI_0001", nil), 1000.24), b])[1].start == nil)
        var held = b
        held.locked = true
        check("sync drone: nothing from a clip that's only to check, one placed by the clock itself, or another camera's; a held clip stays",
              byClock([placed(a, 1000.24, .flashes, 0.6), b])[1].start == nil && byClock([placed(a, 1000.24, .clock, 0.5, locked: true), b])[1].start == nil
              && byClock([b], and: [SyncCamera(name: "Other", key: "o", clips: [placed(a, 1000.24)])])[0].start == nil
              && byClock([placed(a, 1000.24), held])[1].start == nil)
        // (Where the clock puts it, another of its camera's clips already is.)
        check("sync drone: not onto another of its camera's clips", byClock([placed(a, 1000.24), b, placed(drone("DJI_0005", nil), 1295, .flashes, 0.5)])[1].start == nil)
        // Saves from before the fine clock open; the new fields are kept.
        var kept = placed(b, 12.5, .clock, 0.5)
        kept.clockFrom = "DJI_0001"
        let plain = try? JSONEncoder().encode(SyncClip(path: "/d/old.mov")), full = try? JSONEncoder().encode(kept)
        let again = full.flatMap { try? JSONDecoder().decode(SyncClip.self, from: $0) }
        check("sync drone: a save without the fine clock opens, one with it keeps it",
              plain.map { !String(decoding: $0, as: UTF8.self).contains("clock\"") && !String(decoding: $0, as: UTF8.self).contains("clockWall") } == true
              && plain.flatMap { try? JSONDecoder().decode(SyncClip.self, from: $0) }?.clockFine == false
              && again?.method == .clock && again?.clockWall == b.clockWall && again?.clockFrom == "DJI_0001")

        // 4. A split take: the next file's clock starts where the one before ends.
        make("Split/DJI_0010.MP4", created: t, log: log(t + 7200 + 0.32))
        make("Split/DJI_0011.MP4", created: t + 5, log: log(t + 7200 + 0.32 + 2 + 0.023))
        make("Split/DJI_0012.MP4", created: t + 5, log: log(t + 7200 + 0.32 + 4 + 0.023 + 1))
        let split = read("Split")
        if let first = split["DJI_0010.MP4"], let second = split["DJI_0011.MP4"], let third = split["DJI_0012.MP4"] {
            var cameras = [SyncCamera(name: "Drone", key: "d", clips: [placed(first, 500), second, third])]
            CameraSync.joinRollovers(&cameras)
            let joined = cameras[0].clips
            CameraSync.placeByClock(&cameras)
            check("sync drone: a split take's next file joins the one before; one after a pause doesn't (by its clock, to check)",
                  near(first.duration, 2, 0.01) && CameraSync.rollsOver(first, second) && !CameraSync.rollsOver(second, third) && !CameraSync.rollsOver(second, first)
                  && joined[1].start == 500 + first.duration && joined[1].method == .flashes && joined[1].confidence == 0.9 && joined[2].start == nil
                  && near(cameras[0].clips[2].start, 500 + 5, 0.001) && cameras[0].clips[2].quality == .fair,
                  "\(first.duration) \(joined[1].start ?? -1) \(cameras[0].clips[2].start ?? -1)")
        } else {
            check("sync drone: split clips made", false)
        }

        // 5. A show: a camera with sound, the same light cue twice a minute apart, and a drone that filmed both (and, by its
        // clock, a stretch between them with no flashes).
        let cue = [0, 1.3, 2.1, 4.4, 5.0, 7.7, 9.1], u = t + 3600
        make("Show/CamA/A001.mov", length: 120, flashes: cue.map { 20 + $0 } + cue.map { 80 + $0 }, created: u - 15, sound: true)
        let seen = cue.map { 5 + $0 }
        make("Show/Drone/DJI_0001.MP4", length: 20, flashes: seen, created: u, log: log(u + 7200 + 0.32))
        make("Show/Drone/DJI_0002.MP4", length: 20, flashes: seen, created: u + 60, log: log(u + 7200 + 0.32 + 60.02))
        make("Show/Drone/DJI_0003.MP4", length: 20, flashes: seen, created: u + 35, log: log(u + 7200 + 0.32 + 35))
        // (No log: a clock in whole seconds.)
        make("Show/Drone/DJI_0004.MP4", length: 20, flashes: seen, created: u - 10)
        let found = CameraSync.files(in: [base.appendingPathComponent("Show", isDirectory: true)])
        var show = CameraSync.group(found.compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) })
        guard show.count == 2, let droneAt = show.firstIndex(where: { $0.clips.count == 4 }) else { return check("sync drone: show grouped", false, "\(show.map(\.name))") }
        for c in show.indices { for i in show[c].clips.indices { show[c].clips[i].slateChecked = true } }
        func at(_ cameras: [SyncCamera], _ name: String) -> SyncClip? { cameras.flatMap(\.clips).first { $0.name == name } }
        func hold(_ cameras: inout [SyncCamera], _ name: String, at start: Double) {
            for i in cameras[droneAt].clips.indices where cameras[droneAt].clips[i].name == name {
                (cameras[droneAt].clips[i].start, cameras[droneAt].clips[i].method, cameras[droneAt].clips[i].locked) = (start, .manual, true)
            }
        }
        func said(_ cameras: [SyncCamera]) -> String {
            cameras.flatMap(\.clips).map { "\($0.name) \($0.start.map { String(format: "%.3f", $0) } ?? "-") \($0.method?.rawValue ?? "-") \(String(format: "%.2f", $0.confidence))" }.joined(separator: ", ")
        }
        /// Sync Again as the window does it: with a clip without sound held by hand, the sure clips stay where they are.
        func syncAgain(_ cameras: [SyncCamera]) async -> [SyncCamera] {
            var input = cameras
            let stay = CameraSyncModel.held(cameras.flatMap(\.clips), only: nil, fresh: [])
            for c in input.indices { for i in input[c].clips.indices where stay.contains(input[c].clips[i].id) { input[c].clips[i].locked = true } }
            var output = await CameraSync.sync(input, options: .init(ffmpeg: ffmpeg))
            for c in output.indices { for i in output[c].clips.indices where stay.contains(output[c].clips[i].id) { output[c].clips[i].locked = false } }
            return output
        }
        // First as it comes: the camera by its sound; the drone saw the cue that plays twice, nothing says which time.
        show = await CameraSync.sync(show, options: .init(ffmpeg: ffmpeg))
        check("sync drone: a light cue seen twice isn't guessed: the drone isn't synced",
              at(show, "A001.mov")?.start == 0 && show[droneAt].clips.allSatisfy { $0.start == nil && $0.quality == .rough }, said(show))
        // The first drone clip placed by hand, then Sync Again.
        var fine = show
        hold(&fine, "DJI_0001.MP4", at: 15)
        check("sync drone: with a drone clip held by hand, Sync Again keeps the sure clips (what ties the sync to it)",
              CameraSyncModel.held(fine.flatMap(\.clips), only: nil, fresh: []) == Set([at(show, "A001.mov")?.id].compactMap { $0 })
              && CameraSyncModel.held(show.flatMap(\.clips), only: nil, fresh: []).isEmpty)
        fine = await syncAgain(fine)
        check("sync drone: with its fine clock, flashes are looked for where it says: the second cue isn't taken for the first",
              at(fine, "A001.mov")?.start == 0 && at(fine, "DJI_0001.MP4")?.start == 15 && at(fine, "DJI_0002.MP4")?.method == .flashes
              && near(at(fine, "DJI_0002.MP4")?.start, 75, 0.045), said(fine))
        check("sync drone: where the clock says there are no flashes, it's by its clock, to check: never the cue seconds away",
              at(fine, "DJI_0003.MP4")?.method == .clock && near(at(fine, "DJI_0003.MP4")?.start, 50, 0.05) && at(fine, "DJI_0003.MP4")?.quality == .fair
              && at(fine, "DJI_0003.MP4")?.clockFrom != nil, said(fine))
        check("sync drone: the clip with a clock in whole seconds isn't synced, only shown at its rough place",
              at(fine, "DJI_0004.MP4")?.start == nil && at(fine, "DJI_0004.MP4")?.method == nil && at(fine, "DJI_0004.MP4")?.quality == .rough, said(fine))
        // The same without the logs: the cue that plays twice can't be told apart, nothing is guessed.
        var coarse = show
        for i in coarse[droneAt].clips.indices { coarse[droneAt].clips[i].clockWall = nil }
        hold(&coarse, "DJI_0001.MP4", at: 15)
        coarse = await syncAgain(coarse)
        check("sync drone: without fine clocks nothing is placed (a cue seen twice isn't guessed, a clock in seconds places nothing)",
              ["DJI_0002.MP4", "DJI_0003.MP4", "DJI_0004.MP4"].allSatisfy { at(coarse, $0)?.start == nil && at(coarse, $0)?.quality == .rough }, said(coarse))
        // Two clips placed by hand that disagree with their clocks (5 s): no narrower search, nothing by the clock.
        var torn = show
        hold(&torn, "DJI_0001.MP4", at: 15)
        hold(&torn, "DJI_0003.MP4", at: 55)
        torn = await syncAgain(torn)
        check("sync drone: clips placed by hand that disagree place nothing", at(torn, "DJI_0002.MP4")?.start == nil && at(torn, "DJI_0004.MP4")?.start == nil
              && at(torn, "DJI_0003.MP4")?.start == 55, said(torn))
    }
}
