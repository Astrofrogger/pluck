import Foundation

extension PhotoSelfTest {
    /// A real shoot's mix (2026-11-28): two cameras jam-synced to each other, one whose own clock isn't (its timecode went to
    /// an audio track), an action camera with its clock as timecode, and a recorder without timecode holding a file from
    /// the day before. Each goes where its sound says; the other day's file isn't put under the footage.
    static func syncMixedTest() {
        func clip(_ name: String, tc: Double?, created: Double, video: Bool = true, duration: Double = 600) -> SyncClip {
            var c = SyncClip(path: "/shoot/\(name)")
            c.timecode = tc; c.created = Date(timeIntervalSinceReferenceDate: created)
            c.hasVideo = video; c.hasAudio = true; c.fps = video ? 25 : 0; c.duration = duration
            return c
        }
        func heard(_ c: SyncClip, _ start: Double?, _ confidence: Double) -> SyncClip {
            var c = c
            c.start = start; c.method = start == nil ? nil : .audio; c.confidence = start == nil ? 0 : confidence
            return c
        }
        // The timeline in the sound's time; the R6's clock and the jam-synced pair's are 8 h apart.
        let r6Offset = 1000 - 41538.28, jam = r6Offset - 29295.57
        let r6 = clip("R6LO2206.MP4", tc: 41538.28, created: 817587730, duration: 4508)
        let fx = [clip("WIDEOPEN5620.MP4", tc: 69997.44, created: 817586001), clip("WIDEOPEN5621.MP4", tc: 70782.6, created: 817586786, duration: 4559)]
        let c50 = clip("C_0049.MP4", tc: 73316.36, created: 817590114, duration: 1240)
        let dji = clip("DJI_0003_D.MP4", tc: 70295.4, created: 817583488, duration: 1874)
        let today = clip("261128_002.WAV", tc: 0, created: 817588367, video: false, duration: 3564)
        let yesterday = clip("261127_002.WAV", tc: 5592, created: 817512070, video: false, duration: 2643)
        let djiHeard = 70295.4 + jam + 7
        let cameras = [SyncCamera(name: "R6II", key: "r6", clips: [r6]), SyncCamera(name: "FX30", key: "fx", clips: fx),
                       SyncCamera(name: "C50", key: "c50", clips: [c50]), SyncCamera(name: "DJI", key: "dji", clips: [dji]),
                       SyncCamera(name: "Sound", key: "sound", clips: [today, yesterday])]
        let sound = [SyncCamera(name: "R6II", key: "r6", clips: [heard(r6, 1000, 1)]),
                     SyncCamera(name: "FX30", key: "fx", clips: fx.map { heard($0, $0.timecode! + jam, 0.9) }),
                     SyncCamera(name: "C50", key: "c50", clips: [heard(c50, 73316.36 + jam, 0.9)]),
                     // (An action camera's sound: matched, not surely.)
                     SyncCamera(name: "DJI", key: "dji", clips: [heard(dji, djiHeard, 0.5)]),
                     SyncCamera(name: "Sound", key: "sound", clips: [heard(today, 1800, 0.9), heard(yesterday, 900, 0.3)])]
        guard let placed = CameraSync.byTimecode(cameras, sound: sound) else { check("sync mixed: placed", false); return }
        // (The timeline is in the clock most cameras share: compared to where the first FX30 clip is, as the sound has it.)
        let anchor = (placed[1].clips[0].start ?? 0) - (fx[0].timecode! + jam)
        func at(_ c: SyncClip) -> Double? { c.start.map { $0 - anchor } }
        let djiPlaced = placed[3].clips[0], wavToday = placed[4].clips[0], wavYesterday = placed[4].clips[1]
        let fxOK = zip(placed[1].clips, fx).allSatisfy { abs((at($0) ?? 0) - ($1.timecode! + jam)) < 0.05 }
        check("sync mixed: jam-synced cameras by timecode", fxOK && abs((at(placed[2].clips[0]) ?? 0) - (73316.36 + jam)) < 0.05
              && abs((at(placed[0].clips[0]) ?? 0) - 1000) < 0.05,
              "\(placed.map { $0.clips.map { at($0) ?? -1 } })")
        check("sync mixed: action camera by its sound, not its clock", abs((at(djiPlaced) ?? 0) - djiHeard) < 0.05 && djiPlaced.method == .audio,
              "at \(at(djiPlaced) ?? -1) (heard \(djiHeard)), \(String(describing: djiPlaced.method))")
        check("sync mixed: recorder without timecode by sound, the other day's file not placed",
              abs((at(wavToday) ?? 0) - 1800) < 0.05 && wavYesterday.start == nil,
              "today \(at(wavToday) ?? -1), yesterday \(wavYesterday.start ?? -1)")
    }

