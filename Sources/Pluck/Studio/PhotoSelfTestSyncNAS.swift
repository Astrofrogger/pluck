import Foundation

extension PhotoSelfTest {
    /// A real project on a network share (its folder in ~/.pluck-test/syncnas.txt, only read): synced as the Sync page does
    /// it, timed per stage, and what came out per camera. Run with the test copy started from a shell that may read the share.
    static func syncNASTest() async {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("sync nas: ffmpeg", false)
        }
        // One dropped folder or file per line; a line starting with "+" is added for a last run only (a sound recording, say).
        guard let lines = try? String(contentsOfFile: NSHomeDirectory() + "/../syncnas.txt", encoding: .utf8).split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }),
              !lines.isEmpty else { return note("sync nas: no folder named in syncnas.txt") }
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true) }
        let started = Date.now
        // Read as the Sync page does: several at once, then its proxy rule (CameraSyncModel.leaveOutProxies, nothing here yet).
        func read(_ dropped: [URL]) async -> [CameraSync.Probe] {
            let found = CameraSync.files(in: dropped)
            let width = found.first.map { SoundCopy.isRemote($0.file) } == true ? min(4, CameraSync.width) : CameraSync.width
            let read = await CameraSync.each(found, width: width) { ($0.file, CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe)) }
            for (file, probe) in read where probe == nil { note("sync nas: couldn't read \(file.path)") }
            return read.compactMap(\.1)
        }
        let all = await read(lines.filter { !$0.hasPrefix("+") && $0 != "?" }.map(url))
        note("sync nas: \(all.count) clips read in \(String(format: "%.1f", Date.now.timeIntervalSince(started))) s")
        let (pairs, aside) = CameraSync.setAside(here: [], new: all.map(\.clip))
        func out(_ clip: SyncClip) -> Bool { aside.contains(clip.id) }
        let left = all.filter { out($0.clip) }, probes = all.filter { !out($0.clip) }
        note("sync nas: \(left.count) proxies left out (\(left.filter { pairs[$0.clip.id] != nil }.count) with their original here): " + left.map(\.clip.path).joined(separator: " | "))
        note("sync nas: kept: " + probes.map { String(format: "%@ %.1f s tc %@%@", $0.clip.path, $0.clip.duration, $0.clip.timecode.map { String(format: "%.2f", $0) } ?? "-", $0.clip.hasAudio ? "" : " no sound") }.joined(separator: " | "))
        // A sync saved beside this media is reopened by the page: which of its clips would then move aside as proxies.
        for folder in lines.filter({ $0 != "?" }).map({ url($0.hasPrefix("+") ? String($0.dropFirst()) : $0) }).flatMap({ [$0, $0.deletingLastPathComponent()] }) {
            guard let saved = CameraSync.load(folder).map({ CameraSync.refreshed($0, ffprobe: ffprobe) }) else { continue }
            let (paired, gone) = CameraSync.setAside(here: saved.cameras.flatMap(\.clips), new: [], reopened: true)
            let stay = saved.cameras.map { camera in var camera = camera; camera.clips.removeAll { gone.contains($0.id) }; return camera }.filter { !$0.clips.isEmpty }
            note("sync nas: saved sync in \(folder.path): \(saved.cameras.count) cameras, \(saved.cameras.flatMap(\.clips).count) clips; reopened: \(gone.count) proxies left out (\(paired.count) with their original), "
                 + "\(stay.count) cameras stay: " + stay.map { "\($0.name) (" + $0.clips.map { "\($0.name) \($0.start.map { String(format: "%.3f", $0) } ?? "-")" }.joined(separator: ", ") + ")" }.joined(separator: " | "))
        }
        // (A line "?": only what's read and left out, no sync.)
        if lines.contains("?") { return }
        var cameras = CameraSync.group(probes)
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
        func report(_ synced: [SyncCamera], _ label: String) {
            for camera in synced {
                let rows = camera.clips.map { clip in
                    "\(clip.name) \(clip.start.map { String(format: "%.5f", $0) } ?? "-") \(clip.method?.rawValue ?? "not synced") \(String(format: "%.3f drift %.7f", clip.confidence, clip.drift))"
                }
                note("sync nas: \(label.isEmpty ? "" : label + ": ")\(camera.name) [\(camera.key)]: " + rows.joined(separator: " | "))
            }
        }
        let (fresh, first) = await run("first sync")
        report(fresh, "first sync")
        var (synced, again) = await run("again")
        let extra = lines.filter { $0.hasPrefix("+") }.map { url(String($0.dropFirst())) }
        if !extra.isEmpty {
            report(synced, "without the added")
            cameras += CameraSync.group(await read(extra))
            synced = await run("with the added").0
        }
        let total = first
        note(String(format: "sync nas: re-sync %.0f s", again))
        note(String(format: "sync nas: done in %.0f s", total))
        report(synced, "")
        let placed = synced.flatMap(\.clips).filter { $0.start != nil }.count
        check("sync nas: synced in under 10 minutes", total < 600, String(format: "%.0f s, %d of %d placed", total, placed, synced.flatMap(\.clips).count))
    }
}
