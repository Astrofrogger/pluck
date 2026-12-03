import Foundation

extension PhotoSelfTest {
    /// A real project on a network share (its folder in ~/.pluck-test/syncnas.txt, only read): synced as the Sync page does
    /// it, timed per stage, and what came out per camera. Run with the test copy started from a shell that may read the share.
    static func syncNASTest() async {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("sync nas: ffmpeg", false)
        }
        guard let path = try? String(contentsOfFile: NSHomeDirectory() + "/../syncnas.txt", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return note("sync nas: no folder named in syncnas.txt") }
        let folder = URL(fileURLWithPath: path)
        let started = Date.now
        let probes = CameraSync.files(in: [folder]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe) }
        let cameras = CameraSync.group(probes)
        note("sync nas: \(cameras.count) cameras, \(cameras.flatMap(\.clips).count) clips, read in \(String(format: "%.1f", Date.now.timeIntervalSince(started))) s")
        final class Stages: @unchecked Sendable {
            let lock = NSLock(); var list: [(String, Date)] = []
            func mark(_ text: String) { lock.withLock { if !text.isEmpty, list.last?.0 != text { list.append((text, .now)) } } }
        }
        // First as a sync never done before (nothing remembered), then again (as after changing something).
        try? FileManager.default.removeItem(at: SyncCache.rememberedFolder)
        // Same options as the Sync page (CameraSyncView).
        func run(_ label: String) async -> ([SyncCamera], TimeInterval) {
            let stages = Stages(), cache = SyncCache(), begun = Date.now
            stages.mark("Starting")
            let synced = await CameraSync.sync(cameras, options: .init(ffmpeg: ffmpeg, sound: { cache.sound($0) }, piece: { cache.piece($0) },
                                                                      cache: cache, ffprobe: ffprobe, inParts: { cache.worthParts($0) })) { _, text in
                // Counters ("3 of 11") would split one stage into many lines.
                stages.mark(text.replacingOccurrences(of: #"\d+ of \d+"#, with: "#", options: .regularExpression))
            }
            cache.clear()
            let end = Date.now, list = stages.lock.withLock { stages.list }
            for (k, (text, at)) in list.enumerated() {
                let took = (k + 1 < list.count ? list[k + 1].1 : end).timeIntervalSince(at)
                if took >= 1 { note(String(format: "sync nas: %@ · %@ %.1f s", label, text, took)) }
            }
            let total = end.timeIntervalSince(begun)
            note(String(format: "sync nas: %@ %.0f s", label, total))
            return (synced, total)
        }
        let (_, first) = await run("first sync")
        let (synced, again) = await run("again")
        let total = first
        note(String(format: "sync nas: re-sync %.0f s", again))
        note(String(format: "sync nas: done in %.0f s", total))
        for camera in synced {
            let rows = camera.clips.map { clip in
                "\(clip.name) \(clip.start.map { String(format: "%.2f", $0) } ?? "-") \(clip.method?.rawValue ?? "not synced") \(String(format: "%.2f", clip.confidence))"
            }
            note("sync nas: \(camera.name): " + rows.joined(separator: " | "))
        }
        let placed = synced.flatMap(\.clips).filter { $0.start != nil }.count
        check("sync nas: synced in under 10 minutes", total < 600, String(format: "%.0f s, %d of %d placed", total, placed, synced.flatMap(\.clips).count))
    }
}