    /// The false-sync pass (2026-11-29): record-run takes, midnight, the next day, a camera without sound, recorder pauses,
    /// overlapping clips on export, drift markers, proxies by shared timecode, a clock that jumped, a file replaced.
    static func syncFalseTest() {
        let base = Date(timeIntervalSinceReferenceDate: 817_500_000)
        func clip(_ name: String, tc: Double?, at created: Double?, video: Bool = true, audio: Bool = true, duration: Double = 300) -> SyncClip {
            var c = SyncClip(path: "/false/\(name)")
            c.timecode = tc; c.created = created.map { base.addingTimeInterval($0) }
            c.hasVideo = video; c.hasAudio = audio; c.fps = video ? 25 : 0; c.duration = duration
            return c
        }
        func heard(_ c: SyncClip, _ start: Double?) -> SyncClip {
            var c = c
            c.start = start; c.method = start == nil ? nil : .audio; c.confidence = start == nil ? 0 : 0.9
            return c
        }
        // The reference: a jam-synced pair (its clock 1000 s behind the sound's time).
        let a = [clip("A1", tc: 40000, at: 40000), clip("A2", tc: 41000, at: 41000)]
        let aHeard = a.map { heard($0, $0.timecode! - 1000) }

        // 1. Record-run: three takes each heard at its own offset, a fourth not heard: not placed by its timecode.
        let run = [clip("R1", tc: 100, at: 40100), clip("R2", tc: 400, at: 40900), clip("R3", tc: 700, at: 41800), clip("R4", tc: 1000, at: 42500)]
        let runHeard = [heard(run[0], 40100 - 1000), heard(run[1], 40900 - 1000), heard(run[2], 41800 - 1000), heard(run[3], nil)]
        let recRun = CameraSync.byTimecode([SyncCamera(name: "A", key: "a", clips: a), SyncCamera(name: "R", key: "r", clips: run)],
                                           sound: [SyncCamera(name: "A", key: "a", clips: aHeard), SyncCamera(name: "R", key: "r", clips: runHeard)])
        check("sync false: record-run timecode isn't spread to unheard takes", recRun?[1].clips[3].start == nil,
              "\(recRun?[1].clips.map { "\($0.start ?? -1) \($0.method?.rawValue ?? "-")" } ?? [])")

        // 2. Midnight and 3. the next day: a camera checked at 23:50 and 23:55; 00:10 the same night lands after them, a clip
        // at 10:00 the next morning lands on the next morning.
        let night = 86400.0 - 600
        let late = [clip("N1", tc: night, at: night), clip("N2", tc: night + 300, at: night + 300),
                    clip("N3", tc: 600, at: 86400 + 600), clip("N4", tc: 36000, at: 86400 + 36000)]
        let lateHeard = [heard(late[0], night - 1000), heard(late[1], night + 300 - 1000), heard(late[2], nil), heard(late[3], nil)]
        let ref = [clip("M1", tc: night, at: night), clip("M2", tc: night + 300, at: night + 300)]
        let nights = CameraSync.byTimecode([SyncCamera(name: "M", key: "m", clips: ref), SyncCamera(name: "N", key: "n", clips: late)],
                                           sound: [SyncCamera(name: "M", key: "m", clips: ref.map { heard($0, $0.timecode! - 1000) }),
                                                   SyncCamera(name: "N", key: "n", clips: lateHeard)])
        let n1 = nights?[1].clips[0].start ?? 0, n3 = nights?[1].clips[2].start
        check("sync false: timecode past midnight follows on", n3.map { abs($0 - n1 - 1200) < 0.05 } ?? false, "N1 \(n1), N3 \(n3 ?? -1)")
        // (The camera's own clock tells which day: on the next day, 10 h 10 min after N1, not at the first day's 10:00.)
        let n4 = nights?[1].clips[3].start
        check("sync false: the next day lands on the next day", n4.map { abs($0 - n1 - 36600) < 0.05 } ?? false, "N1 \(n1), N4 \(n4 ?? -1)")

        // 4. A camera without sound, its clock unconfirmed while the others' is: placed, but to check.
        let mute = [clip("S1", tc: 40500, at: 40500, audio: false)]
        let silent = CameraSync.byTimecode([SyncCamera(name: "A", key: "a", clips: a), SyncCamera(name: "S", key: "s", clips: mute)],
                                           sound: [SyncCamera(name: "A", key: "a", clips: aHeard), SyncCamera(name: "S", key: "s", clips: mute)])
        check("sync false: a camera without sound on timecode is to check", silent?[1].clips[0].start != nil && silent?[1].clips[0].quality != .good,
              "\(silent?[1].clips[0].confidence ?? -1)")

        // 5. A recorder in record-run: the next file's timecode follows on, but it was made 10 min later: not a rollover.
        var w1 = clip("W1.WAV", tc: 3600, at: 3600, video: false, duration: 600), w2 = clip("W2.WAV", tc: 4200, at: 4800, video: false, duration: 600)
        var w3 = clip("W3.WAV", tc: 4200, at: 4200, video: false, duration: 600)
        w1.path = "/false/rec/W1.WAV"; w2.path = "/false/rec/W2.WAV"; w3.path = "/false/rec/W3.WAV"
        check("sync false: a recorder's pause isn't a rollover", !CameraSync.rollsOver(w1, w2) && CameraSync.rollsOver(w1, w3))

        // 6. Two clips of one camera overlapping: each on its own track on export. 7. Drift adding up to a frame: a marker.
        var o1 = clip("O1", tc: nil, at: nil, duration: 100), o2 = clip("O2", tc: nil, at: nil, duration: 100)
        o1.start = 0; o2.start = 50; o1.confidence = 0.9; o2.confidence = 0.9; o1.method = .audio; o2.method = .audio
        o2.drift = 0.0005
        let placements = CameraSyncExport.placements([SyncCamera(name: "O", key: "o", clips: [o1, o2])], rate: 25)
        let tracks = Set(placements.compactMap(\.videoTrack))
        let marks = CameraSyncExport.markers(placements)
        check("sync false: overlapping clips of one camera get their own tracks", tracks.count == 2 && Set(placements.compactMap(\.audioTrack)).count == 2,
              "\(placements.map { "\($0.videoTrack ?? -1)/\($0.audioTrack ?? -1)" })")
        check("sync false: drift of a frame or more marked", marks.count == 1, "\(marks.count)")
        // A third clip back on the first track: the second track is still made (tracks counted by track, not by camera).
        var o3 = o1; o3.id = UUID(); o3.path = "/false/O3"; o3.start = 120
        let three = CameraSyncExport.placements([SyncCamera(name: "O", key: "o", clips: [o1, o2, o3])], rate: 25)
        let made = CameraSyncExport.timelineInstruction(name: "T", used: three, label: "", rate: 25, start: nil, rates: [:],
                                                        options: ResolveSendOptions(), rushes: "")
        check("sync false: every track a camera's clips are on is made", made["videoTracks"] as? Int == 2 && made["audioTracks"] as? Int == 2,
              "\(made["videoTracks"] ?? -1)/\(made["audioTracks"] ?? -1) \(three.map { "\($0.videoTrack ?? -1)/\($0.audioTrack ?? -1)" })")
        // A GoPro's chapters, each synced on its own, meeting a frame over: one track, each ending where the next starts.
        var chapters: [SyncClip] = []
        for n in 0..<4 {
            var c = clip("GX0\(n + 1)0042.MP4", tc: nil, at: nil, duration: 707.04)
            c.path = "/false/gopro/GX0\(n + 1)0042.MP4"; c.start = Double(n) * 707.0; c.confidence = 0.9; c.method = .audio
            chapters.append(c)
        }
        let chained = CameraSyncExport.placements([SyncCamera(name: "GoPro", key: "g", clips: chapters)], rate: 25)
        let items = CameraSyncExport.resolveItems(chained, rate: 25)
        let meets = zip(chained, chained.dropFirst()).allSatisfy { $0.record + $0.frames == $1.record }
        check("sync false: a GoPro's chapters stay on one track, end to end", Set(chained.compactMap(\.videoTrack)) == [1] && meets
              && (items.first?["sourceOut"] as? Int ?? 0) == chained[0].frames,
              "\(chained.map { "\($0.videoTrack ?? -1) \($0.record)+\($0.frames)" })")
        let shown = CameraSyncView.rows(SyncCamera(name: "GoPro", key: "g", clips: chapters), places: Dictionary(uniqueKeysWithValues: chapters.map { ($0.id, $0.start!) }))
        check("sync false: a GoPro's chapters drawn on one row", Set(shown.values) == [0], "\(shown.values.sorted())")

        // 8. A proxy in a proxy folder whose timecode two originals share (jam-synced cameras): not paired by timecode.
        func video(_ path: String, tc: Double, width: Int) -> SyncClip {
            var c = SyncClip(path: path); c.hasVideo = true; c.fps = 25; c.duration = 60; c.timecode = tc; c.width = width; c.height = width * 9 / 16; return c
        }
        let pair = CameraSync.proxies([video("/false/A/C0001.MP4", tc: 500, width: 3840), video("/false/B/X0001.MP4", tc: 500, width: 3840),
                                       video("/false/OptimizedMedia/abc.mov", tc: 500, width: 960)])
        check("sync false: a proxy isn't paired by a timecode two clips share", pair.isEmpty, "\(pair.count)")

        // 9. A camera whose clock jumped (offsets 20 min apart): no clock hint.
        var j1 = clip("J1", tc: nil, at: 1000, duration: 60), j2 = clip("J2", tc: nil, at: 5000, duration: 60), j3 = clip("J3", tc: nil, at: 9000, duration: 60)
        j1.start = 0; j2.start = 4000 + 1200
        let hint = CameraSync.clockHint([SyncCamera(name: "J", key: "j", clips: [j1, j2, j3])], 0, 2, shared: false)
        check("sync false: a clock that jumped isn't a hint", hint == nil, "\(hint ?? -1)")

        // 10. A saved clip whose file was replaced since: read again.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-sync-false-\(UUID().uuidString).mov")
        try? Data("one".utf8).write(to: file)
        var saved = SyncClip(path: file.path)
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        saved.fileSize = values?.fileSize.map(Int64.init); saved.fileDate = values?.contentModificationDate
        let before = saved.unchanged
        try? Data("a longer file".utf8).write(to: file)
        check("sync false: a replaced file is read again", before && !saved.unchanged)
        try? FileManager.default.removeItem(at: file)
    }

