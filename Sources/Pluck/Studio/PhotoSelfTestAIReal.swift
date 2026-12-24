import AppKit
import AVFoundation

/// The AI tools on real (small, made by ffmpeg) files, called from aitools: frame times of remade
/// copies, HDR, slow motion with its sound, burned-in subtitles inside the picture, rotated clips.
extension PhotoSelfTest {
    static func aiRealTest(ffmpeg: String, ffprobe: String, folder: URL) async {
        func run(_ tool: String, _ args: [String]) async -> String { await ToolOutput.run(tool, args) }
        func make(_ name: String, _ args: [String]) async -> URL {
            let file = folder.appendingPathComponent(name)
            let log = await run(ffmpeg, ["-y", "-v", "error"] + args + [file.path])
            if !FileManager.default.fileExists(atPath: file.path) { check("ai: made \(name)", false, log) }
            return file
        }
        func video(_ file: URL) async -> (rate: String, average: String, frames: Int) {
            let text = await run(ffprobe, ["-v", "error", "-count_frames", "-select_streams", "v:0", "-show_entries", "stream=r_frame_rate,avg_frame_rate,nb_read_frames",
                                           "-of", "default=nk=1:nw=1", file.path])
            let lines = text.split(separator: "\n").map(String.init)
            return lines.count >= 3 ? (lines[0], lines[1], Int(lines[2]) ?? 0) : ("", "", 0)
        }
        /// How uneven the frames are: the shortest and the longest gap between two frames (seconds).
        func gaps(_ file: URL) async -> (Double, Double) {
            let text = await run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", file.path])
            let times = text.split(whereSeparator: { $0 == "\n" || $0 == "," }).compactMap { Double($0) }.sorted()
            let steps = zip(times.dropFirst(), times).map { $0 - $1 }
            return (steps.min() ?? 0, steps.max() ?? 0)
        }
        /// Average luma and how strong the colour is (0–255 scale) of the first frame.
        func look(_ file: URL) async -> (luma: Double, colour: Double) {
            let text = await run(ffmpeg, ["-v", "error", "-i", file.path, "-frames:v", "1", "-vf", "format=yuv444p,signalstats,metadata=print:file=-", "-f", "null", "-"])
            func value(_ key: String) -> Double { text.components(separatedBy: "signalstats.\(key)=").last.flatMap { Double($0.prefix { "0123456789.".contains($0) }) } ?? -1 }
            return (value("YAVG"), value("SATAVG"))
        }

        // Frame times of a 23.976 clip through the rewriter (New Background, Privacy Blur).
        let clip = await make("film.mov", ["-f", "lavfi", "-i", "testsrc2=s=640x360:r=24000/1001:d=2", "-f", "lavfi", "-i", "sine=f=400:d=1",
                                           "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        let rewritten = folder.appendingPathComponent("rewritten.mov")
        do {
            try await FrameRewriter().run(input: clip, output: rewritten, codec: .hevc, progress: { _ in }) { $0.image }
            let was = await video(clip), now = await video(rewritten), even = await gaps(rewritten)
            check("ai: a remade 23.976 copy has the same frames, evenly timed", now.frames == was.frames && now.rate == "24000/1001" && now.average == "24000/1001"
                  && even.1 - even.0 < 0.0001, "\(was) → \(now), gaps \(even)")
        } catch { check("ai: a remade 23.976 copy has the same frames, evenly timed", false, error.localizedDescription) }

        // HLG: Upscale & Smooth reads it as Rec.709, the way the other picture tools do.
        let hlg = await make("hlg.mov", ["-f", "lavfi", "-i", "testsrc2=s=640x360:r=25:d=0.4", "-vf",
                                         "format=gbrpf32le,setparams=color_primaries=bt709:color_trc=bt709:colorspace=gbr,zscale=t=linear:npl=203,zscale=p=bt2020:t=arib-std-b67:m=bt2020nc:r=tv:npl=203,format=p010le",
                                         "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-b:v", "8M", "-tag:v", "hvc1",
                                         "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc"])
        if #available(macOS 26, *), Enhance.canSmooth {
            do {
                let same = folder.appendingPathComponent("hlg-same.mov"), smooth = folder.appendingPathComponent("hlg-smooth.mov")
                try await FrameRewriter().run(input: hlg, output: same, codec: .hevc, progress: { _ in }) { $0.image }
                try await VideoEnhancer(options: .init(upscale: .off, motion: .smooth)).run(input: hlg, output: smooth, progress: { _ in })
                let a = await look(same), b = await look(smooth)
                check("ai: Smooth Motion converts HDR like the other tools", a.luma > 0 && abs(a.luma - b.luma) < 4 && abs(a.colour - b.colour) < 4, "\(a) against \(b)")
                let slow = folder.appendingPathComponent("slow.mov")
                try await VideoEnhancer(options: .init(upscale: .off, motion: .slow2)).run(input: clip, output: slow, progress: { _ in })
                let was = await video(clip), now = await video(slow), even = await gaps(slow)
                check("ai: slow motion is evenly timed at the clip's rate", now.frames == was.frames * 2 - 1 && now.rate == "24000/1001" && even.1 - even.0 < 0.0001,
                      "\(was) → \(now), gaps \(even)")
            } catch { check("ai: Smooth Motion", false, error.localizedDescription) }
        } else {
            skip("ai: Smooth Motion", "not supported on this Mac")
        }

        // Burned-in subtitles: a long cue stays inside the picture, in every shape and script.
        let long = "Every morning the whole village walks down to the harbour to see the boats come home"
        let chinese = "每天早上整个村庄的人都会走到港口去看渔船回家然后一起吃早饭聊聊天再回去工作直到太阳下山"
        for (name, width, height, text) in [("9:16", 1080, 1920, long), ("1:1", 1080, 1080, long), ("4:5", 1080, 1350, long), ("16:9", 1920, 1080, long),
                                            ("16:9 Chinese", 1920, 1080, chinese)] {
            for emphasis in [CaptionDesign.Emphasis.plain, .box] {
                var design = CaptionDesign()
                design.emphasis = emphasis
                design.size = .large
                let ass = folder.appendingPathComponent("wide.ass"), raw = folder.appendingPathComponent("wide.gray")
                try? Captions.subtitles([Transcript.Cue(start: 0, end: 2, text: text, words: 0..<1)], width: width, height: height, design: design)
                    .write(to: ass, atomically: true, encoding: .utf8)
                _ = await run(ffmpeg, ["-y", "-v", "error", "-f", "lavfi", "-i", "color=black:s=\(width)x\(height):r=25:d=1", "-vf", Captions.filter(ass) + ",format=gray",
                                       "-frames:v", "1", "-f", "rawvideo", raw.path])
                let pixels = (try? [UInt8](Data(contentsOf: raw))) ?? []
                var left = width, right = 0
                if pixels.count >= width * height {
                    for y in 0..<height { for x in 0..<width where pixels[y * width + x] > 60 { left = min(left, x); right = max(right, x) } }
                }
                let edge = width / 25
                check("ai: \(name) subtitles (\(emphasis)) stay in the picture", right > left && left >= edge && right <= width - edge, "\(left)…\(right) of \(width)")
            }
        }

        // A phone clip stored lying down with a rotation: its size is the upright one.
        let flat = await make("flat.mp4", ["-f", "lavfi", "-i", "testsrc2=s=640x360:r=25:d=0.5", "-c:v", "libx264", "-pix_fmt", "yuv420p"])
        let turned = folder.appendingPathComponent("turned.mp4")
        _ = await run(ffmpeg, ["-y", "-v", "error", "-display_rotation", "90", "-i", flat.path, "-c", "copy", turned.path])
        if let size = await AppDelegate.shared?.ai.videoSize(turned), let plain = await AppDelegate.shared?.ai.videoSize(flat) {
            check("ai: a rotated clip's size is upright", size == (360, 640) && plain == (640, 360), "\(size), \(plain)")
        } else {
            check("ai: a rotated clip's size is upright", false, "no size")
        }

        await aiLogicTest(folder: folder)
        await aiMuxTest(ffmpeg: ffmpeg, ffprobe: ffprobe, folder: folder, clip: clip, hlg: hlg)
    }

    /// What needs no video: transcripts of one file, notes that fit the model, problems told once, Stop.
    private static func aiLogicTest(folder: URL) async {
        // Two languages of one file: the corrected Dutch one is still there after English was made, and picking it lasts.
        let path = folder.appendingPathComponent("talk.mov").path
        func transcript(_ language: String, _ text: String, _ created: Date) -> Transcript {
            Transcript(id: UUID().uuidString, title: "talk", filePath: path, language: language, created: created, words: [.init(s: 0, e: 1, t: text)])
        }
        let dutch = transcript("nl", " gecorrigeerd", Date(timeIntervalSinceNow: -100)), english = transcript("en", " fresh", Date(timeIntervalSinceNow: -50))
        TranscriptStore.save(dutch)
        TranscriptStore.save(english)
        func afterRestart() -> String? { TranscriptStore.current().first { $0.filePath == path }?.id }
        check("ai: a second language keeps the first transcript", TranscriptStore.versions(forFile: path).map(\.id) == [english.id, dutch.id]
              && TranscriptStore.find(forFile: path)?.id == english.id && afterRestart() == english.id, "\(TranscriptStore.versions(forFile: path).map(\.language))")
        TranscriptStore.choose(dutch)
        check("ai: the transcript picked by hand wins, also after a restart", TranscriptStore.find(forFile: path)?.id == dutch.id && afterRestart() == dutch.id
              && TranscriptStore.load(dutch.id)?.text == "gecorrigeerd", TranscriptStore.find(forFile: path)?.language ?? "none")
        // A long job finishing on an old copy keeps words corrected meanwhile.
        var old = dutch, corrected = TranscriptStore.load(dutch.id) ?? dutch
        corrected.words[0].t = " opnieuw"
        TranscriptStore.save(corrected)
        TranscriptStore.update(&old) { $0.summary = "s" }
        check("ai: a summary doesn't undo a correction", TranscriptStore.load(dutch.id)?.text == "opnieuw" && TranscriptStore.load(dutch.id)?.summary == "s",
              TranscriptStore.load(dutch.id)?.text ?? "none")

        // Derush: what was skipped or not heard is still to do, what's done isn't done again.
        var clip = DerushSession.Clip(file: folder.appendingPathComponent("talk.mov"))
        let fresh = clip.needs(speech: false, picture: false)
        clip.heard = true
        let speech = clip.needs(speech: true, picture: false), silent = clip.needs(speech: false, picture: false), picture = clip.needs(speech: false, picture: true)
        clip.transcribed = true
        clip.lookedAt = true
        check("ai: derush does only what's missing", fresh && speech && !silent && picture && !clip.needs(speech: true, picture: true))

        // Problems: one as it is, a night's worth in one alert.
        let one = AIStudio.message(for: [("A", "a")]), many = AIStudio.message(for: (1...12).map { ("Title \($0)", "why \($0)") })
        check("ai: problems are told together", AIStudio.message(for: []) == nil && one?.title == "A" && one?.text == "a" && many?.title.contains("12") == true
              && many?.text.contains("Title 1\nwhy 1") == true && many?.text.contains("why 8") == true && many?.text.contains("why 9") == false, "\(many?.title ?? "")")

        // Notes on a three-hour talk are condensed until they fit one request.
        if #available(macOS 26, *) {
            let part = Array(repeating: "word", count: 1000).joined(separator: " "), note = Array(repeating: "note", count: 150).joined(separator: " ")
            var biggest = 0, calls = 0
            let material = try? await OnDeviceWriter.condensed(Array(repeating: part, count: 30)) { text, _, _ in
                biggest = max(biggest, OnDeviceWriter.size(of: text.replacingOccurrences(of: "\n", with: " ")))
                calls += 1
                return note
            }
            let last = OnDeviceWriter.size(of: (material ?? "").replacingOccurrences(of: "\n", with: " "))
            check("ai: a long video's notes fit one request", last > 0 && last <= 1000 && biggest <= 1000, "last \(last) words, biggest \(biggest), \(calls) requests")
            struct Refused: Error {}
            var got: [Int] = []
            try? await OnDeviceWriter.each([1, 2, 3]) { _, part in
                if part == 2 { throw Refused() }
                got.append(part)
            }
            var reported = false
            do { try await OnDeviceWriter.each([1, 2]) { _, _ in throw Refused() } } catch { reported = error is Refused }
            check("ai: one refused part doesn't lose the others", got == [1, 3] && reported, "\(got)")
        }

        // Stop ends the tool that's running.
        let begun = Date()
        let task = Task { await ToolOutput.run("/bin/sleep", ["20"]) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.value
        check("ai: Stop ends a measuring tool", Date().timeIntervalSince(begun) < 5, String(format: "%.1f s", Date().timeIntervalSince(begun)))

        // Subtitle files from Windows, and blank lines with a space in them.
        let srt = "1\r\n00:00:01,000 --> 00:00:02,000\r\nÉén\r\n \r\n2\r\n00:00:03,000 --> 00:00:04,000\r\nTwee\r\n"
        let wide = folder.appendingPathComponent("wide.srt")
        try? (Data([0xFF, 0xFE]) + (srt.data(using: .utf16LittleEndian) ?? Data())).write(to: wide)
        let cues = (try? SubtitleFiles.cues(in: wide)) ?? []
        check("ai: UTF-16 subtitles, blank lines with a space", cues.map(\.text) == ["Één", "Twee"], "\(cues.map(\.text))")

        // The visual index: made by a better describer than today's is kept, by a lesser one redone.
        let seen = folder.appendingPathComponent("seen.txt")
        try? Data("x".utf8).write(to: seen)
        let modified = (try? seen.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
        func current(_ by: String, now: String) -> Bool {
            VisualIndex.isCurrent(.init(path: seen.path, modified: modified, describer: by, shots: []), for: seen, describer: now)
        }
        check("ai: an index is only redone for a better one", current("model", now: "labels") && current("labels", now: "labels") && !current("labels", now: "model"))

        // New Background: a green screen that isn't pure green or even, and frames without a subject.
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        func pixel(_ image: CIImage, _ x: Int, _ y: Int) -> [Int] {
            var value = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &value, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            return value.map(Int.init)
        }
        let area = CGRect(x: 0, y: 0, width: 640, height: 360)
        let green = CIImage(color: CIColor(red: 0.12, green: 0.65, blue: 0.25)).cropped(to: area)
        let uneven = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 360)).composited(over: green)
        var options = Background.Options()
        options.kind = .color
        options.color = "0000FF"
        options.keep = .plain
        if let painted = try? Background.Painter(options: options).paint(uneven) {
            let there = pixel(painted, 500, 180)
            check("ai: a studio green screen is keyed", there[2] > 240 && there[1] < 15, "\(there)")
        } else { check("ai: a studio green screen is keyed", false, "failed") }
        options.keep = .subject
        do {
            let empty = CIImage(color: CIColor(red: 0.3, green: 0.3, blue: 0.3)).cropped(to: area)
            let there = pixel(try Background.Painter(options: options).paint(empty), 320, 180)
            check("ai: no subject shows the new background, not the old", there[2] > 240 && there[0] < 15, "\(there)")
        } catch { skip("ai: no subject shows the new background", error.localizedDescription) }
    }

