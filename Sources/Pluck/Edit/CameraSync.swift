import CryptoKit
import Accelerate
import Foundation
import Vision

/// Sync Cameras: clips from several cameras (and a separate sound recorder) put on one timeline
/// by timecode (embedded, or a timecode slate shown to the camera) checked against the sound,
/// by sound where there's no usable timecode, and cameras without sound (a drone) by the light
/// flashes the synced cameras saw too. Clock times only hint (narrow the search, a rough place).

/// One clip: what it is, and where it sits once synced (timeline time = start + t · (1 + drift)).
struct SyncClip: Identifiable, Hashable, Sendable, Codable {
    enum Method: String, Sendable, Codable { case audio, timecode, timecodeOffset, slate, flashes, light, manual, clock }
    enum Quality { case good, fair, poor, rough, none }
    /// Why a clip with sound wasn't placed: nothing to hear in it, its sound couldn't be read, or it matches nothing here.
    enum Missed: String, Sendable, Codable { case silent, unread, unmatched }

    var id = UUID()
    var path: String
    var duration = 0.0
    /// 0 for sound only.
    var fps = 0.0
    var hasAudio = false
    var hasVideo = false
    /// The first frame's timecode, in real seconds (23.976/29.97/59.94 frames 1001/1000 longer, as sound and slates count).
    var timecode: Double?
    /// Its timecode is drop frame (; or . before the frames).
    var dropFrame = false
    /// Where the sound starts after the picture (stream start times).
    var audioOffset = 0.0
    /// When it was recorded by the camera's clock (or the file's dates: `clockFromFile`).
    var created: Date?
    var clockFromFile = false
    /// Its first frame by the camera's own fine clock (a drone's flight log beside it: to the ms), as that clock reads,
    /// no time zone (seconds since 1970 as if it were UTC). Only ever compared within one camera.
    var clockWall: Double?
    var clockFine: Bool { clockWall != nil }
    /// Seconds the drone had been on at its first frame (a DJI metadata track, "djmd"): every clip of one power-on, whichever
    /// lens, on one clock to the µs; a battery change starts it again (see `sessionClocks`).
    var uptime: Double?
    /// Its fine clock comes from its power-on alone (no flight log in that power-on: where the power-on sits is known to a
    /// second only): it holds only against clips of that power-on (the same value).
    var powerOn: Double?
    /// Placed by its clock (`.clock`): the clip of its camera it was placed from.
    var clockFrom: String?
    /// The time a timecode slate shown to the camera reads at the first frame, once looked for.
    var slate: Double?
    var slateChecked = false
    /// The slate's other reading when the clip alone can't tell 23.976 from 24 (29.97 from 30…), and whether `slate`
    /// counts its frames 1001/1000 longer (nil: a rate without the two, 25 or 50).
    var slateOther: Double?
    var slateNTSC: Bool?
    /// Every timecode read off its picture (to check by eye), and whether it agrees with the slate value.
    var shown: [ShownTimecode] = []
    /// Frames the slate it shows is off from the other cameras' slates where it's synced.
    var slateOff: Int?
    /// Where its clock time alone puts it: shown, never synced.
    var rough: Double?
    var start: Double?
    var drift = 0.0
    var method: Method?
    var confidence = 0.0
    var locked = false
    /// Checked by eye and confirmed (Return in the review): counts as sure, keeps how it was placed. Kept optional so older saves open.
    var confirmedMark: Bool?
    var confirmed: Bool { get { confirmedMark == true } set { confirmedMark = newValue ? true : nil } }
    /// How far its place was moved for its camera's sound delay (see `SyncCamera.soundDelay`): its sound's own place is
    /// `start - soundShift`. Nil: not moved.
    var soundShift: Double?
    /// The picture's size and codec ("prores Proxy", "h264"), to tell a proxy from its original.
    var width = 0
    var height = 0
    var codec = ""
    /// A proxy of this clip that was dropped too: played (and listened to) instead, the original synced and sent.
    var proxy: String?
    /// A proxy whose original isn't here: the only copy of that angle.
    var isProxy = false
    /// In a proxy folder under what was dropped (noted when read; nil: not, or read before this was noted).
    var proxyFolder: Bool?
    /// Not placed by the last sync, and why (shown with the clip).
    var missed: Missed?

    /// Its sound streams' channel counts (ffprobe), and whether its sound was listened to for timecode (LTC), and how to read
    /// its sound without that channel (nil: as it is).
    var audioLayout: [Int]?
    var ltcChecked: Bool?
    var soundMap: [String]?
    /// Its timecode was read off a sound channel (LTC).
    var timecodeFromSound: Bool?
    /// That channel, counted from 1 over all its sound streams (as Resolve counts a clip's channels): left out of the edit.
    var ltcChannel: Int?
    /// The file's size and date when it was read: a saved sync whose file changed since reads it again.
    var fileSize: Int64?
    var fileDate: Date?
    var file: URL { URL(fileURLWithPath: path) }
    /// The file is as it was read (true when that wasn't noted).
    var unchanged: Bool {
        guard fileSize != nil || fileDate != nil else { return true }
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return values?.fileSize.map(Int64.init) == fileSize && values?.contentModificationDate == fileDate
    }
    var name: String { file.lastPathComponent }
    func time(_ local: Double) -> Double? { start.map { $0 + local * (1 + drift) } }
    var end: Double? { time(duration) }
    var quality: Quality {
        guard start != nil else { return rough != nil ? .rough : .none }
        if method == .manual || confirmed || locked { return .good }
        return confidence >= 0.7 ? .good : confidence >= 0.4 ? .fair : .poor
    }
}

/// A timecode read off a clip's picture: at which frame, what it read.
struct ShownTimecode: Hashable, Sendable, Codable {
    var frame: Int
    var text: String
    var agrees: Bool
}

/// One camera (or sound recorder): its clips in order.
struct SyncCamera: Identifiable, Hashable, Sendable, Codable {
    var id = UUID()
    var name: String
    /// What it was grouped by (a serial, a camera letter, a folder).
    var key: String
    var clips: [SyncClip]
    /// How late the sound reached it (seconds; sound travels 343 m a second), measured on the light it and the reference
    /// camera both saw, and how sure (the share of pieces that agree); its clips placed by sound moved by it so the pictures
    /// line up (see `correctSoundDelay`). Nil: not measured surely, nothing moved.
    var soundDelay: Double?
    var soundDelaySure: Double?

    var hasAudio: Bool { clips.contains { $0.hasAudio } }
    var isSoundRecorder: Bool { !clips.isEmpty && clips.allSatisfy { !$0.hasVideo } }
    var audioLength: Double { clips.filter(\.hasAudio).map(\.duration).reduce(0, +) }
}

