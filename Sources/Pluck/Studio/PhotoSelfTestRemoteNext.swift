import Foundation

extension PhotoSelfTest {
    /// Edit Anywhere fixes after 4.1.5 (-PluckScreenshotOnly remotenext): the same file sent twice is placed once, names that
    /// would go over each other, changes dated after a clock that's ahead; then a host and a client in this test copy: shares a
    /// Mac has no access to aren't told, a role in one folder is enough there, and pulls follow an original that changed.
    static func remoteNextTest() async {
        remoteNextFiles()
        remoteNextNames()
        await remoteNextOverlay()
        await remoteNextWire()
    }

    private static func remoteNextFiles() {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("RemoteNext-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func write(_ name: String, _ text: String, modified: Double? = nil) -> URL {
            let url = folder.appendingPathComponent(name)
            fm.createFile(atPath: url.path, contents: Data(text.utf8))
            if let modified { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path) }
            return url
        }
        // The answer of the last piece lost: the same file comes again.
        let there = write("A.mov", "same bytes", modified: 1000), sha = (try? RemoteSendInto.hash(there)) ?? ""
        let again = write(".part1", "same bytes"), other = write(".part2", "other byte")
        let one = try? RemoteSendInto.place(again, in: folder, name: "A.mov") { RemoteSendInto.same($0, size: 10, modified: 1001, sha256: sha) }
        let otherSHA = (try? RemoteSendInto.hash(other)) ?? ""
        let two = try? RemoteSendInto.place(other, in: folder, name: "A.mov") { RemoteSendInto.same($0, size: 10, modified: 1001, sha256: otherSHA) }
        check("next: a file sent twice is placed once, another one beside it", one == "A.mov" && two == "A 2.mov" && !fm.fileExists(atPath: again.path)
              && (try? String(contentsOf: there, encoding: .utf8)) == "same bytes", "\(one ?? "-") \(two ?? "-")")
        let part = write(".part3", "same bytes")
        let published = try? RemoteDriveWriteHost.publish(part, root: folder, folder: folder, name: "A.mov", modified: 1000, base: nil, mac: "Mac") {
            RemoteSendInto.same($0, size: 10, modified: 1000, sha256: sha)
        }
        check("next: a drive write that comes twice is no conflict", published?["name"] as? String == "A.mov" && published?["conflict"] as? Bool != true, "\(published ?? [:])")
        check("next: the last piece gets longer for a big file", RemoteSendInto.lastTimeout(0) == 120 && RemoteSendInto.lastTimeout(100_000_000_000) >= 2000)

        // A NAS that can't rename exclusively: still never over a file that's there.
        let proxy = write(".proxy1", "proxy"), free = folder.appendingPathComponent("P.mov")
        let moved = OfficeProxies.moveIfFree(proxy, to: free) { _, _ in ENOTSUP }
        let second = write(".proxy2", "second")
        let kept = OfficeProxies.moveIfFree(second, to: free) { _, _ in ENOTSUP }, plain = OfficeProxies.moveIfFree(second, to: free)
        check("next: a proxy goes into place on a NAS without exclusive rename, never over one there",
              moved && !kept && !plain && (try? String(contentsOf: free, encoding: .utf8)) == "proxy" && fm.fileExists(atPath: second.path))