    /// A camera jammed once, its clock drifting a frame an hour since: the clips its sound can't check still land within half
    /// a frame (its drift read off the checked ones). Checks that scatter (no one clock) don't make a drift.
    static func syncDriftTest() {
        let base = Date(timeIntervalSinceReferenceDate: 817_500_000)
        func clip(_ name: String, tc: Double, at created: Double) -> SyncClip {
            var c = SyncClip(path: "/drift/\(name)")
            c.timecode = tc; c.created = base.addingTimeInterval(created)
            c.hasVideo = true; c.hasAudio = true; c.fps = 25; c.duration = 120
            return c
        }
        func heard(_ c: SyncClip, _ start: Double?) -> SyncClip {
            var c = c
            c.start = start; c.method = start == nil ? nil : .audio; c.confidence = start == nil ? 0 : 0.9
            return c
        }
        // The reference: jam-synced all day (its timecode 1000 s past the sound's time).
        let a = (0..<6).map { k in clip("A\(k)", tc: 40000 + Double(k) * 5000, at: 40000 + Double(k) * 5000) }
        let aHeard = a.map { heard($0, $0.timecode! - 1000) }
        // D: truth at 39000 + k h (the timeline counts in the reference's timecode: 1000 s on); its timecode gains 40 ms (a frame) an hour. Takes 3 and 6 aren't heard.
        let truth = (0..<9).map { 39000 + Double($0) * 3600 }
        let d = truth.enumerated().map { k, t in clip("D\(k)", tc: t + 1000 + 0.04 * Double(k), at: t + 1000) }
        let dHeard = d.indices.map { k in heard(d[k], [3, 6].contains(k) ? nil : truth[k]) }
        let placed = CameraSync.byTimecode([SyncCamera(name: "A", key: "a", clips: a), SyncCamera(name: "D", key: "d", clips: d)],
                                           sound: [SyncCamera(name: "A", key: "a", clips: aHeard), SyncCamera(name: "D", key: "d", clips: dHeard)])
        let errors = placed.map { p in truth.indices.map { k in p[1].clips[k].start.map { abs($0 - truth[k] - 1000) } ?? 99 } } ?? []
        check("sync drift: a drifting camera's unheard takes land within half a frame", errors.count == 9 && errors.allSatisfy { $0 < 0.02 },
              "\(errors.map { String(format: "%.3f", $0) })")
        // S: checks scattered by up to half a second (no one clock): its unheard take isn't placed by its timecode.
        let scatter = [0.0, 0.31, -0.22, 0.47, 0.12, -0.4]
        let s = scatter.indices.map { k in clip("S\(k)", tc: truth[k] + 1000 + scatter[k], at: truth[k] + 1000) } + [clip("S6", tc: truth[6] + 1000, at: truth[6] + 1000)]
        let sHeard = s.indices.map { k in heard(s[k], k == 6 ? nil : truth[k]) }
        let scattered = CameraSync.byTimecode([SyncCamera(name: "A", key: "a", clips: a), SyncCamera(name: "S", key: "s", clips: s)],
                                              sound: [SyncCamera(name: "A", key: "a", clips: aHeard), SyncCamera(name: "S", key: "s", clips: sHeard)])
        check("sync drift: scattered checks aren't a drift", scattered != nil && scattered?[1].clips[6].start == nil,
              "\(scattered?[1].clips.map { $0.start ?? -1 } ?? [])")
    }
}
