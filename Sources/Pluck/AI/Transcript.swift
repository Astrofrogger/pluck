import Foundation

/// What was said in a video or song, word by word with timings, made on this Mac by the local
/// speech recognizer. Also holds what local AI later adds: a summary and chapters. Transcripts
/// are stored in Application Support/Pluck/Transcripts, one JSON file each, and are what
/// subtitles, search, summaries and shorts are built from.
struct Transcript: Codable, Identifiable, Sendable {
    struct Word: Codable, Sendable {
        /// Start and end in seconds.
        var s: Double
        var e: Double
        /// As recognised, usually with its leading space (" word").
        var t: String
    }

    struct Chapter: Codable, Sendable, Hashable {
        var start: Double
        var title: String
    }

    var id: String
    var title: String
    var filePath: String
    var sourceURL: String?
    /// BCP-47, e.g. "en-US".
    var language: String
    var duration: Double?
    var created: Date
    /// When this one was picked over the file's other transcripts (another language); nil for the
    /// one made last. (Optional: older versions of Pluck read the file without it.)
    var chosen: Date?
    var words: [Word]
    var summary: String?
    var keyPoints: [String]?
    var chapters: [Chapter]?
    /// Who spoke when (local AI), if speakers were looked for.
    var speakerTurns: [SpeakerTurn]?
    /// Names the user gave the speakers, by number ("1": "Sam").
    var speakerNames: [String: String]?
    /// The passages local AI marked for building a story with.
    var storyBeats: [StoryBeat]?
    /// The transcript (and its summary) translated on this Mac, by language ("en", "nl").
    var translations: [String: Translation]?

    struct Translation: Codable, Sendable {
        struct Line: Codable, Sendable {
            var s: Double
            var e: Double
            var t: String
        }

        var lines: [Line]
        var summary: String?
        var keyPoints: [String]?
    }

    struct SpeakerTurn: Codable, Sendable, Hashable {
        var s: Double
        var e: Double
        /// 1, 2, 3… in the order they first speak.
        var speaker: Int
    }

    /// When it became the file's current transcript.
    var recency: Date { chosen ?? created }
    var text: String { words.map(\.t).joined().trimmingCharacters(in: .whitespaces) }
    var fileURL: URL { URL(fileURLWithPath: filePath) }

    // MARK: - Subtitle cues

    struct Cue: Sendable, Identifiable, Hashable {
        var start: Double
        var end: Double
        var text: String
        /// The words this cue was made from (indices into `words`), for karaoke-style captions.
        var words: Range<Int>
        /// Who says it, when speakers are known.
        var speaker: Int? = nil
        var id: Double { start }
    }

    // MARK: - Speakers

    var hasSpeakers: Bool { !(speakerTurns ?? []).isEmpty }

    /// The speaker of each word: the turn it falls in, or the nearest one close by.
    func wordSpeakers() -> [Int?] {
        guard let turns = speakerTurns, !turns.isEmpty else { return Array(repeating: nil, count: words.count) }
        var result: [Int?] = []
        var last: Int?
        for word in words {
            let middle = (word.s + word.e) / 2
            let inside = turns.first { $0.s <= middle && middle <= $0.e }
            let near = inside ?? turns.min { distance($0, middle) < distance($1, middle) }.flatMap { distance($0, middle) < 1 ? $0 : nil }
            let speaker = near?.speaker ?? last
            result.append(speaker)
            last = speaker
        }
        return result
    }

    private func distance(_ turn: SpeakerTurn, _ time: Double) -> Double {
        time < turn.s ? turn.s - time : (time > turn.e ? time - turn.e : 0)
    }

    /// "Speaker 2", or the name the user gave them.
    func speakerName(_ speaker: Int) -> String {
        if let name = speakerNames?[String(speaker)], !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return String(localized: "Speaker \(speaker)")
    }

    /// The cue's text with "Name: " in front where the speaker changes (for subtitles and the
    /// language model, so it knows who said what).
    func labeled(_ cues: [Cue]) -> [Cue] {
        var previous: Int?
        return cues.map { cue in
            var cue = cue
            if let speaker = cue.speaker, speaker != previous {
                cue.text = "\(speakerName(speaker)): " + cue.text
            }
            previous = cue.speaker ?? previous
            return cue
        }
    }