        for name in [".pluck-versions", "Day 1"] {
            try? fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
            _ = write(name + "/x.mov", "x")
        }
        check("next: the versions folder can't be reached by path", (try? RemoteEditHost.resolve(".pluck-versions/x.mov", in: folder)) == nil
              && (try? RemoteEditHost.resolve(".PLUCK-VERSIONS", in: folder)) == nil && (try? RemoteEditHost.resolve("Day 1/x.mov", in: folder)) != nil)
        check("next: a folder on this Mac is local, one that isn't there isn't known", RemoteShares.isLocal(folder)
              && !RemoteShares.isLocal(folder.appendingPathComponent("Gone")) && !RemoteShares.isLocal(URL(fileURLWithPath: "/Volumes/Gone-\(UUID().uuidString)")))
    }

    private static func remoteNextNames() {
        let ahead = Date.now.addingTimeInterval(3600)
        check("next: a change is dated after the one it replaces, also by a clock ahead", OfficeAccess.after(ahead) > ahead
              && abs(OfficeAccess.after(nil).timeIntervalSinceNow) < 5 && abs(OfficeAccess.after(.distantPast).timeIntervalSinceNow) < 5)
        var first = SendSync.Folder(path: "/a/Audio"), second = SendSync.Folder(path: "/b/audio")
        first.sent = ["x": .init(size: 1, modified: 2)]
        second.sent = first.sent
        let named = SendSync.named([first, second, SendSync.Folder(path: "/c/Other")])
        check("next: two folders called alike go to the office under two names", named.map(\.remote) == ["Audio", "audio 2", "Other"]
              && named[0].sent.count == 1 && named[1].sent.isEmpty && SendSync.named(named) == named, "\(named.map(\.remote))")
        check("next: an office Mac from before versions can't wake", !OfficeWake.canWake(nil))
    }

    /// The drive's own files: one replaced at the office is read whole at its new size; copies the office won't give back stay.
    private static func remoteNextOverlay() async {
        let overlay = RemoteDriveOverlay(office: "next-\(UUID().uuidString)", share: "s")
        defer { try? FileManager.default.removeItem(at: overlay.folder) }
        overlay.hostWrites = true
        _ = try? overlay.create("a.txt", folder: false)
        _ = try? await overlay.write("a.txt", offset: 0, data: Data("mine".utf8))
        overlay.commit("a.txt")
        let item = overlay.snapshot.items["a.txt"]
        overlay.sent(spool: item?.spool, path: "a.txt", version: item?.version ?? 0, remote: "a.txt", base: nil, conflict: false)
        overlay.fetch = { _, _, _ in throw OfficeLink.Failure.office("no originals") }
        await overlay.dropReadableSpools()
        let stays = try? await overlay.read("a.txt", offset: 0, count: 100)
        check("next: at Disconnect a copy the office won't give back stays", stays == Data("mine".utf8))
        let theirs = Data("theirs, longer".utf8)
        overlay.fetch = { [weak overlay] remote, offset, count in
            guard overlay?.isSize(Int64(theirs.count), of: remote) != false else { throw RemoteDriveError.busy }
            return theirs.subdata(in: Int(offset)..<min(theirs.count, Int(offset) + count))
        }
        await overlay.dropReadableSpools()
        check("next: and one it gives back goes", overlay.snapshot.items["a.txt"]?.spool == nil)
        let busy = try? await overlay.read("a.txt", offset: 0, count: 100), then = try? await overlay.read("a.txt", offset: 0, count: 100)
        check("next: a file replaced at the office is read whole, not cut at the old size", busy == nil && then == theirs)
    }

    private static func remoteNextWire() async {
        let fm = FileManager.default
        UserDefaults.standard.set(Int.random(in: 47_900...48_900), forKey: "PluckScreenshotPort")
        let base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("RemoteNextTest-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("Share", isDirectory: true), local = base.appendingPathComponent("Local", isDirectory: true)
        for name in ["Open", "Shut", "C001.RDC"] { try? fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        let clip = root.appendingPathComponent("Open/a.mov")
        fm.createFile(atPath: clip.path, contents: Data(repeating: 1, count: 1000))
        fm.createFile(atPath: root.appendingPathComponent("C001.RDC/C001_001.R3D").path, contents: Data(repeating: 2, count: 500))
        let server = OfficeRenderServer.shared, client = OfficeRenderClient.shared, archive = OfficeArchive.shared
        let access = OfficeAccess.shared, pulls = RemotePullManager.shared, pins = RemotePins.shared
        archive.add(root)
        server.start()
        for _ in 0..<100 where !server.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        let savedAction = RemotePullClient.manifestAction
        defer {
            RemotePullClient.manifestAction = savedAction
            for job in pulls.jobs { pulls.remove(job) }
            for pin in pins.pins { pins.unpin(pin) }
            client.forget()
            for device in server.devices { server.remove(device) }
            archive.remove(root)
            server.stop()
            try? fm.removeItem(at: base)
            UserDefaults.standard.removeObject(forKey: "PluckScreenshotPort")
        }
        server.startPairing()
        guard let code = server.pairing?.code else { return check("next: pairing code", false, server.problem ?? "") }
        do { try await client.pair(.address("127.0.0.1"), code: code) } catch { return check("next: paired over this Mac", false, error.localizedDescription) }
        guard let device = server.devices.first else { return check("next: paired over this Mac", false, "no device") }
        func refused(_ work: () async throws -> Void) async -> Bool {
            do { try await work(); return false } catch { return true }
        }
        let id = OfficeProxies.id(root), subject = device.id.uuidString
        let whole = OfficeAccess.folderKey(root: root, share: id, relative: ""), open = OfficeAccess.folderKey(root: root, share: id, relative: "Open")

        // No Access on the whole share: it isn't told, nor its projects; with a role in one folder it is, for that folder.
        server.setRole(.editor, for: device.id)
        access.set(subject: subject, folder: whole, role: OfficeAccess.Role.none)
        guard let mac = server.devices.first(where: { $0.id == device.id }) else { return check("next: the paired Mac is kept", false) }
        var project = RemoteCheckout.Project(id: UUID(), name: "P", share: id)
        let hidden = (try? await client.shares()).map { !$0.contains { $0.id == id } }, hiddenStatus = (try? await client.status()).map { !$0.shares.contains { $0.id == id } }
        let hiddenFolders = ((try? await client.ask("proxyFolders"))?["folders"] as? [[String: Any]]).map { !$0.contains { $0["id"] as? String == id } }
        let shut = !RemoteResolveProject.sees(project, mac)
        project.holder = device.id
        check("next: a share with No Access isn't listed, nor its projects (but the one it has checked out)",
              hidden == true && hiddenStatus == true && hiddenFolders == true && shut && RemoteResolveProject.sees(project, mac),
              "\(String(describing: hidden)) \(String(describing: hiddenStatus)) \(String(describing: hiddenFolders)) \(shut)")
        let noRoot = await refused { _ = try await client.ask("resolveRoot", ["share": id]) }
        check("next: nor where it is, nor its renders", noRoot && !RemoteResolveProject.sees(share: id, mac))
        let noProxies = await refused { _ = try await client.ask("proxyMake", ["folder": id, "format": "light"]) }
        let noManifest = await refused { _ = try await client.ask("shareManifest", ["share": id, "path": "", "format": "light"]) }
        check("next: its proxies and manifest are refused, and a render into it", noProxies && noManifest
              && (try? RemoteResolveProject.renderFolder(share: id, project: "P", for: mac)) == nil, "\(noProxies) \(noManifest)")
        server.setRole(.viewer, for: device.id)
        access.set(subject: subject, folder: open, role: .downloader)
        let shown = (try? await client.shares())?.contains { $0.id == id }
        let noStream = await refused { _ = try await client.ask("driveInfo") }
        let noList = await refused { _ = try await client.ask("shareManifest", ["share": id, "path": "", "format": "light"]) }
        let noShut = await refused { _ = try await client.ask("shareManifest", ["share": id, "path": "Shut", "format": "light"]) }
        let watch: [String: Any] = ["share": id, "path": "Open", "format": "light", "on": false]
        RemoteShares.shared.addWatch("Open", format: .light, in: root)
        let noStop = await refused { _ = try await client.ask("shareWatch", watch) }
        access.set(subject: subject, folder: open, role: .editor)
        let stops = (try? await client.ask("shareWatch", watch))?["on"] as? Bool
        access.set(subject: subject, folder: open, role: .downloader)
        check("next: only an Editor stops a watched folder", noStop && stops == false, "\(noStop) \(String(describing: stops))")
        check("next: Downloader in one folder only: the share, its manifest and streaming work, another folder stays shut",
              shown == true && !noStream && !noList && noShut,
              "\(String(describing: shown)) \(noStream) \(noList) \(noShut)")
        access.set(subject: subject, folder: open, role: nil)
        access.set(subject: subject, folder: whole, role: nil)
        server.setRole(.editor, for: device.id)

        // A file too big to read back in time counts as sent by its size and date (a sparse file: it takes no room).
        let big = root.appendingPathComponent("big.mov"), size = Int64(1) << 40
        fm.createFile(atPath: big.path, contents: nil)
        if truncate(big.path, off_t(size)) == 0 {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: big.path)
            func present(_ modified: Double?) async -> String? {
                var file: [String: Any] = ["share": id, "path": "big.mov", "size": size, "sha256": "00"]
                if let modified { file["modified"] = modified }
                return ((try? await client.ask("resolveMissing", ["files": [file]]))?["present"] as? [String])?.first
            }
            let same = await present(1_000_001), later = await present(1_000_100), older = await present(nil)
            check("next: a very big file sent before isn't sent again", same == "big.mov" && later == "" && older == "",
                  "\(same ?? "-") \(later ?? "-") \(older ?? "-")")
        }
        try? fm.removeItem(at: big)

        guard let share = (try? await client.shares())?.first(where: { $0.id == id }) else { return check("next: the share is listed", false) }
        // An original that changed since the pull was made: fetched at its size now.
        do { try await pulls.pullOriginal(share: share, path: "Open/a.mov", into: local) } catch { return check("next: an original is pulled", false, error.localizedDescription) }
        let changed = Data(repeating: 3, count: 1500)
        try? changed.write(to: clip)
        guard let job = pulls.jobs.first(where: { $0.paths == ["Open/a.mov"] }) else { return check("next: the pull is kept", false) }
        var elsewhere = job
        elsewhere.office = Data([1])
        let before = pulls.fetched, waits = await pulls.pass(elsewhere)
        check("next: a pull of another office isn't filled from this one", waits && pulls.fetched == before && pulls.progress[job.id]?.problem != nil && client.isPaired(nil))
        let more = await pulls.pass(job)
        let here = try? Data(contentsOf: URL(fileURLWithPath: job.destination).appendingPathComponent("Open/a.mov"))
        check("next: an original that changed is fetched as it is now", !more && here == changed, "\(more) \(here?.count ?? -1) \(String(describing: pulls.progress[job.id]))")
        // Changed or deleted here: it stays so until it's asked for again.
        let copy = URL(fileURLWithPath: job.destination).appendingPathComponent("Open/a.mov"), mine = Data("mine".utf8)
        func again() async { if let job = pulls.jobs.first(where: { $0.id == job.id }) { _ = await pulls.pass(job) } }
        try? mine.write(to: copy)
        await again()
        let kept = try? Data(contentsOf: copy)
        try? fm.removeItem(at: copy)
        await again()
        let gone = !fm.fileExists(atPath: copy.path) && pulls.progress[job.id]?.finished == true
        try? mine.write(to: copy)
        try? await pulls.pullOriginal(share: share, path: "Open/a.mov", into: local)
        await again()
        check("next: an original changed or deleted here is only fetched when asked again", kept == mine && gone && (try? Data(contentsOf: copy)) == changed,
              "\(kept?.count ?? -1) \(gone)")
        // Replaced at the office by one of the same size, halfway: never half of each.
        let slow = root.appendingPathComponent("Open/slow.mov"), older = Data(repeating: 5, count: 3 << 20), newer = Data(repeating: 6, count: 3 << 20)
        try? older.write(to: slow)
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: slow.path)
        let limit = pulls.limit
        pulls.limit = 1 << 20
        try? await pulls.pullOriginal(share: share, path: "Open/slow.mov", into: local)
        if let job = pulls.jobs.first(where: { $0.paths == ["Open/slow.mov"] }) {
            let passing = Task { await pulls.pass(job) }
            for _ in 0..<500 where (pulls.progress[job.id]?.bytesHere ?? 0) == 0 { try? await Task.sleep(for: .milliseconds(10)) }
            let part = pulls.progress[job.id]?.bytesHere ?? 0
            try? newer.write(to: slow)
            _ = await passing.value
            check("next: an original replaced by one of the same size halfway comes whole", part > 0 && part < Int64(newer.count)
                  && (try? Data(contentsOf: URL(fileURLWithPath: job.destination).appendingPathComponent("Open/slow.mov"))) == newer, "\(part)")
            pulls.remove(job)
        } else {
            check("next: an original replaced by one of the same size halfway comes whole", false, "no pull")
        }
        pulls.limit = limit
        // Sending: a file whose drive is away stays on the list and is said; one added during a pass isn't lost.
        let sync = SendSync.shared, away = base.appendingPathComponent("Unplugged/x.mov"), one = base.appendingPathComponent("one.mov"), two = base.appendingPathComponent("two.mov")
        for file in [one, two] { fm.createFile(atPath: file.path, contents: Data(repeating: 7, count: 5000)) }
        sync.send([away, one])
        let sendingPass = Task { await sync.pass() }
        for _ in 0..<2000 where sync.sending == nil { await Task.yield() }
        let during = sync.sending != nil
        sync.send([two])
        await sendingPass.value
        check("next: a file whose drive is away stays on the list, and one added meanwhile", during && sync.files.contains(away.path) && sync.files.contains(two.path)
              && sync.problem != nil, "\(during) \(sync.files) \(sync.problem ?? "")")
        sync.removeFiles()
        check("next: files waiting can be taken off the list", sync.files.isEmpty && fm.fileExists(atPath: two.path))
        pulls.remove(job)
        // One whose size wasn't known: never an empty file.
        pulls.pullPieces(share: share, items: [RemotePieces.Item(share: id, path: "Open/a.mov", range: nil, frames: nil)], sizes: [:], into: local)
        if let job = pulls.jobs.last {
            _ = await pulls.pass(job)
            let file = URL(fileURLWithPath: job.destination).appendingPathComponent(RemotePieces.folder + "/Open/a.mov")
            check("next: an original of unknown size comes whole", (try? Data(contentsOf: file)) == changed, "\(String(describing: pulls.progress[job.id]))")
        } else {
            check("next: an original of unknown size comes whole", false, "no pull")
        }

        // Keep on This Mac, originals: a clip that is a folder comes as its files.
        OfficeActions.registerAll()
        if OfficeActions.handler("nextTestManifest") == nil {
            OfficeActions.register("nextTestManifest") { arguments, _ in
                ["entries": [["share": arguments["share"] ?? "", "path": "C001.RDC", "proxy": "C001.mov", "reel": "C001", "size": 1] as [String: Any]], "pending": 0]
            }
        }
        RemotePullClient.manifestAction = "nextTestManifest"
        do {
            try await pins.pin(share: share, path: "", originals: true)
            let pin = pins.pins.first
            let kept = pin.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0.destination).appendingPathComponent("C001.RDC/C001_001.R3D")) }
            check("next: a clip folder is kept as its files", kept?.count == 500 && pin?.here.map(\.proxy) == ["C001.RDC/C001_001.R3D"] && pin?.waiting.isEmpty == true,
                  "\(String(describing: pin))")
        } catch {
            check("next: a clip folder is kept as its files", false, error.localizedDescription)
        }
    }
}