    /// The ffmpeg commands of the tools, on small files.
    private static func aiMuxTest(ffmpeg: String, ffprobe: String, folder: URL, clip: URL, hlg: URL) async {
        func run(_ tool: String, _ args: [String]) async -> String { await ToolOutput.run(tool, args) }
        func streams(_ file: URL) async -> [String] {
            await run(ffprobe, ["-v", "error", "-show_entries", "stream=codec_type", "-of", "csv=p=0", file.path])
                .split(whereSeparator: { $0 == "\n" || $0 == "," }).map(String.init).filter { $0 != "data" }
        }
        func rate(_ file: URL) async -> String {
            await run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=r_frame_rate", "-of", "csv=p=0", file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func length(_ file: URL, _ stream: String) async -> Double {
            Double(await run(ffprobe, ["-v", "error", "-select_streams", stream, "-show_entries", "stream=duration", "-of", "csv=p=0", file.path])
                .trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: [","])) ?? 0
        }

        // Slow motion (no sound) and a copy whose sound ends early (the clip's is 1 s of 2).
        let slow = folder.appendingPathComponent("slow-saved.mp4"), short = folder.appendingPathComponent("short-sound.mp4")
        let tags = await FrameRewriter.keepingSource(clip, input: 1, ffprobe: ffprobe)
        let slowLog = await run(ffmpeg, FrameRewriter.combining(clip, with: clip, sound: false) + ["-c:a", "copy"] + tags + ["-c:v", "copy", slow.path])
        let slowStreams = await streams(slow)
        check("ai: slow motion is saved, without sound", slowStreams == ["video"], "\(slowStreams) \(slowLog)")
        _ = await run(ffmpeg, FrameRewriter.combining(clip, with: clip) + ["-c:a", "copy"] + tags + ["-c:v", "copy", short.path])
        let picture = await length(short, "v:0"), sound = await length(short, "a:0")
        check("ai: sound that ends early doesn't cut the picture", picture > 1.9 && sound > 0.9 && sound < 1.2, "picture \(picture), sound \(sound)")