    /// Words grouped into readable subtitles: at most `maxCharacters`, at most `maxDuration`
    /// seconds, split at pauses and after sentences where possible.
    func cues(maxCharacters: Int = 84, maxDuration: Double = 6) -> [Cue] {
        var cues: [Cue] = []
        var first = 0
        var text = ""
        let speakers = wordSpeakers()
        func close(at index: Int) {
            guard index > first else { return }
            let line = text.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty {
                cues.append(Cue(start: words[first].s, end: words[index - 1].e, text: line, words: first..<index, speaker: speakers[first]))
            }
            first = index
            text = ""
        }
        for (index, word) in words.enumerated() {
            if index > first {
                let previous = words[index - 1]
                let tooLong = text.count + word.t.count > maxCharacters
                let tooSlow = word.e - words[first].s > maxDuration
                let pause = word.s - previous.e > 0.8
                let sentenceEnd = [".", "?", "!", "…"].contains { previous.t.hasSuffix($0) } && text.count > 20
                // A new speaker always starts a new line.
                let newSpeaker = speakers[index] != nil && speakers[index] != speakers[index - 1]
                if tooLong || tooSlow || pause || sentenceEnd || newSpeaker { close(at: index) }
            }
            text += word.t
        }
        close(at: words.count)
        return cues
    }

    /// Breaks a long cue into two balanced lines at the space nearest the middle.
    static func twoLines(_ text: String, longerThan limit: Int = 42) -> String {
        guard text.count > limit else { return text }
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        let before = text[..<middle].lastIndex(of: " ")
        let after = text[middle...].firstIndex(of: " ")
        let split: String.Index? = switch (before, after) {
        case let (b?, a?): text.distance(from: b, to: middle) <= text.distance(from: middle, to: a) ? b : a
        case let (b?, nil): b
        case let (nil, a?): a
        default: nil
        }
        guard let split else { return text }
        return text[..<split] + "\n" + text[text.index(after: split)...]
    }

    // MARK: - Subtitle files

    static func srt(_ cues: [Cue]) -> String {
        cues.enumerated().map { index, cue in
            "\(index + 1)\n\(timestamp(cue.start, comma: true)) --> \(timestamp(cue.end, comma: true))\n\(twoLines(cue.text))\n"
        }.joined(separator: "\n")
    }

