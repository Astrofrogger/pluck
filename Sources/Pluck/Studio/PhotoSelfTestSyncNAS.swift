import Foundation
import os

extension PhotoSelfTest {
    /// A real project on a network share (what's dropped in ~/.pluck-test/syncnas.txt, one folder or file per line; only read):
    /// read and synced by the Sync page's own model, timed per stage, and what came out per camera. Nothing is saved beside
    /// the media (everything under /Volumes counts as a camera card here). A line "?": only what's read and left out, no sync.
    /// Run with the test copy started from a shell that may read the share.
    @MainActor static func syncNASTest() async {
        guard let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else { return check("sync nas: ffmpeg", false) }
        guard let lines = try? String(contentsOfFile: NSHomeDirectory() + "/../syncnas.txt", encoding: .utf8).split(separator: "\n")
            .map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }), !lines.isEmpty else { return note("sync nas: no folder named in syncnas.txt") }
        let dropped = lines.filter { $0 != "?" }.map { line -> URL in
            let path = line.hasPrefix("+") ? String(line.dropFirst()) : line
            return URL(fileURLWithPath: path, isDirectory: (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
        }
        CameraSync.testCards = ["/Volumes"]
        defer { CameraSync.testCards = [] }
        // A sync saved beside this media is reopened by the page: which of its clips then move aside as proxies.
        for folder in dropped.flatMap({ [$0, $0.deletingLastPathComponent()] }) {
            guard let saved = CameraSync.load(folder).map({ CameraSync.refreshed($0, ffprobe: ffprobe) }) else { continue }
            let (paired, gone) = CameraSync.setAside(here: saved.cameras.flatMap(\.clips), new: [], reopened: true)
            let stay = saved.cameras.map { camera in var camera = camera; camera.clips.removeAll { gone.contains($0.id) }; return camera }.filter { !$0.clips.isEmpty }
            note("sync nas: saved sync in \(folder.path): \(saved.cameras.count) cameras, \(saved.cameras.flatMap(\.clips).count) clips; reopened: \(gone.count) proxies left out (\(paired.count) with their original), \(stay.count) cameras stay")
        }
        // First as a sync never done before (nothing remembered), then again (as after changing something).
        try? FileManager.default.removeItem(at: SyncCache.rememberedFolder)
        let model = CameraSyncModel()
        /// Waits for the model, and says how long each stage took.
        func wait() async -> (total: TimeInterval, stages: String) {
            let begun = Date.now
            var spent: [CameraSyncModel.Stage: TimeInterval] = [:], last = Date.now
            // (What it says it's doing, each for how long; counters would split one step into many.)
            var said: [(String, Date)] = []
            while model.running, Date.now.timeIntervalSince(begun) < 3600 {
                try? await Task.sleep(for: .milliseconds(50))
                if let stage = model.stage { spent[stage, default: 0] += Date.now.timeIntervalSince(last) }
                last = .now
                if let status = model.status?.replacingOccurrences(of: #"\d+ of \d+"#, with: "#", options: .regularExpression), said.last?.0 != status { said.append((status, .now)) }
            }
            for (k, (text, at)) in said.enumerated() {
                let took = (k + 1 < said.count ? said[k + 1].1 : Date.now).timeIntervalSince(at)
                if took >= 1.5 { note(String(format: "sync nas: · %@ %.1f s (at %.0f s)", text, took, at.timeIntervalSince(begun))) }
            }
            let stages = CameraSyncModel.Stage.allCases.map { String(format: "%@ %.1f s", "\($0)", spent[$0] ?? 0) }.joined(separator: ", ")
            return (Date.now.timeIntervalSince(begun), stages)
        }
        func places() -> [String] {
            model.cameras.flatMap { camera in
                camera.clips.map { clip in
                    "\(camera.name) | \(clip.name) | \(clip.start.map { String(format: "%.5f", $0) } ?? "-") | \(clip.method?.rawValue ?? "not synced") | "
                        + String(format: "%.3f | drift %.7f", clip.confidence, clip.drift) + " | \(clip.quality) | proxy \(clip.proxy.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "-")"
                }
            }
        }
        model.add(dropped)
        let read = await wait()
        note(String(format: "sync nas: read in %.1f s: %d cameras, %d clips, %d proxies left out", read.total, model.cameras.count, model.clips.count, model.proxiesLeftOut.count))
        note("sync nas: left out: " + model.proxiesLeftOut.map(\.clip.name).joined(separator: ", "))
        if let problem = model.problem { note("sync nas: after reading: \(problem)") }
        if lines.contains("?") { return }
        // (How each exact match came out, beside the result: -PluckSyncTrace YES.)
        let traced = OSAllocatedUnfairLock(initialState: [String]())
        if UserDefaults.standard.bool(forKey: "PluckSyncTrace") {
            CameraSync.trace = { line in traced.withLock { $0.append(line) } }
            CameraSync.lightTrace = { line in traced.withLock { $0.append(line) } }
        }
        defer { CameraSync.trace = nil; CameraSync.lightTrace = nil }
        // (A smaller budget for light, as if the footage were larger: -PluckSyncLightBudget 180 for a 32×18 project as HD.)
        let budget = CameraSync.lightBudget
        if let set = UserDefaults.standard.object(forKey: "PluckSyncLightBudget") as? String, let value = Double(set) { CameraSync.lightBudget = value }
        defer { CameraSync.lightBudget = budget }
        model.sync()
        let first = await wait()
        for line in traced.withLock({ $0 }) { note("sync nas: trace: \(line)") }
        note(String(format: "sync nas: first sync %.0f s (%@)", first.total, first.stages))
        let fresh = places()
        for row in fresh { note("sync nas: first sync: \(row)") }
        note("sync nas: says: \((model.problem ?? "-").replacingOccurrences(of: "\n", with: " / ")) · \((model.done ?? "-").replacingOccurrences(of: "\n", with: " / "))")
        model.sync()
        let again = await wait()
        note(String(format: "sync nas: again %.0f s (%@)", again.total, again.stages))
        for (a, b) in zip(fresh, places()) where a != b { note("sync nas: again differs: \(b)") }
        let placed = model.clips.filter { $0.start != nil }.count
        check("sync nas: synced in under 10 minutes", first.total < 600, String(format: "%.0f s, %d of %d placed", first.total, placed, model.clips.count))
        model.clear()
    }
}