        // Shorts keep the video's frame rate, up to 60.
        for (source, expected) in [("25", "25/1"), ("50", "50/1"), ("30000/1001", "30000/1001"), ("120", "60/1")] {
            let input = folder.appendingPathComponent("rate.mp4"), output = folder.appendingPathComponent("short.mp4")
            _ = await run(ffmpeg, ["-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=640x360:r=\(source):d=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", input.path])
            guard let graph = try? Shorts.filterGraph(sourceWidth: 640, sourceHeight: 360, shots: [.init(start: 0, end: 1, framing: .crop(0.5))],
                                                      commandFile: folder.appendingPathComponent("framing.txt"), captions: nil) else { continue }
            let log = await run(ffmpeg, Shorts.arguments(.init(start: 0, end: 1, title: "t"), of: input, graph: graph) + [output.path])
            let made = await rate(output)
            check("ai: a short of \(source) fps video is \(expected)", made == expected, made + (made.isEmpty ? " " + log : ""))
        }

        // HDR becomes SDR in the H.264 copies; SDR isn't touched.
        let plain = await AIStudio.inSDR("[0:v]null[out]", from: clip, ffmpeg: ffmpeg, ffprobe: ffprobe)
        let mapped = await AIStudio.inSDR("[0:v]null[out]", from: hlg, ffmpeg: ffmpeg, ffprobe: ffprobe)
        let sdr = folder.appendingPathComponent("sdr.mp4")
        let sdrLog = await run(ffmpeg, ["-y", "-v", "error", "-i", hlg.path, "-filter_complex", mapped, "-map", "[out]", "-c:v", "libx264", "-pix_fmt", "yuv420p", sdr.path])
        let colour = await run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=color_transfer,color_primaries", "-of", "csv=p=0", sdr.path])
        check("ai: HDR is tone-mapped for H.264, SDR left alone", plain == "[0:v]null[out]" && mapped.contains("tonemap") && colour.contains("bt709") && !colour.contains("arib"),
              "\(colour) \(sdrLog)")