    /// "00:01:02,345" (SRT) or "00:01:02.345".
    static func timestamp(_ seconds: Double, comma: Bool = false) -> String {
        let ms = Int((max(seconds, 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, comma ? "," : ".", ms % 1000)
    }

    /// ASS subtitles for burning into the picture. `karaoke` highlights each word as it's spoken
    /// (used for shorts); otherwise plain lower-third subtitles.
    static func ass(_ cues: [Cue], words: [Word], width: Int, height: Int, karaoke: Bool, offset: Double = 0) -> String {
        let size = karaoke ? Int(Double(height) * 0.045) : Int(Double(height) * 0.055)
        let margin = karaoke ? Int(Double(height) * 0.26) : Int(Double(height) * 0.06)
        // Colours are &HAABBGGRR. Karaoke: spoken words turn from white to Pluck pink.
        let primary = karaoke ? "&H006B5CFF" : "&H00FFFFFF"
        let secondary = "&H00FFFFFF"
        var out = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(width)
        PlayResY: \(height)
        WrapStyle: 0
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,\(size),\(primary),\(secondary),&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,\(max(size / 12, 2)),\(max(size / 20, 1)),2,\(width / 12),\(width / 12),\(margin),1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """
        func assTime(_ t: Double) -> String {
            let cs = Int((max(t, 0) * 100).rounded())
            return String(format: "%d:%02d:%02d.%02d", cs / 360_000, cs / 6000 % 60, cs / 100 % 60, cs % 100)
        }
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "{", with: "(").replacingOccurrences(of: "}", with: ")")
        }
        for cue in cues {
            let start = cue.start - offset, end = cue.end - offset
            guard end > 0 else { continue }
            let text: String
            if karaoke {
                // {\kN} = this word lasts N centiseconds; the fill sweeps through each word in turn.
                var line = ""
                var cursor = cue.start
                for index in cue.words {
                    let word = words[index]
                    let lead = max(word.s - cursor, 0)
                    if lead > 0.01 { line += "{\\k\(Int((lead * 100).rounded()))}" }
                    line += "{\\k\(max(Int(((word.e - word.s) * 100).rounded()), 1))}" + escape(word.t).uppercased()
                    cursor = word.e
                }
                text = line.trimmingCharacters(in: .whitespaces)
            } else {
                text = escape(twoLines(cue.text)).replacingOccurrences(of: "\n", with: "\\N")
            }
            out += "Dialogue: 0,\(assTime(start)),\(assTime(end)),Default,,0,0,0,,\(text)\n"
        }
        return out
    }
}

extension Transcript {
    /// The words in `range` corrected to `text` (a misheard word, a name): the stretch keeps its
    /// timing, so captions burned in from it (Shorts, Cutdowns) stay in sync. The same number of
    /// words keep their own timings; otherwise the stretch is shared out by length.
    func correctingWords(_ range: ClosedRange<Int>, to text: String) -> Transcript {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty, range.lowerBound >= 0, range.upperBound < words.count else { return self }
        let old = Array(words[range])
        let lead = String(old[0].t.prefix { $0.isWhitespace })
        var new: [Word] = []
        if tokens.count == old.count {
            new = zip(old, tokens).enumerated().map { i, pair in
                Word(s: pair.0.s, e: pair.0.e, t: (i == 0 ? lead : String(pair.0.t.prefix { $0.isWhitespace })) + pair.1)
            }
        } else {
            let start = old[0].s, end = old[old.count - 1].e
            let total = Double(tokens.reduce(0) { $0 + $1.count })
            var at = start
            for (i, token) in tokens.enumerated() {
                let next = i == tokens.count - 1 ? end : at + (end - start) * Double(token.count) / total
                new.append(Word(s: at, e: next, t: (i == 0 ? lead : " ") + token))
                at = next
            }
        }
        var corrected = self
        corrected.words.replaceSubrange(range, with: new)
        return corrected
    }
}

/// Transcripts on disk.
enum TranscriptStore {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pluck/Transcripts", isDirectory: true)
    }

    static func url(for id: String) -> URL { folder.appendingPathComponent("\(id).json") }

    static func load(_ id: String) -> Transcript? {
        guard let data = try? Data(contentsOf: url(for: id)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Transcript.self, from: data)
    }

    static func save(_ transcript: Transcript) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? encoder.encode(transcript).write(to: url(for: transcript.id), options: .atomic)
        lock.withLock {
            // A new one is the file's current one; saving again (a correction, a summary) changes nothing there.
            if index != nil, index?[transcript.filePath]?.contains(transcript.id) != true {
                index?[transcript.filePath, default: []].insert(transcript.id, at: 0)
            }
            kept[transcript.id] = transcript
        }
        NotificationCenter.default.post(name: didSave, object: transcript.id)
    }

    // MARK: - Finding by file, without reading them all

    /// Which transcripts belong to which file, the current one first (built once by reading them
    /// all, then kept up to date as they're saved), and the last few read.
    nonisolated(unsafe) private static var index: [String: [String]]?
    nonisolated(unsafe) private static var kept: [String: Transcript] = [:]
    private static let lock = NSLock()

    private static func cached(_ id: String) -> Transcript? {
        if let known = lock.withLock({ kept[id] }) {
            if FileManager.default.fileExists(atPath: url(for: id).path) { return known }
            lock.withLock { kept[id] = nil }
            return nil
        }
        guard let transcript = load(id) else { return nil }
        lock.withLock {
            kept[id] = transcript
            if kept.count > 48 { kept.removeValue(forKey: kept.keys.first!) }
        }
        return transcript
    }

    /// Posted with the transcript's id after it's saved (a new summary, chapters…).
    static let didSave = Notification.Name("PluckTranscriptSaved")

    static func all() -> [Transcript] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { load($0.deletingPathExtension().lastPathComponent) }
    }

    /// The current transcript of each file: the one made or chosen last.
    static func current() -> [Transcript] {
        var newest: [String: Transcript] = [:]
        for transcript in all() where newest[transcript.filePath].map({ $0.recency < transcript.recency }) ?? true {
            newest[transcript.filePath] = transcript
        }
        return Array(newest.values)
    }

    /// The transcript of a file, if one was made (from the index: no reading every transcript).
    static func find(forFile path: String) -> Transcript? {
        guard let id = ids(forFile: path).first else { return nil }
        if let transcript = cached(id), transcript.filePath == path { return transcript }
        // Gone or changed since: look again.
        lock.withLock { index = nil }
        return versions(forFile: path).first
    }

    /// Every transcript made of a file (one per spoken language), the current one first.
    static func versions(forFile path: String) -> [Transcript] {
        ids(forFile: path).compactMap(cached).filter { $0.filePath == path }
    }

    private static func ids(forFile path: String) -> [String] {
        if let known = lock.withLock({ index }) { return known[path] ?? [] }
        let built = Dictionary(grouping: all().sorted { $0.recency > $1.recency }, by: \.filePath).mapValues { $0.map(\.id) }
        lock.withLock { index = built }
        return built[path] ?? []
    }

    /// Makes this the file's current transcript, over its others (also after a restart).
    static func choose(_ transcript: Transcript) {
        guard ids(forFile: transcript.filePath).first != transcript.id else { return }
        var transcript = load(transcript.id) ?? transcript
        transcript.chosen = .now
        lock.withLock { index?[transcript.filePath]?.removeAll { $0 == transcript.id } }
        save(transcript)
    }

    /// Changes the transcript as it is on disk now, so words corrected while a long job ran on an
    /// older copy of it are kept.
    static func update(_ transcript: inout Transcript, _ change: (inout Transcript) -> Void) {
        transcript = load(transcript.id) ?? transcript
        change(&transcript)
        save(transcript)
    }
}

/// ffmpeg filter arguments.
enum FFmpegFilter {
    /// A path written so ffmpeg's filter syntax reads it literally.
    static func path(_ url: URL) -> String {
        url.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ":", with: "\\:")
            .replacingOccurrences(of: "'", with: "\\'").replacingOccurrences(of: ",", with: "\\,")
    }
}
