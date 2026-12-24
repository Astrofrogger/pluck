import AppKit
import Foundation

extension AIStudio {
    /// Shorts from several videos, one after the other, each with the moments chosen for it.
    func makeShorts(_ items: [DownloadItem], options: Shorts.Options) {
        for item in items { makeShorts(item, options: options) }
    }

    /// Makes vertical shorts from a video into a "(shorts)" folder next to it: of `reviewed`
    /// moments when the user went through them, otherwise of the best ones found.
    func makeShorts(_ item: DownloadItem, options: Shorts.Options, reviewed: [Shorts.Moment]? = nil) {
        guard #available(macOS 26, *), let file = item.existingFile, item.aiStatus == nil else { return }
        enqueue(item) { [self] in
            item.aiStatus = String(localized: "Preparing…")
            item.aiProgress = nil
            do {
                let transcript = try await existingOrNewTranscript(for: item, file: file, language: options.language)
                item.aiStatus = String(localized: "Choosing the best moments…")
                item.aiProgress = nil
                var moments = reviewed ?? []
                if reviewed == nil { moments = await Shorts.moments(in: transcript, options: options) }
                guard !moments.isEmpty else { throw LocalAI.Failure.noSpeech }
                guard let size = await videoSize(file) else { throw Converting.Failure.noVideo }

                let folder = Converting.outputFolder(in: file.deletingLastPathComponent(),
                                                     name: file.deletingPathExtension().lastPathComponent + String(localized: " (shorts)"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                defer { rmdir(folder.path) }     // (only goes when it's empty: nothing was made)
                for (index, moment) in moments.enumerated() {
                    item.aiStatus = String(localized: "Making short \(index + 1) of \(moments.count)…")
                    item.aiProgress = 0
                    try await renderShort(moment, number: index + 1, from: file, size: size, transcript: transcript,
                                          options: options, into: folder, item: item)
                }
                finishJob(item)
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            } catch {
                failJob(item, error, title: String(localized: "Shorts couldn’t be made from “\(item.title)”"))
            }
        }
    }

    @available(macOS 26, *)
    private func renderShort(_ moment: Shorts.Moment, number: Int, from file: URL, size: (Int, Int), transcript: Transcript,
                             options: Shorts.Options, into folder: URL, item: DownloadItem) async throws {
        let (width, height) = size
        let duration = moment.end - moment.start
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-short-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        // Find the cuts, then frame each shot on its own (steady crop, or the whole picture).
        let cropFraction = (Double(height) * 9 / 16).rounded(.down) / Double(width)
        var cuts: [Double] = []
        if let ffmpegPath = toolPath("ffmpeg") {
            cuts = await Shorts.cuts(in: file, from: moment.start, to: moment.end, ffmpeg: ffmpegPath)
        }
        let shots: [Shorts.Shot]
        if cropFraction >= 0.95 {
            shots = [Shorts.Shot(start: 0, end: duration, framing: .crop(0.5))]     // already vertical
        } else if options.framing == .whole {
            shots = [Shorts.Shot(start: 0, end: duration, framing: .fit)]
        } else {
            shots = await Shorts.shots(file, from: moment.start, to: moment.end, cuts: cuts, cropFraction: cropFraction,
                                       choice: options.framing)
        }
        var captions: URL?
        if let design = options.captions {
            captions = work.appendingPathComponent("captions.ass")
            try Shorts.captionFile(for: moment, transcript: transcript, design: design, cuts: cuts, to: captions!)
        }
        let graph = try Shorts.filterGraph(sourceWidth: width, sourceHeight: height, shots: shots,
                                           commandFile: work.appendingPathComponent("framing.txt"), captions: captions)

        let name = "\(number) - \(Folders.sanitize(moment.title))"
        let output = Converting.outputURL(folder: folder.path, name: name, fileExtension: "mp4")
        try await ffmpeg(Shorts.arguments(moment, of: file, graph: await inSDR(graph, from: file), sound: await soundMaps(file)) + [output.path],
                         failure: Converting.Failure.noVideo, duration: duration, item: item)
    }
}

extension Shorts {
    /// ffmpeg's arguments for one short (the output comes after them), at the video's own frame rate: the apps
    /// take up to 60, and 25 or 50 made into 30 stutters.
    static func arguments(_ moment: Moment, of file: URL, graph: String, sound: [String] = ["-map", "0:a?"]) -> [String] {
        ["-y", "-v", "error", "-progress", "pipe:1", "-nostats",
         "-ss", String(moment.start), "-t", String(moment.end - moment.start), "-i", file.path,
         "-filter_complex", graph, "-map", "[out]"] + sound + [
         "-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p", "-fpsmax", "60",
         "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"]
    }
}
