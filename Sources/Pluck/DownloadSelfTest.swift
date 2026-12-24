import AppKit

/// Tests: one link downloaded into each of several folders in turn, each result written as a line
/// with whatever was left in the folder (screenshot mode "downloadtest").
@MainActor
enum DownloadSelfTest {
    static func run(defaults: UserDefaults, manager: DownloadManager) async {
        if defaults.bool(forKey: "PluckScreenshotLocal") { return await local(defaults: defaults, manager: manager) }
        guard let link = defaults.string(forKey: "PluckScreenshotLink"), let folders = defaults.string(forKey: "PluckScreenshotFile"),
              let log = defaults.string(forKey: "PluckScreenshotLog") else { return }
        var lines: [String] = []
        for (n, folder) in folders.split(separator: "|").map(String.init).enumerated() {
            // A different link each time, so it isn't taken for a repeat of the one before.
            let url = link + (link.contains("?") ? "&" : "?") + "attempt=\(n)"
            manager.add([url], folder: folder, fromOtherDevice: false)
            guard let item = manager.items.first(where: { $0.url == url }) else {
                lines.append("\(folder)\tnot added")
                continue
            }
            for _ in 0..<1200 where ![.finished, .failed, .cancelled].contains(item.state) { try? await Task.sleep(for: .milliseconds(250)) }
            let left = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted().joined(separator: ", ")
            lines.append("\(folder)\t\(item.state)\t\(item.fileURL?.lastPathComponent ?? "-")\t\(item.errorMessage ?? "")\tleft: \(left)")
            try? lines.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8)
        }
        lines.append("done")
        try? lines.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    // MARK: - Without the internet