        // Remove Silences with a microphone on each of two tracks: both kept, and speech on the second isn't a pause.
        let two = folder.appendingPathComponent("two.mov"), cut = folder.appendingPathComponent("two-cut.mp4")
        _ = await run(ffmpeg, ["-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=25:d=6", "-f", "lavfi", "-i", "sine=f=300:d=6", "-f", "lavfi", "-i", "sine=f=900:d=6",
                               "-filter_complex", "[1:a]volume=0:enable='gt(t,2)'[a];[2:a]volume=0:enable='lt(t,4)'[b]", "-map", "0:v", "-map", "[a]", "-map", "[b]",
                               "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", two.path])
        let first = await Tighten.silences(in: two, ffmpeg: ffmpeg, minimum: 0.5), both = await Tighten.silences(in: two, ffmpeg: ffmpeg, minimum: 0.5, tracks: [0, 1])
        check("ai: a pause is quiet on every track", first.count == 1 && first[0].upperBound > 5.9 && both.count == 1 && abs(both[0].lowerBound - 2) < 0.1 && abs(both[0].upperBound - 4) < 0.1,
              "\(first) / \(both)")
        let cutLog = await run(ffmpeg, ["-y", "-v", "error", "-i", two.path, "-filter_complex", Tighten.filterGraph(keeps: [0...2, 4...6], video: true, tracks: [0, 1]),
                                        "-map", "[v]"] + (0..<2).flatMap { ["-map", Tighten.label($0)] } + ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", cut.path])
        let kept = await streams(cut)
        let v = await length(cut, "v:0"), a = await length(cut, "a:1")
        // An iPhone's second track (spatial sound, which ffmpeg can't decode): named so in the file, as one of theirs says it.
        var bytes = (try? Data(contentsOf: two)) ?? Data()
        if let track = bytes.range(of: Data("stsd".utf8), options: .backwards)?.upperBound {
            for (was, now) in [("mp4a", "apac"), ("wave", "free")] {
                if let at = bytes.range(of: Data(was.utf8), in: track..<bytes.endIndex) { bytes.replaceSubrange(at, with: Data(now.utf8)) }
            }
        }
        let spatial = folder.appendingPathComponent("spatial.mov"), spoken = folder.appendingPathComponent("spatial-out.mp4")
        try? bytes.write(to: spatial)
        let maps = Converting.soundMaps(spatial, ffprobe: ffprobe)
        let spatialLog = await run(ffmpeg, ["-y", "-v", "error", "-i", spatial.path, "-map", "0:v:0"] + maps + ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", spoken.path])
        let spokenStreams = await streams(spoken)
        check("ai: a sound track ffmpeg can't decode is left out", maps == ["-map", "0:a:0"] && Converting.soundTracks(two, ffprobe: ffprobe) == [0, 1]
              && spokenStreams == ["video", "audio"], "\(maps) \(spokenStreams) \(spatialLog)")
        check("ai: Remove Silences keeps every sound track", kept == ["video", "audio", "audio"] && abs(v - 4) < 0.1 && abs(a - 4) < 0.1, "\(kept) \(v) \(a) \(cutLog)")
    }
}
