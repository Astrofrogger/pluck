import Foundation

extension PhotoSelfTest {
    /// Sync Cameras' proxies: originals dropped with their proxies (a Proxy folder of ProRes Proxy copies,
    /// _Proxy names, Sony's Sub/…S03, Resolve's OptimizedMedia with its own names) leave the proxies out, a
    /// proxy without its original is left out too (only proxies dropped: they stay, marked), two cameras that only
    /// share a name aren't taken for one, and no "Proxy" camera is made. Also: a proxy a little longer with no
    /// timecode, Resolve's ProxyMedia, Pluck's own proxy folder (in Dutch, the footage's folders kept) for two
    /// cameras writing the same names, and reading several clips at once giving what one at a time gives.
    @MainActor static func syncProxiesTest(ffmpeg: String) async {
        let fm = FileManager.default
        // In the work folder beside the test home when there is one (deleted after either way).
        let work = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent().appendingPathComponent("syncfix", isDirectory: true)
        let base = (fm.fileExists(atPath: work.deletingLastPathComponent().appendingPathComponent("st410.sh").path) ? work : URL(fileURLWithPath: NSHomeDirectory()))
            .appendingPathComponent("fix-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        func make(_ path: String, size: String, tc: String?, proxy: Bool, seconds: Double = 5) -> Bool {
            let file = base.appendingPathComponent(path)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc=s=\(size):r=25:d=\(seconds)",
                                 "-f", "lavfi", "-i", "sine=f=440:d=\(seconds)", "-shortest"]
                + (proxy ? ["-c:v", "prores_ks", "-profile:v", "0"] : ["-c:v", "mpeg4", "-q:v", "10"]) + ["-c:a", "pcm_s16le"] + (tc.map { ["-timecode", $0] } ?? []) + [file.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let files: [(String, String, String?, Bool)] = [
            ("A-cam/A038_05231239_C004.mov", "640x360", "10:00:00:00", false),
            ("Proxy/A038_05231239_C004.mov", "320x180", "10:00:00:00", true),
            ("B-cam/IZ6A5272.mov", "640x360", "10:01:00:00", false),
            ("B-cam/IZ6A5272_Proxy.mov", "320x180", "10:01:00:00", true),
            ("C-cam/C0001.mov", "640x360", "10:02:00:00", false),
            ("C-cam/Sub/C0001S03.mov", "320x180", "10:02:00:00", false),
            ("D-cam/Z004_C001.mov", "640x360", "10:03:00:00", false),
            ("OptimizedMedia/8f2c-41aa.mov", "320x180", "10:03:00:00", true),
            ("Proxy/N164_C002.mov", "320x180", "10:04:00:00", true),
            ("X-cam/R6LO9274.mov", "640x360", "10:05:00:00", false),
            ("Y-cam/R6LO9274.mov", "640x360", "10:05:00:00", false),
            ("E-cam/E001.mov", "640x360", nil, false),
            ("E-cam/Proxy/E001.mov", "320x180", nil, false),
            ("H-cam/H001.mov", "640x360", "10:08:00:00", false),
            ("ProxyMedia/H001.mov", "320x180", "10:08:00:00", false),
            ("F-cam/PRIVATE/M4ROOT/CLIP/C0007.mov", "640x360", nil, false),
            ("G-cam/PRIVATE/M4ROOT/CLIP/C0007.mov", "640x360", nil, false),
            ("Shoot – Proxy’s (H.265)/F-cam/PRIVATE/M4ROOT/CLIP/C0007.mov", "320x180", nil, false),
            ("Shoot – Proxy’s (H.265)/G-cam/PRIVATE/M4ROOT/CLIP/C0007.mov", "320x180", nil, false),
        ]
        // (A proxy often runs a few frames longer than its original.)
        for (path, size, tc, proxy) in files where !make(path, size: size, tc: tc, proxy: proxy, seconds: path == "E-cam/Proxy/E001.mov" ? 5.2 : 5) {
            return check("sync proxies: test clips made", false, path)
        }
        let model = CameraSyncModel()
        model.add([base])
        for _ in 0..<200 where model.running { try? await Task.sleep(for: .milliseconds(100)) }
        let names = model.cameras.map { "\($0.name):\($0.clips.map(\.name).joined(separator: "+"))" }.joined(separator: ", ")
        let left = Set(model.proxiesLeftOut.map { $0.clip.file.deletingLastPathComponent().lastPathComponent + "/" + $0.clip.name })
        check("sync proxies: every proxy left out, the one without its original too", model.proxiesLeftOut.count == 9
              && left == ["Proxy/A038_05231239_C004.mov", "B-cam/IZ6A5272_Proxy.mov", "Sub/C0001S03.mov", "OptimizedMedia/8f2c-41aa.mov", "Proxy/N164_C002.mov",
                          "Proxy/E001.mov", "ProxyMedia/H001.mov", "CLIP/C0007.mov"], left.sorted().joined(separator: ", "))
        let clips = model.clips
        func clip(_ path: String) -> SyncClip? { clips.first { $0.path.hasSuffix("/" + path) } }
        check("sync proxies: each original knows its proxy (played instead)",
              clip("A-cam/A038_05231239_C004.mov")?.proxy?.hasSuffix("Proxy/A038_05231239_C004.mov") == true
              && clip("B-cam/IZ6A5272.mov")?.proxy?.hasSuffix("IZ6A5272_Proxy.mov") == true
              && clip("C-cam/C0001.mov")?.proxy?.hasSuffix("Sub/C0001S03.mov") == true
              && clip("D-cam/Z004_C001.mov")?.proxy?.hasSuffix("8f2c-41aa.mov") == true, names)
        check("sync proxies: a longer proxy with no timecode, ProxyMedia, and Pluck's own folder for two cameras with the same names",
              clip("E-cam/E001.mov")?.proxy?.hasSuffix("E-cam/Proxy/E001.mov") == true && clip("H-cam/H001.mov")?.proxy?.hasSuffix("ProxyMedia/H001.mov") == true
              && clip("F-cam/PRIVATE/M4ROOT/CLIP/C0007.mov")?.proxy?.hasSuffix("(H.265)/F-cam/PRIVATE/M4ROOT/CLIP/C0007.mov") == true
              && clip("G-cam/PRIVATE/M4ROOT/CLIP/C0007.mov")?.proxy?.hasSuffix("(H.265)/G-cam/PRIVATE/M4ROOT/CLIP/C0007.mov") == true,
              clips.map { "\($0.name)←\($0.proxy.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path.suffix(24) } ?? "-")" }.joined(separator: ", "))
        check("sync proxies: none stays as a clip beside originals", !clips.contains(where: \.isProxy) && !clips.contains { $0.path.contains("Prox") }, names)
        // Only proxies dropped: they're the clips.
        let only = CameraSyncModel()
        only.add([base.appendingPathComponent("Proxy")])
        for _ in 0..<200 where only.running { try? await Task.sleep(for: .milliseconds(100)) }
        check("sync proxies: only proxies dropped stay, marked", only.proxiesLeftOut.isEmpty && only.clips.count == 2 && only.clips.allSatisfy(\.isProxy),
              only.clips.map(\.name).joined(separator: ", "))
        // Read several at once: what one at a time gives, in the same order.
        if let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") {
            func facts(_ clips: [SyncClip]) -> [String] { clips.map { "\($0.path) \($0.duration) \($0.timecode ?? -1) \($0.width) \($0.codec)" }.sorted() }
            var began = Date.now
            let alone = CameraSync.files(in: [base]).compactMap { CameraSync.probe($0.file, root: $0.root, ffprobe: ffprobe)?.clip }
            let slow = Date.now.timeIntervalSince(began)
            began = .now
            let again = CameraSyncModel()
            again.add([base])
            for _ in 0..<2000 where again.running { try? await Task.sleep(for: .milliseconds(10)) }
            note(String(format: "sync proxies: %d clips read in %.2f s one at a time, %.2f s at once", alone.count, slow, Date.now.timeIntervalSince(began)))
            check("sync proxies: read at once as one at a time", facts(alone) == facts(clips + model.proxiesLeftOut.map(\.clip))
                  && again.cameras.map { "\($0.name):\($0.clips.map(\.name).joined(separator: "+"))" }.joined(separator: ", ") == names
                  && again.proxiesLeftOut.map(\.clip.path) == model.proxiesLeftOut.map(\.clip.path), "\(alone.count) read")
        }
        check("sync proxies: two cameras sharing a name stay two", clip("X-cam/R6LO9274.mov") != nil && clip("Y-cam/R6LO9274.mov") != nil
              && clip("X-cam/R6LO9274.mov")?.proxy == nil, names)
        check("sync proxies: no proxy grouped as a camera beside its original", clips.count == 10
              && !model.cameras.contains { $0.clips.contains { $0.path.contains("/OptimizedMedia/") || $0.name.contains("_Proxy") || $0.name.hasSuffix("S03.mov") } }, names)
        // Dropped later than their originals: still left out.
        let later = CameraSyncModel()
        later.add(files.filter { !$0.0.contains("Proxy") && !$0.0.contains("Sub/") && !$0.0.contains("Optimized") }.map { base.appendingPathComponent($0.0) })
        for _ in 0..<200 where later.running { try? await Task.sleep(for: .milliseconds(100)) }
        later.add([base.appendingPathComponent("Proxy"), base.appendingPathComponent("C-cam/Sub")])
        for _ in 0..<200 where later.running { try? await Task.sleep(for: .milliseconds(100)) }
        check("sync proxies: proxies dropped after their originals are left out too", later.proxiesLeftOut.count == 3 && later.clips.count == 10
              && !later.clips.contains(where: \.isProxy), later.clips.map(\.name).joined(separator: ", "))
        // What's sent is the original, never its proxy.
        if let c = model.cameras.firstIndex(where: { $0.clips.contains { $0.proxy != nil } }) {
            model.cameras[c].clips[0].start = 0
            let xml = CameraSyncExport.fcpxml(model.cameras, name: "Proxies")
            check("sync proxies: the original is sent, not its proxy", xml.contains(model.cameras[c].clips[0].name) && !xml.contains("/Proxy/") && !xml.contains("_Proxy")
                  && !xml.contains("/Sub/") && !xml.contains("OptimizedMedia"))
        }
        let left0 = model.proxiesLeftOut.map(\.clip.path)
        model.includeProxies()
        check("sync proxies: Include puts them back", model.proxiesLeftOut.isEmpty && model.clips.count == 19)
        // A sync saved with its proxies as cameras (as before they were left out: nothing kept of their folders), reopened.
        for c in model.cameras.indices {
            for i in model.cameras[c].clips.indices {
                model.cameras[c].clips[i].proxyFolder = nil
                model.cameras[c].clips[i].start = Double(c * 100 + i) + 0.25
                model.cameras[c].clips[i].method = .audio
            }
        }
        model.cameras[0].name = "Main"
        // (After the model's own save of these changes, a moment later: this older one is the one reopened.)
        try? await Task.sleep(for: .milliseconds(800))
        try? CameraSync.save(SyncSave(version: 1, cameras: model.cameras))
        let saved = Dictionary(model.clips.map { ($0.path, $0.start) }, uniquingKeysWith: { a, _ in a })
        let reopened = CameraSyncModel()
        reopened.add([base])
        for _ in 0..<200 where reopened.running { try? await Task.sleep(for: .milliseconds(100)) }
        check("sync proxies: a saved sync with proxies as cameras reopens with them left out, the originals where they were",
              reopened.proxiesLeftOut.count == 9 && reopened.clips.count == 10 && reopened.clips.allSatisfy { $0.start != nil && $0.start == saved[$0.path] && $0.method == .audio }
              && Set(reopened.proxiesLeftOut.map(\.clip.path)) == Set(left0) && reopened.cameras.first?.name == "Main" && !reopened.cameras.contains { $0.clips.isEmpty }
              && reopened.clips.first { $0.path.hasSuffix("A-cam/A038_05231239_C004.mov") }?.proxy?.hasSuffix("Proxy/A038_05231239_C004.mov") == true,
              "\(reopened.proxiesLeftOut.count) left out, \(reopened.clips.count) clips in \(reopened.cameras.count) cameras")
        reopened.includeProxies()
        check("sync proxies: Include brings a reopened sync's proxies back", reopened.proxiesLeftOut.isEmpty && reopened.clips.count == 19)
        await syncRobustTest(ffmpeg: ffmpeg)
    }
}
