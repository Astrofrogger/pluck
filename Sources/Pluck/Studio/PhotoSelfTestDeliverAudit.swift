import AppKit

/// The December audit of Deliver, one check per fix: the store's own (deliverystore), then those against a fake NAS (reviewflow's round 3).
extension PhotoSelfTest {
    static func deliverAuditStoreTest() async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("DeliverAudit-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // The merge rules, on the cases the host's own test uses.
        let vectors = (try? JSONSerialization.jsonObject(with: Data(mergeVectors.utf8))) as? [String: Any] ?? [:]
        func uid(_ n: Any?) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n as? Int ?? 0))! }
        let someHost = Deliver.Host(name: "NAS", kind: .nas)
        func asset(_ v: Any?) -> Deliver.Asset? {
            var wire = v as? [String: Any] ?? [:]
            wire["id"] = uid(99).uuidString
            wire["name"] = "A"; wire["kind"] = "video"; wire["status"] = "none"
            wire["versions"] = (wire["versions"] as? [[Any]] ?? []).map { ["id": uid($0[0]).uuidString, "number": $0[1], "added": "2026-11-16T\($0[2]):00:00Z"] }
            if let removed = wire["removedVersions"] as? [Any] { wire["removedVersions"] = removed.map { uid($0).uuidString } }
            return DeliverSync.asset(wire, host: someHost)
        }
        var wrong: [String] = []
        let versionCases = vectors["versions"] as? [[String: Any]] ?? [], commentCases = vectors["comments"] as? [[String: Any]] ?? []
        for v in versionCases {
            guard let stored = asset(v["stored"]), let incoming = asset(v["incoming"]) else { wrong.append("unreadable"); continue }
            func joined(_ stored: Deliver.Asset, _ incoming: Deliver.Asset) -> Deliver.Asset {
                let wins = DeliverMerge.incomingWins(stored: .init(stored), incoming: .init(incoming))
                return DeliverMerge.versions(stored: stored, incoming: incoming, incomingWins: wins) ?? (wins ? incoming : stored)
            }
            func seen(_ a: Deliver.Asset) -> String { "\(a.rev ?? 0) \(a.by ?? "") \((a.removedVersions ?? []).map(\.uuidString)) \(a.versions.map { "\($0.id) \($0.number)" })" }
            let got = joined(stored, incoming)
            let want = "\(v["rev"] ?? 0) \(v["by"] ?? "") \((v["removed"] as? [Any] ?? []).map { uid($0).uuidString }) \((v["versions"] as? [[Any]] ?? []).map { "\(uid($0[0])) \($0[1])" })"
            if seen(got) != want || seen(joined(got, incoming)) != want || seen(joined(got, got)) != want { wrong.append("\(v["name"] ?? ""): \(seen(got)) ≠ \(want)") }
        }
        for v in commentCases {
            func comment(_ x: Any?) -> Deliver.Comment? {
                let full: [String: Any] = ["id": uid(1).uuidString, "asset": uid(2).uuidString, "version": uid(3).uuidString, "author": "A", "created": "2026-11-16T08:00:00Z",
                                           "completed": false, "replies": [Any]()]
                return (try? JSONSerialization.data(withJSONObject: full.merging(x as? [String: Any] ?? [:]) { $1 })).flatMap { try? Deliver.decoder.decode(Deliver.Comment.self, from: $0) }
            }
            guard let stored = comment(v["stored"]), let incoming = comment(v["incoming"]) else { wrong.append("\(v["name"] ?? ""): unreadable"); continue }
            let got = DeliverMerge.comment(stored: stored, incoming: incoming)
            if got.text != v["text"] as? String || got.completed != v["completed"] as? Bool || got.rev != v["rev"] as? Int || got.by != v["by"] as? String
                || (got.reactions ?? [:]).count != v["reactions"] as? Int || DeliverMerge.comment(stored: got, incoming: stored).text != got.text {
                wrong.append("\(v["name"] ?? ""): “\(got.text)” \(got.completed) \(got.reactions ?? [:]) \(got.rev ?? 0) \(got.by ?? "")")
            }
        }
        check("DE-2/13: two Macs' versions and comment changes join as on the host (shared cases)", versionCases.count >= 11 && commentCases.count >= 2 && wrong.isEmpty, wrong.joined(separator: " | "))

        // DE-11: a folder of 2,000 files is one save and one change for the host; so are a status and a move of all of them.
        let store = DeliverStore(root: base.appendingPathComponent("Review", isDirectory: true)), publish = ReviewPublish(store: store)
        guard let project = try? store.newProject("Spring") else { return check("audit: setup", false, "") }
        let files = base.appendingPathComponent("Clips", isDirectory: true)
        try? fm.createDirectory(at: files, withIntermediateDirectories: true)
        for n in 0..<2000 { fm.createFile(atPath: files.appendingPathComponent("Clip \(n).mov").path, contents: Data([1])) }
        var notes: [DeliverStore.Journal] = []
        store.journal = { notes.append($0) }
        let began = Date.now
        let added = (try? store.add([files], to: project.id, folder: nil)) ?? []
        let assetNotes = notes.filter { if case .objects(_, _, _, let assets, _) = $0 { !assets.isEmpty } else { false } }.count
        notes = []
        store.setStatus(.inProgress, of: added.map(\.id), by: "Editor")
        let statusNotes = notes.count
        store.move(assets: added.map(\.id), to: nil)
        let all = store.content(project.id).assets
        check("DE-11: 2,000 files, one save; status and move of all of them too", added.count == 2000 && assetNotes == 1 && statusNotes == 2 && notes.count == 3
              && all.allSatisfy { $0.status == .inProgress && $0.folder == nil }, "\(added.count) \(assetNotes) \(statusNotes) \(notes.count) \(String(format: "%.1f", Date.now.timeIntervalSince(began))) s")

        // DE-3: that project goes up in lines every host reads (1 MiB), with nothing missing.
        let manifest = publish.manifest(project: project.id, only: nil, host: nil).json
        let pieces = DeliverSync.pieces(manifest)
        let sizes = pieces.map { (try? JSONSerialization.data(withJSONObject: ["op": "publish", "merge": true, "manifest": $0]))?.count ?? .max }
        let sentAssets = Set(pieces.flatMap { ($0["projects"] as? [[String: Any]] ?? []).flatMap { ($0["assets"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } } })
        check("DE-3: a big project goes in lines under 1 MiB, whole", pieces.count > 1 && sizes.allSatisfy { $0 < 1 << 20 } && sentAssets.count == 2000, "\(sizes) \(sentAssets.count)")

        // DE-10: a link's long history from a host: read once, each entry once, counted right.
        store.journal = nil
        guard let link = try? store.newLink(scope: .project(project.id), title: "Client") else { return check("audit: link", false, "") }
        let history = (0..<5000).map { n in Deliver.Activity(link: link.id, at: Date.now.addingTimeInterval(-Double(n)), name: "Viewer \(n % 7)", kind: n % 5 == 0 ? "opened" : "viewed") }
        let entries: [[String: Any]] = history.compactMap { item in (try? Deliver.encoder.encode(item)).flatMap { try? JSONSerialization.jsonObject(with: $0) }.map { ["activity": $0] } }
        let start = Date.now
        publish.merge(entries, project: project.id)
        publish.merge(entries, project: project.id)
        let views = store.views(link.id), took = Date.now.timeIntervalSince(start)
        store.log(.init(link: link.id, name: "New", kind: "opened"))
        check("DE-10: 5,000 activity entries come in at once, once each", store.activity(link.id).count == 5001 && views == (1000, 7) && store.views(link.id) == (1001, 8) && took < 15,
              "\(store.activity(link.id).count) \(views) \(String(format: "%.1f", took)) s")

        // DE-1: the log's order decides: a status set by hand after an approval stays; one set here and not sent yet too.
        let hero = added[0].id, version = added[0].current.id
        func approval(_ decision: String) -> [String: Any] {
            ["approval": ["id": UUID().uuidString, "asset": hero.uuidString, "version": version.uuidString, "author": "Client", "decision": decision, "created": DeliverServer.date(.now)]]
        }
        func status(_ value: String) -> [String: Any] { ["field": ["id": UUID().uuidString, "asset": hero.uuidString, "field": "status", "value": value, "by": "Editor", "at": DeliverServer.date(.now)]] }
        let approve = approval("approve")
        publish.merge([approve, status("inProgress")], project: project.id)
        let byHand = store.find(hero)?.asset.status
        publish.merge([status("inProgress"), approval("approve")], project: project.id)
        let approved = store.find(hero)?.asset.status
        publish.merge([approval("changes")], project: project.id, unsent: [status("approved")])
        check("DE-1: the last word on a status counts, by hand or by approval", byHand == .inProgress && approved == .approved && store.find(hero)?.asset.status == .approved
              && store.approvals(project.id).count == 3, "\(String(describing: byHand)) \(String(describing: approved)) \(String(describing: store.find(hero)?.asset.status)) \(store.approvals(project.id).count)")
        var said: [[String: Any]] = []
        store.journal = { if case .entries(let list) = $0 { said += list } }
        store.setStatus(.needsReview, of: hero, by: "Editor")
        store.journal = nil
        check("DE-1: a status set here goes in the host's log too", (said.first?["field"] as? [String: Any])?["value"] as? String == "needsReview", "\(said)")

        // DE-12: the project's switches go over, off as well; a wire without them (an older Pluck) leaves this Mac's.
        store.setOption(project: project.id) { $0.transcripts = true; $0.uhd = true; $0.spokenLanguage = "nl" }
        let mine = store.project(project.id)!
        var wire = ReviewPublish.meta(mine)
        let same = DeliverSync.project(wire)
        for key in ["transcripts", "uhd", "spokenLanguage"] { wire[key] = nil }
        let old = DeliverSync.project(wire, over: mine)
        var off = mine
        off.transcripts = nil; off.uhd = nil; off.spokenLanguage = nil
        let turnedOff = DeliverSync.project(ReviewPublish.meta(off), over: mine)
        check("DE-12: project switches stay after a sync", same?.transcripts == true && same?.spokenLanguage == "nl" && old?.transcripts == true && old?.uhd == true && old?.spokenLanguage == "nl"
              && turnedOff?.transcripts == nil && turnedOff?.uhd == nil && turnedOff?.spokenLanguage == nil, "\(String(describing: old))")

        // DE-16: v3, v5 and v4 rendered together: v5 is offered; v4 later isn't.
        var one = Deliver.Asset(name: "Hero_v2", kind: .video, versions: [.init(number: 2, path: "/x/Hero_v2.mov", size: 1)])
        one.folder = nil
        store.edit(project.id) { $0.assets = [one] }
        let watcher = DeliverWatch(store: store)
        watcher.posted = { _, _, _ in }
        let watch = DeliverWatch.Watch(project: project.id, local: files.path)
        watcher.add(watch)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func render(_ n: Int) -> (path: String, name: String, size: Int64, modified: Date) { ("/r/Hero_v\(n).mov", "Hero_v\(n).mov", 5_000_000, t0) }
        for at in [t0, t0.addingTimeInterval(11)] { watcher.consider([render(3), render(5), render(4)], watch: watch, now: at) }
        let highest = watcher.found.map(\.number)
        for at in [t0.addingTimeInterval(20), t0.addingTimeInterval(40)] { watcher.consider([("/r2/Hero_v4.mov", "Hero_v4.mov", 5_000_000, t0)], watch: watch, now: at) }
        check("DE-16: the highest of several new versions is offered", highest == [5] && watcher.found.map(\.number) == [5], "\(highest) \(watcher.found.map(\.number))")

        // DE-17: what's exported has no team notes unless asked for, and says so then; nor do Resolve's markers.
        let probe = Deliver.Probe(duration: 4, fpsNum: 25, fpsDen: 1, width: 1920, height: 1080, startTimecode: "00:00:00:00", dropFrame: false, hasAudio: true, frames: 100)
        var note = Deliver.Comment(asset: one.id, version: one.current.id, frame: 10, text: "Logo early", author: "Client")
        note.replies = [.init(text: "Client is wrong", author: "Editor", internal: true), .init(text: "Moved", author: "Editor")]
        let team = Deliver.Comment(asset: one.id, version: one.current.id, frame: 20, text: "Budget is gone", author: "Editor", internal: true)
        let clip = DeliverExport.Clip(name: "Hero", version: 2, probe: probe)
        let out = DeliverExport.exported([note, team], includeInternal: false), full = DeliverExport.exported([note, team], includeInternal: true)
        let shared = DeliverExport.csv(out, clip: clip) + DeliverExport.text(out, clip: clip)
        let marks = DeliverResolveMarkers.markers([note, team], probe: probe, rate: 25, openOnly: false, includeInternal: false)
        check("DE-17: exports leave out team notes, or mark them", !shared.contains("wrong") && !shared.contains("Budget") && shared.contains("Moved")
              && DeliverExport.text(full, clip: clip).contains("Editor  (internal): Client is wrong") && DeliverExport.csv(full, clip: clip).contains("Editor  (internal): Client is wrong")
              && marks.count == 1 && !marks[0].note.contains("wrong") && marks[0].note.contains("Moved"), shared)

        // DE-25: a line cut short by a crash doesn't take the next one with it: see the host test. DE-21: a damaged file is kept.
        let linksFile = store.root.appendingPathComponent("links.json")
        try? Data("[{\"id\": broken".utf8).write(to: linksFile)
        let damaged = DeliverStore(root: store.root)
        _ = try? damaged.newLink(scope: .project(project.id), title: "After")
        let aside = ((try? fm.contentsOfDirectory(atPath: store.root.path)) ?? []).filter { $0.hasPrefix("links.json.unreadable-") }
        let kept = aside.first.flatMap { try? String(contentsOf: store.root.appendingPathComponent($0), encoding: .utf8) }
        check("DE-21: a review file that can't be read is set aside, not written over", aside.count == 1 && kept == "[{\"id\": broken"
              && DeliverStore(root: store.root).links.map(\.title) == ["After"], "\(aside)")

        // DE-23: a card's picture comes small, off the main thread, and is known after that.
        var photo = Deliver.Asset(name: "Photo", kind: .image, versions: [.init(number: 1, path: "/nowhere/p.jpg", size: 1)])
        photo.versions[0].copy = .ready(["image"])
        let folder = store.copies(photo.current.id)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if let context = CGContext(data: nil, width: 2560, height: 1440, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
           let image = context.makeImage() { _ = DeliverExport.jpeg(image, folder.appendingPathComponent("image.jpg")) }
        let small = await DeliverPictures.load("image.jpg", photo, photo.current, side: 800, store: store)
        check("DE-23: a card's picture is made small once and kept", small.map { max($0.width, $0.height) } == 800
              && DeliverPictures.known(DeliverPictures.key("image.jpg", photo.current, side: 800)) != nil, "\(small?.width ?? 0)")
    }

    /// DE-9: a frame of a video that's only on the NAS (a comments' PDF), from its review copy there, is the original's frame.
    static func nasFrameCheck(_ original: URL, copies: URL, store: DeliverStore, base: URL) async {
        let publish = ReviewPublish(store: DeliverStore(root: base.appendingPathComponent("NASFrame", isDirectory: true)))
        guard let host = publish.addNAS(name: "Frame NAS", address: "frame.test:8790", pairing: "pluck-host:" + DeliverKeys.base64url(Data(repeating: 6, count: 32)) + "@"
                                        + Array(repeating: "AB", count: 32).joined(separator: ":")) else { return check("DE-9: a frame from the NAS", false, "setup") }
        let before = ReviewHostClient.fake, asset = UUID(), version = UUID()
        ReviewHostClient.fake = { request, _ in
            if (request["path"] as? String)?.hasSuffix("/ready.json") == true { return ["bytes": Data(#"{"renditions":["1080"]}"#.utf8)] } // (the host writes it)
            guard request["op"] as? String == "get" else { return ["ok": true] }
            guard let path = request["path"] as? String, path.hasPrefix("copies/\(version.uuidString)/"),
                  let data = try? Data(contentsOf: copies.appendingPathComponent(String(path.dropFirst("copies/\(version.uuidString)/".count)))) else { return ["error": "not found"] }
            let from = min(Int(request["offset"] as? Int64 ?? 0), data.count)
            return ["bytes": data.subdata(in: from..<min(from + Int(request["length"] as? Int64 ?? .max / 2), data.count))]
        }
        ReviewHostTunnel.lanProbe = { _, _ in true }
        DeliverPlayback.testHosts = [host]
        defer { ReviewHostClient.fake = before; ReviewHostTunnel.lanProbe = nil; DeliverPlayback.testHosts = nil }
        func grey(_ image: CGImage?) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 32 * 18)
            guard let image, let context = CGContext(data: &out, width: 32, height: 18, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return [] }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 18))
            return out
        }
        var off: [Double] = []
        if case .copy(let copy) = await DeliverPlayback.fromHost(asset, version, audio: false) {
            let last = copy.indexes[copy.renditions[0]]?.segments.last?.t ?? 0
            for seconds in [0.5, last + 0.3] { // (the first piece and the last one)
                let mine = grey(await DeliverExport.image(original, seconds: seconds, maxSide: 640)), theirs = grey(await DeliverPlayback.frame(copy, seconds: seconds, maxSide: 640))
                off.append(mine.isEmpty || theirs.isEmpty ? 255 : zip(mine, theirs).map { abs(Double($0) - Double($1)) }.reduce(0, +) / Double(mine.count))
            }
            off.append(last)
            copy.ranges.close()
        }
        check("DE-9: a frame of a video that's only on the NAS is the right one", off.count == 3 && off[0] < 8 && off[1] < 8, "\(off)")
    }

    /// Against a NAS in this process.
    static func deliverAuditHostTest() async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("DeliverAuditHost-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let before = ReviewHostClient.fake
        defer {
            ReviewHostClient.fake = before
            DeliverPlayback.testHosts = nil
            try? fm.removeItem(at: base)
        }
        let fake = ReviewFakeHost()
        ReviewHostClient.fake = { fake.answer($0, $1) }
        let store = DeliverStore(root: base.appendingPathComponent("Review", isDirectory: true)), publish = ReviewPublish(store: store)
        let fp = Array(repeating: "AB", count: 32).joined(separator: ":")
        let clip = base.appendingPathComponent("Clip.mov")
        fm.createFile(atPath: clip.path, contents: Data(repeating: 3, count: 4000))
        guard let host = publish.addNAS(name: "Audit NAS", address: "audit.test:8790", pairing: "pluck-host:" + DeliverKeys.base64url(Data(repeating: 7, count: 32)) + "@" + fp),
              let project = try? store.newProject("Audit"), let asset = (try? store.add([clip], to: project.id, folder: nil))?.first,
              let link = try? store.newLink(scope: .project(project.id), title: "Client") else { return check("audit host: setup", false, "") }

        // DE-7: a reply made just before Pluck quits goes to a host that isn't the data NAS at the next start.
        await publish.publish(.project(project.id), to: host)
        await publish.pull()
        ReviewHostClient.fake = { _, _ in nil }
        let reply = try? store.addComment(asset: asset.id, version: asset.current.id, frame: nil, text: "Fixed in v2", author: "Editor")
        ReviewHostClient.fake = { fake.answer($0, $1) }
        let restarted = ReviewPublish(store: DeliverStore(root: store.root))
        await restarted.pull()
        await restarted.pull()
        let arrived = fake.entries.filter { ($0["comment"] as? [String: Any])?["id"] as? String == reply?.id.uuidString }.count
        check("DE-7: what wasn't sent before quitting is sent after", publish.publications.count == 1 && reply != nil && arrived == 1, "\(publish.publications.count) \(arrived)")

        // DE-6: half-made burned-in copies stay here; finished ones go.
        let folder = store.copies(asset.current.id), marked = DeliverCopies.marked(folder, link: link.id)
        try? fm.createDirectory(at: marked, withIntermediateDirectories: true)
        fm.createFile(atPath: marked.appendingPathComponent("poster.jpg").path, contents: Data([1]))
        func names() -> [String] { publish.manifest(project: project.id, only: nil, host: host).files.map(\.path) }
        let half = names().contains { $0.contains("/wm-") }
        fm.createFile(atPath: marked.appendingPathComponent("ready").path, contents: Data())
        check("DE-6: a link's burned-in copies go up once they're whole", !half && names().contains { $0.hasSuffix("/wm-\(link.id.uuidString)/poster.jpg") }, "\(names())")

        // DE-22: a move the NAS refuses is said, "Synced" isn't, and the next round finishes it.
        let nas = ReviewFakeHost()
        let team = DeliverStore(root: base.appendingPathComponent("Team", isDirectory: true)), teamPublish = ReviewPublish(store: team)
        guard let data = teamPublish.addNAS(name: "Data NAS", address: "data.test:8790", pairing: "pluck-host:" + DeliverKeys.base64url(Data(repeating: 8, count: 32)) + "@" + fp),
              let spring = try? team.newProject("Spring"), let hero = (try? team.add([clip], to: spring.id, folder: nil))?.first,
              let client = try? team.newLink(scope: .project(spring.id), title: "Client") else { return check("audit host: setup 2", false, "") }
        let sync = DeliverSync(store: team, publish: teamPublish)
        sync.manual = true
        ReviewHostClient.fake = { request, body in request["op"] as? String == "publish" ? ["error": "disk-full"] : nas.answer(request, body) }
        let refused = (try? await sync.migrate(to: data)) == nil, problem = sync.problem, footer = sync.footer ?? ""
        await sync.round()
        let still = sync.state.migrated == nil && sync.footer?.hasPrefix(String(localized: "Synced with")) != true
        ReviewHostClient.fake = { nas.answer($0, $1) }
        await sync.round()
        check("DE-22: a move that didn't work is said and goes on by itself", refused && problem != nil && footer == String(localized: "Can’t sync: \(problem ?? "")") && still
              && sync.state.migrated != nil && nas.objects["project:" + spring.id.uuidString] != nil && sync.footer?.hasPrefix(String(localized: "Synced with")) == true,
              "\(refused) \(footer) \(still) \(sync.footer ?? "-")")

        // DE-4: a link turned off while a long upload runs is off on the NAS at once, not after it.
        sync.testFlushPause = .seconds(4)
        team.rename(asset: hero.id, to: "Long upload")
        let pushing = Task { await sync.round() }
        try? await Task.sleep(for: .milliseconds(300))
        team.revoke(client.id)
        await sync.round()
        let offFirst = nas.objects["link:" + client.id.uuidString]?.wire["revoked"] is String, busy = nas.objects["asset:" + hero.id.uuidString]?.wire["name"] as? String != "Long upload"
        sync.testFlushPause = nil
        await pushing.value
        await sync.round()
        check("DE-4: a link turned off doesn't wait behind an upload", offFirst && busy && nas.objects["asset:" + hero.id.uuidString]?.wire["name"] as? String == "Long upload" && sync.outbox().isEmpty,
              "\(offFirst) \(busy) \(sync.outbox().count)")

        // DE-25: a line cut short by a crash loses only itself.
        let outbox = team.root.appendingPathComponent("outbox.jsonl")
        try? Data("{\"n\": 900, \"publ".utf8).write(to: outbox)
        team.rename(project: spring.id, to: "Spring 2")
        await sync.round()
        check("DE-25: the change after a torn outbox line still goes up", nas.objects["project:" + spring.id.uuidString]?.wire["name"] as? String == "Spring 2", "")

        // DE-20: a client's file removed on another Mac doesn't come back with its upload entry; one that's new still does.
        teamPublish.update(host: data.id) { $0.outageLevel = 1 }
        let gone = UUID(), fresh = UUID()
        func upload(_ id: UUID) -> [String: Any] {
            ["upload": ["id": id.uuidString, "for": "asset", "path": "uploads/\(client.id.uuidString)/\(id.uuidString).mov", "name": "Client \(id.uuidString.prefix(4)).mov", "size": 10,
                        "link": client.id.uuidString, "by": "Client"], "seq": 0]
        }
        for id in [gone, fresh] { nas.entries.append(upload(id).merging(["seq": nas.entries.count + 1]) { $1 }) }
        nas.storeSeq += 1
        nas.objects["asset:" + gone.uuidString] = (["id": gone.uuidString, "kind": "asset", "project": spring.id.uuidString, "rev": 3, "at": DeliverServer.date(.now), "by": "another"], nas.storeSeq, true)
        await sync.round()
        check("DE-20: a client's file removed elsewhere stays removed", team.find(gone) == nil && team.find(fresh) != nil, "\(team.content(spring.id).assets.map(\.name))")

        // DE-9: a photo that's only on the NAS: its picture comes from there and is kept.
        let jpeg = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .jpeg, properties: [:]) ?? Data()
        let photo = team.addReferences([(name: "Photo", kind: .image, path: ReviewPublish.nasPath(host: data.id, path: "photos/Photo.jpg"), size: 1)], to: spring.id)[0]
        var gets = 0
        ReviewHostClient.fake = { request, body in
            guard request["op"] as? String == "get" else { return nas.answer(request, body) }
            gets += 1
            return request["path"] as? String == "copies/\(photo.current.id.uuidString)/image.jpg" ? ["bytes": jpeg] : ["error": "not found"]
        }
        DeliverPlayback.testHosts = [data]
        let picture = await DeliverPictures.load("image.jpg", photo, photo.current, side: 0, store: team)
        _ = await DeliverPictures.load("image.jpg", photo, photo.current, side: 32, store: team)
        let still9 = await DeliverExport.still(for: Deliver.Comment(asset: photo.id, version: photo.current.id, text: "x", author: "A", anchor: [0.5, 0.5]), asset: photo, version: photo.current, store: team)
        check("DE-9: a picture that's only on the NAS shows, and is in the comments' PDF", !jpeg.isEmpty && picture?.width == 64 && gets == 1 && still9 != nil
              && fm.fileExists(atPath: team.copies(photo.current.id).appendingPathComponent("image.jpg").path), "\(String(describing: picture?.width)) \(gets)")

        // DE-15: a full NAS ends the wait: the file goes in from this Mac, flagged; it isn't sent again and again.
        ReviewHostClient.fake = { request, body in request["op"] as? String == "upload-begin" ? ["error": "space"] : nas.answer(request, body) }
        let queue = DeliverShareQueue(store: team, publish: teamPublish)
        let spot = base.appendingPathComponent("Spot.mov")
        fm.createFile(atPath: spot.path, contents: Data(repeating: 5, count: 100))
        queue.add(.init(file: spot.path, size: 100, project: spring.id, upload: .init(host: data.id, folder: "renders/Client")))
        async let a = queue.attempt()
        async let b = queue.attempt()
        _ = await (a, b)
        let local = team.content(spring.id).assets.filter { $0.name == "Spot" }
        let flagged = DeliverUploads.shared.failures.contains { $0.version == local.first?.current.id && $0.why == String(localized: "There isn’t enough space on the NAS.") }
        queue.add(.init(file: base.appendingPathComponent("Gone.mov").path, size: 100, project: spring.id, upload: .init(host: data.id, folder: "renders/Client")))
        await queue.attempt()
        // (Away: it waits, as before.)
        ReviewHostClient.fake = { _, _ in nil }
        queue.add(.init(file: spot.path, size: 100, project: spring.id, upload: .init(host: data.id, folder: "renders/Client")))
        await queue.attempt()
        check("DE-15: an upload that can't work stops waiting and says why", local.count == 1 && local.first?.current.path == spot.path && flagged && queue.entries.count == 1, "\(local.count) \(flagged) \(queue.entries.count)")
        DeliverNASAlert.shared.dismiss(now: .distantPast)
    }
}
