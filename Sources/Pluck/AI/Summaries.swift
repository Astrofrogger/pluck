import Foundation
import FoundationModels

/// Summaries, key points and chapters from a transcript, written by Apple's on-device language
/// model (local AI, Apple Intelligence). Its context is small, so long transcripts are handled in
/// parts: each part is condensed, then the parts are combined.
@available(macOS 26, *)
enum OnDeviceWriter {
    @Generable
    struct Overview {
        @Guide(description: "A summary of the whole video in 3 to 5 sentences.")
        var summary: String
        @Guide(description: "The most important points, each one short sentence.", .count(3...6))
        var keyPoints: [String]
    }

    @Generable
    struct ChapterPlan {
        @Guide(description: "The topics of this part, in order.", .count(1...8))
        var chapters: [ChapterIdea]
    }

    @Generable
    struct ChapterIdea {
        @Guide(description: "The timestamp of the line where this topic starts, exactly as written in the transcript, like 03:15.")
        var start: String
        @Guide(description: "A short chapter title of at most 6 words.")
        var title: String
    }

    /// Roughly 1,000 words per request leaves room for instructions and the answer.
    private static let wordsPerPart = 1000

    /// The user's language, named in English for the model's instructions ("Dutch").
    private static var userLanguage: String {
        Locale(identifier: "en").localizedString(forLanguageCode: Locale.current.language.languageCode?.identifier ?? "en") ?? "English"
    }

    static func summarize(_ transcript: Transcript, progress: @escaping @Sendable (Double) -> Void) async throws -> (String, [String]) {
        // With speakers known, lines say who's talking, so the summary can too.
        let lines = transcript.hasSpeakers ? transcript.labeled(transcript.cues()).map(\.text) : transcript.cues().map(\.text)
        let parts = chunks(of: lines, size: wordsPerPart)
        let material = try await condensed(parts, progress: progress) { part, index, count in
            let session = LanguageModelSession(instructions: """
                You condense part of a video transcript into short factual notes. \
                Keep names, numbers and conclusions. Write in \(userLanguage).
                """)
            return try await session.respond(to: "Transcript part \(index + 1) of \(count):\n\(part)").content
        }
        let session = LanguageModelSession(instructions: """
            You summarize videos for someone deciding whether to watch them. Be specific and \
            neutral; don't invent anything that isn't in the material. Write in \(userLanguage).
            """)
        let title = transcript.title
        let overview = try await session.respond(
            to: "Video title: \(title)\n\(parts.count > 1 ? "Notes on the video" : "Transcript"):\n\(material)",
            generating: Overview.self)
        progress(1)
        return (overview.content.summary, overview.content.keyPoints)
    }

    /// The parts made into notes that fit one request; the notes of a long video (each part gives some) are condensed
    /// again until they do.
    static func condensed(_ parts: [String], progress: @escaping @Sendable (Double) -> Void = { _ in },
                          note: (_ part: String, _ index: Int, _ count: Int) async throws -> String) async throws -> String {
        var parts = parts
        // (Each round makes them fewer; six is far more than any video needs.)
        for _ in 0..<6 where parts.count > 1 {
            var notes: [String] = []
            try await each(parts) { index, part in
                let made = try await note(part, index, parts.count)
                notes.append(made)
                progress(Double(index + 1) / Double(parts.count + 1))
            }
            // Split up again by line: a note is several.
            parts = chunks(of: notes.flatMap { $0.components(separatedBy: "\n") + [""] }, size: wordsPerPart)
        }
        return (parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Goes over a transcript's parts. One the model refuses (it does for some ordinary subjects)
    /// is left out; only when none worked is there something to report.
    static func each<Part>(_ parts: [Part], _ work: (Int, Part) async throws -> Void) async throws {
        var worked = 0, failure: Error?
        for (index, part) in parts.enumerated() {
            try Task.checkCancellation()
            do {
                try await work(index, part)
                worked += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failure = error
            }
        }
        if worked == 0, let failure { throw failure }
    }

    /// Chapters with real start times: the model only picks among the transcript's own
    /// timestamps, which are then matched back to the exact second.
    static func chapters(_ transcript: Transcript, progress: @escaping @Sendable (Double) -> Void) async throws -> [Transcript.Chapter] {
        let cues = transcript.cues(maxCharacters: 160, maxDuration: 15)
        guard !cues.isEmpty else { return [] }
        let lines = cues.map { "[\(clock($0.start))] \($0.text)" }
        // Smaller parts than for summaries: the model then looks at every topic change closely.
        let parts = chunks(of: lines, size: 400)
        var found: [Transcript.Chapter] = []
        try await each(parts) { index, part in
            let session = LanguageModelSession(instructions: """
                You split a timestamped video transcript into chapters, like the chapters on a \
                YouTube video. Start a new chapter wherever the subject changes; a chapter usually \
                covers one to three minutes, so a part like this has two to four. Use the \
                timestamp of the line where each subject starts. Write the titles in the \
                language of the transcript.
                """)
            let plan = try await session.respond(to: "Transcript:\n\(part)", generating: ChapterPlan.self)
            for idea in plan.content.chapters {
                guard let seconds = Self.seconds(from: idea.start) else { continue }
                // Snap to the nearest real line start.
                let start = cues.min { abs($0.start - seconds) < abs($1.start - seconds) }?.start ?? seconds
                found.append(Transcript.Chapter(start: start, title: idea.title.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            progress(Double(index + 1) / Double(parts.count))
        }
        return tidy(found, duration: transcript.duration ?? cues.last?.end ?? 0)
    }

    /// In order, no near-duplicates (chapters at least 30 s, or 10 % of a short video, apart),
    /// and starting at 0:00 as players expect.
    static func tidy(_ chapters: [Transcript.Chapter], duration: Double) -> [Transcript.Chapter] {
        let minimum = min(30, max(duration * 0.1, 5))
        var result: [Transcript.Chapter] = []
        for chapter in chapters.sorted(by: { $0.start < $1.start }) where !chapter.title.isEmpty {
            if let last = result.last, chapter.start - last.start < minimum { continue }
            result.append(chapter)
        }
        if var first = result.first, first.start > 0 {
            if first.start < minimum { first.start = 0; result[0] = first }
            else { result.insert(Transcript.Chapter(start: 0, title: String(localized: "Intro")), at: 0) }
        }
        return result
    }

    /// Roughly how much of the model's context a line takes, in words. Chinese, Japanese and
    /// Korean are written without (many) spaces, so each of their characters counts as well.
    static func size(of line: String) -> Int {
        let wide = line.unicodeScalars.filter { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value)
            || (0xAC00...0xD7AF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }.count
        return line.split(separator: " ").count + wide
    }

    private static func chunks(of lines: [String], size: Int) -> [String] {
        var parts: [String] = []
        var current: [String] = []
        var count = 0
        for line in lines {
            let words = Self.size(of: line)
            if count + words > size, !current.isEmpty {
                parts.append(current.joined(separator: "\n"))
                current = []
                count = 0
            }
            current.append(line)
            count += words
        }
        if !current.isEmpty { parts.append(current.joined(separator: "\n")) }
        return parts
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func seconds(from clock: String) -> Double? {
        let parts = clock.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}