    /// Small videos made with ffmpeg, served on 127.0.0.1 (yt-dlp's generic extractor), and stand-ins for yt-dlp where
    /// the moment matters. Everything in a folder of the test's own.
    private static func local(defaults: UserDefaults, manager: DownloadManager) async {
        guard let log = defaults.string(forKey: "PluckScreenshotLog"), let ytdlp = manager.executableURL else { return }
        var lines: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            lines.append(ok ? "PASS \(name)" : "FAIL \(name): \(detail)")
            try? lines.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8)
        }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("PluckDownloadTest-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        let site = dir.appendingPathComponent("site", isDirectory: true)
        for name in ["a", "b", "slow"] { try? fm.createDirectory(at: site.appendingPathComponent(name), withIntermediateDirectories: true) }

        // Settings for this run only: the argument domain comes before what's saved, and is never saved itself.
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        func set(_ key: String, _ value: Any) {
            arguments[key] = value
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        for (key, value) in [Prefs.ytdlpPath: ytdlp.path, Prefs.notify: false, Prefs.autoUpdate: false, Prefs.maxConcurrent: 4, Prefs.splitChapters: false, Prefs.lyrics: false,
                             Prefs.cookiesBrowser: "", Prefs.fileNaming: "automatic", Prefs.embedMetadata: true, Prefs.embedThumbnail: true,
                             Prefs.embedSubtitles: false, Prefs.removeSponsors: false, Prefs.musicImport: false, Prefs.aiAutoTranscribe: false] as [String: Any] { set(key, value) }

        func run(_ tool: String, _ arguments: [String], wait: Bool = true) -> Process? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            if wait { process.waitUntilExit() }
            return process
        }
        func video(_ path: String, _ picture: String, seconds: Int) {
            _ = run(manager.tool("ffmpeg") ?? "", ["-y", "-v", "error", "-f", "lavfi", "-i", "\(picture)=s=320x180:d=\(seconds)", "-f", "lavfi", "-i", "sine=440:d=\(seconds)",
                                                  "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", site.appendingPathComponent(path).path])
        }
        video("a/Talk.mp4", "testsrc", seconds: 4)
        video("b/Talk.mp4", "testsrc2", seconds: 8)
        video("slow/Slow.mp4", "testsrc2", seconds: 20)
        for folder in ["a", "b"] { try? fm.copyItem(at: site.appendingPathComponent("\(folder)/Talk.mp4"), to: site.appendingPathComponent("\(folder)/It's a \"Tälk\" $1.mp4")) }
        // (/slow/ comes in at 100 kB a second, /status/<n> answers with that code, /list is a feed of 36 videos.)
        try? """
        import http.server, os, re, sys, time
        class H(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                m = re.match(r"/status/(\\d+)", self.path)
                if m: self.send_error(int(m[1])); return
                if self.path == "/list":
                    items = "".join(f"<item><title>Part {n}</title><guid>part{n}</guid><enclosure url='http://127.0.0.1:{port}/a/Talk.mp4?n={n}' type='video/mp4'/></item>" for n in range(36))
                    body = f"<?xml version='1.0'?><rss version='2.0'><channel><title>List</title>{items}</channel></rss>".encode()
                    self.send_response(200); self.send_header("Content-Type", "application/rss+xml"); self.send_header("Content-Length", str(len(body))); self.end_headers()
                    self.wfile.write(body); return
                if not self.path.startswith("/slow/"): return super().do_GET()
                data = open("." + self.path.split("?")[0], "rb").read(); start = 0
                r = re.match(r"bytes=(\\d+)-", self.headers.get("Range") or "")
                if r: start = int(r[1])
                self.send_response(206 if r else 200); self.send_header("Content-Type", "video/mp4"); self.send_header("Accept-Ranges", "bytes")
                if r: self.send_header("Content-Range", f"bytes {start}-{len(data)-1}/{len(data)}")
                self.send_header("Content-Length", str(len(data) - start)); self.end_headers()
                try:
                    for at in range(start, len(data), 20000): self.wfile.write(data[at:at+20000]); time.sleep(0.2)
                except OSError: pass
        os.chdir(sys.argv[1])
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); port = server.server_address[1]
        open(sys.argv[2], "w").write(str(port)); server.serve_forever()
        """.write(to: dir.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
        let portFile = dir.appendingPathComponent("port").path
        let python = ["/opt/homebrew/bin/python3", "/usr/bin/python3"].first { fm.isExecutableFile(atPath: $0) } ?? ""
        let server = run(python, [dir.appendingPathComponent("server.py").path, site.path, portFile], wait: false)
        defer { server?.terminate(); try? fm.removeItem(at: dir) }
        for _ in 0..<50 where ((try? String(contentsOfFile: portFile, encoding: .utf8)) ?? "").isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        let base = "http://127.0.0.1:" + ((try? String(contentsOfFile: portFile, encoding: .utf8)) ?? "0")

        func folder(_ name: String) -> URL {
            let url = dir.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func names(_ folder: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
        func add(_ link: String, to folder: URL, options: DownloadOptions = DownloadOptions(), split: Bool = false) -> DownloadItem {
            let item = DownloadItem(url: link.hasPrefix("http") ? link : base + link, options: options, folder: folder.path)
            item.splitChapters = split
            manager.items.insert(item, at: 0)
            manager.pump()
            return item
        }
        func until(_ seconds: Double = 60, _ done: () -> Bool) async {
            for _ in 0..<Int(seconds * 10) where !done() { try? await Task.sleep(for: .milliseconds(100)) }
        }
        func ends(_ items: DownloadItem...) async { await until { items.allSatisfy(\.isDone) } }
        func said(_ item: DownloadItem) -> String { "\(item.state) \(item.fileURL?.lastPathComponent ?? "-") \(item.errorMessage ?? "")" }
        func standIn(_ name: String, _ script: String) -> String {
            let url = dir.appendingPathComponent(name + ".sh")
            try? ("#!/bin/bash\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }

        // Another video with the same title: both kept, the first one untouched.
        var out = folder("titles")
        let first = add("/a/Talk.mp4", to: out)
        await ends(first)
        let original = first.fileURL.flatMap { try? Data(contentsOf: $0) }
        let second = add("/b/Talk.mp4", to: out)
        await ends(second)
        check("titles: another video gets its own file", names(out) == ["Talk [Talk].mp4", "Talk.mp4"] && second.fileURL?.lastPathComponent == "Talk [Talk].mp4",
              "\(names(out)) \(said(first)) \(said(second))")
        check("titles: the first one is untouched", original != nil && first.fileURL.flatMap { try? Data(contentsOf: $0) } == original)
        // The same video again, no longer in the list: the file that's there.
        LibraryStore.shared.record(manager.items)
        manager.items.removeAll()
        let again = add("/a/Talk.mp4", to: out)
        await ends(again)
        check("titles: the same video isn't downloaded twice", names(out).count == 2 && again.fileURL?.lastPathComponent == "Talk.mp4", "\(names(out)) \(said(again))")
        // Download Again: a new file.
        manager.resolve(.init(existing: again, url: base + "/a/Talk.mp4", options: DownloadOptions(), folder: out.path, clip: nil, fromOtherDevice: false), with: .downloadAgain)
        if let anew = manager.items.first {
            await ends(anew)
            check("titles: Download Again makes a new file", names(out).count == 3 && anew.fileURL?.lastPathComponent == "Talk [Talk] 2.mp4", "\(names(out)) \(said(anew))")
        }
        // Its sound only: the video stays.
        var sound = DownloadOptions()
        sound.kind = .audio
        sound.audioFormat = .m4a
        let audio = add("/a/Talk.mp4", to: out, options: sound)
        await ends(audio)
        check("titles: the sound of it leaves the video", names(out).count == 4 && names(out).contains("Talk.mp4") && audio.fileURL?.pathExtension == "m4a", "\(names(out)) \(said(audio))")
        // Two at the same moment, with a name a shell could trip over.
        out = folder("together")
        let odd = "It's%20a%20%22T%C3%A4lk%22%20$1.mp4"
        let left = add("/a/\(odd)", to: out), right = add("/b/\(odd)", to: out)
        await ends(left, right)
        check("titles: two at once, two files", names(out).count == 2 && left.state == .finished && right.state == .finished && left.fileSize != right.fileSize
              && left.fileURL != right.fileURL, "\(names(out)) \(said(left)) \(said(right))")

        // Pause and Resume straight away, a few times: it finishes, in one piece, under its own name.
        out = folder("pause")
        let slow = add("/slow/Slow.mp4", to: out)
        for _ in 0..<3 {
            await until(20) { slow.state == .downloading && slow.progress > 0 }
            manager.pause(slow)
            manager.resume(slow)
        }
        check("pause: running again", slow.isActive, said(slow))
        // The same link while it's on its way: not a second time.
        manager.add([base + "/slow/Slow.mp4"], options: slow.options, folder: out.path, fromOtherDevice: false)
        check("add: the same link once", manager.items.filter { $0.url == slow.url }.count == 1)
        await ends(slow)
        let whole = (try? fm.attributesOfItem(atPath: site.appendingPathComponent("slow/Slow.mp4").path)[.size] as? Int64) ?? 0
        check("pause: resumes to the whole file", slow.state == .finished && names(out) == ["Slow.mp4"] && abs((slow.fileSize ?? 0) - whole) < 20_000,
              "\(names(out)) \(slow.fileSize ?? 0) of \(whole) \(said(slow))")

        // Dead links, and a site that's down.
        let gone = add("/status/404", to: folder("dead")), down = add("/status/503", to: folder("dead"))
        await until(40) { gone.isDone && down.retryAt != nil }
        check("dead: a 404 fails at once", gone.state == .failed && gone.retryCount == 0, "\(gone.retryCount) \(said(gone))")
        check("dead: a 503 is tried again", down.retryCount > 0, said(down))
        manager.cancel(down)
        func network(_ text: String) -> Bool { DownloadManager.explain("ERROR: " + text, folder: "/x", drive: "X").network }
        check("errors: which are the connection's", network("[generic] a: Unable to download webpage: The read operation timed out") && network("unable to download video data: HTTP Error 403: Forbidden")
              && !network("[generic] a: Unable to download webpage: HTTP Error 403: Forbidden") && !network("unable to download video data: [Errno 28] No space left on device")
              && !network("[youtube] a: Video unavailable. This video is private"))
        let age = DownloadManager.explain("ERROR: [youtube] a: Sign in to confirm your age. Use --cookies-from-browser", folder: "/x", drive: "X")
        check("errors: an age check asks for a login", age.login && age.message == DownloadManager.explain("ERROR: login required", folder: "/x", drive: "X").message, age.message)

        // Chapters: a file that was there before stays, whoever's it is.
        let info: [String: Any] = ["id": "chap", "title": "Talk", "ext": "mp4", "url": base + "/b/Talk.mp4", "webpage_url": base + "/chapters", "extractor": "generic",
                                   "extractor_key": "Generic", "duration": 8, "chapters": [["start_time": 0, "end_time": 4, "title": "One"], ["start_time": 4, "end_time": 8, "title": "Two"]]]
        try? JSONSerialization.data(withJSONObject: info).write(to: dir.appendingPathComponent("info.json"))
        set(Prefs.ytdlpPath, standIn("chapters", "exec '\(ytdlp.path)' --load-info-json '\(dir.appendingPathComponent("info.json").path)' \"$@\""))
        out = folder("chapters")
        try? Data("someone else's".utf8).write(to: out.appendingPathComponent("Talk.mp4"))
        let split = add("/chapters", to: out, split: true)
        await ends(split)
        check("chapters: another video of that name stays", (try? Data(contentsOf: out.appendingPathComponent("Talk.mp4"))) == Data("someone else's".utf8)
              && split.chapterCount == 2 && names(out) == ["Talk [chap]", "Talk.mp4"], "\(names(out)) \(split.chapterCount ?? 0) \(said(split))")
        out = folder("chapters2")
        let full = add("/chapters", to: out)
        await ends(full)
        LibraryStore.shared.record(manager.items)
        let later = add("/chapters", to: out, split: true)
        await ends(later)
        check("chapters: the video downloaded before stays", names(out) == ["Talk", "Talk.mp4"] && later.chapterCount == 2, "\(names(out)) \(said(later))")
        out = folder("chapters3")
        let only = add("/chapters", to: out, split: true)
        await ends(only)
        check("chapters: its own whole file goes", names(out) == ["Talk"] && only.chapterCount == 2, "\(names(out)) \(said(only))")

        // A line still on its way after Pause; Cancel with the picture in and the sound half.
        set(Prefs.ytdlpPath, standIn("halfway", """
        while [ $# -gt 0 ]; do if [ "$1" = -P ]; then d="$2"; fi; shift; done
        echo x > "$d/Merge.f137.mp4"; echo x > "$d/Merge.f140.m4a.part"; echo x > "$d/Merge.temp.mp4"; echo x > "$d/Merge.first.mp4"
        echo "PLUCK|finished|1|1|1|1|0|$d/Merge.f137.mp4"; echo "PLUCK|downloading|1|2|2|1|1|$d/Merge.f140.m4a"
        trap 'echo "PLUCK|downloading|1|2|2|1|1|$d/Merge.f140.m4a"; exit 15' TERM
        for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do sleep 1; done
        """))
        out = folder("halfway")
        let half = add("/half", to: out)
        await until(10) { half.downloadTargets.count == 2 }
        manager.pause(half)
        try? await Task.sleep(for: .seconds(2))
        check("pause: stays paused", half.state == .paused, said(half))
        manager.resume(half)
        await until(10) { half.state == .downloading }
        manager.cancel(half)
        try? await Task.sleep(for: .seconds(2))
        check("cancel: nothing half done stays", half.state == .cancelled && names(out) == ["Merge.first.mp4"], "\(names(out)) \(said(half))")

        // A video in a playlist, sent from a phone: that video, no picker. A whole playlist is for whoever is at the Mac.
        manager.add(["https://www.youtube.com/watch?v=aaaaaaaaaaa&list=PLb"], folder: out.path, fromOtherDevice: true)
        check("phone: a video in a playlist is added", manager.picks.isEmpty && manager.items.first?.url.contains("aaaaaaaaaaa") == true)
        if let sent = manager.items.first { manager.cancel(sent) }

        // A search that YouTube refuses says so.
        set(Prefs.ytdlpPath, standIn("refused", "echo 'ERROR: [youtube] a: Sign in to confirm you’re not a bot. Use --cookies' >&2; exit 1"))
        manager.startSearch("anything", kind: .videos)
        await until(10) { manager.search?.phase == .failed }
        check("search: says why it failed", manager.search?.phase == .failed && manager.search?.problem != nil)
        manager.search = nil
        set(Prefs.ytdlpPath, ytdlp.path)

        // A list longer than 30 with something new at its end.
        out = folder("list")
        let subscriptions = Subscriptions.shared
        subscriptions.manager = manager
        subscriptions.subscribe(url: base + "/list", title: "List", owner: nil, options: DownloadOptions(), folder: out.path, known: (0..<35).map { "part\($0)" }, downloadingNow: [])
        if let id = subscriptions.list.first(where: { $0.url == base + "/list" })?.id {
            let before = Set(manager.items.map(\.id))
            subscriptions.check([id])
            await until(40) { subscriptions.checking.isEmpty }
            let found = manager.items.filter { !before.contains($0.id) }.map(\.url)
            check("subscriptions: new at the end of a long list", found.count == 1 && found[0].contains("n=35"), "\(found) \(subscriptions.list.first { $0.id == id }?.problem ?? "")")
            await until { !manager.items.contains(where: \.isActive) }
            subscriptions.remove(id)
        }

        // A long queue survives a quit, with what each file is called.
        let queue = (0..<300).map { n -> DownloadItem in
            let item = DownloadItem(url: base + "/queue/\(n)", options: DownloadOptions(), folder: out.path)
            item.state = .paused
            return item
        }
        queue[299].listedTitle = "Episode"
        queue[299].listedShow = "Show"
        queue[299].ownsName = true
        queue[299].nameNumber = 2
        let done = (0..<250).map { n -> DownloadItem in
            let item = DownloadItem(url: base + "/done/\(n)", options: DownloadOptions(), folder: out.path)
            item.state = .cancelled
            return item
        }
        History.save(done + queue)
        let back = History.load()
        check("history: everything still to do is kept", back.filter { $0.state == .paused }.count == 300 && back.count == 500, "\(back.count)")
        check("history: names and episodes come back", back.last?.listedTitle == "Episode" && back.last?.listedShow == "Show" && back.last?.ownsName == true && back.last?.nameNumber == 2
              && back.dropLast().last?.ownsName == false)
        manager.items = []
        manager.saveHistory()

        // Sharing when its port is taken (by this test, or by a Pluck that's running).
        let taken = socket(AF_INET6, SOCK_STREAM, 0)
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = LibraryServer.preferredPort.bigEndian
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(taken, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        listen(taken, 1)
        LibraryServer.shared.start()
        await until(5) { LibraryServer.shared.isRunning || LibraryServer.shared.problem != nil }
        check("sharing: another port when its own is taken", LibraryServer.shared.isRunning && LibraryServer.shared.port != LibraryServer.preferredPort,
              "\(LibraryServer.shared.port ?? 0) \(LibraryServer.shared.problem ?? "")")
        LibraryServer.shared.stop()
        close(taken)

        LibraryStore.shared.remove(LibraryStore.shared.entries.filter { $0.path.hasPrefix(dir.path) })
        // (Before "done": whoever started the test may stop Pluck as soon as that's there.)
        server?.terminate()
        server?.waitUntilExit()
        try? fm.removeItem(at: dir)
        lines.append("done")
        try? lines.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8)
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }
}