enum CameraSync {
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "mxf", "mts", "m2ts", "avi", "mkv", "insv", "r3d", "braw", "crm"]
    static let audioExtensions: Set<String> = ["wav", "bwf", "aif", "aiff", "mp3", "m4a", "flac"]

    // MARK: - Finding and grouping

    /// The clips in what was dropped, each with the folder it was dropped in (proxies, thumbnails
    /// and the later files of a split RED take left out).
    static func files(in urls: [URL]) -> [(file: URL, root: URL)] {
        var found: [(URL, URL)] = []
        for url in urls {
            if url.hasDirectoryPath, let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for case let file as URL in walk where wanted(file) { found.append((file, url)) }
            } else if wanted(url) {
                found.append((url, url.deletingLastPathComponent()))
            }
        }
        return found.sorted { $0.0.path.localizedStandardCompare($1.0.path) == .orderedAscending }
    }

    /// A clip to sync: picture or sound, not a RED take's own .wav, not a later file of a split RED take.
    static func wanted(_ url: URL) -> Bool {
        let kind = url.pathExtension.lowercased()
        guard videoExtensions.contains(kind) || audioExtensions.contains(kind) else { return false }
        // A RED camera's own .wav sits in the take's folder: it's the take's sound, not a recorder.
        if audioExtensions.contains(kind), url.deletingLastPathComponent().pathExtension.lowercased() == "rdc" { return false }
        return RawFormats.spanned(url) == nil
    }

    struct Probe: Sendable {
        var clip: SyncClip
        var root: URL
        var serial: String?
        var model: String?
    }

    /// A clip's length, rate, sound, timecode and camera (ffprobe; RED and Blackmagic RAW through the raw decoder).
    static func probe(_ file: URL, root: URL, ffprobe: String) -> Probe? {
        var clip = SyncClip(path: file.path)
        // (Any folder from the dropped one down: Pluck's own proxies keep the footage's folders, a card's are deep.)
        let below = file.deletingLastPathComponent().standardizedFileURL.pathComponents.dropFirst(max(root.standardizedFileURL.pathComponents.count - 1, 0))
        if below.contains(where: proxyFolderName) { clip.proxyFolder = true }
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        clip.fileSize = values?.fileSize.map(Int64.init)
        clip.fileDate = values?.contentModificationDate
        if RawFormats.isRawVideo(file) {
            guard let source = try? openRaw(file) else { return nil }
            defer { source.close() }
            let info = source.info
            clip.fps = info.fps
            clip.width = info.width
            clip.height = info.height
            clip.codec = info.format
            clip.duration = Double(info.frames) / max(info.fps, 1)
            clip.hasVideo = true
            clip.hasAudio = info.audioChannels > 0 || ((try? source.audio()) ?? nil) != nil
            // RED keeps two timecodes: the time of day when the camera was set to show that one (it's what Resolve and its
            // proxies then carry); its other, "edge" code runs on from take to take and says nothing of the gaps between them.
            let timecode = info.meta["user_timecode_preference"] == "1" ? info.absoluteTimecode.flatMap { $0.isEmpty ? nil : $0 } ?? info.timecode : info.timecode
            clip.timecode = timecode.flatMap { seconds(timecode: $0, fps: info.fps) }
            clip.dropFrame = timecode.map(isDropFrame) ?? false
            clip.created = rawDate(info.meta)
            if clip.created == nil { fileClock(&clip) }
            let serial = ["camera_id", "serial_number", "camera_serial_number", "Camera Serial #"].lazy.compactMap { info.meta[$0] }.first { !$0.isEmpty }
            return Probe(clip: clip, root: root, serial: serial, model: info.camera)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-v", "error", "-show_streams", "-show_format", "-of", "json", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let streams = json["streams"] as? [[String: Any]] ?? []
        let format = json["format"] as? [String: Any] ?? [:]
        // (Cover art in a sound file is a "video" stream of one picture.)
        let video = streams.first { $0["codec_type"] as? String == "video" && ($0["disposition"] as? [String: Any])?["attached_pic"] as? Int != 1 }
        let audio = streams.first { $0["codec_type"] as? String == "audio" }
        guard video != nil || audio != nil else { return nil }
        func rate(_ text: Any?) -> Double? {
            guard let parts = (text as? String)?.split(separator: "/").compactMap({ Double($0) }), parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
            return parts[0] / parts[1]
        }
        func number(_ value: Any?) -> Double? { (value as? String).flatMap(Double.init) }
        clip.hasVideo = video != nil
        clip.hasAudio = audio != nil
        clip.audioLayout = streams.filter { $0["codec_type"] as? String == "audio" }.map { $0["channels"] as? Int ?? 1 }
        clip.width = video?["width"] as? Int ?? 0
        clip.height = video?["height"] as? Int ?? 0
        clip.codec = [video?["codec_name"] as? String, video?["profile"] as? String].compactMap { $0 }.joined(separator: " ")
        clip.fps = video.map { rate($0["avg_frame_rate"]) ?? rate($0["r_frame_rate"]) ?? 25 } ?? 0
        clip.duration = number(format["duration"]) ?? number(video?["duration"]) ?? number(audio?["duration"]) ?? 0
        if let video, let audio, let a = number(audio["start_time"]), let v = number(video["start_time"]) { clip.audioOffset = a - v }
        var tags: [String: String] = [:]
        var dji = file.lastPathComponent.uppercased().hasPrefix("DJI_")
        for source in [format["tags"]] + streams.map({ $0["tags"] }) {
            for (key, value) in source as? [String: Any] ?? [:] {
                guard let value = value as? String else { continue }
                if tags[key.lowercased()] == nil { tags[key.lowercased()] = value }
                if ["encoder", "handler_name"].contains(key.lowercased()), value.uppercased().contains("DJI") { dji = true }
            }
        }
        if let text = tags["timecode"], clip.fps > 0 { clip.timecode = seconds(timecode: text, fps: clip.fps); clip.dropFrame = isDropFrame(text) }
        // A sound recorder's (BWF) timecode: samples since midnight.
        if clip.timecode == nil, !clip.hasVideo, let samples = tags["time_reference"].flatMap(Double.init), let rate = number(audio?["sample_rate"]), rate > 0 {
            clip.timecode = samples / rate
        }
        // The camera's own date (with its time zone) first, then the file's.
        for text in [tags["com.apple.quicktime.creationdate"], tags["creation_time"]].compactMap({ $0 }) where clip.created == nil {
            clip.created = ISO8601DateFormatter.withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text) ?? DateFormatter.zoned.date(from: text)
        }
        // A sound recorder's (BWF) own date and time of day, as its clock shows them (ffprobe's `date` and a `creation_time` of the time alone; no zone: taken as this Mac's).
        if clip.created == nil, !clip.hasVideo { clip.created = rawDate(["local_date": tags["date"] ?? "", "local_time": tags["creation_time"] ?? ""]) }
        if clip.created == nil { fileClock(&clip) }
        if dji, !clip.clockFromFile { djiHour(&clip) }
        // A drone's or action camera's own metadata track: DJI's (its serial, how long it had been on), GoPro's (the GPS time).
        let ffmpeg = URL(fileURLWithPath: ffprobe).deletingLastPathComponent().appendingPathComponent("ffmpeg").path
        func track(_ tag: String) -> (data: Data, at: Double)? {
            guard let stream = streams.first(where: { $0["codec_tag_string"] as? String == tag }), let index = stream["index"] as? Int,
                  let data = firstPacket(file, stream: index, ffmpeg: ffmpeg) else { return nil }
            return (data, number(stream["start_time"]) ?? 0)
        }
        let djiTrack = clip.hasVideo ? track("djmd").flatMap { djiMeta($0.data) } : nil
        clip.uptime = djiTrack?.uptime
        if clip.hasVideo { fineClock(&clip, wall: sidecarClock(file) ?? track("gpmd").flatMap { found in goProTime(found.data).map { $0 - found.at } }) }
        let serial = tags.first { $0.key.contains("serial") || $0.key.hasSuffix("camera.identifier") }?.value ?? djiTrack?.serial
        let model = tags["com.apple.quicktime.model"] ?? tags["model"] ?? tags["com.android.model"] ?? djiTrack?.name
        return Probe(clip: clip, root: root, serial: serial?.trimmingCharacters(in: .whitespaces), model: model)
    }

    // MARK: - Proxies

    /// Folders proxies are kept in: Resolve's ProxyMedia and OptimizedMedia, a camera's Proxy or Sub (Sony XAVC),
    /// Pluck's "… – Proxies (H.265)" (named in the app's language: "Proxy’s", "Proxys", "プロキシ"…).
    static func proxyFolderName(_ part: String) -> Bool {
        let name = part.lowercased()
        return ["sub", "optimizedmedia", "optimised media", "optimized media"].contains(name)
            || ["proxy", "proxies", "プロキシ", "프록시", "代理"].contains { name.contains($0) }
    }

    static func inProxyFolder(_ clip: SyncClip) -> Bool {
        // (Else the nearest three folders: a drive or a folder far above named "Proxies" doesn't make everything a proxy.)
        clip.proxyFolder == true || clip.file.deletingLastPathComponent().pathComponents.suffix(3).contains(where: proxyFolderName)
    }

    /// A clip's name without its extension(s) and a proxy's mark: "A001_Proxy.mov", "A001.MXF.mov" (Pluck),
    /// "C0001S03.MP4" (Sony), "…_P.mov" (RED), "…_001.R3D" all give the original's.
    static func baseName(_ clip: SyncClip) -> (name: String, marked: Bool) {
        var name = clip.file.deletingPathExtension().lastPathComponent
        let inner = (name as NSString).pathExtension.lowercased()
        if videoExtensions.contains(inner) { name = (name as NSString).deletingPathExtension }
        if clip.file.pathExtension.lowercased() == "r3d", let mark = name.range(of: "_[0-9]{3}$", options: .regularExpression) { name.removeSubrange(mark) }
        for pattern in ["(?i)[ ._-]?prox(y|ies)$", "_[Pp]$", "(?<=[0-9])S[0-9]{2}$"] {
            if let mark = name.range(of: pattern, options: .regularExpression) { name.removeSubrange(mark); return (name.uppercased(), true) }
        }
        return (name.uppercased(), false)
    }

    /// The low-resolution copy a camera wrote beside a clip (DJI's .LRF): the same sound in a small file, listened to instead.
    static func lowRes(_ file: URL) -> URL? {
        for kind in ["LRF", "lrf"] {
            let url = file.deletingPathExtension().appendingPathExtension(kind)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// How much a clip looks like a proxy: in a proxy folder, a proxy's mark in its name, a proxy codec.
    static func proxyLook(_ clip: SyncClip) -> Int {
        let codec = clip.codec.lowercased()
        return (inProxyFolder(clip) ? 1 : 0) + (baseName(clip).marked ? 1 : 0) + (codec.hasPrefix("prores") && (codec.hasSuffix("proxy") || codec.hasSuffix(" lt")) ? 1 : 0)
    }

    /// Proxies whose original is among the clips (proxy → original): the same name (or, in a proxy folder,
    /// the same timecode) and length within a frame (half a second for one that looks like a proxy: theirs
    /// often run a few frames over or short), and smaller or more proxy-like than the original.
    /// shortcut: Pluck's proxy manifest isn't read; its proxies match by name and folder like any other.
    static func proxies(_ clips: [SyncClip]) -> [UUID: UUID] {
        var pairs: [UUID: UUID] = [:]
        let videos = clips.filter(\.hasVideo)
        let bases = Dictionary(grouping: videos) { baseName($0).name }
        for proxy in videos {
            let look = proxyLook(proxy)
            let frame = 1.5 / max(proxy.fps, 24)
            let base = baseName(proxy).name
            var named = bases[base] ?? []
            // (A RED take's proxy keeps the "_001" of the take's first file.)
            if let mark = base.range(of: "_[0-9]{3}$", options: .regularExpression) {
                named += (bases[String(base[..<mark.lowerBound])] ?? []).filter { $0.file.pathExtension.lowercased() == "r3d" }
            }
            // (Resolve's OptimizedMedia has names of its own: there, the timecode has to match.)
            var timed = inProxyFolder(proxy) && proxy.timecode != nil ? videos.filter { $0.id != proxy.id && ($0.timecode.map { abs($0 - proxy.timecode!) < frame } ?? false) } : []
            // (Jam-synced cameras share timecode: only a timecode no other clip has tells which original it is.)
            if timed.count > 1 { timed = [] }
            // (Two cameras both write C0001.MP4, each with its proxy: the original filed the same way is its own.)
            func near(_ o: SyncClip) -> Int {
                if sameTree(o.file, proxy.file) { return .max }
                return zip(o.file.pathComponents.dropLast().reversed(), proxy.file.pathComponents.dropLast().reversed()).prefix { $0 == $1 }.count
            }
            let original = (named + timed).filter { o in
                guard o.id != proxy.id, abs(o.duration - proxy.duration) < (look > 0 ? max(frame, 0.5) : frame) else { return false }
                if let a = o.timecode, let b = proxy.timecode, abs(a - b) >= frame { return false }
                if !named.contains(where: { $0.id == o.id }) && proxy.width >= o.width { return false }
                // (Same name, no proxy sign: only in the same folder tree. Two cameras both write C0001.MP4.)
                if look == 0 && !sameTree(o.file, proxy.file) { return false }
                // (Lower resolution alone: at most half the pixels, so two cameras started together aren't taken for one.)
                let area = proxy.width * proxy.height, full = o.width * o.height
                let smaller = area > 0 && full > 0 && (area * 2 <= full || (look > 0 && area < full))
                return (smaller || look > proxyLook(o)) && !(o.width > 0 && proxy.width > o.width)
            }.max { (near($0), $0.width * $0.height) < (near($1), $1.width * $1.height) }
            if let original { pairs[proxy.id] = original.id }
        }
        // A chain (a proxy of a proxy) points at the real original.
        for (proxy, original) in pairs { if let further = pairs[original] { pairs[proxy] = further } }
        return pairs
    }

    /// Which clips are set aside as proxies (proxy → original, and all that go): a proxy whose original is among them, and,
    /// with originals there, a new clip that is surely a proxy (in a proxy folder, or two signs of one) though its original
    /// isn't. `reopened`: so is one already here (a save from before proxies were left out; its folder is all that's known).
    /// `unreadable`: the names (as `baseName` gives them) of dropped clips that couldn't be read: their proxies stay, the only copy that plays.
    static func setAside(here: [SyncClip], new: [SyncClip], reopened: Bool = false, unreadable: Set<String> = []) -> (pairs: [UUID: UUID], out: Set<UUID>) {
        let all = here + new
        let pairs = proxies(all)
        let originals = all.contains { $0.hasVideo && pairs[$0.id] == nil && !inProxyFolder($0) && !baseName($0).marked }
        func standsIn(_ clip: SyncClip) -> Bool {
            let name = baseName(clip).name
            // (A RED take's proxy keeps the "_001" of the take's first file.)
            return unreadable.contains(name) || unreadable.contains(name.replacingOccurrences(of: "_[0-9]{3}$", with: "", options: .regularExpression))
        }
        func sure(_ clip: SyncClip, folder: Bool) -> Bool { originals && clip.hasVideo && (folder || proxyLook(clip) >= 2) && !standsIn(clip) }
        let out = new.filter { pairs[$0.id] != nil || sure($0, folder: $0.proxyFolder == true) }
            + here.filter { pairs[$0.id] != nil || reopened && sure($0, folder: inProxyFolder($0)) }
        return (pairs, Set(out.map(\.id)))
    }

    /// One file's folder holds the other (or they share one).
    static func sameTree(_ a: URL, _ b: URL) -> Bool {
        let x = a.deletingLastPathComponent().standardizedFileURL.path + "/", y = b.deletingLastPathComponent().standardizedFileURL.path + "/"
        return x.hasPrefix(y) || y.hasPrefix(x)
    }

    /// The raw decoder (RED, Blackmagic RAW); tests put a stand-in here.
    nonisolated(unsafe) static var openRaw: (URL) throws -> RawSource = { try RawFormats.open($0) }

    /// When a RED or Blackmagic RAW clip began, from its metadata: RED's GMT date and time, else its local ones,
    /// Blackmagic's date recorded (with a time). nil without a time of day (a date alone is no clock).
    /// shortcut: the date formats are RED's documented yyyyMMdd/HHmmss and guesses for Blackmagic; check on real camera files.
    static func rawDate(_ meta: [String: String]) -> Date? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyyMMddHHmmss"
        func date(_ day: String?, _ time: String?, _ zone: TimeZone) -> Date? {
            let digits = ((day ?? "") + (time ?? "")).filter(\.isNumber)
            guard digits.count == 14 else { return nil }
            parser.timeZone = zone
            return parser.date(from: digits)
        }
        return date(meta["gmt_date"], meta["gmt_time"], TimeZone(identifier: "UTC")!)
            ?? date(meta["local_date"], meta["local_time"], .current)
            ?? date(meta["date_recorded"], meta["time_recorded"], .current)
    }

    /// The file's dates as a last resort: its last change (kept when copied), less its length, else when it was made.
    static func fileClock(_ clip: inout SyncClip) {
        guard let values = try? clip.file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey]) else { return }
        clip.created = values.contentModificationDate.map { $0.addingTimeInterval(-clip.duration) } ?? values.creationDate
        clip.clockFromFile = clip.created != nil
    }

    /// A DJI drone's recording date can be whole hours off (local time written as UTC, a zone or summer time mixed up) while
    /// the file's own date is right: moved by the whole quarter hours between them. Only a clean multiple (within 3 s, 14 h at
    /// most): a copy that reset the file's date moves nothing.
    static func djiHour(_ clip: inout SyncClip) {
        guard let created = clip.created, let changed = clip.fileDate else { return }
        let gap = changed.timeIntervalSince(created) - clip.duration, quarters = (gap / 900).rounded()
        guard quarters != 0, abs(quarters) <= 56, abs(gap - quarters * 900) <= 3 else { return }
        clip.created = created.addingTimeInterval(quarters * 900)
    }

    /// The time a DJI flight log beside a clip (same name, .SRT) gives its first frame: "2026-01-10 11:00:04.320" (or ",320"),
    /// as the drone's clock reads (no zone), less where that line's cue starts. nil: no log, or one without milliseconds.
    static func sidecarClock(_ file: URL) -> Double? {
        let found = ["SRT", "srt"].lazy.map { file.deletingPathExtension().appendingPathExtension($0) }.first { FileManager.default.fileExists(atPath: $0.path) }
        guard let found, let handle = try? FileHandle(forReadingFrom: found) else { return nil }
        defer { try? handle.close() }
        // (The first cue is all that's read: a log is a line per frame.)
        guard let head = (try? handle.read(upToCount: 4096)).flatMap({ String(decoding: $0 ?? Data(), as: UTF8.self) }),
              let cue = try? Regex(#"(\d{2}):(\d{2}):(\d{2})[,.](\d{3}) -->"#).firstMatch(in: head),
              let stamp = try? Regex(#"(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})[.,](\d{3})"#).firstMatch(in: head[cue.range.upperBound...]) else { return nil }
        func numbers(_ match: Regex<AnyRegexOutput>.Match) -> [Int] { match.output.dropFirst().compactMap { $0.substring.flatMap { Int($0) } } }
        let at = numbers(cue), d = numbers(stamp)
        guard at.count == 4, d.count == 7 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let day = calendar.date(from: DateComponents(year: d[0], month: d[1], day: d[2], hour: d[3], minute: d[4], second: d[5])) else { return nil }
        return day.timeIntervalSince1970 + Double(d[6]) / 1000 - (Double(at[0] * 3600 + at[1] * 60 + at[2]) + Double(at[3]) / 1000)
    }

    /// A metadata track's first sample, as it is in the file (ffmpeg copies it out).
    static func firstPacket(_ file: URL, stream: Int, ffmpeg: String) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-v", "error", "-i", file.path, "-map", "0:\(stream)", "-c", "copy", "-frames:d", "1", "-f", "data", "-"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data.isEmpty || data.count > 1 << 20 ? nil : data
    }

    /// Protocol-buffer fields as they come: the field's number, its value (varint, fixed 32 or 64 bits), or its bytes
    /// (length-delimited). nil: not a protocol buffer.
    static func protoFields(_ data: Data) -> [(field: Int, value: UInt64, bytes: Data)]? {
        let bytes = [UInt8](data)
        var out: [(Int, UInt64, Data)] = [], i = 0
        func varint() -> UInt64? {
            var value: UInt64 = 0, shift: UInt64 = 0
            while i < bytes.count, shift < 64 {
                let byte = bytes[i]
                i += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        while i < bytes.count {
            guard let key = varint(), key >> 3 > 0, key >> 3 < 1 << 29 else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                out.append((field, value, Data()))
            case 1, 5:
                let size = key & 7 == 1 ? 8 : 4
                guard bytes.count - i >= size else { return nil }
                out.append((field, (0..<size).reduce(UInt64(0)) { $0 | UInt64(bytes[i + $1]) << (8 * UInt64($1)) }, Data()))
                i += size
            case 2:
                guard let size = varint(), UInt64(bytes.count - i) >= size else { return nil }
                out.append((field, 0, Data(bytes[i..<i + Int(size)])))
                i += Int(size)
            default: return nil
            }
        }
        return out
    }

    /// What a DJI metadata track's first sample says: the drone's serial and name, and how long it had been on at the first
    /// frame. By DJI's published layout (the clip's header: field 1 of field 1; its serial 5, µs since power-on 9, name 10),
    /// as found in an Avata 2's files (the µs there match its flight log to a frame over a whole power-on).
    /// shortcut: the layout also has a GPS time (whole seconds, as text), but no drone's published layout uses it and none was
    /// seen in real files: not read. Read it once a drone's files are seen to carry it.
    static func djiMeta(_ data: Data) -> (serial: String?, name: String?, uptime: Double?)? {
        guard let clip = protoFields(data)?.first(where: { $0.field == 1 })?.bytes,
              let header = protoFields(clip)?.first(where: { $0.field == 1 })?.bytes, let fields = protoFields(header) else { return nil }
        func text(_ n: Int) -> String? {
            fields.first { $0.field == n }.map { String(decoding: $0.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let micro = fields.first { $0.field == 9 }?.value
        // (A product's serial is letters and digits; a counter of zero is no clock.)
        let serial = text(5).flatMap { $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? $0 : nil }
        return (serial, text(10), micro.flatMap { $0 > 0 ? Double($0) / 1_000_000 : nil })
    }

    /// The UTC a GoPro's GPS gave in its metadata track's first sample (GPMF: big-endian KLV, a FourCC, a type, a sample size
    /// and a repeat count, 32-bit aligned, type 0 nests): GPSU ("yymmddhhmmss.sss", HERO5–10) with a 2D or 3D fix (GPSF), or
    /// GPS9's days since 2000 and seconds since midnight (HERO11 and later) by its own TYPE and SCAL, with a fix.
    /// shortcut: by GoPro's published format only (no GoPro file was at hand): the time taken as the first sample's start.
    static func goProTime(_ data: Data) -> Double? {
        let bytes = [UInt8](data)
        func int(_ at: Int, _ size: Int, signed: Bool) -> Double {
            let raw = (0..<size).reduce(UInt64(0)) { $0 << 8 | UInt64(bytes[at + $1]) }
            guard signed, raw >> (8 * UInt64(size) - 1) == 1 else { return Double(raw) }
            return size >= 8 ? Double(Int64(bitPattern: raw)) : Double(Int64(bitPattern: raw | ~((1 << (8 * UInt64(size))) - 1)))
        }
        func sizes(_ kind: UInt8) -> Int? { ["b": 1, "B": 1, "c": 1, "s": 2, "S": 2, "l": 4, "L": 4, "f": 4, "j": 8, "J": 8, "d": 8][Character(UnicodeScalar(kind))] }
        var found: Double?
        func walk(_ from: Int, _ to: Int) {
            var i = from, fix: Double?, utc: Double?, type: [UInt8] = [], scale: [Double] = [], nine: (at: Int, count: Int)?
            while i + 8 <= to, found == nil {
                let key = String(decoding: bytes[i..<i + 4], as: UTF8.self), kind = bytes[i + 4], size = Int(bytes[i + 5])
                let length = size * (Int(bytes[i + 6]) << 8 | Int(bytes[i + 7])), body = i + 8
                guard body + length <= to else { return }
                if kind == 0 { walk(body, body + length) }
                switch key {
                case "GPSF" where length >= 4: fix = int(body, min(size, 4), signed: false)
                case "GPSU" where length >= 16:
                    let text = String(decoding: bytes[body..<body + 16], as: UTF8.self)
                    let parser = DateFormatter()
                    parser.locale = Locale(identifier: "en_US_POSIX")
                    parser.timeZone = TimeZone(identifier: "UTC")
                    parser.dateFormat = "yyMMddHHmmss.SSS"
                    utc = parser.date(from: text)?.timeIntervalSince1970
                case "TYPE": type = Array(bytes[body..<body + length]).filter { $0 != 0 }
                case "SCAL" where size > 0 && kind != 0:
                    scale = stride(from: body, to: body + length, by: size).map { int($0, size, signed: kind == UInt8(ascii: "s") || kind == UInt8(ascii: "l")) }
                case "GPS9" where kind == UInt8(ascii: "?"): nine = (body, size)
                default: break
                }
                i = body + (length + 3) / 4 * 4
            }
            if let utc, (fix ?? 0) >= 2 { found = utc; return }
            // GPS9: latitude, longitude, altitude, 2D and 3D speed, days since 2000, seconds since midnight, DOP, fix.
            guard let nine, type.count >= 9 else { return }
            let widths = type.map { sizes($0) ?? 0 }
            guard !widths.contains(0), widths.reduce(0, +) <= nine.count else { return }
            func field(_ n: Int) -> Double {
                let at = nine.at + widths[..<n].reduce(0, +)
                let value = int(at, widths[n], signed: [UInt8(ascii: "b"), UInt8(ascii: "s"), UInt8(ascii: "l"), UInt8(ascii: "j")].contains(type[n]))
                let by = scale.count == type.count ? scale[n] : scale.first ?? 1
                return value / (by == 0 ? 1 : by)
            }
            if field(8) >= 2 { found = 946_684_800 + field(5) * 86400 + field(6) }
        }
        walk(0, bytes.count)
        return found
    }

    /// A drone's fine clock (its flight log, or a GoPro's GPS time) as the clip's date: its zone the whole quarter hours that
    /// bring it within 5 s of the date in the file, else this Mac's.
    static func fineClock(_ clip: inout SyncClip, wall: Double?) {
        guard let wall else { return }
        clip.clockWall = wall
        var zone = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: wall)))
        if let created = clip.created?.timeIntervalSince1970, !clip.clockFromFile {
            let quarters = ((wall - created) / 900).rounded()
            if abs(quarters) <= 56, abs(wall - created - quarters * 900) <= 5 { zone = quarters * 900 }
        }
        clip.created = Date(timeIntervalSince1970: wall - zone)
        clip.clockFromFile = false
    }

    /// "01:02:03:04" (or with ; or . for drop frame) in real seconds: at 23.976/29.97/59.94 the label's frames last
    /// 1001/1000 longer (10:00:00:00 non-drop is 36036 s), as sound, BWF and slates count.
    static func seconds(timecode: String, fps: Double) -> Double? {
        let parts = timecode.split(whereSeparator: { ":;.".contains($0) }).compactMap { Int($0) }
        guard parts.count == 4, fps > 0 else { return nil }
        let base = max(fps.rounded(), 1)
        return shownSeconds(parts, drop: isDropFrame(timecode), rate: base, fractional: abs(fps - base) > 0.01)
    }

    static func isDropFrame(_ timecode: String) -> Bool { DropFrame.isDrop(timecode) }

    /// Clips into cameras: by serial number in the metadata, else the camera letter in RED and
    /// Blackmagic names, else the card's camera, else the card's folder (split by file name
    /// pattern where one folder holds several cameras). Sound-only files make their own group.
    static func group(_ probes: [Probe]) -> [SyncCamera] {
        var cards: [URL: CameraCard] = [:]
        // The camera's folder: the first folder under what was dropped (a card), else the dropped folder itself.
        func folder(_ probe: Probe) -> URL {
            let parts = probe.clip.file.deletingLastPathComponent().standardizedFileURL.pathComponents
            let root = probe.root.standardizedFileURL.pathComponents
            guard parts.count > root.count, Array(parts.prefix(root.count)) == root else { return probe.root }
            return probe.root.appendingPathComponent(parts[root.count], isDirectory: true)
        }
        func prefix(_ name: String) -> String { String(name.prefix { !$0.isNumber && $0 != "_" && $0 != "-" && $0 != "." }).uppercased() }
        let prefixesByFolder = Dictionary(grouping: probes, by: folder).mapValues { Set($0.map { prefix($0.clip.name) }) }
        var order: [String] = []
        var byKey: [String: SyncCamera] = [:]
        for probe in probes {
            let place = folder(probe)
            let kind = probe.clip.file.pathExtension.lowercased()
            var key: String
            var name: String
            if let serial = probe.serial, !serial.isEmpty {
                key = "serial:" + serial
                name = probe.model ?? serial
            } else if ["r3d", "braw"].contains(kind), let letter = probe.clip.name.first, letter.isLetter,
                      probe.clip.name.dropFirst().prefix(3).allSatisfy(\.isNumber) {
                let brand = kind == "r3d" ? "RED" : "Blackmagic"
                key = "letter:\(brand) \(letter.uppercased())"
                name = "\(brand) \(letter.uppercased())"
            } else {
                // (The card's camera only for a folder of one camera's files.)
                let single = (prefixesByFolder[place]?.count ?? 0) <= 1
                let card = single ? cards[place] ?? CameraCard.read(place) : CameraCard(brand: "Camera")
                cards[place] = card
                if let cardKey = card.key {
                    key = "card:" + cardKey
                    name = card.name
                } else {
                    key = "folder:" + place.path
                    name = place.lastPathComponent
                    // "Card B001" → "B001": the card's own name is what tells cameras apart.
                    if let range = name.range(of: "card ", options: [.caseInsensitive, .anchored]), range.upperBound < name.endIndex {
                        name = String(name[range.upperBound...])
                    }
                    if (prefixesByFolder[place]?.count ?? 0) > 1 {
                        let own = prefix(probe.clip.name)
                        key += "/" + own
                        if !own.isEmpty { name += " " + own }
                    }
                }
            }
            if !probe.clip.hasVideo, !key.hasPrefix("serial:") {
                key = "sound:" + place.path
                name = String(localized: "Sound")
            }
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = SyncCamera(name: name, key: key, clips: [])
            }
            byKey[key]?.clips.append(probe.clip)
        }
        var cameras = order.compactMap { byKey[$0] }
        // Two cameras of the same model: "Sony FX3", "Sony FX3 2".
        var seen: [String: Int] = [:]
        for index in cameras.indices {
            let count = (seen[cameras[index].name] ?? 0) + 1
            seen[cameras[index].name] = count
            if count > 1 { cameras[index].name += " \(count)" }
            cameras[index].clips.sort { ($0.timecode ?? 0, $0.created ?? .distantPast, $0.path) < ($1.timecode ?? 0, $1.created ?? .distantPast, $1.path) }
        }
        sessionClocks(&cameras)
        return cameras
    }

    // MARK: - Sync

    struct Options: Sendable {
        var ffmpeg: String
        /// The sound of a clip as a file ffmpeg reads (RED and BRAW: made by the raw decoder).
        var sound: @Sendable (SyncClip) -> URL? = { $0.file }
        /// Where short pieces of a clip's sound are read (the exact match): its sound copy if one was made, else the clip
        /// (a few seconds read off a share are quick; a whole copy for them isn't). Nil: `sound`.
        var piece: (@Sendable (SyncClip) -> URL?)? = nil
        /// Sound already measured, kept between syncs.
        var cache: SyncCache?
        /// Sound before timecode, for a shoot whose timecode can't be trusted.
        var audioFirst = false
        /// Timecode shown on camera (a slate, a timecode app held in frame, burned-in): looked for all through each clip's first and last 10 s.
        var shownTimecode = false
        /// Clips read and matched at once (1: one after the other, the overlap read piece by piece, no proxies: the old way, for checks).
        var width = CameraSync.width
        /// What's happening as it happens, to show it.
        var live: (@Sendable (Live) -> Void)?
        /// For a clip read before its sound streams were noted (a saved sync): their channels.
        var ffprobe: String?
        /// Clips listened to in parts first (long clips on a share: their sound is in many small pieces there, each read
        /// apart): `partLength` seconds every `partEvery`. One that can't be placed from them is listened to in full.
        var inParts: (@Sendable (SyncClip) -> Bool)? = nil
        var partEvery = 300.0, partLength = 60.0
    }

    enum Live: Sendable {
        case listening(UUID), heard(UUID)
        /// A clip's place found (by sound; the rest come at the end).
        case placed(SyncClip)
    }

    /// The camera the others are matched to: a sound recorder if there is one, else the camera with the most sound.
    static func master(_ cameras: [SyncCamera]) -> Int? {
        let withSound = cameras.indices.filter { cameras[$0].hasAudio }
        return withSound.first { cameras[$0].isSoundRecorder } ?? withSound.max { cameras[$0].audioLength < cameras[$1].audioLength }
    }

    /// What the sound of each clip is like, every 10 ms: the onset curve and its six bands.
    private struct Heard {
        var channels: [[Float]]
        /// Listened to in parts (a long clip on a share, first): the stretches heard, in values; nil: all of it.
        var parts: [Range<Int>]? = nil
        /// Listened to on its proxy (or a camera's low-resolution copy), not the clip itself.
        var proxied = false
        var count: Int { channels.first?.count ?? 0 }
    }

    /// The times a clip is listened to in parts: `length` seconds every `every` (a last one too short to match left out).
    static func partWindows(duration: Double, every: Double, length: Double) -> [ClosedRange<Double>] {
        stride(from: 0.0, to: duration, by: every).map { $0...min($0 + length, duration) }.filter { $0.upperBound - $0.lowerBound >= min(length, 35) }
    }

    /// Those times in values (100 a second), less the first few of each (the sound starting there isn't a sound).
    static func partRanges(_ windows: [ClosedRange<Double>], frames: Int, skip: Int) -> [Range<Int>] {
        windows.compactMap { w in
            let at = Int((w.lowerBound / AudioFeatures.step).rounded()), to = min(at + Int(((w.upperBound - w.lowerBound) / AudioFeatures.step).rounded()) - 1, frames)
            return at + skip < to ? (at + skip)..<to : nil
        }
    }

    /// Syncs every clip that isn't locked: timecode (embedded or a slate) checked by sound, then
    /// sound, then light flashes (sound first with `audioFirst`); clock times give what's left a
    /// rough place. `progress` gets a share (0…1) and what's happening.
    /// For the self-tests: every clip listened to in parts (seconds every, seconds long).
    nonisolated(unsafe) static var forceParts: (every: Double, length: Double)?
    /// For the self-tests: clips heard in parts, and those that then had to be heard in full.
    nonisolated(unsafe) static var partsHeard = 0, partsRelistened = 0
    nonisolated(unsafe) static var partsWhy: [String] = []
    /// For the self-tests: how each exact match came out (clip, reference, onsets, waveform). Called from several threads.
    nonisolated(unsafe) static var trace: (@Sendable (String) -> Void)?

    static func sync(_ cameras: [SyncCamera], options: Options, progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async -> [SyncCamera] {
        // The same clips give the same places whatever order they come in (ties, the anchor, which of two clashing clips is
        // flagged all go by order): synced in one fixed order, handed back in the order given.
        let synced = await syncInOrder(canonical(cameras), options: options, progress: progress)
        options.cache?.forgetReads()
        return cameras.map { camera in
            guard var done = synced.first(where: { $0.id == camera.id }) else { return camera }
            let at = Dictionary(done.clips.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            done.clips = camera.clips.map { clip in at[clip.id].map { done.clips[$0] } ?? clip }
            return done
        }
    }

    /// Cameras by what they are (their key, name, first clip), each one's clips by timecode, date and path: nothing random
    /// (no ids) and nothing that depends on the order files were dropped in.
    static func canonical(_ cameras: [SyncCamera]) -> [SyncCamera] {
        func clipOrder(_ a: SyncClip, _ b: SyncClip) -> Bool {
            (a.timecode ?? 0, a.created?.timeIntervalSince1970 ?? 0, a.path, a.duration) < (b.timecode ?? 0, b.created?.timeIntervalSince1970 ?? 0, b.path, b.duration)
        }
        let sorted = cameras.map { camera in var camera = camera; camera.clips.sort(by: clipOrder); return camera }
        return sorted.sorted { ($0.key, $0.name, $0.clips.first?.path ?? "") < ($1.key, $1.name, $1.clips.first?.path ?? "") }
    }

    private static func syncInOrder(_ cameras: [SyncCamera], options: Options, progress: @escaping @Sendable (Double, String) -> Void) async -> [SyncCamera] {
        var options = options
        if let forced = forceParts { options.inParts = { _ in true }; options.partEvery = forced.every; options.partLength = forced.length }
        var cameras = cameras
        sessionClocks(&cameras)
        let all = cameras.indices.flatMap { c in cameras[c].clips.indices.map { (c, $0) } }
        for (c, i) in all where !cameras[c].clips[i].locked {
            cameras[c].clips[i].start = nil
            cameras[c].clips[i].method = nil
            cameras[c].clips[i].confidence = 0
            cameras[c].clips[i].drift = 0
            cameras[c].clips[i].rough = nil
            cameras[c].clips[i].clockFrom = nil
            cameras[c].clips[i].soundShift = nil
        }
        for (c, i) in all { cameras[c].clips[i].slateOff = nil }
        for c in cameras.indices { (cameras[c].soundDelay, cameras[c].soundDelaySure) = (nil, nil) }
        // Held clips moved for their camera's sound delay: on their sound's place while matching (as the others are), put back
        // as they were by `correctSoundDelay`.
        var held: [UUID: Double] = [:]
        for (c, i) in all where cameras[c].clips[i].locked && bySoundPlace(cameras[c].clips[i], audioFirst: options.audioFirst) {
            guard let start = cameras[c].clips[i].start, let shift = cameras[c].clips[i].soundShift else { continue }
            held[cameras[c].clips[i].id] = start
            cameras[c].clips[i].start = start - shift
        }
        // Timecode slates shown to the cameras (read once).
        let unread = all.filter { !cameras[$0.0].clips[$0.1].slateChecked && cameras[$0.0].clips[$0.1].hasVideo }
        if !unread.isEmpty { progress(0, String(localized: "Looking for timecode slates")) }
        let known = cameras
        // (Read while the clips are listened to: the listening doesn't need them, and a frame from each end of every clip
        // takes a while on a share.)
        let slateOptions = options
        async let slateReads = each(unread, width: slateOptions.width) { c, i in
            Task.isCancelled ? nil : await slate(known[c].clips[i], ffmpeg: slateOptions.ffmpeg, thorough: slateOptions.shownTimecode)
        }
        // Timecode recorded as sound (a Tentacle into a camera's audio input): read once per clip.
        let ltcWaiting = all.filter { cameras[$0.0].clips[$0.1].hasAudio && cameras[$0.0].clips[$0.1].ltcChecked != true && !RawFormats.isRawVideo(cameras[$0.0].clips[$0.1].file) }
        if !ltcWaiting.isEmpty { progress(0, String(localized: "Looking for timecode on sound tracks")) }
        let ltcKnown = cameras
        let ltcFound = await each(ltcWaiting, width: options.width) { c, i -> (layout: [Int], found: LTC.Found?) in
            let clip = ltcKnown[c].clips[i]
            guard !Task.isCancelled else { return ([], nil) }
            let layout = clip.audioLayout ?? options.ffprobe.map { LTC.layout(clip.file, ffprobe: $0) } ?? []
            return (layout, await LTC.find(in: clip.file, layout: layout, fps: clip.fps, audioOffset: clip.audioOffset, ffmpeg: options.ffmpeg, duration: clip.duration))
        }
        if Task.isCancelled { return cameras }
        for ((c, i), result) in zip(ltcWaiting, ltcFound) {
            cameras[c].clips[i].ltcChecked = true
            if cameras[c].clips[i].audioLayout == nil, !result.layout.isEmpty { cameras[c].clips[i].audioLayout = result.layout }
            guard let found = result.found else { continue }
            Self.useLTC(found, on: &cameras[c].clips[i])
        }
        var sound = await bySound(cameras, options: options, last: options.audioFirst, progress: progress)
        let slates = await slateReads
        if Task.isCancelled { return sound }
        for ((c, i), found) in zip(unread, slates) {
            cameras[c].clips[i].slate = found?.value
            cameras[c].clips[i].slateOther = found?.other
            cameras[c].clips[i].slateNTSC = found?.ntsc
            cameras[c].clips[i].shown = found?.shown ?? []
            cameras[c].clips[i].slateChecked = true
            (sound[c].clips[i].slate, sound[c].clips[i].slateOther, sound[c].clips[i].slateNTSC) = (found?.value, found?.other, found?.ntsc)
            sound[c].clips[i].shown = found?.shown ?? []
            sound[c].clips[i].slateChecked = true
        }
        let heard = sound
        resolveSlates(&cameras, sound: heard)
        resolveSlates(&sound, sound: heard)
        if !options.audioFirst, let placed = byTimecode(cameras, sound: sound) {
            cameras = placed
        } else {
            // Sound first: timecode where a camera's timecode agrees with its synced clips.
            cameras = sound
            progress(0.8, String(localized: "Checking timecode"))
            placeByTimecode(&cameras)
        }
        // Clips whose sound overlaps nothing the first round placed (a set only timecode cameras also filmed), or that it placed
        // too unsure to keep (a wrong match then): matched again, against everything placed now (the sound is kept from the
        // first round).
        func open(_ c: Int, _ i: Int) -> Bool {
            let clip = cameras[c].clips[i]
            return !clip.locked && clip.method != .manual && (clip.start == nil || clip.confidence < unsure)
        }
        if !options.audioFirst, all.contains(where: { open($0.0, $0.1) && cameras[$0.0].clips[$0.1].hasAudio }),
           all.contains(where: { cameras[$0.0].clips[$0.1].start != nil && !open($0.0, $0.1) }) {
            progress(0.8, String(localized: "Matching what's left"))
            var known = cameras
            for (c, i) in all where open(c, i) { known[c].clips[i].start = nil }
            let again = await bySound(known, options: options, last: true, only: Set(all.filter { open($0.0, $0.1) }.map { cameras[$0.0].clips[$0.1].id }), progress: progress)
            if Task.isCancelled { return cameras }
            for (c, i) in all where open(c, i) && again[c].clips[i].start != nil && again[c].clips[i].confidence > cameras[c].clips[i].confidence {
                cameras[c].clips[i] = again[c].clips[i]
            }
        }
        placeByOwnTimecode(&cameras)
        await correctSoundDelay(&cameras, options: options, held: held)
        if Task.isCancelled { return cameras }
        // Cameras without sound (or whose sound didn't match): light flashes.
        if all.contains(where: { cameras[$0.0].clips[$0.1].start == nil && cameras[$0.0].clips[$0.1].hasVideo }) {
            progress(0.85, String(localized: "Looking for flashes"))
            // (A clip whose sound was heard and matches nothing: its sound says it isn't here. Flashes place it to check at most.)
            let unmatched = Set(all.filter { heard[$0.0].clips[$0.1].hasAudio && heard[$0.0].clips[$0.1].missed == nil }.map { cameras[$0.0].clips[$0.1].id })
            await placeByFlashes(&cameras, options: options, unmatched: unmatched)
        }
        joinRollovers(&cameras)
        checkOverlaps(&cameras)
        // Never forced: a place too unsure to use (under 0.4) is left out; the clip is shown not synced, at its clock's rough
        // place, to be placed by hand.
        for (c, i) in all where !cameras[c].clips[i].locked && cameras[c].clips[i].method != .manual && cameras[c].clips[i].start != nil
            && cameras[c].clips[i].confidence < unsure {
            cameras[c].clips[i].start = nil
            cameras[c].clips[i].method = nil
            cameras[c].clips[i].confidence = 0
            cameras[c].clips[i].drift = 0
        }
        placeByClock(&cameras)
        for (c, i) in all where cameras[c].clips[i].start == nil { cameras[c].clips[i].rough = clockHint(cameras, c, i, shared: true) }
        for (c, i) in all {
            let clip = cameras[c].clips[i]
            cameras[c].clips[i].missed = clip.start != nil || !clip.hasAudio ? nil : heard[c].clips[i].missed ?? .unmatched
        }
        checkSlates(&cameras)
        progress(1, "")
        return cameras
    }

    /// Every clip with sound placed by its sound alone (the master's frame, or the locked clips').
    /// `last`: the last round of matching (what's left): clips heard in parts that still aren't placed are heard in full.
    /// `only`: the clips whose result is used (the rest are only matched against): the last check below is left out for the others.
    private static func bySound(_ cameras: [SyncCamera], options: Options, last: Bool = false, only: Set<UUID>? = nil, progress: @escaping @Sendable (Double, String) -> Void) async -> [SyncCamera] {
        var cameras = cameras
        let all = cameras.indices.flatMap { c in cameras[c].clips.indices.map { (c, $0) } }
        // Matching by sound works in each clip's sound time (its sound can start a moment after its picture).
        func shift(_ sign: Double) {
            for (c, i) in all where cameras[c].clips[i].start != nil {
                cameras[c].clips[i].start! += sign * cameras[c].clips[i].audioOffset * (1 + cameras[c].clips[i].drift)
            }
        }
        shift(1)
        // 1. Listen to every clip (several at once; a clip's proxy where there is one: smaller, quicker over a network).
        let sounding = all.filter { cameras[$0.0].clips[$0.1].hasAudio }.map { cameras[$0.0].clips[$0.1] }
        let listened = Counter()
        // The first values jump just for the sound starting (nothing before it): left out, or every clip's start "matches".
        let skip = Int(AudioFeatures.latency / AudioFeatures.step) + 3
        let why = Reasons()
        /// `original`: the clip itself, not its proxy (a proxy that didn't place it: its sound may not be the clip's).
        @Sendable func listen(_ clip: SyncClip, partly: Bool, original: Bool = false) async -> Heard? {
            if Task.isCancelled { return nil }
            // (Kept per file read: a proxy's rough listen isn't reused for its original.)
            // (Not with a timecode channel: its proxy's channels may be laid out otherwise; it's kept apart in the cache.)
            let proxy = options.width > 1 && clip.soundMap == nil && !original ? (clip.proxy.map { URL(fileURLWithPath: $0) } ?? Self.lowRes(clip.file)) : nil
            let map = Self.soundMap(clip)
            // (In parts only without a proxy: a proxy's sound is quick to read whole.)
            let partly = partly && proxy == nil
            let windows = partly ? partWindows(duration: clip.duration, every: options.partEvery, length: options.partLength) : []
            let frames = Int(clip.duration / AudioFeatures.step) + 1
            let parts = partly ? partRanges(windows, frames: frames, skip: skip) : nil
            // (Every track mixed is another listen than the first track alone, as it was read before: kept apart too.)
            let key = (clip.soundMap != nil ? clip.path + "|without timecode" : map != nil ? clip.path + "|all tracks" : clip.path)
                + (partly ? "|parts \(Int(options.partEvery)) \(Int(options.partLength))" : "")
            let proxyKey = proxy.map { $0.path + "|all tracks" }
            if let proxyKey, let known = options.cache?.heard(proxyKey) { return Heard(channels: known, proxied: true) }
            if let known = options.cache?.heard(key) { return Heard(channels: known, parts: parts) }
            options.live?(.listening(clip.id))
            defer { options.live?(.heard(clip.id)) }
            let number = listened.next()
            progress(Double(number) / Double(max(sounding.count, 1)) * 0.4, String(localized: "Listening to \(clip.name)"))
            if partly, let parts {
                // Each part read on its own (from a copy of only those parts' sound, on a share), measured, and laid at its
                // place in curves the clip's length; nothing between them.
                let skipSound = max(0, clip.audioOffset)
                let source = options.cache?.partCopy(clip.file, parts: windows.map { ($0.lowerBound + skipSound - 2)...($0.upperBound + skipSound + 2) }) ?? clip.file
                var channels: [[Float]]?
                for (window, range) in zip(windows, parts) {
                    guard !Task.isCancelled, let samples = try? await AudioFeatures.samples(of: source, ffmpeg: options.ffmpeg, from: window.lowerBound + skipSound,
                                                                                        duration: window.upperBound - window.lowerBound, map: map) else { continue }
                    let features = AudioFeatures(samples: samples)
                    let curves = [features.onset] + features.bands
                    if channels == nil { channels = Array(repeating: [Float](repeating: 0, count: frames), count: curves.count) }
                    let at = Int((window.lowerBound / AudioFeatures.step).rounded())
                    for c in curves.indices { for k in range where k - at < curves[c].count { channels![c][k] = curves[c][k - at] } }
                }
                guard let channels else { why.note(clip.id, .unread); return nil }
                options.cache?.keep(key, channels)
                return Heard(channels: channels, parts: parts)
            }
            // (The proxy only for this rough listen: the exact match reads the original.)
            var samples: [Float]?, read = key
            if let proxy, let proxyKey {
                // (Every sound track of it: Resolve's proxy of a RED clip has one per input, the first two often silent.)
                let file = options.cache?.local(proxy) ?? proxy
                samples = try? await AudioFeatures.samples(of: file, ffmpeg: options.ffmpeg, map: AudioFeatures.everyTrack(of: file, ffmpeg: options.ffmpeg))
                // (A proxy made without sound, or unreadable: the clip itself.)
                if let heard = samples, AudioFeatures.silent(heard) { samples = nil }
                if samples != nil { read = proxyKey }
            }
            if samples == nil, let file = options.sound(clip) { samples = try? await AudioFeatures.samples(of: file, ffmpeg: options.ffmpeg, map: map) }
            guard let samples else { why.note(clip.id, .unread); return nil }
            guard !AudioFeatures.silent(samples) else { why.note(clip.id, .silent); return nil }
            let features = AudioFeatures(samples: samples)
            let channels = ([features.onset] + features.bands).map { curve in curve.enumerated().map { $0.offset < skip ? 0 : $0.element } }
            options.cache?.keep(read, channels)
            return Heard(channels: channels, proxied: read == proxyKey)
        }
        func wantsParts(_ clip: SyncClip) -> Bool {
            options.width > 1 && (options.inParts?(clip) ?? false) && clip.duration >= options.partEvery * 2
        }
        let heardList = await each(sounding, width: options.width) { clip -> (UUID, Heard)? in
            await listen(clip, partly: wantsParts(clip)).map { (clip.id, $0) }
        }
        var heard = Dictionary(heardList.compactMap { $0 }, uniquingKeysWith: { a, _ in a })
        for (c, i) in all { cameras[c].clips[i].missed = why.found(cameras[c].clips[i].id) }
        partsHeard += heard.values.filter { $0.parts != nil }.count
        if Task.isCancelled { return cameras }
        // 2. By sound: the master's longest clip first, then whatever matches what's placed, round by round.
        let master = Self.master(cameras)
        let masterClips = master.map { Set(cameras[$0].clips.map(\.id)) } ?? []
        /// How many of the other cameras' clips were recorded while a clip of the master was, by their clocks (within 10
        /// minutes), then its length: the longest file isn't the one to start from when it's a soundcheck hours before.
        func during(_ clip: SyncClip) -> (Int, Double) {
            guard let from = clip.created?.timeIntervalSince1970 else { return (0, clip.duration) }
            let others = all.filter { !masterClips.contains(cameras[$0.0].clips[$0.1].id) }.map { cameras[$0.0].clips[$0.1] }
            return (others.filter { o in o.created.map { $0.timeIntervalSince1970 + o.duration > from - 600 && $0.timeIntervalSince1970 < from + clip.duration + 600 } ?? false }.count, clip.duration)
        }
        /// The clip this round of syncing started from (nothing was placed yet).
        var anchored: (c: Int, i: Int)?
        if !all.contains(where: { cameras[$0.0].clips[$0.1].start != nil }), let master,
           let anchor = cameras[master].clips.indices.filter({ heard[cameras[master].clips[$0].id] != nil })
            .max(by: { during(cameras[master].clips[$0]) < during(cameras[master].clips[$1]) }) {
            cameras[master].clips[anchor].start = 0
            cameras[master].clips[anchor].method = .audio
            cameras[master].clips[anchor].confidence = 1
            anchored = (master, anchor)
            options.live?(.placed(cameras[master].clips[anchor]))
        }
        /// The clip at a coarse place, then exact against the placed clip it shares most with
        /// (another camera's; surer ones and the master's first, as a reference's drift carries over).
        @Sendable func refined(_ known: [SyncCamera], _ others: [SyncClip], _ c: Int, _ clip: SyncClip, _ match: Match, quick: Bool) async -> (SyncClip, Fine?) {
            var clip = clip
            clip.start = match.start
            clip.drift = match.drift
            clip.confidence = match.confidence
            clip.method = .audio
            func worth(_ o: SyncClip) -> Double { overlap(o, clip) * o.confidence * (masterClips.contains(o.id) ? 2 : 1) * (o.drift == 0 ? 1.5 : 1) }
            // (Never its own camera's: a camera doesn't record two clips at once.)
            let candidates = others.filter { o in o.id != clip.id && !known[c].clips.contains { $0.id == o.id } }
            var references = candidates.filter { overlap($0, clip) > 10 }.sorted { worth($0) > worth($1) }
            if references.isEmpty { references = candidates.filter { overlap($0, clip) > 1 }.sorted { overlap($0, clip) > overlap($1, clip) }.prefix(1).map { $0 } }
            // (The next two when the first gives nothing: a reference can be silent, or drowned out, just there.)
            var confirmed: (reference: SyncClip, fine: Fine)?
            for reference in references.prefix(quick ? 1 : 3) {
                if let fine = await fine(clip, reference: reference, around: match.at, options: options, windows: quick ? 3 : 24) { confirmed = (reference, fine); break }
            }
            guard let (reference, fine) = confirmed else {
                // Not confirmed on the waveforms: never sure.
                clip.confidence = min(clip.confidence, 0.6)
                return (clip, nil)
            }
            trace?(String(format: "%@ vs %@%@: onsets %.2f rival %.2f, waveform %.2f hits %.2f of %d points, ref %.2f", clip.name, reference.name, quick ? " (quick)" : "",
                          match.confidence, match.rival, fine.confidence, fine.hits, fine.points, reference.confidence))
            clip.start = fine.start
            clip.drift = fine.drift
            // The waveforms confirm a place, they don't make an unclear one unique: no surer than the onsets were clear
            // (+0.3), nor than what it was matched against.
            clip.confidence = min(1, (clip.confidence + fine.confidence) / 2 + 0.2, match.confidence + 0.3)
            // Fewer than half the pieces tried matched: the two share some sound, not a recording of one moment. To check.
            if fine.hits < 0.5 { clip.confidence = min(clip.confidence, 0.65) }
            if reference.confidence < 0.7, !reference.locked { clip.confidence = min(clip.confidence, 0.65) }
            return (clip, fine)
        }
        /// A waiting clip's place against what's placed (nil: none found, or none it can tell from another).
        @Sendable func place(_ known: [SyncCamera], _ others: [SyncClip], _ composite: Composite, _ heard: Heard, _ c: Int, _ i: Int) async -> SyncClip? {
            let clip = known[c].clips[i]
            // Where the camera's clock puts it (its clock offset known from its placed clips) narrows the search.
            let hint = clip.clockFromFile ? nil : clockHint(known, c, i, shared: false)
            var matches = narrowed(coarse(heard.channels, composite, parts: heard.parts), hint: hint)
            // A long clip that shares only a little with what's placed (one short take inside an hour of it): its pieces can
            // all fall beside that stretch (and one beside it fit a little). Then what's placed is looked for in it instead.
            if (matches.first?.confidence ?? 0) < 0.5 {
                let flipped = reversedCoarse(heard.channels, parts: heard.parts, composite)
                if (flipped.first?.confidence ?? 0) > (matches.first?.confidence ?? 0) { matches = narrowed(flipped, hint: hint) }
            }
            guard let first = matches.first else { return nil }
            /// Not clear from the onsets (a steady beat repeats, a song played twice): every likely place checked on the
            /// waveform itself; placed only when the best is clearly better than the next (one bar off can match too).
            func everyPlace() async -> SyncClip? {
                var tried: [(clip: SyncClip, fine: Double, at: Double)] = []
                for match in matches {
                    let (found, fine) = await refined(known, others, c, clip, match, quick: true)
                    if let fine, fine.confidence >= 0.5 { tried.append((found, fine.confidence, match.at)) }
                }
                // (None on a quick look at three pieces: the best place once more, all along the clip.)
                if tried.isEmpty {
                    let (found, fine) = await refined(known, others, c, clip, first, quick: false)
                    if let fine, fine.confidence >= 0.5 { tried.append((found, fine.confidence, first.at)) }
                }
                guard let best = tried.max(by: { $0.fine < $1.fine }) else { return nil }
                let next = tried.filter { abs($0.clip.start! - best.clip.start!) > 0.3 }.map(\.fine).max() ?? 0
                // Repeats it can't tell apart (one bar off sounds the same): not placed, not guessed.
                guard next < best.fine * 0.6 else { return nil }
                var (placed, fine) = await refined(known, others, c, clip, Match(start: best.clip.start!, confidence: 0.5, at: best.at, drift: best.clip.drift), quick: false)
                placed.confidence = max(placed.confidence, 0.5)
                // (The onsets couldn't tell: sure only when the waveform does all along the clip, six pieces or more and half
                // of those tried; else to check.)
                if !(fine.map { $0.points >= 6 && $0.hits >= 0.5 } ?? false) { placed.confidence = min(placed.confidence, 0.65) }
                return placed
            }
            var result: SyncClip?
            if first.confidence >= 0.35 {
                let (found, fine) = await refined(known, others, c, clip, first, quick: false)
                result = found
                // The onsets fit another place nearly as well (over 0.6 of the best): that place on the waveform too. As
                // sharp a match there: repeats it can't tell apart, not placed, not guessed.
                if first.rival > 0.6, let fine, let start = found.start {
                    for other in matches.dropFirst().filter({ $0.score >= first.score * 0.6 && abs($0.start - first.start) > 0.3 }).prefix(2) {
                        let (there, rival) = await refined(known, others, c, clip, other, quick: true)
                        if let rival, let at = there.start, abs(at - start) > 0.3, rival.confidence >= fine.confidence * 0.6, rival.strength >= fine.strength * 0.6 { return nil }
                    }
                }
                // Onsets a little clearer than the unclear ones (under 0.5) hold a place the waveform confirms all along under
                // sure, where unclear ones would have had every place checked and could be: then the same check, the same rule.
                if first.confidence < 0.5, found.confidence < 0.7, let fine, fine.points >= 6, fine.hits >= 0.5, let start = found.start,
                   let other = await everyPlace(), let at = other.start, abs(at - start) < 0.005, other.confidence > found.confidence {
                    result = other
                }
            } else {
                result = await everyPlace()
            }
            // Far from where its own camera's clock puts it (its other clips placed): to check, not sure. (A cap, not a
            // no: a clock can jump after a battery change. A camera dating a take at its end: the take's length more.)
            if var placed = result, let hint, let start = placed.start, abs(start - hint) > 600 + clip.duration {
                placed.confidence = min(placed.confidence, 0.4)
                result = placed
            }
            return result
        }
        /// Clips placed over another clip of their own camera, with that clip: one of each pair is wrong (see `settle`).
        var conflicts: [(c: Int, new: Int, old: Int)] = []
        /// Round by round, each waiting clip against what was placed before the round (`only`: against those clips alone),
        /// until a round places nothing. How many it placed.
        func rounds(against only: Set<UUID>? = nil, limit: Int = 8) async -> Int {
            var total = 0
            for round in 0..<limit {
                if Task.isCancelled { return total }
                let placed = all.filter { cameras[$0.0].clips[$0.1].start != nil && heard[cameras[$0.0].clips[$0.1].id] != nil && (only?.contains(cameras[$0.0].clips[$0.1].id) ?? true) }
                let waiting = all.filter { cameras[$0.0].clips[$0.1].start == nil && heard[cameras[$0.0].clips[$0.1].id] != nil }
                guard !placed.isEmpty, !waiting.isEmpty else { break }
                let composite = Composite(placed.map { (cameras[$0.0].clips[$0.1], heard[cameras[$0.0].clips[$0.1].id]!.channels, heard[cameras[$0.0].clips[$0.1].id]!.parts) })
                let others = placed.map { cameras[$0.0].clips[$0.1] }
                let known = cameras, listened = heard
                // Each waiting clip against what was placed before this round (several at once).
                let matched = Counter()
                let results = await each(waiting, width: options.width) { (c, i) -> SyncClip? in
                    if Task.isCancelled { return nil }
                    let clip = known[c].clips[i]
                    progress(0.4 + 0.35 * Double(matched.next()) / Double(waiting.count) / Double(round + 1), String(localized: "Matching \(clip.name)"))
                    return await place(known, others, composite, listened[clip.id]!, c, i)
                }
                var found = 0
                for ((c, i), result) in zip(waiting, results) {
                    guard var result else { continue }
                    // A camera can't record two clips at once: overlapping one of its own placed clips, it's to check.
                    if let a = result.start, let b = result.end,
                       let old = cameras[c].clips.firstIndex(where: { o in o.id != result.id && o.start != nil && min(b, o.end!) - max(a, o.start!) > 1
                           // (Not two clips of a folder that their own dates say were filmed at once: two cameras' in one folder.)
                           && !(cameras[c].key.hasPrefix("folder:") && clash(o, result)) }) {
                        result.confidence = min(result.confidence, 0.3)
                        conflicts.append((c, i, old))
                    }
                    cameras[c].clips[i] = result
                    found += 1
                    // (Shown in picture time.)
                    var shown = result
                    shown.start! -= result.audioOffset * (1 + result.drift)
                    options.live?(.placed(shown))
                }
                total += found
                guard found > 0 else { break }
            }
            return total
        }
        func unplace(_ c: Int, _ i: Int) {
            cameras[c].clips[i].start = nil
            cameras[c].clips[i].method = nil
            cameras[c].clips[i].confidence = 0
            cameras[c].clips[i].drift = 0
        }
        /// Two clips of one camera at the same time: the same sound was there twice (a soundcheck of the same tracks, a track
        /// played again) and one of the two matched the wrong one. The first placed isn't right for being first: when the
        /// other cameras' sound fits the later one clearly better, the first makes way and both are matched again.
        /// Whether anything changed.
        func settle() -> Bool {
            var changed = false
            for (c, new, old) in conflicts {
                let a = cameras[c].clips[new], b = cameras[c].clips[old]
                guard a.start != nil, b.start != nil, a.confidence <= 0.3, !a.locked, !b.locked, b.method == .audio, overlap(a, b) > 1 else { continue }
                let rest = all.filter { $0.0 != c && cameras[$0.0].clips[$0.1].start != nil && heard[cameras[$0.0].clips[$0.1].id] != nil }
                guard !rest.isEmpty else { continue }
                let composite = Composite(rest.map { (cameras[$0.0].clips[$0.1], heard[cameras[$0.0].clips[$0.1].id]!.channels, heard[cameras[$0.0].clips[$0.1].id]!.parts) })
                /// How well a clip fits the other cameras' sound where it is (only where they're heard).
                func fit(_ clip: SyncClip) -> Double {
                    guard let curves = heard[clip.id]?.channels, let start = clip.start else { return 0 }
                    let lag = Int(((start - composite.origin) / AudioFeatures.step).rounded())
                    var dot = 0.0, ea = 0.0, eb = 0.0, shared = 0
                    for k in 0..<(curves.first?.count ?? 0) where composite.covered.indices.contains(lag + k) && composite.covered[lag + k] {
                        shared += 1
                        for channel in 0..<min(curves.count, composite.channels.count) {
                            let x = Double(composite.channels[channel][lag + k]), y = Double(curves[channel][k])
                            dot += x * y; ea += x * x; eb += y * y
                        }
                    }
                    return shared >= 300 && ea > 0 && eb > 0 ? dot / sqrt(ea * eb) : 0
                }
                let later = fit(a), first = fit(b)
                guard later > 0.1, later > first * 1.25 else { continue }
                unplace(c, new)
                unplace(c, old)
                if anchored.map({ $0 == (c, old) }) ?? false { anchored = nil }
                changed = true
            }
            conflicts = []
            return changed
        }
        for pass in 0..<2 {
            _ = await rounds()
            for _ in 0..<2 where settle() { _ = await rounds() }
            // Clips heard in parts that couldn't be placed from them, or not surely: listened to in full, and matched again
            // (so listening in parts is only ever quicker, never a sync missed).
            guard pass == 0, last else { break }
            // (So is one heard on its proxy: a proxy's sound isn't always its clip's.)
            let partly = all.filter { c, i in
                let clip = cameras[c].clips[i]
                return (heard[clip.id]?.parts != nil || heard[clip.id]?.proxied == true) && !clip.locked && clip.method != .manual && (clip.start == nil || clip.confidence < unsure)
            }
            guard !partly.isEmpty, !Task.isCancelled else { break }
            partsRelistened += partly.filter { heard[cameras[$0.0].clips[$0.1].id]?.parts != nil }.count
            partsWhy += partly.filter { heard[cameras[$0.0].clips[$0.1].id]?.parts != nil }.map { c, i in
                let clip = cameras[c].clips[i]
                return "\(clip.name) \(Int(clip.duration)) s: " + (clip.start == nil ? "not placed" : String(format: "%.2f %@", clip.confidence, clip.method?.rawValue ?? ""))
            }
            let whole = await each(partly.map { cameras[$0.0].clips[$0.1] }, width: options.width) { clip in await listen(clip, partly: false, original: true) }
            for ((c, i), full) in zip(partly, whole) {
                guard let full else { continue }
                heard[cameras[c].clips[i].id] = full
                unplace(c, i)
            }
        }
        // 3. Clips that match each other but nothing placed (another part of the day, a second day, a set the master never
        // heard): started again from the longest of them. When the first clip gathered nothing at all, the new one takes
        // its place (the master's longest file was a soundcheck); else, in the last round only, they're a group of their own,
        // in sync with each other, put where the clock says and to check (nothing ties them to the rest; no clock, no place).
        var startedFrom = Set<UUID>()
        var islands: [(members: Set<UUID>, move: Double)] = []
        for _ in 0..<3 {
            if Task.isCancelled { break }
            let placed = all.filter { cameras[$0.0].clips[$0.1].start != nil && heard[cameras[$0.0].clips[$0.1].id] != nil }
            let waiting = all.filter { c, i in
                let clip = cameras[c].clips[i]
                return clip.start == nil && heard[clip.id] != nil && !clip.locked && !startedFrom.contains(clip.id)
            }
            let alone = anchored.map { anchor in placed.count == 1 && placed[0] == anchor } ?? false
            guard alone || last, waiting.count >= 2, Set(waiting.map(\.0)).count >= 2 else { break }
            func first(_ place: (Int, Int)) -> (Int, Double) { let clip = cameras[place.0].clips[place.1]; return (masterClips.contains(clip.id) ? 1 : 0, clip.duration) }
            guard let (c, i) = waiting.max(by: { first($0) < first($1) }) else { break }
            startedFrom.insert(cameras[c].clips[i].id)
            let before = cameras
            guard !alone else {
                if let anchor = anchored { unplace(anchor.c, anchor.i) }
                cameras[c].clips[i].start = 0
                cameras[c].clips[i].method = .audio
                cameras[c].clips[i].confidence = 1
                guard await rounds(against: [cameras[c].clips[i].id], limit: 1) > 0 else { cameras = before; continue }
                anchored = (c, i)
                _ = await rounds()
                for _ in 0..<2 where settle() { _ = await rounds() }
                continue
            }
            // (Without a clock that says where they belong, nothing does: left unplaced, not put somewhere. Nor further than
            // two days from the rest: shortcut: a longer shoot's other days stay unplaced, lift when the lanes show days apart.)
            let placedClips = all.map { cameras[$0.0].clips[$0.1] }.filter { $0.start != nil }
            guard let hint = clockHint(cameras, c, i, shared: true), let low = placedClips.compactMap(\.start).min(), let high = placedClips.compactMap(\.end).max(),
                  hint > low - 172_800, hint < high + 172_800 else { continue }
            // (Matched an hour after everything else, moved to the clock's place at the end: what's matched against stays small.)
            let move = hint - (high + 3600)
            cameras[c].clips[i].start = high + 3600 + cameras[c].clips[i].audioOffset
            cameras[c].clips[i].method = .clock
            cameras[c].clips[i].confidence = 0.5
            var members: Set<UUID> = [cameras[c].clips[i].id]
            // (Only against its own: the rest already had their turn at these clips.)
            for _ in 0..<8 {
                let had = Set(all.map { cameras[$0.0].clips[$0.1] }.filter { $0.start != nil }.map(\.id))
                guard await rounds(against: members, limit: 1) > 0 else { break }
                members.formUnion(all.map { cameras[$0.0].clips[$0.1] }.filter { $0.start != nil && !had.contains($0.id) }.map(\.id))
            }
            // The group at the same time as clips it was matched against and didn't fit: it wasn't recorded then (its clock
            // is off, or it's another event's). Not placed.
            let group = all.map { cameras[$0.0].clips[$0.1] }.filter { members.contains($0.id) && $0.start != nil }
            let clashes = group.contains { n in placedClips.contains { o in heard[o.id] != nil && min(n.end! + move, o.end!) - max(n.start! + move, o.start!) > 1 } }
            guard members.count > 1, !clashes else { cameras = before; continue }
            islands.append((members, move))
        }
        // 4. Every sure place asked once more, now that everything is placed: does the clip's sound fit somewhere else among
        // the other clips as well as where it is? Then it isn't sure (the same music twice: only one play was placed when it
        // was matched).
        let placedNow = all.filter { cameras[$0.0].clips[$0.1].start != nil && heard[cameras[$0.0].clips[$0.1].id] != nil }
        if placedNow.count >= 3, !Task.isCancelled {
            let whole = Composite(placedNow.map { (cameras[$0.0].clips[$0.1], heard[cameras[$0.0].clips[$0.1].id]!.channels, heard[cameras[$0.0].clips[$0.1].id]!.parts) })
            let known = cameras, listened = heard
            let others = placedNow.map { known[$0.0].clips[$0.1] }
            let sure = placedNow.filter { c, i in
                let clip = known[c].clips[i]
                return clip.method == .audio && !clip.locked && clip.confidence >= 0.7 && (only?.contains(clip.id) ?? true)
            }
            // (A few at once: each works on a copy of everything placed.)
            let competing = await each(sure, width: min(options.width, 3)) { (c, i) -> Bool in
                let clip = known[c].clips[i]
                guard !Task.isCancelled, let own = listened[clip.id], let start = clip.start else { return false }
                let matches = coarse(own.channels, whole.without(clip, own.channels, own.parts), parts: own.parts)
                let here = matches.filter { abs($0.start - start) <= 1 }.map(\.score).max() ?? 0
                let elsewhere = matches.filter { abs($0.start - start) > 1 && $0.score > 0.05 && $0.score >= here * 0.6 }.sorted { $0.score > $1.score }.prefix(2)
                guard let around = elsewhere.first?.at else { return false }
                // The same piece of it on the waveform, where it is and there.
                let fits = await refined(known, others, c, clip, Match(start: start, confidence: clip.confidence, at: around, drift: clip.drift), quick: true).1
                for match in elsewhere {
                    let (there, rival) = await refined(known, others, c, clip, match, quick: true)
                    guard let rival, let at = there.start, abs(at - start) > 1 else { continue }
                    if rival.confidence >= (fits?.confidence ?? 0) * 0.6, rival.strength >= (fits?.strength ?? 0) * 0.6 { return true }
                }
                return false
            }
            for ((c, i), rival) in zip(sure, competing) where rival { cameras[c].clips[i].confidence = min(cameras[c].clips[i].confidence, 0.35) }
        }
        for (members, move) in islands {
            for (c, i) in all where members.contains(cameras[c].clips[i].id) && cameras[c].clips[i].start != nil { cameras[c].clips[i].start! += move }
        }
        checkClocks(&cameras, master: master)
        shift(-1)
        return cameras
    }

    /// Clips placed by sound whose camera's clock (a date in the file, not the file's own) says another time than the other
    /// cameras' clocks do: to check. A camera whose own clips agree has a clock that's off by one amount (a wrong time zone):
    /// only its clips that don't fit that. A camera with one clip is held against the clocks two other cameras agree on (the
    /// master's, when there are just the two). Over 12 hours off is a clock never set (or a file made later), and says nothing. The master's own clips are what the
    /// others are placed against: never marked.
    static func checkClocks(_ cameras: inout [SyncCamera], master: Int?) {
        func dated(_ clip: SyncClip) -> Bool { clip.start != nil && clip.method == .audio && clip.created != nil && !clip.clockFromFile }
        func marks(_ c: Int, _ i: Int) -> Bool { c != master && dated(cameras[c].clips[i]) && !cameras[c].clips[i].locked }
        func offset(_ clip: SyncClip) -> Double { clip.start! - clip.created!.timeIntervalSince1970 }
        func off(_ clip: SyncClip, from value: Double) -> Bool { (600 + clip.duration...12 * 3600).contains(abs(offset(clip) - value)) }
        var steady: [Int: Double] = [:], single: [Int: Double] = [:]
        for c in cameras.indices {
            let clips = cameras[c].clips.filter(dated)
            if let agreed = consensus(clips.map(offset), tolerance: 600 + (clips.map(\.duration).max() ?? 0)), agreed.members.count >= 2 {
                steady[c] = agreed.value
                for i in cameras[c].clips.indices where marks(c, i) && off(cameras[c].clips[i], from: agreed.value) {
                    cameras[c].clips[i].confidence = min(cameras[c].clips[i].confidence, 0.4)
                }
            } else if clips.count == 1 {
                single[c] = offset(clips[0])
            }
        }
        // (The master's first: on a tie, its clock is the one the others are held against.)
        let order = cameras.indices.sorted { ($0 == master ? 0 : 1, $0) < ($1 == master ? 0 : 1, $1) }
        let values = order.compactMap { steady[$0] ?? single[$0] }
        guard let shared = consensus(values, tolerance: 600),
              shared.members.count >= 2 || (values.count == 2 && master.map { steady[$0] ?? single[$0] != nil } ?? false) else { return }
        for c in cameras.indices where steady[c] == nil {
            for i in cameras[c].clips.indices where marks(c, i) && off(cameras[c].clips[i], from: shared.value) {
                cameras[c].clips[i].confidence = min(cameras[c].clips[i].confidence, 0.4)
            }
        }
    }

    /// How a clip's sound is read: without its timecode channel, else every sound track mixed (a camera writes one per
    /// input, the first often a silent one; ffmpeg alone would read only that).
    static func soundMap(_ clip: SyncClip) -> [String]? { clip.soundMap ?? AudioFeatures.mix(clip.audioLayout?.count ?? 0) }

    /// Why clips couldn't be listened to (noted from several at once).
    private final class Reasons: @unchecked Sendable {
        private let lock = NSLock()
        private var why: [UUID: SyncClip.Missed] = [:]
        func note(_ id: UUID, _ reason: SyncClip.Missed) { lock.withLock { why[id] = reason } }
        func found(_ id: UUID) -> SyncClip.Missed? { lock.withLock { why[id] } }
    }

    /// How many clips are read at once: half the cores (each ffmpeg uses more than one).
    static let width = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount / 2))

    /// `work` on each item, `width` at a time; the results in the items' order.
    static func each<T: Sendable, R: Sendable>(_ items: [T], width: Int, _ work: @escaping @Sendable (T) async -> R) async -> [R] {
        await withTaskGroup(of: (Int, R).self) { group in
            var results = [R?](repeating: nil, count: items.count), next = 0
            for _ in 0..<min(max(width, 1), items.count) {
                let k = next
                group.addTask { (k, await work(items[k])) }
                next += 1
            }
            for await (k, result) in group {
                results[k] = result
                if next < items.count {
                    let k = next
                    group.addTask { (k, await work(items[k])) }
                    next += 1
                }
            }
            return results.map { $0! }
        }
    }

    /// 0, 1, 2… from any thread.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
    }

    /// How long two placed clips run at the same time.
    static func overlap(_ a: SyncClip, _ b: SyncClip) -> Double {
        guard let a0 = a.start, let a1 = a.end, let b0 = b.start, let b1 = b.end else { return 0 }
        return max(0, min(a1, b1) - max(a0, b0))
    }

    // MARK: Coarse: onset curves against everything placed so far

    /// Everything placed, on one timeline at 100 values a second: each clip's curves averaged where they overlap.
    private struct Composite {
        var origin: Double
        var channels: [[Float]]
        /// Where something placed is heard (a gap between placed clips is silence, not sound to match).
        var covered: [Bool] = []
        /// Before averaging: what each place adds up to, and how many clips are heard there.
        private var sums: [[Float]] = []
        private var counts: [Float] = []
        /// Its channels at 25 a second and their spectra, worked out once for every clip matched against it.
        var prepared = Prepared()

        /// Everything but one of the clips it was made of (to ask what else that clip's sound fits).
        func without(_ clip: SyncClip, _ curves: [[Float]], _ parts: [Range<Int>]?) -> Composite {
            let count = curves.first?.count ?? 0, length = counts.count
            guard let start = clip.start, count > 0, length > 0 else { return self }
            var rest = self
            rest.sums = []
            rest.counts = []
            rest.prepared = Prepared()
            let step = AudioFeatures.step
            func index(_ k: Int) -> Int { Int(((start + Double(k) * step * (1 + clip.drift) - origin) / step).rounded()) }
            // What the clip itself added, over its own stretch only.
            let low = index(0), size = max(index(count - 1) - low + 1, 1)
            var own = [[Float]](repeating: [Float](repeating: 0, count: size), count: sums.count), ownCount = [Float](repeating: 0, count: size)
            for k in (parts ?? [0..<count]).flatMap({ Array($0.clamped(to: 0..<count)) }) {
                let j = index(k) - low
                guard j >= 0, j < size, low + j >= 0, low + j < length else { continue }
                ownCount[j] += 1
                for b in own.indices where b < curves.count { own[b][j] += curves[b][k] }
            }
            for j in 0..<size where ownCount[j] > 0 {
                let left = counts[low + j] - ownCount[j]
                rest.covered[low + j] = left > 0
                for b in own.indices { rest.channels[b][low + j] = left > 1 ? (sums[b][low + j] - own[b][j]) / left : left > 0 ? sums[b][low + j] - own[b][j] : 0 }
            }
            return rest
        }

        init(_ placed: [(SyncClip, [[Float]], [Range<Int>]?)]) {
            let step = AudioFeatures.step
            let first = placed.compactMap(\.0.start).min() ?? 0
            let last = placed.compactMap { $0.0.time(Double($0.1.first?.count ?? 0) * step) }.max() ?? first
            origin = first
            let length = Int(((last - first) / step).rounded()) + 1
            let bands = placed.first?.1.count ?? 0
            var sums = [[Float]](repeating: [Float](repeating: 0, count: length), count: bands)
            var counts = [Float](repeating: 0, count: length)
            for (clip, curves, parts) in placed {
                guard let start = clip.start else { continue }
                // (Heard in parts: only those; between them nothing was heard, it isn't silence to match.)
                let count = curves.first?.count ?? 0
                for k in (parts ?? [0..<count]).flatMap({ Array($0.clamped(to: 0..<count)) }) {
                    let index = Int(((start + Double(k) * step * (1 + clip.drift) - first) / step).rounded())
                    guard index >= 0, index < length else { continue }
                    counts[index] += 1
                    for b in 0..<bands { sums[b][index] += curves[b][k] }
                }
            }
            self.sums = sums
            self.counts = counts
            for b in 0..<bands { for k in 0..<length where counts[k] > 1 { sums[b][k] /= counts[k] } }
            channels = sums
            covered = counts.map { $0 > 0 }
        }
    }

    struct Match {
        /// Where the clip starts on the timeline.
        var start: Double
        var confidence: Double
        /// The clip-local time the match was measured around.
        var at: Double
        /// From where the pieces of the clip matched, when they don't agree with no drift.
        var drift = 0.0
        /// The best other place of that piece (more than 0.3 s away), as a share of this one: near 1, the onsets can't tell them apart.
        var rival = 0.0
        /// How well the piece fits at this place (1 is a perfect match).
        var score: Float = 0
    }

    /// The best place for a clip's sound: half-minute pieces of it (short, so slow drift doesn't
    /// blur the match) searched at 25 values a second, the best few places checked at 100, the
    /// clearest piece kept.
    /// The best first; then the other likely places of the same piece (a steady beat makes several), unconfirmed.
    private static func coarse(_ curves: [[Float]], _ composite: Composite, parts: [Range<Int>]? = nil) -> [Match] {
        let count = curves.first?.count ?? 0, piece = min(count, 3000, parts.map { $0.map(\.count).max() ?? 0 } ?? count)
        guard piece >= 300, (composite.channels.first?.count ?? 0) >= 300 else { return [] }
        // Half-minute pieces along the clip (up to eight), so a piece lies inside what's placed even when the clip only partly does.
        let pieces = count > piece ? min(8, Int(ceil(Double(count) / Double(piece) * 1.5))) : 1
        var starts = (0..<pieces).map { pieces == 1 ? 0 : (count - piece) * $0 / (pieces - 1) }
        // Heard in parts: the pieces from inside the parts (up to eight, spread over them).
        if let parts {
            let room = parts.filter { $0.count >= piece }
            guard !room.isEmpty else { return [] }
            let picked = room.count <= 8 ? room : (0..<8).map { room[$0 * (room.count - 1) / 7] }
            starts = picked.map { $0.lowerBound + ($0.count - piece) / 2 }
        }
        let wide = composite.prepared.decimated(composite.channels)
        var best: (lag: Int, from: Int, peak: Float, second: Float, others: [(lag: Int, value: Float)], value: Float)?
        var clear: [(lag: Int, from: Int, peak: Float, value: Float)] = []
        for from in Set(starts).sorted() {
            let part = curves.map { Array($0[from..<(from + piece)]) }
            let small = part.map { decimated($0, 4) }
            let minOverlap = max(Int(Double(small[0].count) * 0.5), 50)
            guard let scores = normalizedCorrelation(wide, small, minOverlap: minOverlap, prepared: composite.prepared) else { continue }
            // (Five that may lie within one peak's width: the exact place is often beside the top. Then three more that are
            // other places, not the same one again.)
            let peaks = topPeaks(scores.values, count: 5, apart: 3, more: 3, further: 8)
            guard let top = peaks.first else { continue }
            // The best other place (more than 0.3 s away): close to the peak, the match isn't sure (a loop, a steady beat).
            var second: Float = 0, any = false
            for k in scores.values.indices where abs(k - top) > 8 && (!any || scores.values[k] > second) { second = scores.values[k]; any = true }
            // Each candidate at 100 a second, ±6 values around it.
            let refined = peaks.map { candidate -> (lag: Int, value: Float) in
                let centre = (candidate + scores.firstLag) * 4
                return ((centre - 6)...(centre + 6)).map { ($0, correlation(composite.channels, part, lag: $0, minOverlap: minOverlap * 4)) }
                    .max { $0.1 < $1.1 }!
            }
            guard let finest = refined.max(by: { $0.value < $1.value }) else { continue }
            let peak = scores.values[top]
            if peak > 0.1, second < peak * 0.8 { clear.append((finest.lag, from, peak, finest.value)) }
            if best == nil || peak - second > best!.peak - best!.second {
                best = (finest.lag, from, peak, second, refined.filter { $0.lag != finest.lag && $0.value > 0.05 }, finest.value)
            }
        }
        guard let best, best.peak > 0 else { return [] }
        let clarity = Double(1 - max(best.second, 0) / best.peak)
        // (Sure only when the next best place is well under the best: full marks at half of it. At over 0.8 of it, never
        // sure, whatever the waveform says; over 0.6, the other places are tried on the waveform too, see `place`.)
        var confidence = min(1, clarity / 0.5) * min(1, Double(best.peak) / 0.3)
        // How much of the piece really lies over placed sound there (gaps between placed clips are zeros, not sound).
        let heard = (0..<piece).filter { k in composite.covered.indices.contains(best.lag + k) && composite.covered[best.lag + k] }.count
        let tooLittle = Double(heard) < min(1000, Double(piece) * 0.5)
        let step = AudioFeatures.step
        // Pieces that agree on one line: surer, and the line's slope is the drift (to 1/10,000 or so).
        var drift = 0.0
        let agreeing = clear.filter { $0.from != best.from }.compactMap { other -> Double? in
            let slope = Double(other.lag - best.lag) / Double(other.from - best.from) - 1
            return abs(slope) < 0.003 ? slope : nil
        }
        if !agreeing.isEmpty {
            drift = median(agreeing)
            if abs(drift) < 0.0001 { drift = 0 }
            confidence = min(1, confidence + 0.25 * Double(agreeing.count))
        }
        if tooLittle { confidence = min(confidence, 0.3) }
        // Pieces as clear that put the clip somewhere else (the same music at two moments): not sure, unless more pieces
        // agree than disagree; their places are tried on the waveform too.
        let disagreeing = clear.filter { other in
            other.from != best.from && other.peak >= best.peak * 0.7 && abs(Double(other.lag - best.lag) / Double(other.from - best.from) - 1) >= 0.003
        }
        if !disagreeing.isEmpty, disagreeing.count >= agreeing.count { confidence = min(confidence, 0.3) }
        let at = Double(best.from + piece / 2) * step
        return [Match(start: composite.origin + (Double(best.lag) - Double(best.from) * (1 + drift)) * step, confidence: confidence, at: at, drift: drift,
                      rival: Double(max(best.second, 0) / best.peak), score: best.value)]
            + best.others.map { Match(start: composite.origin + Double($0.lag - best.from) * step, confidence: 0, at: at, score: $0.value) }
            + disagreeing.map { Match(start: composite.origin + Double($0.lag - $0.from) * step, confidence: 0, at: Double($0.from + piece / 2) * step, score: $0.value) }
    }

    /// The other way round, for a clip longer than all that's placed is heard: pieces of what's placed (where it's heard)
    /// looked for along the clip. The same matches: where the clip starts, around which of its moments.
    private static func reversedCoarse(_ curves: [[Float]], parts: [Range<Int>]?, _ composite: Composite) -> [Match] {
        let count = curves.first?.count ?? 0
        var runs: [Range<Int>] = [], from: Int?
        for (k, heard) in composite.covered.enumerated() {
            if heard, from == nil { from = k }
            if !heard, let start = from { runs.append(start..<k); from = nil }
        }
        if let start = from { runs.append(start..<composite.covered.count) }
        // (Only worth it when the clip's own pieces were spread thin: under eight of them can't cover it.)
        guard count > 8 * 3000, runs.map(\.count).reduce(0, +) < count, !runs.isEmpty else { return [] }
        var clip = SyncClip(path: "")
        clip.start = 0
        return coarse(composite.channels, Composite([(clip, curves, parts)]), parts: runs).filter { $0.confidence.isFinite && $0.start.isFinite }.map { match in
            // (Its start there is where the timeline's origin falls in the clip.)
            Match(start: composite.origin - match.start, confidence: match.confidence, at: match.at + match.start, rival: match.rival, score: match.score)
        }
    }

    /// Every `factor` values as their largest.
    static func decimated(_ values: [Float], _ factor: Int) -> [Float] {
        stride(from: 0, to: values.count, by: factor).map { values[$0..<min($0 + factor, values.count)].max() ?? 0 }
    }

    /// The highest local peaks, at least `apart` values from each other.
    static func topPeaks(_ values: [Float], count: Int, apart: Int, more: Int = 0, further: Int = 0) -> [Int] {
        // (Highest first, the earlier of two alike. Only the highest few hundred are sorted, which nearly always holds every
        // pick; when it doesn't, all of them: the same picks either way.)
        func picks(_ order: [Int]) -> [Int]? {
            var chosen: [Int] = []
            for index in order {
                if chosen.count == count + more { return chosen }
                if chosen.allSatisfy({ abs($0 - index) > (chosen.count < count ? apart : further) }) { chosen.append(index) }
            }
            return chosen.count == count + more || order.count == values.count ? chosen : nil
        }
        func ordered(_ indices: [Int]) -> [Int] { indices.sorted { (values[$0], -$0) > (values[$1], -$1) } }
        let keep = 512
        if values.count > keep * 4, let cut = largest(values, keep), let found = picks(ordered(values.indices.filter { values[$0] >= cut })) { return found }
        return picks(ordered(Array(values.indices))) ?? []
    }

    /// The `k`-th largest of the values (nil for fewer, or any not a number).
    static func largest(_ values: [Float], _ k: Int) -> Float? {
        guard k > 0, values.count >= k, !values.contains(where: \.isNaN) else { return nil }
        var list = values, lo = 0, hi = list.count - 1, want = k - 1
        // Quickselect, largest first: list[want] ends as it would in a sort from the largest down.
        while lo < hi {
            let pivot = list[(lo + hi) / 2]
            var i = lo, j = hi
            while i <= j {
                while list[i] > pivot { i += 1 }
                while list[j] < pivot { j -= 1 }
                if i <= j { list.swapAt(i, j); i += 1; j -= 1 }
            }
            if want <= j { hi = j } else if want >= i { lo = i } else { break }
        }
        return list[want]
    }

    /// b laid at each place along a (b[0] at a[lag]), summed over channels, divided by both
    /// sides' energy where they overlap (1 is a perfect match). Places with less than `minOverlap`
    /// values in common are left out: `values[0]` is lag `firstLag`.
    /// `prepared`: a's spectra and energy kept from before (many pieces against one timeline: worked out once).
    static func normalizedCorrelation(_ a: [[Float]], _ b: [[Float]], minOverlap: Int, prepared: Prepared? = nil) -> (firstLag: Int, values: [Float])? {
        let na = a.first?.count ?? 0, nb = b.first?.count ?? 0
        let firstLag = minOverlap - nb, lastLag = na - minOverlap
        guard na > 0, nb > 0, firstLag <= lastLag else { return nil }
        let channels = min(a.count, b.count)
        let log2n = fftSize(na + nb)
        let (spectraA, energyA) = prepared?.spectra(of: a, channels: channels, log2n: log2n) ?? Prepared.measure(a, channels: channels, log2n: log2n)
        var sum = [Float](repeating: 0, count: lastLag - firstLag + 1)
        var energyB = [Double](repeating: 0, count: nb + 1)
        // (The channels' products summed before going back: one inverse transform, not one per channel.)
        let raw = crossCorrelation(zip(spectraA.prefix(channels), (0..<channels).map { spectrum(b[$0], log2n: log2n) }).map { ($0, $1) })
        let n = raw.count
        if n > 0 { for (index, lag) in (firstLag...lastLag).enumerated() { sum[index] = raw[(lag % n + n) % n] } }
        for channel in 0..<channels {
            for k in 0..<nb { energyB[k + 1] += Double(b[channel][k] * b[channel][k]) }
        }
        for k in 0..<nb { energyB[k + 1] += energyB[k] }
        for (index, lag) in (firstLag...lastLag).enumerated() {
            let i0 = max(0, -lag), i1 = min(nb, na - lag)
            let ea = energyA[lag + i1] - energyA[lag + i0], eb = energyB[i1] - energyB[i0]
            sum[index] = ea > 0 && eb > 0 ? sum[index] / Float(sqrt(ea * eb)) : 0
        }
        return (firstLag, sum)
    }

    /// One side of `normalizedCorrelation` worked out once for many: each channel's spectrum at an FFT size, and the running
    /// sum of its energy (shared by the tasks matching against it).
    final class Prepared: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Int: (spectra: [Spectrum], energy: [Double])] = [:]
        private var wide: [[Float]]?

        func spectra(of a: [[Float]], channels: Int, log2n: Int) -> (spectra: [Spectrum], energy: [Double]) {
            lock.withLock {
                if let known = kept[log2n * 64 + channels] { return known }
                let made = Self.measure(a, channels: channels, log2n: log2n)
                kept[log2n * 64 + channels] = made
                return made
            }
        }
        /// The channels at a quarter of the rate (each four values' largest).
        func decimated(_ channels: [[Float]]) -> [[Float]] {
            lock.withLock {
                if let wide { return wide }
                let made = channels.map { CameraSync.decimated($0, 4) }
                wide = made
                return made
            }
        }
        static func measure(_ a: [[Float]], channels: Int, log2n: Int) -> (spectra: [Spectrum], energy: [Double]) {
            let na = a.first?.count ?? 0
            var energy = [Double](repeating: 0, count: na + 1)
            for channel in 0..<channels { for k in 0..<na { energy[k + 1] += Double(a[channel][k] * a[channel][k]) } }
            for k in 0..<na { energy[k + 1] += energy[k] }
            return ((0..<channels).map { spectrum(a[$0], log2n: log2n) }, energy)
        }
    }

    /// The same at one lag, worked out directly.
    private static func correlation(_ a: [[Float]], _ b: [[Float]], lag: Int, minOverlap: Int) -> Float {
        let na = a.first?.count ?? 0, nb = b.first?.count ?? 0
        let i0 = max(0, -lag), i1 = min(nb, na - lag)
        guard i1 - i0 >= minOverlap else { return -1 }
        var dot: Float = 0, ea: Float = 0, eb: Float = 0
        for channel in 0..<min(a.count, b.count) {
            a[channel].withUnsafeBufferPointer { pa in
                b[channel].withUnsafeBufferPointer { pb in
                    var d: Float = 0, x: Float = 0, y: Float = 0
                    let length = vDSP_Length(i1 - i0)
                    vDSP_dotpr(pa.baseAddress! + lag + i0, 1, pb.baseAddress! + i0, 1, &d, length)
                    vDSP_svesq(pa.baseAddress! + lag + i0, 1, &x, length)
                    vDSP_svesq(pb.baseAddress! + i0, 1, &y, length)
                    dot += d; ea += x; eb += y
                }
            }
        }
        return ea > 0 && eb > 0 ? dot / sqrt(ea * eb) : 0
    }

    /// The smallest power of two (as its log) at least `need`.
    static func fftSize(_ need: Int) -> Int {
        var log2n = 1
        while (1 << log2n) < need { log2n += 1 }
        return log2n
    }

    /// FFT setups by size, made once (a setup is only read while it's used: shared by every task).
    private static let setupLock = NSLock()
    nonisolated(unsafe) private static var setups: [Int: FFTSetup] = [:]
    static func fftSetup(_ log2n: Int) -> FFTSetup? {
        setupLock.withLock {
            if let known = setups[log2n] { return known }
            guard let made = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else { return nil }
            setups[log2n] = made
            return made
        }
    }

    /// A signal's spectrum, zero-padded to 2^log2n (packed: bin 0 holds DC in the real part and Nyquist in the imaginary one).
    struct Spectrum: Sendable {
        var log2n: Int
        var real: [Float]
        var imaginary: [Float]
    }

    static func spectrum(_ x: [Float], log2n: Int) -> Spectrum {
        let n = 1 << log2n, half = n / 2
        var padded = x + [Float](repeating: 0, count: max(0, n - x.count))
        var real = [Float](repeating: 0, count: half), imaginary = [Float](repeating: 0, count: half)
        guard let setup = fftSetup(log2n) else { return Spectrum(log2n: log2n, real: real, imaginary: imaginary) }
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                padded.withUnsafeMutableBufferPointer { p in
                    p.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
                }
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
            }
        }
        return Spectrum(log2n: log2n, real: real, imaginary: imaginary)
    }

    /// r[k] = Σ a[k + i] · b[i], circular over a power-of-two length ≥ both (negative k at the end).
    /// `whiten`: each frequency weighed the same (GCC-PHAT), for a sharp peak at the exact delay.
    static func crossCorrelation(_ a: [Float], _ b: [Float], whiten: ClosedRange<Double>? = nil) -> [Float] {
        let log2n = fftSize(a.count + b.count)
        return crossCorrelation(spectrum(a, log2n: log2n), spectrum(b, log2n: log2n), whiten: whiten)
    }

    static func crossCorrelation(_ a: Spectrum, _ b: Spectrum, whiten: ClosedRange<Double>? = nil) -> [Float] {
        let log2n = a.log2n, n = 1 << log2n, half = n / 2
        guard b.log2n == log2n else { return [] }
        let (ar, ai, br, bi) = (a.real, a.imaginary, b.real, b.imaginary)
        var real = [Float](repeating: 0, count: half), imaginary = [Float](repeating: 0, count: half)
        // (Packed: bin 0 holds DC in the real part and Nyquist in the imaginary one.)
        real[0] = whiten == nil ? ar[0] * br[0] : 0
        imaginary[0] = whiten == nil ? ai[0] * bi[0] : 0
        for k in 1..<half {
            var r = ar[k] * br[k] + ai[k] * bi[k], i = ai[k] * br[k] - ar[k] * bi[k]
            if let whiten {
                let hz = Double(k) / Double(n) * AudioFeatures.sampleRate
                let size = sqrt(r * r + i * i)
                if whiten.contains(hz), size > 1e-12 { r /= size; i /= size } else { r = 0; i = 0 }
            }
            real[k] = r
            imaginary[k] = i
        }
        return inverse(real, imaginary, log2n: log2n)
    }

    /// Σ over the pairs of a[k + i] · b[i] (as above, unwhitened), the products summed first: one inverse transform.
    static func crossCorrelation(_ pairs: [(Spectrum, Spectrum)]) -> [Float] {
        guard let log2n = pairs.first?.0.log2n, pairs.allSatisfy({ $0.0.log2n == log2n && $0.1.log2n == log2n }) else { return [] }
        let half = (1 << log2n) / 2
        var real = [Float](repeating: 0, count: half), imaginary = [Float](repeating: 0, count: half)
        for (a, b) in pairs {
            let (ar, ai, br, bi) = (a.real, a.imaginary, b.real, b.imaginary)
            real[0] += ar[0] * br[0]
            imaginary[0] += ai[0] * bi[0]
            for k in 1..<half {
                real[k] += ar[k] * br[k] + ai[k] * bi[k]
                imaginary[k] += ai[k] * br[k] - ar[k] * bi[k]
            }
        }
        return inverse(real, imaginary, log2n: log2n)
    }

    /// Back from a packed spectrum, scaled as `crossCorrelation` gives it.
    private static func inverse(_ real: [Float], _ imaginary: [Float], log2n: Int) -> [Float] {
        let n = 1 << log2n, half = n / 2
        guard let setup = fftSetup(log2n) else { return [] }
        var real = real, imaginary = imaginary
        var out = [Float](repeating: 0, count: n)
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2n), FFTDirection(FFT_INVERSE))
                out.withUnsafeMutableBufferPointer { o in
                    o.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half)) }
                }
            }
        }
        var scale = 1 / Float(4 * n)
        vDSP_vsmul(out, 1, &scale, &out, 1, vDSP_Length(n))
        return out
    }

    // MARK: Fine: the waveforms themselves, along the overlap

    struct Fine: Codable {
        var start: Double
        var drift: Double
        var confidence: Double
        /// How far the measurements are from the fitted line (seconds).
        var spread: Double
        /// The share of the pieces tried (where both clips had something to hear) that matched: sound that's the same
        /// only here and there (a music bed under two recordings) matches in few.
        var hits: Double
        /// How many pieces matched.
        var points: Int
        /// How sharply the pieces matched (the peak over its surroundings, times `hits`): to weigh one place against another.
        var strength: Double
    }

    /// Four-second pieces of the clip's sound matched sample by sample (GCC-PHAT at 8 kHz, to a
    /// fraction of a sample) against the reference, from where the coarse match was outwards,
    /// each one searched close to where the ones before put it. A straight line through them gives
    /// the exact start and the drift between the two clocks.
    static func fine(_ clip: SyncClip, reference: SyncClip, around: Double, options: Options, windows: Int = 24) async -> Fine? {
        // The same two clips, placed the same, matched near the same place: as it came out before (a sync again doesn't read
        // the pieces off a share again). Kept with what was heard (see SyncCache.remembered).
        guard options.cache != nil, let start = clip.start, let refStart = reference.start else {
            return await measuredFine(clip, reference: reference, around: around, options: options, windows: windows)
        }
        let key = [clip.path, (soundMap(clip) ?? []).joined(separator: " "), reference.path, (soundMap(reference) ?? []).joined(separator: " "),
                   String(format: "%.5f %.5f %.5f %.4f %.4f %d", start, refStart, around, clip.audioOffset, reference.audioOffset, windows),
                   // (Both drifts too: measured under another drift it comes out otherwise. And whether the overlap is read whole.)
                   String(format: "%.9f %.9f %d", clip.drift, reference.drift, options.width > 1 ? 1 : 0)].joined(separator: "|")
        if let known = SyncCache.rememberedFine(key, files: [clip.file, reference.file]) { return known.fine }
        // (Not kept when ffmpeg couldn't be started for a piece, the Mac busy: the next sync measures it again, it doesn't
        // inherit a miss this one had by chance.)
        let failures = SyncCache.ReadFailures()
        let fine = await SyncCache.$failures.withValue(failures) {
            await measuredFine(clip, reference: reference, around: around, options: options, windows: windows)
        }
        if !Task.isCancelled, !failures.any { SyncCache.rememberFine(key, files: [clip.file, reference.file], fine) }
        return fine
    }

    private static func measuredFine(_ clip: SyncClip, reference: SyncClip, around: Double, options: Options, windows: Int) async -> Fine? {
        // (ffmpeg seeks from the file's start: the picture's, when the sound starts after it.)
        let skipClip = max(0, clip.audioOffset), skipReference = max(0, reference.audioOffset)
        guard let start = clip.start, let refStart = reference.start, let clipSource = (options.piece ?? options.sound)(clip), let refSource = (options.piece ?? options.sound)(reference) else { return nil }
        let rate = AudioFeatures.sampleRate, window = 4.0
        // The overlap in the clip's own time.
        let from = max(0, (refStart - start) / (1 + clip.drift)), to = min(clip.duration, (reference.end! - start) / (1 + clip.drift))
        guard to - from >= window + 0.5 else { return nil }
        let count = min(max(Int((to - from) / 8), 2), 24)
        let centres = (0..<count).map { from + window / 2 + 0.2 + Double($0) * (to - from - window - 0.4) / Double(max(count - 1, 1)) }
            .sorted { abs($0 - around) < abs($1 - around) }.prefix(windows)
        // A clip still on a share (no sound copy: heard in parts, or through its proxy): only the seconds read here fetched
        // off it, in one go (each piece read there would be ffmpeg reading the whole index over the network again).
        var clipSound = clipSource, refSound = refSource
        /// The reference's times fetched into `refSound` (nil: all of its sound is there).
        var refFetched: [ClosedRange<Double>]?
        if let cache = options.cache {
            let e0 = (1 + clip.drift) / (1 + reference.drift) - 1, c0 = (start - refStart) / (1 + reference.drift)
            if clipSound == clip.file, let copy = cache.partCopy(clip.file, parts: centres.map {
                ($0 - window / 2 - 1 + skipClip)...($0 + window / 2 + 1 + skipClip) }) { clipSound = copy }
            // (Each piece is looked for within hundredths of a second of where the ones before put it: two seconds either
            // side of that are fetched, not seven; a piece that lands outside them after all is fetched on its own, below.
            // On a share's disks every chunk is a seek: this is half of them.)
            if refSound == reference.file {
                let parts = centres.map { centre in
                    let y = c0 + centre * (1 + e0) + skipReference
                    return (y - window / 2 - 2)...(y + window / 2 + 2) }
                if let copy = cache.partCopy(reference.file, parts: parts) { refSound = copy; refFetched = parts }
            }
        }
        // The overlap read once from each file (not a read per piece), when it isn't long: the pieces are cut from it.
        // shortcut: over 20 minutes of overlap is read piece by piece (memory); a chunked read would suit hour-long takes.
        var clipSpan: (from: Double, samples: [Float])?, refSpan: (from: Double, samples: [Float])?
        if options.width > 1, to - from <= 1200 {
            let e0 = (1 + clip.drift) / (1 + reference.drift) - 1, c0 = (start - refStart) / (1 + reference.drift)
            let y0 = max(0, c0 + from * (1 + e0) - 1), y1 = min(reference.duration, c0 + to * (1 + e0) + 1)
            async let a = try? SyncCache.samples(of: clipSound, options: options, from: from + skipClip, duration: to - from, map: soundMap(clip))
            async let b = y1 > y0 ? try? SyncCache.samples(of: refSound, options: options, from: y0 + skipReference, duration: y1 - y0,
                                                           map: soundMap(reference)) : nil
            if let a = await a { clipSpan = (from + skipClip, a) }
            if let b = await b { refSpan = (y0 + skipReference, b) }
        }
        func piece(_ file: URL, _ span: (from: Double, samples: [Float])?, from at: Double, duration: Double, map: [String]?) async -> [Float]? {
            if let span {
                let i0 = Int(((at - span.from) * rate).rounded()), n = Int((duration * rate).rounded())
                if i0 >= 0, i0 + n <= span.samples.count { return Array(span.samples[i0..<(i0 + n)]) }
            }
            return try? await SyncCache.samples(of: file, options: options, from: at, duration: duration, map: map)
        }
        var points: [(x: Double, y: Double, weight: Double)] = []
        /// Every piece read from both clips, and how loud each side was there; how sharp each match was.
        var tried: [(x: Double, clip: Float, reference: Float)] = [], sharp: [Double: Double] = [:]
        /// Every piece's correlation as measured (from the start of the stretch read; its yardstick), to hold against the line at the end.
        var measured: [(x: Double, y0: Double, span: Double, r: [Float], mean: Double, deviation: Double)] = []
        // The reference's own time for a clip time, from the points so far (coarse at first).
        func line() -> (c: Double, e: Double) {
            guard points.count >= 2, let lo = points.map(\.x).min(), let hi = points.map(\.x).max(), hi - lo > 8 else {
                let c = points.isEmpty ? (start - refStart) / (1 + reference.drift) : median(points.map { $0.y - $0.x })
                return (c, points.isEmpty ? (1 + clip.drift) / (1 + reference.drift) - 1 : 0)
            }
            return fit(points)
        }
        for centre in centres {
            if Task.isCancelled { return nil }
            let (c, e) = line()
            let nearest = points.map { abs($0.x - centre) }.min()
            let margin = nearest.map { points.count >= 2 ? 0.012 + 0.0004 * $0 : 0.04 + 0.0015 * $0 } ?? 0.06
            let predicted = c + centre * (1 + e)
            // The clip's piece stretched to the reference's clock, so drift doesn't blur the match.
            let x0 = centre - window / 2, span = window * (1 + e)
            guard predicted - span / 2 - margin >= 0, predicted + span / 2 + margin <= reference.duration else { continue }
            // The peak is looked for within `margin` of where it's expected, and measured against the correlation a quarter
            // of a second either side (the margin, when wider): the same yardstick however narrow the search. (Measured over
            // the search alone, a search the pieces before narrowed is mostly the peak's own shoulders: a true match there
            // could never stand out by 7.)
            let room = max(margin, 0.25), before = min(room, predicted - span / 2), after = min(room, reference.duration - predicted - span / 2)
            let y0 = predicted - span / 2 - before
            let refFrom = y0 + skipReference, refLength = span + before + after
            var refFile = refSound, refCut = refSpan
            if let refFetched, !refFetched.contains(where: { $0.lowerBound + 0.5 <= refFrom && refFrom + refLength <= $0.upperBound - 0.5 }) {
                refFile = options.cache?.partCopy(reference.file, parts: [(refFrom - 3)...(refFrom + refLength + 3)]) ?? reference.file
                refCut = nil
            }
            guard let a = await piece(refFile, refCut, from: refFrom, duration: refLength, map: soundMap(reference)),
                  let raw = await piece(clipSound, clipSpan, from: x0 + skipClip, duration: window, map: soundMap(clip)),
                  raw.count > Int(window * rate * 0.9) else { continue }
            tried.append((centre, vDSP.rootMeanSquare(raw), vDSP.rootMeanSquare(a)))
            let b = abs(e) < 1e-6 ? raw : (0..<Int(Double(raw.count) * (1 + e))).map { j -> Float in
                let at = Double(j) / (1 + e), i = Int(at), f = Float(at - Double(i))
                return i + 1 < raw.count ? raw[i] * (1 - f) + raw[i + 1] * f : raw[raw.count - 1]
            }
            let r = crossCorrelation(a, b, whiten: 80...3800)
            let expected = Int((before * rate).rounded()), last = r.count - 2
            let range = max(0, expected - Int(margin * rate))...max(0, min(expected + Int(margin * rate), last))
            guard var peak = range.max(by: { r[$0] < r[$1] }) else { continue }
            let values = (0...max(0, min(Int(((before + after) * rate).rounded()), last))).map { Double(r[$0]) }
            let mean = values.reduce(0, +) / Double(values.count)
            let deviation = sqrt(values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count))
            func height(_ k: Int) -> Double { deviation > 0 ? (Double(r[k]) - mean) / deviation : 0 }
            // Two arrivals of one sound (two speaker stacks, a delay tower: a few ms to tens of ms apart) both peak; the
            // louder isn't always the same one. With the line known, the one on it, when it stands out as much.
            let near = Int(0.003 * rate)
            if points.count >= 2, abs(peak - expected) > near,
               let onLine = (max(range.lowerBound, expected - near)...max(range.lowerBound, min(range.upperBound, expected + near))).max(by: { r[$0] < r[$1] }),
               height(onLine) > 7 { peak = onLine }
            let sharpness = height(peak)
            measured.append((centre, y0, span, Array(r[0...min(values.count, last + 1)]), mean, deviation))
            guard sharpness > 7 else { continue }
            // Between samples: a parabola through the peak and its neighbours.
            var shift = 0.0
            if peak > 0, peak + 1 < r.count {
                let l = Double(r[peak - 1]), m = Double(r[peak]), h = Double(r[peak + 1]), d = l - 2 * m + h
                if d < 0 { shift = max(-0.5, min(0.5, 0.5 * (l - h) / d)) }
            }
            points.append((centre, y0 + (Double(peak) + shift) / rate + span / 2, min(sharpness / 12, 1)))
            sharp[centre] = sharpness
        }
        guard !points.isEmpty else { return nil }
        // Points far off the line (a wrong peak, the other arrival) out: the line most of them lie on (through each one, and
        // each two far enough apart), then the line again through those.
        var (c, e) = line()
        func on(_ c0: Double, _ e0: Double, _ list: [(x: Double, y: Double, weight: Double)]) -> [(x: Double, y: Double, weight: Double)] {
            list.filter { abs($0.y - (c0 + $0.x * (1 + e0))) < 0.003 }
        }
        var kept = on(c, e, points)
        var lines = points.map { ($0.y - $0.x, 0.0) }
        for (n, p) in points.enumerated() {
            for q in points.dropFirst(n + 1) where abs(q.x - p.x) > 8 {
                let slope = (q.y - p.y) / (q.x - p.x) - 1
                if abs(slope) < 0.001 { lines.append((p.y - p.x * (1 + slope), slope)) }
            }
        }
        for (c0, e0) in lines where on(c0, e0, points).count > kept.count { kept = on(c0, e0, points) }
        if kept.count >= max(2, points.count / 2) { points = kept; (c, e) = line() }
        // Then every piece read held against that line: one whose sound peaks on it (within 3 ms, by the same 7 over the same
        // yardstick) agrees, whichever arrival was the louder there or however wide its search was.
        var again: [(x: Double, y: Double, weight: Double)] = []
        for piece in measured {
            let expected = Int((((c + piece.x * (1 + e)) - piece.y0 - piece.span / 2) * rate).rounded()), near = Int(0.003 * rate)
            let low = max(1, expected - near), high = min(piece.r.count - 2, expected + near)
            guard low <= high, piece.deviation > 0, let k = (low...high).max(by: { piece.r[$0] < piece.r[$1] }) else { continue }
            let height = (Double(piece.r[k]) - piece.mean) / piece.deviation
            guard height > 7 else { continue }
            var shift = 0.0
            let l = Double(piece.r[k - 1]), m = Double(piece.r[k]), h = Double(piece.r[k + 1]), d = l - 2 * m + h
            if d < 0 { shift = max(-0.5, min(0.5, 0.5 * (l - h) / d)) }
            again.append((piece.x, piece.y0 + (Double(k) + shift) / rate + piece.span / 2, min(height / 12, 1)))
            sharp[piece.x] = height
        }
        if again.count > points.count { points = again; (c, e) = line() }
        // Too little to tell drift from noise: none. (Nor from a few pieces close together: drawn on over a long clip, a
        // drift read off them puts its far end anywhere.)
        let span = (points.map(\.x).max() ?? 0) - (points.map(\.x).min() ?? 0)
        if abs(e) * span < 0.0008 || points.count < 4 || span < max(30, clip.duration / 20) { e = 0; c = median(points.map { $0.y - $0.x }) }
        let spread = sqrt(points.map { pow($0.y - (c + $0.x * (1 + e)), 2) }.reduce(0, +) / Double(points.count))
        let weight = points.map(\.weight).reduce(0, +) / Double(points.count)
        let confidence = min(1, Double(points.count) / 3) * weight * (spread < 0.002 ? 1 : 0.6)
        // Of the pieces where both had something to hear (not a quarter of that side's usual level: a pause, a gap between
        // songs), how many matched.
        func quiet(_ level: Float, _ all: [Float]) -> Bool { level < max(1e-4, 0.25 * Float(median(all.map { Double($0) }))) }
        let matched = Set(points.map(\.x))
        let counted = tried.filter { matched.contains($0.x) || !(quiet($0.clip, tried.map(\.clip)) || quiet($0.reference, tried.map(\.reference))) }
        let hits = counted.isEmpty ? 0 : Double(points.count) / Double(counted.count)
        let strength = points.compactMap { sharp[$0.x] }.reduce(0, +) / Double(points.count) * hits
        // tRef = c + t (1 + e), timeline = refStart + tRef (1 + dRef).
        var drift = (1 + e) * (1 + reference.drift) - 1
        // (A reference's drift measured back out again leaves a trace: under half a millisecond over the clip is none.)
        if abs(drift) * clip.duration < 0.0005 { drift = 0 }
        return Fine(start: refStart + c * (1 + reference.drift), drift: drift, confidence: confidence, spread: spread, hits: hits, points: points.count, strength: strength)
    }

    /// y = c + x (1 + e), weighted least squares.
    private static func fit(_ points: [(x: Double, y: Double, weight: Double)]) -> (c: Double, e: Double) {
        let w = points.map(\.weight).reduce(0, +)
        let mx = points.map { $0.x * $0.weight }.reduce(0, +) / w, my = points.map { $0.y * $0.weight }.reduce(0, +) / w
        let sxx = points.map { $0.weight * ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
        let sxy = points.map { $0.weight * ($0.x - mx) * ($0.y - my) }.reduce(0, +)
        let slope = sxx > 0 ? sxy / sxx : 1
        return (my - slope * mx, slope - 1)
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    // MARK: Timecode

    /// A camera whose timecode agrees with where its clips' sound put them (two or more within a
    /// frame, or one) places its other clips by timecode. A camera with no synced clip uses the
    /// others' timecode when they all agree with each other (jam-synced).
    static func placeByTimecode(_ cameras: inout [SyncCamera]) {
        /// Timecode tells the time of day: offsets a whole day apart (one clip before midnight, one after) are one offset.
        func unwrapped(_ values: [Double]) -> [Double] {
            guard let first = values.first else { return [] }
            return values.map { first + ($0 - first).remainder(dividingBy: 86400) }
        }
        func offsets(_ camera: SyncCamera, sure: Double = 0.5) -> [Double] {
            unwrapped(camera.clips.filter { $0.method == .audio && $0.confidence >= sure }.compactMap { clip in usableTimecode(clip, in: camera).flatMap { tc in clip.start.map { $0 - tc } } })
        }
        let shared: Double? = {
            let all = unwrapped(cameras.map { offsets($0) }.filter { !$0.isEmpty }.map(median))
            guard all.count >= 2, let lo = all.min(), let hi = all.max(), hi - lo < 0.04 else { return nil }
            return median(all)
        }()
        for c in cameras.indices {
            let own = offsets(cameras[c])
            let fps = cameras[c].clips.first?.fps ?? 0, frame = 1 / (fps > 0 ? fps : 25)
            var offset: Double?, confidence = 0.0
            // (Sure only when two clips sure of their own place say so; from clips to check, to check.)
            if own.count >= 2, let lo = own.min(), let hi = own.max(), hi - lo <= frame { offset = median(own); confidence = offsets(cameras[c], sure: 0.7).count >= 2 ? 0.85 : 0.55 }
            else if own.count == 1 { offset = own[0]; confidence = 0.55 }
            else if own.isEmpty, let shared { offset = shared; confidence = 0.6 }
            guard let offset else { continue }
            // (Only in a run of its timecode a clip placed by sound is in, when it didn't run through: see clockRuns.)
            let runs = clockRuns(cameras[c].clips)
            let heardRuns = Set(cameras[c].clips.filter { $0.method == .audio && $0.confidence >= 0.5 }.compactMap { runs[$0.id] })
            // (Past midnight: the day nearest the clips its sound placed, its own camera's first.)
            let near = cameras[c].clips.filter { $0.method == .audio && $0.start != nil }.compactMap(\.start)
            let middle = near.isEmpty ? cameras.flatMap(\.clips).filter { $0.method == .audio && $0.start != nil }.compactMap(\.start) : near
            for i in cameras[c].clips.indices where cameras[c].clips[i].start == nil && !cameras[c].clips[i].locked {
                guard let tc = usableTimecode(cameras[c].clips[i], in: cameras[c]) else { continue }
                if Set(runs.values).count > 1, let run = runs[cameras[c].clips[i].id], !heardRuns.contains(run) { continue }
                let at = tc + offset
                cameras[c].clips[i].start = middle.isEmpty ? at : at + ((median(middle) - at) / 86400).rounded() * 86400
                cameras[c].clips[i].method = .timecode
                cameras[c].clips[i].confidence = confidence
            }
        }
    }

    /// A clip's timecode if it can be used: there, within a day, at a plausible rate. A recorder's 00:00:00 is a recorder
    /// without timecode (its files all start at 0), not midnight.
    /// Below this a place found isn't used (see `sync`).
    static let unsure = 0.4

    static func usableTimecode(_ clip: SyncClip) -> Double? {
        guard let tc = clip.timecode, tc >= 0, tc < 86400 * 1.001, !clip.hasVideo || (1...240).contains(clip.fps) else { return nil }
        if !clip.hasVideo, tc == 0 { return nil }
        return tc
    }

    /// The same, in its camera: 00:00:00:00 on two or more of a camera's takes is timecode that was never set, not a clock.
    static func usableTimecode(_ clip: SyncClip, in camera: SyncCamera) -> Double? {
        if clip.timecode == 0, camera.clips.filter({ $0.timecode == 0 }).count >= 2 { return nil }
        return usableTimecode(clip)
    }

    /// A take still not placed (nothing to hear in it, or nothing its sound matches) in a camera whose timecode wasn't taken
    /// as a clock: by that timecode from a take of the same camera its sound did place, when it ran through between them
    /// (their recording dates say so, see clockRuns). To check, never sure.
    static func placeByOwnTimecode(_ cameras: inout [SyncCamera]) {
        for c in cameras.indices {
            let runs = clockRuns(cameras[c].clips)
            let anchors = cameras[c].clips.filter { $0.start != nil && $0.method == .audio && $0.confidence >= 0.5 && $0.created != nil && !$0.clockFromFile }
            for i in cameras[c].clips.indices where cameras[c].clips[i].start == nil && !cameras[c].clips[i].locked {
                let clip = cameras[c].clips[i]
                guard let tc = usableTimecode(clip), clip.created != nil, !clip.clockFromFile,
                      let anchor = anchors.filter({ runs[$0.id] != nil && runs[$0.id] == runs[clip.id] }).max(by: { $0.confidence < $1.confidence }) else { continue }
                // (Past midnight: the nearer day.)
                cameras[c].clips[i].start = anchor.start! + (tc - anchor.timecode!).remainder(dividingBy: 86400)
                cameras[c].clips[i].method = .timecodeOffset
                cameras[c].clips[i].confidence = min(0.55, anchor.confidence)
            }
        }
    }

    /// A camera's clips in runs its timecode ran through as a clock (clip → run): between two clips in a row a new run starts
    /// where the time from one to the next by its timecode isn't the time by its recording dates (3 s apart or more, whether
    /// the camera dates a take at its start or its end). That's record-run timecode (it stands still between takes: a Canon's
    /// default, RED's edge code) or a clock set anew: it says nothing across that gap. Dates read off the file itself
    /// aren't trusted for this; clips without one stay in the run.
    static func clockRuns(_ clips: [SyncClip]) -> [UUID: Int] {
        let timed = clips.filter { usableTimecode($0) != nil }.sorted { $0.timecode! < $1.timecode! }
        var runs: [UUID: Int] = [:], run = 0
        for (k, clip) in timed.enumerated() {
            if k > 0, let a = timed[k - 1].created, let b = clip.created, !timed[k - 1].clockFromFile, !clip.clockFromFile {
                // (Timecode past midnight: whole days apart is the same time of day.)
                func off(_ gap: Double) -> Double { abs((b.timeIntervalSince(a) - gap).remainder(dividingBy: 86400)) }
                let gap = clip.timecode! - timed[k - 1].timecode!
                if off(gap) > 3, off(gap + clip.duration - timed[k - 1].duration) > 3 { run += 1 }
            }
            runs[clip.id] = run
        }
        return runs
    }

    /// Timecode only tells the time of day: a clip recorded more than 12 h from every clip its camera's timecode was checked
    /// on (another day) can't be placed by it.
    static let sameDay: TimeInterval = 12 * 3600

    /// The middle of the largest set of values within `tolerance` of one (ties: the earliest in the list), and which they are.
    static func consensus(_ values: [Double], tolerance: Double) -> (value: Double, members: [Int])? {
        var best: [Int] = []
        for value in values {
            let members = values.indices.filter { abs(values[$0] - value) <= tolerance }
            if members.count > best.count { best = members }
        }
        return best.isEmpty ? nil : (median(best.map { values[$0] }), best)
    }

    /// A clock that drifts (a camera jammed once, its crystal running a little fast or slow since): its clips' offsets from
    /// the sound (`y`) against their dates (`x`) on one straight line, within `tolerance`, a few strays (a jumped timecode)
    /// left out. Nil unless it spans half an hour, with at least four on it and three in four of them, at under 100 ppm (more
    /// is two clocks, not one drifting). `value`: its offset at `at`, the middle date.
    static func driftLine(_ points: [(n: Int, x: Double, y: Double)], tolerance: Double) -> (value: Double, slope: Double, at: Double, members: [Int])? {
        var kept = points
        while kept.count >= 4, kept.count * 4 >= points.count * 3 {
            let mx = kept.map(\.x).reduce(0, +) / Double(kept.count), my = kept.map(\.y).reduce(0, +) / Double(kept.count)
            let sxx = kept.map { ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
            guard sxx > 0 else { return nil }
            let slope = kept.map { ($0.x - mx) * ($0.y - my) }.reduce(0, +) / sxx
            let misses = kept.map { abs($0.y - my - slope * ($0.x - mx)) }
            let worst = misses.indices.max { misses[$0] < misses[$1] }!
            guard misses[worst] > tolerance else {
                let span = kept.map(\.x).max()! - kept.map(\.x).min()!
                return span >= 1800 && abs(slope) <= 1e-4 ? (my, slope, mx, kept.map(\.n)) : nil
            }
            kept.remove(at: worst)
        }
        return nil
    }

    /// Timecode first: each camera's clips at their timecode (clips without it but showing a slate
    /// at the slate's), the timeline in timecode. The sound only checks it: a camera whose timecode
    /// is off from the sound by one amount (a clock not jam-synced) moves by that amount, a clip
    /// whose timecode jumped from its camera's goes by its sound. Clips without timecode go by
    /// their sound. Nil when there's no timecode, or it can't be tied to the sound placed.
    static func byTimecode(_ cameras: [SyncCamera], sound: [SyncCamera]) -> [SyncCamera]? {
        struct Source { var c: Int; var i: Int; var value: Double; var check: Double?; var weak = false }
        func heard(_ c: Int, _ i: Int) -> SyncClip? {
            let clip = sound[c].clips[i]
            // (Sure matches check timecode: a repeating beat can match a clip one bar off. Ones to check (0.6 and up) only
            // when a camera has no sure ones, see below.)
            return clip.start != nil && (clip.locked || (clip.method == .audio && clip.confidence >= 0.6)) ? clip : nil
        }
        // A group per camera's timecode, one for the slates (a clock of their own).
        var groups: [Int: [Source]] = [:]
        for c in cameras.indices {
            for (i, clip) in cameras[c].clips.enumerated() {
                let value = usableTimecode(clip, in: cameras[c]), key = value != nil ? c : -1
                guard let value = value ?? clip.slate else { continue }
                let by = heard(c, i)
                groups[key, default: []].append(Source(c: c, i: i, value: value, check: by.map { $0.start! - value }, weak: by.map { !$0.locked && $0.confidence < 0.7 } ?? false))
            }
        }
        guard !groups.isEmpty else { return nil }
        // (A sound recorder, no picture rate: a 25 fps frame.)
        func frame(_ sources: [Source]) -> Double { let fps = cameras[sources[0].c].clips[sources[0].i].fps; return 1 / (fps > 0 ? fps : 25) }
        // Each group's offset from the sound, then the one most groups share: the sound's place in timecode.
        // (A clock that drifts: its offset grows by `slope` a second of real time from `at`, its clips' dates.)
        var own: [Int: (value: Double, members: Set<Int>, slope: Double, at: Double)] = [:]
        func date(_ s: Source) -> Double? { cameras[s.c].clips[s.i].created?.timeIntervalSince1970 }
        /// Clocks that rest on one sound match that's itself to check: everything by them is to check.
        var tentative = Set<Int>()
        for key in Array(groups.keys) {
            let sources = groups[key]!
            func clock(_ checks: [Int]) -> (value: Double, members: Set<Int>, slope: Double, at: Double)? {
                var flat = consensus(checks.map { sources[$0].check! }, tolerance: frame(sources))
                // One check among several that disagree isn't a clock (record-run timecode: each take its own offset).
                if let agreed = flat, !(agreed.members.count >= 2 || checks.count == 1) || agreed.members.count * 2 < checks.count { flat = nil }
                // A camera jammed once and running free since: its checks on a line through the day, more than agree flat.
                let points = checks.compactMap { n in date(sources[n]).map { (n: n, x: $0, y: sources[n].check!) } }
                if key != -1, let line = driftLine(points, tolerance: frame(sources) / 2), line.members.count > (flat?.members.count ?? 0) {
                    return (line.value, Set(line.members), line.slope, line.at)
                }
                return flat.map { ($0.value, Set($0.members.map { checks[$0] }), 0, 0) }
            }
            let checked = sources.indices.filter { sources[$0].check != nil }
            if let sure = clock(checked.filter { !sources[$0].weak }) {
                // (Sure matches make the clock: the ones to check say nothing against it.)
                own[key] = sure
                for n in checked where sources[n].weak { groups[key]![n].check = nil }
            } else if let found = clock(checked) {
                // Matches to check that agree to a frame through the timecode confirm each other. One alone is one match.
                own[key] = found
                if found.members.count == 1 { tentative.insert(key) }
            } else {
                for n in checked where sources[n].weak { groups[key]![n].check = nil }
            }
        }
        let ranked = own.sorted { ($0.value.members.count, -$0.key) > ($1.value.members.count, -$1.key) }
        let shared: Double
        // (A drifting clock has no one offset: the steady ones say where the sound sits, when there are any.)
        let steady = ranked.filter { $0.value.slope == 0 }
        if let agreed = consensus((steady.isEmpty ? ranked : steady).map(\.value.value), tolerance: 1.0 / 25) {
            shared = agreed.value
        } else if sound.flatMap(\.clips).contains(where: { $0.method == .audio && !$0.locked }) {
            // shortcut: timecode that no sound ties to the sound placed: sound first; a flash check could tie them.
            return nil
        } else {
            shared = 0
        }
        var cameras = cameras
        var placed = Set<String>()
        for (key, sources) in groups {
            // A camera with sound whose clock its sound didn't confirm, while other cameras' is: not taken to be theirs (a
            // camera that isn't jam-synced, an action camera's own clock). Its clips go by their sound below, else their clock
            // time. (One without sound can't be checked: its timecode is taken as jam-synced, as before.)
            if key != -1, own[key] == nil, !own.isEmpty, sources.contains(where: { cameras[$0.c].clips[$0.i].hasAudio }) { continue }
            // (Without sound, nothing confirms it's on the others' clock: placed, but to check, and only when its own clock
            // (its dates less its timecode) agrees with a confirmed camera's; a timecode another clock wrote isn't used.)
            let unverified = key != -1 && own[key] == nil && !own.isEmpty
            if unverified {
                func relation(_ list: [Source]) -> Double? {
                    let values = list.compactMap { s -> Double? in
                        let clip = cameras[s.c].clips[s.i]
                        return clip.clockFromFile ? nil : clip.created.map { $0.timeIntervalSince1970 - s.value }
                    }
                    return values.isEmpty ? nil : median(values)
                }
                if let mine = relation(sources) {
                    let confirmed = own.compactMap { k, agreed -> Double? in
                        guard k != -1, let list = groups[k] else { return nil }
                        return relation(agreed.members.map { list[$0] })
                    }
                    let slack = 120 + (sources.map { cameras[$0.c].clips[$0.i].duration }.max() ?? 0)
                    if !confirmed.contains(where: { abs($0 - mine) <= slack }) { continue }
                }
            }
            let half = frame(sources) / 2
            // What stands behind this clock: its own sound checks, and those of the other clocks it runs with (jam-synced).
            // One check alone is one sound match: if that's false, every clip of the camera would follow it. To check.
            // And a clock is only known as far as its checks reach: they agree to a frame over the time they span, so a clip
            // further from the nearest of them than that (half an hour at least) may be a frame out or more. To check.
            let jammed = own[key].map { $0.slope == 0 && abs($0.value - shared) < 1.0 / 25 } ?? false
            var checkedAt = (own[key]?.members ?? []).map { sources[$0].value }
            if jammed {
                for (other, agreed) in own where other != key && other != -1 && key != -1 && agreed.slope == 0 && abs(agreed.value - shared) < 1.0 / 25 {
                    checkedAt += agreed.members.compactMap { groups[other]?[$0].value }
                }
            }
            // (Not the slates: a slate read in two frames is taken as it reads, as before.)
            let lone = key != -1 && own[key] != nil && checkedAt.count < 2
            let reach = max((checkedAt.max() ?? 0) - (checkedAt.min() ?? 0), 1800)
            // Its offset from the timeline's timecode, where the source was taken (a drifting clock's, at its date).
            func expected(_ source: Source) -> Double? {
                own[key].map { $0.value + $0.slope * ((date(source) ?? $0.at) - $0.at) }
            }
            func offset(_ source: Source) -> Double {
                let offset = (expected(source) ?? shared) - shared
                return abs(offset) < half && own[key]?.slope ?? 0 == 0 ? 0 : offset
            }
            // Each camera's clock against its timecode (its recording date less its timecode), from its confirmed clips: a clip
            // that doesn't fit is another day, a record-run take or a misread slate, not placed by it. Timecode past midnight
            // is unwrapped by it. (A clock in another time zone is one offset for the camera: it still fits.)
            var relations: [Int: [Double]] = [:]
            for m in own[key]?.members ?? [] {
                if let created = cameras[sources[m].c].clips[sources[m].i].created { relations[sources[m].c, default: []].append(created.timeIntervalSince1970 - sources[m].value) }
            }
            // Its timecode as a clock only through the takes it ran through (see clockRuns): a take in a run none of its
            // sound-checked clips is in isn't placed by it (by its sound below, else shown at its clock's rough place).
            let runs = key == -1 ? [:] : clockRuns(sources.map { cameras[$0.c].clips[$0.i] })
            let checkedRuns = Set((own[key]?.members ?? []).compactMap { runs[cameras[sources[$0].c].clips[sources[$0].i].id] })
            for (n, var source) in sources.enumerated() where !cameras[source.c].clips[source.i].locked {
                if Set(runs.values).count > 1, let run = runs[cameras[source.c].clips[source.i].id], !checkedRuns.contains(run) { continue }
                if own[key]?.members.contains(n) != true, let created = cameras[source.c].clips[source.i].created, let known = relations[source.c] {
                    let expected = median(known), raw = created.timeIntervalSince1970 - source.value
                    let day = ((raw - expected) / 86400).rounded()
                    guard abs(raw - day * 86400 - expected) <= 1800 + cameras[source.c].clips[source.i].duration else { continue }
                    source.value += day * 86400
                }
                placed.insert("\(source.c)/\(source.i)")
                // (Its sound against a clock two or more checks agree on, that its own date says ran through to this take (the time
                // from a checked take to it is the same by timecode and by date, within 3 s): the sound is the odd one out, a
                // track played before. By its timecode, to check.)
                var ranThrough = false
                if let check = source.check, let agreed = own[key], agreed.members.count >= 2, !agreed.members.contains(n), abs(check - (expected(source) ?? agreed.value)) > 5 {
                    let clip = cameras[source.c].clips[source.i]
                    ranThrough = agreed.members.contains { m in
                        let other = cameras[sources[m].c].clips[sources[m].i]
                        guard let a = other.created, let b = clip.created, !other.clockFromFile, !clip.clockFromFile else { return false }
                        func off(_ gap: Double) -> Double { abs((b.timeIntervalSince(a) - gap).remainder(dividingBy: 86400)) }
                        let gap = source.value - sources[m].value
                        return off(gap) <= 3 || off(gap + clip.duration - other.duration) <= 3
                    }
                }
                if !ranThrough, let check = source.check, let agreed = own[key], !agreed.members.contains(n), abs(check - (expected(source) ?? agreed.value)) > half * 2,
                   let by = heard(source.c, source.i) {
                    // Its timecode jumped: by its sound.
                    cameras[source.c].clips[source.i].start = by.start! - shared
                    cameras[source.c].clips[source.i].drift = by.drift
                    cameras[source.c].clips[source.i].method = .audio
                    cameras[source.c].clips[source.i].confidence = by.confidence
                    continue
                }
                let offset = offset(source)
                cameras[source.c].clips[source.i].start = source.value + offset
                cameras[source.c].clips[source.i].method = key == -1 ? .slate : offset == 0 ? .timecode : .timecodeOffset
                // A slate read once only (no second frame agreeing) and nothing heard to confirm it: to check.
                // (So is one that may count 23.976 or 24, nothing telling which.)
                let once = key == -1 && (cameras[source.c].clips[source.i].shown.filter(\.agrees).count < 2 || cameras[source.c].clips[source.i].slateOther != nil)
                // (Checked by its own sound: surest. Not checked itself: as sure as its camera's clock, at most.)
                let far = key != -1 && !checkedAt.isEmpty && (checkedAt.map { abs($0 - source.value) }.min() ?? 0) > reach
                cameras[source.c].clips[source.i].confidence = unverified ? 0.6 : ranThrough || tentative.contains(key) ? 0.65 : source.check != nil ? 0.95 : once ? 0.5
                    : lone || far ? 0.65 : offset != 0 ? 0.85 : 0.8
            }
        }
        // (Days the timeline covers: a clip only its sound put there, unsure and from another day, is left to place by hand.)
        let days = placed.compactMap { key -> Date? in
            let parts = key.split(separator: "/").compactMap { Int($0) }
            return cameras[parts[0]].clips[parts[1]].created
        }
        for c in cameras.indices {
            for i in cameras[c].clips.indices where !placed.contains("\(c)/\(i)") && !cameras[c].clips[i].locked {
                guard let by = sound[c].clips[i].start else { continue }
                if sound[c].clips[i].confidence < 0.7, let created = cameras[c].clips[i].created, !days.isEmpty,
                   !days.contains(where: { abs($0.timeIntervalSince(created)) < sameDay }) { continue }
                cameras[c].clips[i].start = by - shared
                cameras[c].clips[i].drift = sound[c].clips[i].drift
                cameras[c].clips[i].method = sound[c].clips[i].method
                cameras[c].clips[i].confidence = sound[c].clips[i].confidence
            }
        }
        return cameras
    }

    /// Slates whose clip alone can't tell 23.976 from 24 (29.97 from 30…): the reading its own sound puts where the other
    /// slates' sound puts theirs; else the count every other slate was read in; else the first reading stays (to check).
    static func resolveSlates(_ cameras: inout [SyncCamera], sound: [SyncCamera]) {
        let all = cameras.indices.flatMap { c in cameras[c].clips.indices.map { (c, $0) } }
        // Where its sound put it (sure matches only, as byTimecode).
        func heard(_ c: Int, _ i: Int) -> Double? {
            let clip = sound[c].clips[i]
            return clip.start != nil && (clip.locked || (clip.method == .audio && clip.confidence >= 0.7)) ? clip.start : nil
        }
        let sure = all.filter { cameras[$0.0].clips[$0.1].slate != nil && cameras[$0.0].clips[$0.1].slateOther == nil }
        let reference = consensus(sure.compactMap { c, i in heard(c, i).map { $0 - cameras[c].clips[i].slate! } }, tolerance: 1.0 / 25)?.value
        let kinds = Set(sure.compactMap { cameras[$0.0].clips[$0.1].slateNTSC })
        for (c, i) in all {
            guard let first = cameras[c].clips[i].slate, let other = cameras[c].clips[i].slateOther else { continue }
            var pick: Double?
            if let reference, let start = heard(c, i) {
                let frame = 1 / max(cameras[c].clips[i].fps, 1)
                pick = abs(start - first - reference) < frame ? first : abs(start - other - reference) < frame ? other : nil
            }
            if pick == nil, kinds.count == 1, let own = cameras[c].clips[i].slateNTSC { pick = kinds.first == own ? first : other }
            guard let pick else { continue }
            if pick == other { cameras[c].clips[i].slateNTSC?.toggle() }
            cameras[c].clips[i].slate = pick
            cameras[c].clips[i].slateOther = nil
        }
    }

    // MARK: Timecode on a sound track

    /// A clip's LTC: its timecode from now on (it is the timecode the shoot was jammed to), and its sound read without that
    /// channel (a clip whose only sound is LTC has no sound to match by).
    static func useLTC(_ found: LTC.Found, on clip: inout SyncClip) {
        clip.timecode = found.reading.seconds
        clip.dropFrame = found.reading.drop
        clip.timecodeFromSound = true
        if let layout = clip.audioLayout, found.stream < layout.count { clip.ltcChannel = layout.prefix(found.stream).reduce(0, +) + found.channel + 1 }
        if let map = found.soundMap { clip.soundMap = map } else { clip.hasAudio = false; clip.soundMap = nil }
    }

    // MARK: Recorder rollover

    /// A sound recorder's next file continues the take (it split at a size limit): it starts where
    /// the one before ends, by timecode (BWF) or, without, by its date and a name in common.
    /// A drone's too (it splits a long take at a size limit): the next file's fine clock starts where the one before ends.
    static func rollsOver(_ a: SyncClip, _ b: SyncClip) -> Bool {
        guard a.duration > 0, a.file.deletingLastPathComponent() == b.file.deletingLastPathComponent() else { return false }
        // (Not across a lens switch: a new file there too, after a gap, often another size or rate; nor across power-ons.)
        if a.hasVideo, b.hasVideo, let x = a.clockWall, let y = b.clockWall {
            return abs(y - (x + a.duration)) < 0.1 && a.width == b.width && a.height == b.height && abs(a.fps - b.fps) < 0.01 && a.powerOn == b.powerOn
        }
        guard !a.hasVideo, !b.hasVideo else { return false }
        if let x = a.timecode, let y = b.timecode {
            // (Record-run timecode carries on across a pause too: the files' own dates must also follow on.)
            if let p = a.created, let q = b.created, abs(q.timeIntervalSince(p) - a.duration) > 10 { return false }
            // (Past midnight timecode starts over.)
            return abs((y - (x + a.duration)).remainder(dividingBy: 86400)) < 0.05
        }
        guard let x = a.created, let y = b.created, !a.clockFromFile, !b.clockFromFile else { return false }
        return abs(y.timeIntervalSince(x) - a.duration) < 2 && a.name.prefix(4).uppercased() == b.name.prefix(4).uppercased()
    }

    /// Two clips whose own dates (in the files) overlap, whether the camera dates a take at its start or at its end: not one
    /// camera's (a folder with two phones' clips, both IMG_…).
    static func clash(_ a: SyncClip, _ b: SyncClip) -> Bool {
        guard a.hasVideo, b.hasVideo, !a.clockFromFile, !b.clockFromFile, let x = a.created?.timeIntervalSince1970, let y = b.created?.timeIntervalSince1970 else { return false }
        return min(x + a.duration, y + b.duration) - max(x, y) > 2 && min(x, y) - max(x - a.duration, y - b.duration) > 2
    }

    /// One camera (known by its serial number, its card or its letter: not a folder, which may hold two cameras' clips)
    /// doesn't record two clips at once: of two of its clips placed over each other, however they were placed, the less sure
    /// isn't kept (both when neither is surer). A clip held or set by hand stays.
    static func checkOverlaps(_ cameras: inout [SyncCamera]) {
        for c in cameras.indices where ["serial:", "card:", "letter:"].contains(where: cameras[c].key.hasPrefix) {
            let before = cameras[c].clips
            func sure(_ clip: SyncClip) -> Double { clip.locked || clip.method == .manual ? 2 : clip.confidence }
            for a in before.indices where before[a].start != nil && sure(before[a]) < 2 {
                if before.indices.contains(where: { b in b != a && overlap(before[a], before[b]) > 1 && sure(before[b]) >= sure(before[a]) }) {
                    cameras[c].clips[a].confidence = min(cameras[c].clips[a].confidence, 0.3)
                }
            }
        }
    }

    /// A recorder's split files as one continuous lane: each piece right after the one before, from the
    /// surest placed piece of the take (a piece held by hand stays, the ones after it follow it).
    static func joinRollovers(_ cameras: inout [SyncCamera]) {
        for c in cameras.indices where cameras[c].isSoundRecorder || cameras[c].clips.contains(where: \.clockFine) {
            var runs: [[Int]] = []
            for i in cameras[c].clips.indices {
                if let last = runs.last?.last, rollsOver(cameras[c].clips[last], cameras[c].clips[i]) { runs[runs.count - 1].append(i) } else { runs.append([i]) }
            }
            for run in runs where run.count > 1 {
                func sure(_ i: Int) -> Double { let clip = cameras[c].clips[i]; return clip.locked ? 2 : clip.confidence }
                guard let anchor = run.filter({ cameras[c].clips[$0].start != nil }).max(by: { sure($0) < sure($1) }), let at = run.firstIndex(of: anchor) else { continue }
                func follow(_ i: Int, from k: Int, after: Bool) {
                    guard !cameras[c].clips[i].locked, let start = cameras[c].clips[k].start else { return }
                    // (Placed surely by its own sound: that stays.)
                    if cameras[c].clips[i].method == .audio, cameras[c].clips[i].confidence >= 0.7 { return }
                    let from = cameras[c].clips[k], drift = from.drift
                    cameras[c].clips[i].start = after ? start + from.duration * (1 + drift) : start - cameras[c].clips[i].duration * (1 + drift)
                    cameras[c].clips[i].drift = drift
                    cameras[c].clips[i].method = from.method
                    // (Following on by its date alone, to 2 s: where it is to a frame isn't known. To check.)
                    let exact = (from.timecode != nil && cameras[c].clips[i].timecode != nil) || (from.clockWall != nil && cameras[c].clips[i].clockWall != nil)
                    cameras[c].clips[i].confidence = exact ? from.confidence : min(from.confidence, 0.65)
                    cameras[c].clips[i].rough = nil
                }
                for n in run.indices.dropFirst(at + 1) { follow(run[n], from: run[n - 1], after: true) }
                for n in stride(from: at - 1, through: 0, by: -1) { follow(run[n], from: run[n + 1], after: false) }
            }
        }
    }

    // MARK: Clock time

    /// A drone's clips by how long it had been on (`uptime`): each power-on's clips, every lens, on one clock to the µs. Its
    /// flight logs, where there are any, say where that power-on sits on the drone's clock (their median: a log's ms jump a
    /// frame); else the clips' dates, to a second (shared by the power-on's clips, so they still lie right against each other,
    /// marked `powerOn`: never held against another power-on's). A power-on is told by its date less its uptime (within 3 s:
    /// the next power-on is minutes later at least). Run again, it gives the same.
    static func sessionClocks(_ cameras: inout [SyncCamera]) {
        for c in cameras.indices {
            let timed = cameras[c].clips.indices.filter { cameras[c].clips[$0].uptime != nil && cameras[c].clips[$0].created != nil && cameras[c].clips[$0].hasVideo }
            func on(_ i: Int) -> Double { cameras[c].clips[i].created!.timeIntervalSince1970 - cameras[c].clips[i].uptime! }
            var sessions: [[Int]] = []
            for i in timed.sorted(by: { on($0) < on($1) }) {
                if let last = sessions.last?.last, on(i) - on(last) < 3 { sessions[sessions.count - 1].append(i) } else { sessions.append([i]) }
            }
            for session in sessions {
                let logged = session.filter { cameras[c].clips[$0].clockWall != nil && cameras[c].clips[$0].powerOn == nil }
                let base = logged.isEmpty ? (on(session[0]) * 1000).rounded() / 1000 : median(logged.map { cameras[c].clips[$0].clockWall! - cameras[c].clips[$0].uptime! })
                for i in session {
                    cameras[c].clips[i].clockWall = base + cameras[c].clips[i].uptime!
                    cameras[c].clips[i].powerOn = logged.isEmpty ? base : nil
                }
            }
        }
    }

    /// Where a clip's clock time puts it (a hint, never a sync), with its camera's clock offset
    /// from its placed clips (a wrong clock or time zone is one offset), else, if `shared`, the other cameras'.
    /// shortcut: a camera that dates its files at the end of a take has offsets that vary with take length.
    static func clockHint(_ cameras: [SyncCamera], _ c: Int, _ i: Int, shared: Bool) -> Double? {
        let clip = cameras[c].clips[i]
        guard let created = clip.created?.timeIntervalSince1970 else { return nil }
        func offsets(_ camera: SyncCamera) -> [Double] {
            camera.clips.compactMap { k in
                guard let start = k.start, let date = k.created, k.clockFromFile == clip.clockFromFile else { return nil }
                return start - date.timeIntervalSince1970
            }
        }
        let own = offsets(cameras[c])
        // (A clock that jumped (a battery change) or dates takes unevenly isn't a hint: it would rule the right place out.)
        let longest = cameras[c].clips.filter { $0.start != nil }.map(\.duration).max() ?? 0
        if own.count >= 2, own.max()! - own.min()! > 300 + longest { return nil }
        if !own.isEmpty { return created + median(own) }
        let others = cameras.map(offsets).filter { !$0.isEmpty }.map(median)
        return shared && !others.isEmpty ? created + median(others) : nil
    }

    /// Where a camera's fine clock (see `clockWall`) puts a clip, from its clips placed surely (by hand, held, or 0.7 and up;
    /// never one placed by the clock itself): the nearest one's place less its clock, between two of them their offsets
    /// drawn through. Nothing when two sure clips disagree (two frames at 25, and 100 ppm of the time between them for a
    /// clock running fast or slow), or the nearest is over three hours away.
    /// Where a clip's own clock comes from when it's another power-on's without a flight log: only clips of the same power-on
    /// hold against it (see `powerOn`).
    /// A clock that jumped (a battery change, the controller reconnecting, a clock set again) shows as sure clips in runs that
    /// disagree: each run places what lies within it, or beyond it away from the others, when two clips or more agree on it
    /// (one alone may be the clip placed wrong). Between two runs (where it jumped isn't known): nothing. Within one power-on's
    /// own clock nothing can jump: runs that disagree there place nothing.
    /// A lane whose clips overlap by their clocks holds two devices (two drones in one folder): no clock place at all.
    static func clockPlace(_ camera: SyncCamera, _ clip: SyncClip) -> (start: Double, from: SyncClip)? {
        guard let wall = clip.clockWall else { return nil }
        var latest = -Double.infinity
        for timed in camera.clips.filter({ $0.clockWall != nil }).sorted(by: { $0.clockWall! < $1.clockWall! }) {
            if timed.clockWall! < latest - 1 { return nil }
            latest = max(latest, timed.clockWall! + timed.duration)
        }
        let anchors = camera.clips.filter { $0.id != clip.id && $0.start != nil && $0.clockWall != nil && $0.method != .clock && $0.powerOn == clip.powerOn
            && ($0.locked || $0.method == .manual || $0.confidence >= 0.7) }.sorted { $0.clockWall! < $1.clockWall! }
        func offset(_ a: SyncClip) -> Double { a.start! - a.clockWall! }
        var runs: [[SyncClip]] = []
        for a in anchors {
            if let run = runs.last, run.allSatisfy({ abs(offset($0) - offset(a)) <= 0.08 + 1e-4 * (a.clockWall! - $0.clockWall!) }) { runs[runs.count - 1].append(a) } else { runs.append([a]) }
        }
        guard var use = runs.first else { return nil }
        if runs.count > 1 {
            guard clip.powerOn == nil, let k = runs.firstIndex(where: { $0.first!.clockWall! <= wall && wall <= $0.last!.clockWall! })
                    ?? (wall < runs[0].first!.clockWall! ? 0 : wall > runs.last!.last!.clockWall! ? runs.count - 1 : nil),
                  runs[k].count >= 2 else { return nil }
            use = runs[k]
        }
        let before = use.last { $0.clockWall! <= wall }, after = use.first { $0.clockWall! > wall }
        guard let nearest = [before, after].compactMap({ $0 }).min(by: { abs($0.clockWall! - wall) < abs($1.clockWall! - wall) }),
              abs(nearest.clockWall! - wall) <= 3 * 3600 else { return nil }
        var shift = offset(nearest)
        if let before, let after { shift = offset(before) + (offset(after) - offset(before)) * (wall - before.clockWall!) / (after.clockWall! - before.clockWall!) }
        return (wall + shift, nearest)
    }

    /// A camera's clips nothing placed, by its fine clock from the ones placed surely: to check (0.5), never sure. Not one
    /// that would then overlap another of its clips (a camera doesn't record two at once: the clock is off there).
    static func placeByClock(_ cameras: inout [SyncCamera]) {
        for c in cameras.indices {
            let camera = cameras[c]
            for i in camera.clips.indices where camera.clips[i].start == nil && !camera.clips[i].locked {
                guard let place = clockPlace(camera, camera.clips[i]) else { continue }
                let end = place.start + camera.clips[i].duration
                if cameras[c].clips.contains(where: { o in o.id != camera.clips[i].id && o.start != nil && min(end, o.end!) - max(place.start, o.start!) > 1 }) { continue }
                cameras[c].clips[i].start = place.start
                cameras[c].clips[i].drift = 0
                cameras[c].clips[i].method = .clock
                cameras[c].clips[i].confidence = 0.5
                cameras[c].clips[i].clockFrom = place.from.file.deletingPathExtension().lastPathComponent
                cameras[c].clips[i].rough = nil
            }
        }
    }

    /// The sound matches near where the clock puts a clip (all of them if none is near, or there's no clock).
    static func narrowed(_ matches: [Match], hint: Double?, window: Double = 600) -> [Match] {
        guard let hint else { return matches }
        let near = matches.filter { abs($0.start - hint) < window }
        return near.isEmpty ? matches : near
    }

    // MARK: Timecode slates

    /// Timecode shown to the camera (a slate app, a smart slate, burned-in: big HH:MM:SS:FF digits): what it
    /// reads at the clip's first frame (half a shown frame later: a frame shows the one begun before it),
    /// and every reading. Quick: a frame at the start and near the end, a dozen where one shows a timecode,
    /// two readings at least. `thorough`: a frame every 2 s through the first and last 10 s (a few in between
    /// if none), a dozen at the first that shows one; one reading is enough (its confidence is low).
    /// The slate's rate: the clip's, half it, 24, 25, 30 (50/60/120 past those), above the highest frame shown, whichever more readings agree on.
    /// On a 23.976/29.97/59.94 camera 24/30/60 count 1001/1000 longer; on another both counts are tried (23.976 first): the one more
    /// readings agree on over the clip (the counts part by a frame in 40 s at 24), else `other` holds the second (see resolveSlates).
    /// RED and Blackmagic RAW frames come from the raw decoder.
    static func slate(_ clip: SyncClip, ffmpeg: String, thorough: Bool = false) async -> (value: Double, shown: [ShownTimecode], other: Double?, ntsc: Bool?)? {
        guard clip.hasVideo, clip.fps > 0 else { return nil }
        return await Task.detached { () -> (value: Double, shown: [ShownTimecode], other: Double?, ntsc: Bool?)? in
            let raw = RawFormats.isRawVideo(clip.file) ? try? openRaw(clip.file) : nil
            defer { raw?.close() }
            if RawFormats.isRawVideo(clip.file) && raw == nil { return nil }
            func frames(_ file: URL, from: Double, count: Int, ffmpeg: String) -> [CGImage] {
                raw.map { CameraSync.frames($0, first: Int((from * clip.fps).rounded(.up)), count: count) } ?? CameraSync.frames(file, from: from, count: count, ffmpeg: ffmpeg)
            }
            let last = max(0, Int(clip.duration * clip.fps) - 1)
            func at(_ seconds: Double) -> Int { min(last, max(0, Int(seconds * clip.fps))) }
            var spots = thorough ? stride(from: 0.0, to: 10, by: 2).map(at) + stride(from: 10.0, to: 0, by: -2).map { at(clip.duration - $0) }
                : [0, at(clip.duration - 1.5)]
            spots = Array(Set(spots)).sorted()
            var readings: [(frame: Int, tc: [Int], drop: Bool)] = []
            func look(_ spots: [Int]) {
                for spot in spots {
                    // (A quarter frame early: ffmpeg starts at the frame there.)
                    let from = spot == 0 ? 0 : (Double(spot) - 0.25) / clip.fps
                    guard let first = frames(clip.file, from: from, count: 1, ffmpeg: ffmpeg).first, let read = readTimecode(first) else { continue }
                    guard !thorough || readings.isEmpty else { readings.append((spot, read.tc, read.drop)); continue }
                    // A dozen frames where a timecode shows (a second's worth at the first: every frame number, or one shown twice):
                    // its readings, and the slate's rate from its highest frame number.
                    for (k, image) in frames(clip.file, from: from, count: readings.isEmpty ? 26 : 12, ffmpeg: ffmpeg).enumerated() {
                        if let read = readTimecode(image) { readings.append((spot + k, read.tc, read.drop)) }
                    }
                }
            }
            look(spots)
            if thorough, readings.isEmpty, clip.duration > 25 { look((1...4).map { at(clip.duration * Double($0) / 5) }) }
            guard readings.count >= (thorough ? 1 : 2), let most = readings.map({ $0.tc[3] }).max() else { return nil }
            let own = clip.fps.rounded(), ntsc = abs(clip.fps - own) > 0.01
            // (A 50p camera filming a 25 slate shows each frame twice and never frame 25 or more: at 50 it'd be up to half a second off.)
            var rates: [Double] = []
            // (One timecode on two frames in a row: a slate slower than the camera, a 24 or 23.976 one at 25p, never 25.)
            let seen = Dictionary(readings.map { ($0.frame, $0.tc) }, uniquingKeysWith: { a, _ in a })
            let slower = readings.contains { seen[$0.frame - 1] == $0.tc }
            for rate in [own, own / 2, 24, 25, 30, 50, 60, 120] where rate == rate.rounded() && Double(most) < rate && !rates.contains(rate)
                && (!slower || rate < clip.fps - 0.01) { rates.append(rate) }
            // A slate on a 29.97/59.94 camera counts frames 1001/1000 longer, drop frame or not: whichever more readings agree on
            // (a ; is often read as a :), drop frame on a tie where one showed a ; or .
            let shownDrop = readings.contains(where: \.drop)
            func agreement(_ rate: Double, _ fractional: Bool, _ drop: Bool) -> (value: Double, members: [Int])? {
                var offsets = readings.map { shownSeconds($0.tc, drop: drop, rate: rate, fractional: fractional) - Double($0.frame) / clip.fps }
                // Past midnight.
                if let high = offsets.max() { offsets = offsets.map { high - $0 > 43200 ? $0 + 86400 : $0 } }
                return consensus(offsets, tolerance: 1 / rate)
            }
            // (Ties: the first, the clip's own rate.)
            let family: Set<Double> = [24, 30, 48, 60, 120]
            let tried = rates.flatMap { rate in
                (!family.contains(rate) ? [false] : ntsc ? [true] : [true, false]).flatMap { fractional in
                    (fractional ? [shownDrop, !shownDrop] : [false]).compactMap { drop in agreement(rate, fractional, drop).map { (rate, fractional, drop, $0) } }
                }
            }
            guard let (rate, fractional, drop, agreed) = tried.max(by: { $0.3.members.count < $1.3.members.count }), agreed.members.count >= (thorough ? 1 : 2) else { return nil }
            // The other count at this rate agreeing as much: too short a clip to tell.
            let other = ntsc ? nil : tried.first { $0.0 == rate && $0.1 != fractional && $0.3.members.count == agreed.members.count }
            let members = Set(agreed.members)
            let shown = readings.enumerated().map { k, reading in
                ShownTimecode(frame: reading.frame, text: timecodeText(reading.tc, drop: drop && fractional), agrees: members.contains(k))
            }
            return (agreed.value + 0.5 / rate, shown, other.map { $0.3.value + 0.5 / rate }, family.contains(rate) ? fractional : nil)
        }.value
    }

    /// A shown timecode in seconds: whole seconds and frames at an integer `rate`; with `fractional` (29.97,
    /// 59.94) counted in frames of 1001/1000 longer, drop frame skipping the frame numbers drop frame skips.
    static func shownSeconds(_ tc: [Int], drop: Bool, rate: Double, fractional: Bool) -> Double {
        let whole = (tc[0] * 60 + tc[1]) * 60 + tc[2]
        guard fractional else { return Double(whole) + Double(tc[3]) / rate }
        let base = Int(rate)
        var frames = whole * base + tc[3]
        if drop, base % 30 == 0 {
            let minutes = tc[0] * 60 + tc[1]
            frames -= base / 15 * (minutes - minutes / 10)
        }
        return Double(frames) * 1001 / (rate * 1000)
    }

    static func timecodeText(_ tc: [Int], drop: Bool) -> String {
        String(format: "%02d:%02d:%02d", tc[0], tc[1], tc[2]) + (drop ? ";" : ":") + String(format: "%02d", tc[3])
    }

    /// `count` frames from `from` seconds, small and grey.
    static func frames(_ file: URL, from: Double, count: Int, ffmpeg: String) -> [CGImage] {
        let width = 960, height = 540, size = width * height
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-v", "error", "-ss", String(from), "-i", file.path, "-an", "-map", "0:v:0", "-frames:v", String(count),
                             "-vf", "scale=\(width):\(height),format=gray", "-f", "rawvideo", "-"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return stride(from: 0, to: data.count - size + 1, by: size).compactMap { offset in
            guard let provider = CGDataProvider(data: data.subdata(in: offset..<offset + size) as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }

    /// `count` frames of a raw clip from frame `first`, through its decoder, as `frames` gives them (small and grey).
    static func frames(_ raw: RawSource, first: Int, count: Int, width: Int = 960, height: Int = 540) -> [CGImage] {
        var scale = 1
        while scale < 8, raw.info.height / (scale * 2) >= height { scale *= 2 }
        return (first..<min(first + count, raw.info.frames)).compactMap { index in
            (try? raw.displayFrame(index, scale: scale, settings: RawSettings())).flatMap { gray($0, width: width, height: height)?.makeImage() }
        }
    }

    /// A picture drawn grey at a size (8 bits a pixel, no padding).
    static func gray(_ image: CGImage, width: Int, height: Int) -> CGContext? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    /// The timecode a picture shows in big digits, if any: [hours, minutes, seconds, frames], and whether it's drop frame (; or . before the frames).
    static func readTimecode(_ image: CGImage) -> (tc: [Int], drop: Bool)? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        for observation in request.results ?? [] {
            for candidate in observation.topCandidates(3) {
                if let tc = parseTimecode(candidate.string) { return (tc, candidate.string.last { !$0.isNumber && !$0.isWhitespace }.map { ";.".contains($0) } ?? false) }
            }
        }
        return nil
    }

    /// Eight digits and nothing but separators between them ("10:00:51:03", "10 00 51 03") as a valid timecode.
    static func parseTimecode(_ text: String) -> [Int]? {
        guard !text.contains(where: \.isLetter) else { return nil }
        let digits = text.compactMap(\.wholeNumberValue)
        guard digits.count == 8 else { return nil }
        let parts = stride(from: 0, to: 8, by: 2).map { digits[$0] * 10 + digits[$0 + 1] }
        return parts[0] < 24 && parts[1] < 60 && parts[2] < 60 && parts[3] < 120 ? parts : nil
    }

    /// Clips that show a slate, synced: the slate times at their places must agree; the frames off where they don't.
    static func checkSlates(_ cameras: inout [SyncCamera]) {
        let shown = cameras.indices.flatMap { c in cameras[c].clips.indices.filter { cameras[c].clips[$0].slate != nil && cameras[c].clips[$0].start != nil }.map { (c, $0) } }
        let values = shown.map { cameras[$0.0].clips[$0.1].slate! - cameras[$0.0].clips[$0.1].start! }
        guard shown.count >= 2, let agreed = consensus(values, tolerance: 1.0 / 25) else { return }
        for (k, (c, i)) in shown.enumerated() {
            let frames = abs(values[k] - agreed.value) * max(cameras[c].clips[i].fps, 1)
            if frames > 1.5 { cameras[c].clips[i].slateOff = Int(frames.rounded()) }
        }
    }

    // MARK: Sound delay

    /// Placed by its own sound (or by a place its sound gave its camera): where its sound lines up, not its picture.
    static func bySoundPlace(_ clip: SyncClip, audioFirst: Bool) -> Bool {
        clip.method == .audio || clip.method == .timecodeOffset || (audioFirst && clip.method == .timecode)
    }

    /// For the self-tests: how each sound-delay piece came out.
    nonisolated(unsafe) static var delayTrace: (@Sendable (String) -> Void)?

    /// Sound travel delay: a camera far from the stage hears it late (343 m a second: 34 m, 0.1 s), so placed by its sound its
    /// picture is that much early. Each camera placed by sound has its picture matched with the reference camera's (the one
    /// with the most sure picture) on the light changes both saw, in up to six pieces of 20 s where they overlap (the
    /// reference's pieces read first: no changes there, nothing more read). Sure pieces only, by byLight's sure rules: the best
    /// place 0.45 or more within 0.6 s, nothing else there half as good, its own light not repeating (a strobe, a loop), six of
    /// its changes or more landing on the reference's, half of them; the gaps' mean the last fraction of a frame. A camera's
    /// delay: three sure pieces or more agreeing to half a frame (two of three of its sure pieces), twelve changes in all, their
    /// median, 0 to 0.3 s (100 m); else nothing moves. Its clips placed by sound move by it (`soundShift`), held clips stay.
    /// Light compares pictures with pictures only, so a delay is relative: the zero is the reference camera when its place
    /// isn't by sound (timecode: true to its picture already), else the nearest camera measured, taken as at the stage (the
    /// reference itself moves when another is nearer). A recorder's sound (the desk's: no delay) stays the sound.
    /// shortcut: only against the reference camera; chain through the other cameras if shows need it.
    static func correctSoundDelay(_ cameras: inout [SyncCamera], options: Options, held: [UUID: Double]) async {
        defer {
            for c in cameras.indices { for i in cameras[c].clips.indices { if let start = held[cameras[c].clips[i].id] { cameras[c].clips[i].start = start } } }
        }
        let step = AudioFeatures.step, length = 20.0, margin = 0.7, reach = 60
        func sure(_ clip: SyncClip) -> Bool { clip.start != nil && clip.hasVideo && clip.fps > 0 && clip.confidence >= 0.7 && clip.method != .light && clip.method != .flashes }
        func sound(_ clip: SyncClip) -> Bool { bySoundPlace(clip, audioFirst: options.audioFirst) }
        let known = cameras
        func footage(_ c: Int) -> Double { known[c].clips.filter(sure).map(\.duration).reduce(0, +) }
        guard let r = known.indices.filter({ footage($0) > 0 }).max(by: { footage($0) < footage($1) }) else { return }
        let measured = known.indices.filter { $0 != r && known[$0].clips.contains { sure($0) && sound($0) } }
        guard !measured.isEmpty else { return }
        struct Piece { var c: Int; var x: SyncClip; var r: SyncClip; var at: Double }
        var chosen: [Piece] = []
        for c in measured {
            var all: [Piece] = []
            for x in known[c].clips where sure(x) && sound(x) {
                for o in known[r].clips where sure(o) {
                    let lo = max(x.start!, o.start!) + 1, hi = min(x.end!, o.end!) - 1
                    for at in stride(from: lo, through: hi - length, by: length) { all.append(Piece(c: c, x: x, r: o, at: at)) }
                }
            }
            let n = min(all.count, 6)
            chosen += (0..<n).map { all[$0 * all.count / n] }
        }
        let pieces = chosen
        guard !pieces.isEmpty else { return }
        @Sendable func reference(_ k: Int) async -> (first: Double, luma: [[Float]])? {
            let p = pieces[k]
            return Task.isCancelled ? nil : await light(p.r.file, from: max(0, (p.at - margin - p.r.start!) / (1 + p.r.drift)), length: length + 2 * margin, fps: p.r.fps,
                                                        ffmpeg: options.ffmpeg, cache: options.cache)
        }
        func lit(_ found: (first: Double, luma: [[Float]])?) -> Bool { found.map { lightEvents(changes($0.luma).first ?? []).count >= 3 } ?? false }
        // Three of the reference's pieces first (its first, middle and last): no light changes in any, a shoot without them,
        // nothing more read.
        let byTime = pieces.indices.sorted { (pieces[$0].at, $0) < (pieces[$1].at, $1) }
        let probe = Array(Set([byTime[0], byTime[byTime.count / 2], byTime[byTime.count - 1]])).sorted()
        var theirs = [(first: Double, luma: [[Float]])?](repeating: nil, count: pieces.count)
        for (k, found) in zip(probe, await each(probe, width: options.width, reference)) { theirs[k] = found }
        guard probe.contains(where: { lit(theirs[$0]) }), !Task.isCancelled else { return }
        let rest = pieces.indices.filter { !probe.contains($0) }
        for (k, found) in zip(rest, await each(rest, width: options.width, reference)) { theirs[k] = found }
        let lit = pieces.indices.filter { lit(theirs[$0]) }
        guard !lit.isEmpty, !Task.isCancelled else { return }
        let mine = await each(lit, width: options.width) { k in
            Task.isCancelled ? nil : await light(pieces[k].x.file, from: max(0, (pieces[k].at - pieces[k].x.start!) / (1 + pieces[k].x.drift)), length: length,
                                                 fps: pieces[k].x.fps, ffmpeg: options.ffmpeg, cache: options.cache)
        }
        /// A clip's light changes laid on the timeline from `origin` (`count` values), and those that stand out.
        func laid(_ clip: SyncClip, _ found: (first: Double, luma: [[Float]]), origin: Double, count: Int) -> (values: [[Float]], events: [(t: Double, up: Bool)])? {
            let change = changes(found.luma), frame = 1 / clip.fps
            guard change.count == 2 else { return nil }
            var values = [[Float]](repeating: [Float](repeating: 0, count: count), count: 2)
            for channel in 0..<2 {
                for (k, value) in change[channel].enumerated() where value != 0 { lay(value, from: clip.time(found.first + Double(k) * frame)! - origin, frame: frame, into: &values[channel]) }
            }
            return (values, lightEvents(change[0]).map { (clip.time(found.first + Double($0.frame) * frame)!, $0.up) })
        }
        // Each sure piece: how much later its picture lies on the reference's than its sound put it, and how many changes agree.
        var found: [Int: [(delay: Double, changes: Int)]] = [:]
        for (k, read) in zip(lit, mine) {
            let p = pieces[k], zero = Int((margin / step).rounded()), count = Int((length / step).rounded())
            guard let read, let their = theirs[k], let a = laid(p.r, their, origin: p.at - margin, count: Int(((length + 2 * margin) / step).rounded())),
                  let b = laid(p.x, read, origin: p.at, count: count), let scores = normalizedCorrelation(a.values, b.values, minOverlap: count) else { continue }
            let allowed = scores.values.indices.filter { abs($0 + scores.firstLag - zero) <= reach }
            guard let top = allowed.max(by: { scores.values[$0] < scores.values[$1] }) else { continue }
            let best = scores.values[top]
            let rival = allowed.filter { abs($0 - top) > 10 }.map { scores.values[$0] }.max() ?? 0
            let echo = normalizedCorrelation(b.values, b.values, minOverlap: count / 2).map { own in
                own.values.indices.filter { abs($0 + own.firstLag) > 10 }.map { own.values[$0] }.max() ?? 0
            } ?? 1
            let coarse = Double(top + scores.firstLag - zero) * step
            var gaps: [Double] = []
            for event in b.events {
                let t = event.t + coarse
                if let nearest = a.events.filter({ abs($0.t - t) < 0.1 && $0.up == event.up }).min(by: { abs($0.t - t) < abs($1.t - t) }) { gaps.append(nearest.t - t) }
            }
            let middle = gaps.isEmpty ? 0 : median(gaps)
            // (Each camera sees a change at its next frame, half a frame late on average: the gaps' mean less half the frames'
            // difference is the true one, whatever the two rates.)
            let agreeing = gaps.filter { abs($0 - middle) <= 0.5 * (1 / p.x.fps + 1 / p.r.fps) }
            let delay = coarse + (agreeing.isEmpty ? 0 : agreeing.reduce(0, +) / Double(agreeing.count)) - 0.5 * (1 / p.r.fps - 1 / p.x.fps)
            let strong = best >= 0.45 && rival < best * 0.5 && echo < 0.5 && agreeing.count >= 6 && agreeing.count * 2 >= b.events.count
            delayTrace?(String(format: "%@ at %.1f: best %.3f rival %.3f echo %.3f changes %d agreeing %d, delay %.4f%@", p.x.name, p.at, best, rival, echo, b.events.count,
                               agreeing.count, delay, strong ? " sure" : ""))
            if strong { found[p.c, default: []].append((delay, agreeing.count)) }
        }
        var relative: [Int: (delay: Double, sure: Double)] = [:]
        for (c, list) in found where list.count >= 3 {
            let middle = median(list.map(\.delay)), fps = known[c].clips.first(where: sure)?.fps ?? 25
            let agree = list.filter { abs($0.delay - middle) <= 0.5 / fps }
            guard agree.count >= 3, agree.count * 3 >= list.count * 2, agree.map(\.changes).reduce(0, +) >= 12 else { continue }
            let delay = median(agree.map(\.delay))
            if abs(delay) <= 0.3 { relative[c] = (delay, Double(agree.count) / Double(list.count)) }
        }
        let nearest = relative.min { ($0.value.delay, $0.key) < ($1.value.delay, $1.key) }
        let reference = known[r].clips.filter(sure).allSatisfy(sound)
        let base = reference ? min(0, nearest?.value.delay ?? 0) : 0
        var delays = relative.mapValues { (delay: $0.delay - base, sure: $0.sure) }.filter { (0...0.3).contains($0.value.delay) }
        if base < 0, let nearest { delays[r] = (-base, nearest.value.sure) }
        // (Under a hundredth of a second is no delay: nothing moves.)
        for (c, delay) in delays where delay.delay >= 0.01 {
            cameras[c].soundDelay = delay.delay
            cameras[c].soundDelaySure = delay.sure
            for i in cameras[c].clips.indices where !cameras[c].clips[i].locked && cameras[c].clips[i].start != nil && sound(cameras[c].clips[i]) {
                cameras[c].clips[i].start! += delay.delay
                cameras[c].clips[i].soundShift = delay.delay
            }
        }
    }

    // MARK: Flashes and light changes

    /// Each frame's brightness, small and grey (32×18): the whole picture's, then 12 regions' (4 across, 3 down), from about
    /// `from` seconds for `length` (nil: to the end), and the clip time of its first frame. Kept in the sync's cache.
    static func light(_ file: URL, from: Double = 0, length: Double? = nil, fps: Double, ffmpeg: String, cache: SyncCache? = nil) async -> (first: Double, luma: [[Float]])? {
        let rate = fps > 0 ? fps : 25
        // (Read from half a frame before one: the first frame then is that one, whatever rounding ffmpeg does.)
        let index = from > 0 ? Int((from * rate).rounded(.down)) + 1 : 0, start = index > 0 ? (Double(index) - 0.5) / rate : 0
        let first = Double(index) / rate
        let key = file.path + "|light|" + String(format: "%d-%.2f", index, length ?? -1)
        if let kept = cache?.heard(key), kept.count == 13 { return (first, kept) }
        let found = await Task.detached { () -> [[Float]]? in
            let size = 32 * 18
            var frames: [[Float]] = []
            func add(_ pixel: (Int) -> UInt8) {
                var row = [Float](repeating: 0, count: 13)
                for y in 0..<18 {
                    for x in 0..<32 {
                        let value = Float(pixel(y * 32 + x))
                        row[0] += value
                        row[1 + (y / 6) * 4 + x / 8] += value
                    }
                }
                row[0] /= Float(size)
                for k in 1..<13 { row[k] /= 48 }
                frames.append(row)
            }
            if RawFormats.isRawVideo(file) {
                // Every frame through the raw decoder at its smallest (a frame it can't decode keeps the last value).
                // shortcut: one decoder, frame by frame; decode several at once (raw.another()) if long raw takes are too slow.
                guard let raw = try? openRaw(file) else { return nil }
                defer { raw.close() }
                var scale = 1
                while scale < 8, raw.info.height / (scale * 2) >= 18 { scale *= 2 }
                let last = length.map { min(raw.info.frames, index + Int(($0 * rate).rounded(.up))) } ?? raw.info.frames
                for k in index..<max(index, last) {
                    if let image = try? raw.displayFrame(k, scale: scale, settings: RawSettings()), let context = gray(image, width: 32, height: 18), let bytes = context.data {
                        let pixels = bytes.bindMemory(to: UInt8.self, capacity: size)
                        add { pixels[$0] }
                    } else if let previous = frames.last {
                        frames.append(previous)
                    } else {
                        frames.append([Float](repeating: 0, count: 13))
                    }
                }
            } else {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpeg)
                // (The Mac's video decoder where it can: a drone's 4K HEVC in a quarter of the processor time, the same picture;
                // ffmpeg decodes it itself where that can't.)
                // (One filter thread: a picture scaled to 32×18 then reads four times as fast from a small file, as fast from 4K.)
                process.arguments = ["-nostdin", "-v", "error", "-filter_threads", "1", "-hwaccel", "videotoolbox"] + (start > 0 ? ["-ss", String(start)] : []) + ["-i", file.path]
                    + (length.map { ["-t", String($0)] } ?? []) + ["-an", "-map", "0:v:0", "-fps_mode", "passthrough", "-vf", "scale=32:18,format=gray", "-f", "rawvideo", "-"]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return nil }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                data.withUnsafeBytes { bytes in
                    for offset in stride(from: 0, to: data.count - size + 1, by: size) { add { bytes[offset + $0] } }
                }
            }
            guard frames.count >= 2 else { return nil }
            return (0..<13).map { k in frames.map { $0[k] } }
        }.value
        guard let found else { return nil }
        cache?.keep(key, found)
        return (first, found)
    }

    /// How much brighter each frame is than the one before (only brighter), in units of the
    /// clip's usual change: a flash, a strobe or pyro stands out as a big number.
    static func rises(_ luma: [Float]) -> [Float] {
        guard luma.count >= 2 else { return [] }
        var rises = [Float](repeating: 0, count: luma.count)
        for k in 1..<luma.count { rises[k] = max(0, luma[k] - luma[k - 1]) }
        let usual = median(luma.indices.dropFirst().map { Double(abs(luma[$0] - luma[$0 - 1])) })
        return rises.map { $0 / Float(usual + 0.5) }
    }

    static func flashes(_ file: URL, ffmpeg: String) async -> [Float]? {
        await light(file, fps: 25, ffmpeg: ffmpeg).map { rises($0.luma[0]) }
    }

    /// The light changing, frame to frame, signed (darker below 0), in units of the clip's usual change, ±20 at most: the
    /// whole picture's, and the regions' middle one (the middle six of the twelve: a light that changes the whole scene moves
    /// them all, someone walking past only one or two). What a drone and a camera on the ground both see of a stage's lights,
    /// whatever each films of it.
    static func changes(_ luma: [[Float]]) -> [[Float]] {
        guard luma.count == 13, let count = luma.first?.count, count >= 2 else { return [] }
        var whole = [Float](repeating: 0, count: count), middle = [Float](repeating: 0, count: count)
        for k in 1..<count {
            whole[k] = luma[0][k] - luma[0][k - 1]
            let moved = (1..<13).map { luma[$0][k] - luma[$0][k - 1] }.sorted()
            middle[k] = moved[3..<9].reduce(0, +) / 6
        }
        return [whole, middle].map { values in
            let usual = Float(median(values.dropFirst().map { Double(abs($0)) })) + 0.5
            return values.map { max(-20, min(20, $0 / usual)) }
        }
    }

    /// The frames a light change stands out at (over 4 of its usual change, larger than either frame beside it), with its sign.
    static func lightEvents(_ change: [Float]) -> [(frame: Int, up: Bool)] {
        change.indices.filter { k in
            abs(change[k]) > 4 && (k == 0 || abs(change[k]) >= abs(change[k - 1])) && (k == change.count - 1 || abs(change[k]) > abs(change[k + 1]))
        }.map { ($0, change[$0] > 0) }
    }

    /// Each frame over the time it shows (cameras' frames fall at different moments), at 100 values a second from `t`; signed:
    /// the larger change.
    static func lay(_ value: Float, from t: Double, frame: Double, into values: inout [Float]) {
        let step = AudioFeatures.step
        let a = Int((t / step).rounded()), b = max(Int(((t + frame) / step).rounded()), a + 1)
        guard a < values.count, b > 0 else { return }
        for index in max(a, 0)..<min(b, values.count) where abs(value) > abs(values[index]) { values[index] = max(-30, min(value, 30)) }
    }

    /// For the self-tests: how each light-change match came out.
    nonisolated(unsafe) static var lightTrace: (@Sendable (String) -> Void)?

    /// Clips with a picture but no place yet, matched on the light the synced cameras saw: first their flashes (the rises in
    /// brightness at 100 values a second, the best place, then the median gap between matching flashes for the last fraction
    /// of a frame); where that doesn't place them surely, every change of light (stage lights, an LED wall, a blackout: up
    /// and down, the whole picture and its regions), matched as sound is.
    /// shortcut: only the two synced cameras with the most footage are looked at; add more if a show needs it.
    static func placeByFlashes(_ cameras: inout [SyncCamera], options: Options, unmatched: Set<UUID> = []) async {
        // In rounds, within the budget: first what it affords (see lightRound for which first), then the clips whose camera's
        // fine clock now says where to within seconds (a clip of it just placed surely), a short look each. A clip is looked
        // at once, and once more when its fine clock then says where.
        var budget = lightBudget, tried: [UUID: Bool] = [:]
        while budget > 0, !Task.isCancelled, let spent = await lightRound(&cameras, options: options, unmatched: unmatched, budget: budget, tried: &tried) {
            budget -= spent
        }
    }

    /// How much picture placing by light may decode in one sync, in seconds of HD (see `decodeCost`): about an hour.
    nonisolated(unsafe) static var lightBudget = 3600.0

    /// What decoding `seconds` of a clip's picture costs, in seconds of HD: a smaller picture less (by its pixels, a twentieth
    /// at least: a proxy or a tiny picture decodes in next to no time), HD and larger as HD (what the budget was set by), a
    /// clip on a share four times (it's read over the network).
    static func decodeCost(_ clip: SyncClip, seconds: Double) -> Double {
        let pixels = Double(clip.width * clip.height)
        return seconds * (pixels > 0 ? min(1, max(0.05, pixels / 2_073_600)) : 1) * (SoundCopy.isRemote(clip.file) ? 4 : 1)
    }

    /// One round of `placeByFlashes`: what it spent of the budget, nil when there's nothing more to look at.
    private static func lightRound(_ cameras: inout [SyncCamera], options: Options, unmatched: Set<UUID>, budget: Double, tried: inout [UUID: Bool]) async -> Double? {
        let step = AudioFeatures.step
        /// The frames a clip's flashes start at, those on their own only (no other within 0.45 s): a strobe's flashes all
        /// look alike, and one period off fits as well.
        func alone(_ rises: [Float], fps: Double) -> [Int] {
            let onsets = rises.indices.filter { rises[$0] > 8 && ($0 == 0 || rises[$0 - 1] <= 8) }
            return onsets.indices.filter { n in
                (n == 0 || Double(onsets[n] - onsets[n - 1]) / fps > 0.45) && (n == onsets.count - 1 || Double(onsets[n + 1] - onsets[n]) / fps > 0.45)
            }.map { onsets[$0] }
        }
        let decodable = { (clip: SyncClip) in clip.hasVideo }
        let known = cameras
        let references = known.indices
            .filter { c in known[c].clips.contains { $0.start != nil && $0.method != .flashes && $0.method != .light && decodable($0) } }
            .sorted { a, b in
                let length = { (c: Int) in known[c].clips.filter { $0.start != nil }.map(\.duration).reduce(0, +) }
                return length(a) > length(b)
            }
            .prefix(2)
        guard !references.isEmpty else { return nil }
        // Each clip waiting with where its clock puts it: the reference clips' stretches as far as it's then looked for (see
        // byFlashes and byLight; a clip dated by its file alone, half an hour), a minute with its camera's fine clock; one
        // without a clock: all of the synced footage.
        /// Not placed, or placed by light to check (looked at again once its camera's fine clock says where).
        func open(_ clip: SyncClip) -> Bool {
            clip.hasVideo && !clip.locked && (clip.start == nil || (clip.method == .light || clip.method == .flashes) && clip.confidence < 0.7)
        }
        var waiting: [(clip: SyncClip, window: ClosedRange<Double>, exact: Bool, group: String?)] = [], unclocked = Set<UUID>()
        for c in known.indices {
            for (i, clip) in known[c].clips.enumerated() where open(clip) && decodable(clip) {
                // (Its camera's fine clock says where to within seconds: only the reference clips right there.)
                let exact = clockPlace(known[c], clip)?.start
                if let before = tried[clip.id], before || exact == nil { continue }
                let hint = exact ?? clockHint(known, c, i, shared: true)
                // (No clock to say where, and its own sound matched nothing here: a place along everything would be a guess,
                // and costs all of the synced footage.)
                if hint == nil, unmatched.contains(clip.id) { continue }
                let reach = exact != nil ? 60.0 : clip.clockFromFile ? 1800 : 600 + clip.duration + 1
                if hint == nil { unclocked.insert(clip.id) }
                // (A fine clock (a flight log, a power-on's counter) that doesn't say where yet: one of its clips placed surely
                // places the others within seconds.)
                let group = exact != nil || clip.clockWall == nil ? nil : "\(c) \(clip.powerOn.map { "\($0)" } ?? "log")"
                waiting.append((clip, hint.map { ($0 - reach)...($0 + clip.duration + reach) } ?? -Double.infinity...Double.infinity, exact != nil, group))
            }
        }
        guard !waiting.isEmpty else { return nil }
        /// Each reference clip only where the chosen clips' windows fall on it (and a second either side): a stretch for each
        /// run of windows that overlap (two clips far apart on one long take: two short stretches, not all between them).
        func spans(_ chosen: [Int]) -> [(clip: SyncClip, from: Double, length: Double?)] {
            var spans: [(clip: SyncClip, from: Double, length: Double?)] = []
            let windows = chosen.map { waiting[$0].window }.sorted { $0.lowerBound < $1.lowerBound }
            for c in references {
                for clip in known[c].clips {
                    guard let start = clip.start, let end = clip.end, decodable(clip) else { continue }
                    var runs: [ClosedRange<Double>] = []
                    for window in windows where window.overlaps(start...end) {
                        if let last = runs.last, window.lowerBound <= last.upperBound + 2 { runs[runs.count - 1] = last.lowerBound...max(last.upperBound, window.upperBound) } else { runs.append(window) }
                    }
                    for run in runs {
                        let lo = max(0, (run.lowerBound - start) / (1 + clip.drift) - 1), hi = min(clip.duration, (run.upperBound - start) / (1 + clip.drift) + 1)
                        guard hi > lo else { continue }
                        spans.append((clip, lo, lo <= 0 && hi >= clip.duration ? nil : hi - lo))
                    }
                }
            }
            return spans
        }
        // (A clip looked at before was decoded whole then: it's remembered.)
        func cost(_ chosen: [Int]) -> Double {
            spans(chosen).reduce(0.0) { $0 + decodeCost($1.clip, seconds: $1.length ?? $1.clip.duration - $1.from) }
                + chosen.filter { tried[waiting[$0].clip.id] == nil }.reduce(0.0) { $0 + decodeCost(waiting[$1].clip, seconds: waiting[$1].clip.duration) }
        }
        // Each that still fits: first those their fine clock places within seconds, then one clip of each fine clock that
        // doesn't say where yet (the longest that fits: the most light to go by; placed surely, it places the others, looked
        // at next round; else another of them is), then the narrowest (its clock, none: looked for along everything). The
        // rest: placed by its camera's fine clock, or by hand.
        func rank(_ k: Int) -> (Int, Double, String) {
            let width = waiting[k].window.upperBound - waiting[k].window.lowerBound
            return waiting[k].exact ? (0, width, waiting[k].clip.path) : waiting[k].group != nil ? (1, -waiting[k].clip.duration, waiting[k].clip.path) : (2, width, waiting[k].clip.path)
        }
        var chosen: [Int] = [], spent = 0.0, groups = Set<String>()
        for k in waiting.indices.sorted(by: { rank($0) < rank($1) }) {
            if let group = waiting[k].group, groups.contains(group) { continue }
            let more = cost(chosen + [k])
            guard more <= budget else { continue }
            chosen.append(k)
            spent = more
            if let group = waiting[k].group { groups.insert(group) }
        }
        let decode = spans(chosen)
        lightTrace?(String(format: "light: %d waiting (%d without a clock: %@), %d looked at, %d reference spans, %.0f of %.0f s to decode",
                           waiting.count, unclocked.count, waiting.filter { unclocked.contains($0.clip.id) }.map(\.clip.name).joined(separator: " "),
                           chosen.count, decode.count, spent, budget))
        guard !chosen.isEmpty else { return nil }
        for k in chosen { tried[waiting[k].clip.id] = waiting[k].exact }
        guard !decode.isEmpty else { return spent }
        let wanted = decode + chosen.map { (clip: waiting[$0].clip, from: 0.0, length: Double?.none) }
        let began = Date()
        defer { lightTrace?(String(format: "light: round took %.1f s", Date().timeIntervalSince(began))) }
        let read = await each(wanted, width: options.width) { item in
            Task.isCancelled ? nil : await light(item.clip.file, from: item.from, length: item.length, fps: item.clip.fps, ffmpeg: options.ffmpeg, cache: options.cache)
        }
        var lightOf: [UUID: [(first: Double, luma: [[Float]])]] = [:]
        for (item, found) in zip(wanted, read) { if let found { lightOf[item.clip.id, default: []].append(found) } }
        lightTrace?(String(format: "light: decoded in %.1f s", Date().timeIntervalSince(began)))
        var events: [Double] = []
        var placed: [(clip: SyncClip, first: Double, rises: [Float], changes: [[Float]])] = []
        var changeEvents: [(t: Double, up: Bool, frame: Double)] = []
        for c in references {
            for clip in cameras[c].clips where clip.start != nil && decodable(clip) {
                for found in lightOf[clip.id] ?? [] {
                    let rises = rises(found.luma[0]), changes = changes(found.luma)
                    placed.append((clip, found.first, rises, changes))
                    for k in alone(rises, fps: clip.fps) {
                        if let t = clip.time(found.first + Double(k) / clip.fps) { events.append(t) }
                    }
                    for event in lightEvents(changes[0]) {
                        if let t = clip.time(found.first + Double(event.frame) / clip.fps) { changeEvents.append((t, event.up, 1 / clip.fps)) }
                    }
                }
            }
        }
        guard !placed.isEmpty else { return spent }
        let origin = placed.compactMap(\.clip.start).min()!
        let length = Int(((placed.compactMap(\.clip.end).max()! - origin) / step).rounded()) + 1
        var timeline = [Float](repeating: 0, count: length)
        var lights = [[Float]](repeating: [Float](repeating: 0, count: length), count: 2)
        var covered = [Int32](repeating: 0, count: length + 1)
        for item in placed {
            for (k, value) in item.rises.enumerated() where value > 0 {
                guard let t = item.clip.time(item.first + Double(k) / item.clip.fps) else { continue }
                lay(value, from: t - origin, frame: 1 / item.clip.fps, into: &timeline)
            }
            guard let from = item.clip.time(item.first), let to = item.clip.time(item.first + Double(item.rises.count) / item.clip.fps) else { continue }
            for index in max(0, Int(((from - origin) / step).rounded()))..<max(0, min(length, Int(((to - origin) / step).rounded()))) { covered[index + 1] = 1 }
            for channel in 0..<2 {
                for (k, value) in item.changes[channel].enumerated() where value != 0 {
                    guard let t = item.clip.time(item.first + Double(k) / item.clip.fps) else { continue }
                    lay(value, from: t - origin, frame: 1 / item.clip.fps, into: &lights[channel])
                }
            }
        }
        for k in 0..<length { covered[k + 1] += covered[k] }
        /// The share of `from..<to` (in values) the synced cameras' picture covers.
        func cover(_ from: Int, _ to: Int) -> Double {
            let a = max(0, min(length, from)), b = max(a, min(length, to))
            return to > from ? Double(covered[b] - covered[a]) / Double(to - from) : 0
        }
        events.sort()
        changeEvents.sort { $0.t < $1.t }
        let coarsest = placed.map { 1 / max($0.clip.fps, 1) }.max() ?? 0.04

        /// By its flashes: where, and how sure.
        func byFlashes(_ c: Int, _ i: Int, _ clip: SyncClip, _ rises: [Float]) -> (start: Double, confidence: Double)? {
            var own = [Float](repeating: 0, count: Int(clip.duration / step) + 1)
            for (k, value) in rises.enumerated() where value > 0 { lay(value, from: Double(k) / clip.fps, frame: 1 / clip.fps, into: &own) }
            let minOverlap = max(own.count / 3, 300)
            // Only near where its clock puts it, when that's known (a light show repeats all night).
            // With its camera's fine clock and a clip of it placed surely: within 5 s of there (fewer places to be wrong at).
            let exact = clockPlace(known[c], clip)?.start
            let hint = exact ?? (clip.clockFromFile ? nil : clockHint(cameras, c, i, shared: true))
            let reach = exact != nil ? 5 : 600 + clip.duration
            // (Only the stretch it could lie on: the same scores there, a long night's timeline not gone through for each clip.)
            let lo = hint.map { max(0, Int((($0 - reach - origin) / step).rounded(.down))) } ?? 0
            let hi = hint.map { min(timeline.count, Int((($0 + reach - origin) / step).rounded(.up)) + own.count) } ?? timeline.count
            // (What's placed is shorter than a third of the clip: it can't overlap enough anywhere, and its true place may not be among those tried.)
            guard hi - lo >= minOverlap, let found = normalizedCorrelation([Array(timeline[lo..<hi])], [own], minOverlap: minOverlap) else { return nil }
            let scores = (firstLag: found.firstLag + lo, values: found.values)
            let allowed = scores.values.indices.filter { k in
                hint.map { abs(origin + Double(k + scores.firstLag) * step - $0) < reach } ?? true
            }
            guard let top = allowed.max(by: { scores.values[$0] < scores.values[$1] }), scores.values[top] > 0.2 else { return nil }
            // (From 0.1 s away: a strobe's next flash, 0.125 s on at 8 Hz, is another place.)
            let second = allowed.filter { abs($0 - top) > 10 }.map { scores.values[$0] }.max() ?? 0
            // A strobe or a steady light cue matches many places about as well: not placed by flashes.
            guard second < scores.values[top] * 0.6 else { return nil }
            var start = origin + Double(top + scores.firstLag) * step
            // Each of its own flashes against the nearest seen by the synced cameras.
            var gaps: [Double] = []
            for k in alone(rises, fps: clip.fps) {
                let t = start + Double(k) / clip.fps
                if let nearest = events.min(by: { abs($0 - t) < abs($1 - t) }), abs(nearest - t) < 0.1 { gaps.append(nearest - t) }
            }
            // At least three of its own flashes (ones on their own) must land on flashes the others saw. With no clock to
            // say roughly where (looked for all along): six that agree to half a frame, and to check at most.
            guard gaps.count >= 3 else { return nil }
            let middle = median(gaps)
            let agreeing = gaps.filter { abs($0 - middle) <= 0.5 / clip.fps }.count
            if unclocked.contains(clip.id), agreeing < 6 { return nil }
            start += middle
            let clarity = Double(1 - max(second, 0) / scores.values[top])
            var confidence = min(1, clarity / 0.4) * min(1, Double(gaps.count) / 4)
            // Sure only on six flashes or more that agree to half a frame, and not when its own sound matched nothing here.
            if agreeing < 6 || unmatched.contains(clip.id) || unclocked.contains(clip.id) { confidence = min(confidence, 0.65) }
            return (start, confidence)
        }

        /// By every change of light (see `changes`), matched like sound: the best place clearly better than any other within
        /// reach (a strobe, a light loop or a show played twice match many places as well: not placed), at least half of the
        /// clip over the synced cameras' picture there, the clip's own changes not repeating themselves, the changes that
        /// stand out landing on the others' to half a frame of each (the median gap: the last fraction of a frame; six and a
        /// third of those over the synced picture), and the clip's pieces, each looked for alone, mostly finding the same place.
        /// Sure (0.85) only with its clock to say where (its camera's fine clock, or a clock whose whole reach the synced
        /// picture covers: else a repeat may lie where nothing was filmed), a best place 0.45 or more, nothing else within reach
        /// half as good, twelve changes that agree (half of those over the synced picture), and three pieces or more that all
        /// agree; else to check (0.6) at most, and never sure when its own sound matched nothing here.
        func byLight(_ c: Int, _ i: Int, _ clip: SyncClip, _ changes: [[Float]]) -> (start: Double, confidence: Double)? {
            let frame = 1 / clip.fps
            var own = [[Float]](repeating: [Float](repeating: 0, count: Int(clip.duration / step) + 1), count: 2)
            for channel in 0..<2 {
                for (k, value) in changes[channel].enumerated() where value != 0 { lay(value, from: Double(k) * frame, frame: frame, into: &own[channel]) }
            }
            let count = own[0].count
            guard count >= 500 else { return nil }
            let exact = clockPlace(known[c], clip)?.start
            let hint = exact ?? (clip.clockFromFile ? nil : clockHint(cameras, c, i, shared: true))
            let reach = exact != nil ? 5 : 600 + clip.duration
            // Only the stretch of the synced picture it could lie on.
            let lo = hint.map { max(0, Int((($0 - reach - origin) / step).rounded(.down))) } ?? 0
            let hi = hint.map { min(length, Int((($0 + reach - origin) / step).rounded(.up)) + count) } ?? length
            guard hi - lo >= count / 2 else { return nil }
            let slice = lights.map { Array($0[lo..<hi]) }
            guard let scores = normalizedCorrelation(slice, own, minOverlap: count / 2) else { return nil }
            func at(_ k: Int) -> Int { lo + k + scores.firstLag }
            let allowed = scores.values.indices.filter { k in hint.map { abs(origin + Double(at(k)) * step - $0) < reach } ?? true }
            guard let top = allowed.filter({ cover(at($0), at($0) + count) >= 0.5 }).max(by: { scores.values[$0] < scores.values[$1] }) else { return nil }
            let best = scores.values[top]
            let rival = allowed.filter { abs($0 - top) > 10 && cover(at($0), at($0) + count) >= 0.25 }.map { scores.values[$0] }.max() ?? 0
            // Its own changes against themselves, moved: a light that repeats (a strobe, a loop) matches itself elsewhere.
            let echo = normalizedCorrelation(own, own, minOverlap: count / 2).map { found in
                found.values.indices.filter { abs($0 + found.firstLag) > 10 }.map { found.values[$0] }.max() ?? 0
            } ?? 1
            var start = origin + Double(at(top)) * step
            // Its changes that stand out, each against the nearest the others saw (the same way: up or down).
            let mine = lightEvents(changes[0])
            var gaps: [(gap: Double, frame: Double)] = []
            for event in mine {
                let t = start + Double(event.frame) * frame
                if let nearest = changeEvents.filter({ abs($0.t - t) < 0.1 && $0.up == event.up }).min(by: { abs($0.t - t) < abs($1.t - t) }) {
                    gaps.append((nearest.t - t, nearest.frame))
                }
            }
            let middle = gaps.isEmpty ? 0 : median(gaps.map(\.gap))
            // (To half a frame of each: each camera sees a change at its next frame, so the gaps spread over both frames.)
            let agreeing = gaps.filter { abs($0.gap - middle) <= 0.5 * (frame + $0.frame) }.count
            // (Out of those where the synced cameras' picture was: another show's changes land near some by chance, not most.)
            let seen = mine.filter { event in let k = Int(((start + Double(event.frame) * frame - origin) / step).rounded()); return cover(k, k + 1) > 0 }.count
            // Its pieces (10 s at least, four at most, each with three changes that stand out), each looked for alone.
            let pieces = min(4, count / 1000)
            var tried = 0, agreed = 0
            if pieces >= 2 {
                let size = count / pieces
                for p in 0..<pieces {
                    let range = (p * size)..<(p == pieces - 1 ? count : (p + 1) * size)
                    guard mine.filter({ range.contains(Int((Double($0.frame) * frame / step).rounded())) }).count >= 3 else { continue }
                    let part = own.map { Array($0[range]) }
                    guard let found = normalizedCorrelation(slice, part, minOverlap: range.count / 2) else { continue }
                    tried += 1
                    let near = found.values.indices.filter { k in
                        let s = lo + k + found.firstLag - range.lowerBound
                        return (hint.map { abs(origin + Double(s) * step - $0) < reach } ?? true) && cover(s + range.lowerBound, s + range.upperBound) >= 0.5
                    }
                    guard let peak = near.max(by: { found.values[$0] < found.values[$1] }) else { continue }
                    if abs(lo + peak + found.firstLag - range.lowerBound - at(top)) <= max(2, Int(((frame + coarsest) / step).rounded())) { agreed += 1 }
                }
            }
            let window = hint.map { cover(Int((($0 - reach - origin) / step).rounded()), Int((($0 + reach + clip.duration - origin) / step).rounded())) } ?? 0
            lightTrace?(String(format: "%@: best %.3f rival %.3f echo %.3f changes %d seen %d agreeing %d of %d, pieces %d of %d, reach %@ covered %.2f, at %.3f",
                               clip.name, best, rival, echo, mine.count, seen, agreeing, gaps.count, agreed, tried, hint == nil ? "all" : exact != nil ? "fine clock" : "clock",
                               window, start + middle))
            guard best >= 0.3, rival < best * 0.6, echo < 0.6, agreeing >= 6, Double(agreeing) >= 0.3 * Double(seen), tried >= 2, agreed * 2 > tried else { return nil }
            start += middle
            let sure = (exact != nil || window >= 0.8) && best >= 0.45 && rival < best * 0.5 && echo < 0.5 && agreeing >= 12 && Double(agreeing) >= 0.5 * Double(seen)
                && tried >= 3 && agreed == tried
                && !unmatched.contains(clip.id) && !unclocked.contains(clip.id)
            return (start, sure ? 0.85 : 0.6)
        }

        for c in cameras.indices {
            for i in cameras[c].clips.indices where open(cameras[c].clips[i]) {
                let clip = cameras[c].clips[i]
                guard decodable(clip), let found = lightOf[clip.id]?.first else { continue }
                var result = byFlashes(c, i, clip, rises(found.luma[0])).map { (start: $0.start, confidence: $0.confidence, method: SyncClip.Method.flashes) }
                if (result?.confidence ?? 0) < 0.7, let light = byLight(c, i, clip, changes(found.luma)) {
                    // (Its flashes and its changes of light are the same light: two places, neither.)
                    if let flash = result, abs(flash.start - light.start) > 1.5 / clip.fps { result = nil }
                    else if light.confidence > result?.confidence ?? 0 { result = (light.start, light.confidence, .light) }
                }
                guard let result, result.confidence > clip.confidence else { continue }
                cameras[c].clips[i].start = result.start
                cameras[c].clips[i].method = result.method
                cameras[c].clips[i].confidence = result.confidence
            }
        }
        return spent
    }
}

/// What syncing keeps between runs: each file's measured sound, and the raw decoders whose sound files are in use.
final class SyncCache: @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [String: [[Float]]] = [:]
    private var sources: [String: RawSource] = [:]
    /// Stretches of sound read for exact matching, by exactly what was asked of ffmpeg (the same file, from, length and
    /// tracks: the same samples), the latest kept up to `readBudget` bytes. The same stretch is asked for again and again
    /// (a clip against each place it may be, round after round): read once.
    private var read: [String: (samples: [Float], used: Int)] = [:]
    private var readBytes = 0, readUse = 0
    static let readBudget = 128 << 20
    /// Whether a read failed for another reason than the file itself (ffmpeg couldn't be started): what was measured then
    /// isn't what the files give, and isn't kept.
    final class ReadFailures: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false
        var any: Bool { lock.withLock { failed } }
        func mark() { lock.withLock { failed = true } }
    }
    @TaskLocal static var failures: ReadFailures?

    /// The sound of a stretch of a file as `AudioFeatures.samples` reads it, kept for the next ask in this sync (or read
    /// as before, without a cache).
    static func samples(of file: URL, options: CameraSync.Options, from: Double, duration: Double, map: [String]?) async throws -> [Float] {
        guard let cache = options.cache,
              let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let date = values.contentModificationDate else {
            do { return try await AudioFeatures.samples(of: file, ffmpeg: options.ffmpeg, from: from, duration: duration, map: map) } catch {
                if !(error is AudioFeatures.Failure) { failures?.mark() }
                throw error
            }
        }
        let key = [file.path, String(from), String(duration), (map ?? []).joined(separator: " "), options.ffmpeg, "\(size)", "\(date.timeIntervalSince1970)"].joined(separator: "|")
        if let known = cache.lock.withLock({ () -> [Float]? in
            guard let entry = cache.read[key] else { return nil }
            cache.readUse += 1
            cache.read[key]?.used = cache.readUse
            return entry.samples
        }) { return known }
        let samples: [Float]
        do { samples = try await AudioFeatures.samples(of: file, ffmpeg: options.ffmpeg, from: from, duration: duration, map: map) } catch {
            if !(error is AudioFeatures.Failure) { failures?.mark() }
            throw error
        }
        let bytes = samples.count * MemoryLayout<Float>.size
        guard bytes <= readBudget / 4 else { return samples }
        cache.lock.withLock {
            if cache.read[key] == nil { cache.readBytes += bytes }
            cache.readUse += 1
            cache.read[key] = (samples, cache.readUse)
            // (The longest unused out first, until it fits.)
            while cache.readBytes > readBudget, let oldest = cache.read.min(by: { $0.value.used < $1.value.used }) {
                cache.readBytes -= oldest.value.samples.count * MemoryLayout<Float>.size
                cache.read[oldest.key] = nil
            }
        }
        return samples
    }

    func heard(_ path: String) -> [[Float]]? {
        if let known = lock.withLock({ heard[path] }) { return known }
        guard let known = Self.remembered(path) else { return nil }
        lock.withLock { heard[path] = known }
        return known
    }
    func keep(_ path: String, _ curves: [[Float]]) {
        lock.withLock { heard[path] = curves }
        Self.remember(path, curves)
    }

    // MARK: Heard before

    /// What a clip sounded like, kept on disk between syncs and launches (by its path, size and date: a file that changed is
    /// listened to again), so a sync again, or with clips added, only listens to what's new. Kept to 1 GB, oldest out first.
    static let rememberedFolder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Pluck/Sync Heard", isDirectory: true)

    static func rememberedFile(_ key: String) -> URL? {
        // (A key is the clip's path, with "|…" for a variant: its sound without a timecode channel.)
        let path = String(key.split(separator: "|", maxSplits: 1).first ?? "")
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let date = values.contentModificationDate else { return nil }
        let name = Insecure.SHA1.hash(data: Data("\(key)|\(size)|\(date.timeIntervalSince1970)".utf8)).map { String(format: "%02x", $0) }.joined()
        return rememberedFolder.appendingPathComponent(name + ".heard")
    }

    /// An exact match worked out before (nil inside: none was found), by both clips' files as they are now.
    static func rememberedFine(_ key: String, files: [URL]) -> (fine: CameraSync.Fine?, Void)? {
        guard let file = fineFile(key, files: files), let data = try? Data(contentsOf: file) else { return nil }
        if data == Data("none".utf8) { return (nil, ()) }
        guard let fine = try? JSONDecoder().decode(CameraSync.Fine.self, from: data) else { return nil }
        return (fine, ())
    }

    static func rememberFine(_ key: String, files: [URL], _ fine: CameraSync.Fine?) {
        guard let file = fineFile(key, files: files) else { return }
        try? FileManager.default.createDirectory(at: rememberedFolder, withIntermediateDirectories: true)
        try? (fine.flatMap { try? JSONEncoder().encode($0) } ?? Data("none".utf8)).write(to: file, options: .atomic)
    }

    private static func fineFile(_ key: String, files: [URL]) -> URL? {
        var stamp = key
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize, let date = values.contentModificationDate else { return nil }
            stamp += "|\(size)|\(date.timeIntervalSince1970)"
        }
        let name = Insecure.SHA1.hash(data: Data(stamp.utf8)).map { String(format: "%02x", $0) }.joined()
        return rememberedFolder.appendingPathComponent(name + ".fine")
    }

    static func remembered(_ key: String) -> [[Float]]? {
        guard let file = rememberedFile(key), let data = try? Data(contentsOf: file), data.count >= 8 else { return nil }
        let channels = Int(data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) })
        let length = Int(data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) })
        guard channels > 0, channels < 64, data.count == 8 + channels * length * 4 else { return nil }
        // (Touched: the oldest are the first to go.)
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        return (0..<channels).map { c in
            data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self)[(2 + c * length)..<(2 + (c + 1) * length)]) }
        }
    }

    static func remember(_ key: String, _ curves: [[Float]]) {
        guard let file = rememberedFile(key), let length = curves.first?.count, curves.allSatisfy({ $0.count == length }) else { return }
        var data = Data()
        withUnsafeBytes(of: UInt32(curves.count)) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(length)) { data.append(contentsOf: $0) }
        for curve in curves { curve.withUnsafeBytes { data.append(contentsOf: $0) } }
        try? FileManager.default.createDirectory(at: rememberedFolder, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        // Kept to 1 GB: the ones used longest ago go.
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let all = ((try? FileManager.default.contentsOfDirectory(at: rememberedFolder, includingPropertiesForKeys: Array(keys))) ?? [])
            .compactMap { url -> (URL, Int, Date)? in
                guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
                return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.2 > $1.2 }
        var total = 0
        for (url, size, _) in all {
            total += size
            if total > 1 << 30 { try? FileManager.default.removeItem(at: url) }
        }
    }

    private static let copying = DispatchSemaphore(value: 2)
    private var copies: [String: URL] = [:]
    private var gates: [String: NSLock] = [:]
    private let copyFolder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-sync-sound-\(UUID().uuidString)", isDirectory: true)

    /// A clip's sound as a file ffmpeg reads: RED and Blackmagic RAW sound written by the raw decoder (once, kept while syncing);
    /// a clip on a network share, its sound fetched into a local file (once, kept while syncing: see SoundCopy).
    func sound(_ clip: SyncClip) -> URL? {
        guard RawFormats.isRawVideo(clip.file) else { return local(clip.file) }
        guard let source = lock.withLock({ sources[clip.path] }) ?? (try? CameraSync.openRaw(clip.file)) else { return nil }
        lock.withLock { sources[clip.path] = source }
        return (try? source.audio()) ?? nil
    }

    private var partCopies: [String: URL] = [:]

    /// Only some times of a clip's sound, fetched off a share (nil for a clip that isn't on one: read where it is).
    func partCopy(_ file: URL, parts: [ClosedRange<Double>]) -> URL? {
        guard SoundCopy.isRemote(file), !RawFormats.isRawVideo(file) else { return nil }
        // (Keyed by the times too: another step asking for other times of the same clip gets its own copy.)
        let key = file.path + "|" + parts.map { String(format: "%.1f-%.1f", $0.lowerBound, $0.upperBound) }.joined(separator: ",")
        if let made = lock.withLock({ partCopies[key] }) { return made }
        Self.copying.wait()
        defer { Self.copying.signal() }
        guard let made = SoundCopy.make(of: file, in: copyFolder, parts: parts) else { return nil }
        lock.withLock { partCopies[key] = made }
        return made
    }

    /// Whether a clip is worth listening to in parts first: on a share, long, its sound in many small pieces there.
    func worthParts(_ clip: SyncClip) -> Bool {
        guard clip.duration >= 1200, !RawFormats.isRawVideo(clip.file), SoundCopy.isRemote(clip.file) else { return false }
        return (SoundCopy.reads(of: clip.file) ?? 0) > 4000
    }

    /// A clip's sound copy if one was made, else the clip itself (see Options.piece).
    func piece(_ clip: SyncClip) -> URL? {
        guard !RawFormats.isRawVideo(clip.file) else { return sound(clip) }
        return lock.withLock { copies[clip.path] } ?? clip.file
    }

    func local(_ file: URL) -> URL {
        let path = file.path
        if let made = lock.withLock({ copies[path] }) { return made }
        guard SoundCopy.isRemote(file) else { return file }
        // One copy per file, made once (two clips asking at once: the second waits for it).
        let gate = lock.withLock { () -> NSLock in
            if let gate = gates[path] { return gate }
            let gate = NSLock(); gates[path] = gate; return gate
        }
        gate.lock()
        defer { gate.unlock() }
        if let made = lock.withLock({ copies[path] }) { return made }
        // Two clips fetched at a time: a share's disks reading eight clips in many places at once slow to a crawl.
        Self.copying.wait()
        defer { Self.copying.signal() }
        let made = SoundCopy.make(of: file, in: copyFolder) ?? file
        lock.withLock { copies[path] = made }
        return made
    }

    /// Lets go of the stretches read for exact matching (a sync's end: they only help within one).
    func forgetReads() { lock.withLock { read = [:]; readBytes = 0 } }

    func clear() {
        forgetReads()
        lock.withLock {
            heard = [:]
            sources.values.forEach { $0.close() }
            sources = [:]
            copies = [:]
            partCopies = [:]
            gates = [:]
        }
        // (Only the copies' own folder: never a clip.)
        try? FileManager.default.removeItem(at: copyFolder)
    }

    deinit { try? FileManager.default.removeItem(at: copyFolder) }

    init() {
        // Sound copies a sync left behind (Pluck quit while it ran): gone after half a day.
        let temporary = FileManager.default.temporaryDirectory
        let old = (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in old where folder.lastPathComponent.hasPrefix("pluck-sync-sound-") {
            let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < Date.now.addingTimeInterval(-12 * 3600) { try? FileManager.default.removeItem(at: folder) }
        }
    }
}

extension DateFormatter {
    /// "2026-05-01T21:04:05+0200": a camera's own date with its time zone.
    static let zoned: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return formatter
    }()
}

extension ISO8601DateFormatter {
    static let withFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
