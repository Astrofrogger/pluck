import Foundation

extension PhotoSelfTest {
    /// Deliver after 4.1.5: a link counts as off its host only once the host said so, clients' uploads are never lost on
    /// the way, and a new version takes `approvedFinal` out again. Stand-in hosts and temporary folders only.
    static func deliverNextTest() async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("DeliverNext-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let saved = (ReviewHostClient.fake, ReviewHostUploads.ask)
        defer {
            (ReviewHostClient.fake, ReviewHostUploads.ask) = saved
            DeliverNASAlert.shared.dismiss(now: .distantPast)
            try? fm.removeItem(at: base)
        }
        deliverNextFormats(base)
        deliverNextProjectFile(base)
        await deliverNextNAS(base)
        await deliverNextMac(base)
        await deliverNextFirstUpload(base)
    }

    private static func waitFor(_ condition: () -> Bool) async { for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(25)) } }

    /// Files and messages from 4.1.5 (without the new keys), and what's sent only when it's known.
    private static func deliverNextFormats(_ base: URL) {
        let id = UUID().uuidString
        let host = try? Deliver.decoder.decode(Deliver.Host.self, from: Data(#"{"id":"\#(id)","name":"NAS","kind":"nas"}"#.utf8))
        let state = try? Deliver.decoder.decode(DeliverSync.State.self, from: Data(#"{"storeSeq":3,"logSeq":0}"#.utf8))
        let made = try? Deliver.encoder.encode(Deliver.Publication(scope: .project(UUID()), host: UUID()))
        let plain = made.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check("deliver next: files from 4.1.5", host != nil && host?.leaving == nil && state?.storeSeq == 3 && state?.logRead == nil
              && !plain.isEmpty && !plain.contains("removing") && !plain.contains("unsent") && !plain.contains("emptied"), plain)
        let hex = String(repeating: "0a", count: 32), coded = DeliverKeys.base64url(Data(repeating: 10, count: 32))
        check("deliver next: an upload's sum in either form", ReviewHostUploads.hexSum(hex.uppercased()) == hex && ReviewHostUploads.hexSum(coded) == hex
              && ReviewHostUploads.hexSum("abc") == nil && ReviewHostUploads.hexSum(nil) == nil)
        check("deliver next: who sends goes along when known", ReviewPublish.append([], person: nil)["person"] == nil
              && ReviewPublish.append([], person: "p1")["person"] as? String == "p1")

        // On the always-on Mac: what no editor fetched stays, the rest of the folder goes.
        let fm = FileManager.default
        func hosted(_ name: String, _ file: String) -> URL {
            let folder = base.appendingPathComponent(name, isDirectory: true)
            for path in ["bundle/manifest.json", file] {
                try? fm.createDirectory(at: folder.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: folder.appendingPathComponent(path).path, contents: Data("x".utf8))
            }
            ReviewHosting.clear(folder)
            return folder
        }
        let kept = hosted("Pluck Review kept", "uploads/L/a.mov"), gone = hosted("Pluck Review gone", "uploads/.partial/a.part")
        check("deliver next: an upload nobody fetched stays on the always-on Mac", fm.fileExists(atPath: kept.appendingPathComponent("uploads/L/a.mov").path)
              && !fm.fileExists(atPath: kept.appendingPathComponent("bundle").path) && !fm.fileExists(atPath: gone.path))
    }

    /// A new version isn't approved yet: `approvedFinal` goes, Archive's own keys stay.
    private static func deliverNextProjectFile(_ base: URL) {
        let share = base.appendingPathComponent("Share", isDirectory: true), folder = share.appendingPathComponent("Acme/Launch", isDirectory: true)
        let file = folder.appendingPathComponent("Exports/Hero.mov")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8))
        let savedVolumes = OfficeGroup.testVolumes
        OfficeGroup.testVolumes = [(prefix: share.standardizedFileURL.path, remount: "smb://nas-selftest/work")]
        defer { OfficeGroup.testVolumes = savedVolumes }
        let store = DeliverStore(root: base.appendingPathComponent("Final", isDirectory: true))
        guard let project = try? store.newProject("Launch"),
              let asset = store.addReferences([(name: "Hero", kind: .video, path: file.path, size: 1)], to: project.id).first else { return check("deliver next: project", false) }
        DeliverProjectFile.merge(["approvedFinal": "2026-12-01T00:00:00Z", "hold": true], into: folder)
        let before = DeliverProjectFile.read(folder)["approvedFinal"] is String
        _ = try? store.addVersion(reference: file.path, size: 1, to: asset.id)
        let after = DeliverProjectFile.read(folder)
        check("deliver next: a new version isn't approved yet", before && after["approvedFinal"] == nil && after["hold"] as? Bool == true, "\(before) \(after)")
    }

    /// A store with a project, a link on it, and it published on `host` (as saved by an earlier run of Pluck).
    private static func deliverNextStore(_ root: URL, on host: Deliver.Host) -> (store: DeliverStore, project: UUID, link: Deliver.ShareLink)? {
        let store = DeliverStore(root: root)
        guard let project = try? store.newProject("Launch"), let link = try? store.newLink(scope: .project(project.id), title: "Client") else { return nil }
        try? Deliver.encoder.encode([host]).write(to: root.appendingPathComponent("hosts.json"))
        try? Deliver.encoder.encode([Deliver.Publication(scope: .project(project.id), host: host.id)]).write(to: root.appendingPathComponent("published.json"))
        return (store, project.id, link)
    }

    private static func deliverNextNAS(_ base: URL) async {
        let root = base.appendingPathComponent("NAS", isDirectory: true), address = "nas-next.test:8790"
        let pin = Array(repeating: "CD", count: 32).joined(separator: ":")
        let nas = Deliver.Host(name: "NAS", kind: .nas, address: address, pin: pin)
        DeliverKeychain.save(Data(DeliverKeys.base64url(DeliverKeys.random(32)).utf8), as: address, service: DeliverKeychain.hostService)
        defer { DeliverKeychain.delete(address, service: DeliverKeychain.hostService) }
        guard let (store, project, link) = deliverNextStore(root, on: nas) else { return check("deliver next: NAS", false) }
        var answers = false, ops: [String] = []
        ReviewHostClient.fake = { request, _ in
            guard answers else { return nil }
            guard let op = request["op"] as? String else { return ["ok": true] }
            ops.append(op)
            return op == "get" ? ["ok": true, "size": 4, "bytes": Data([1, 2, 3, 4])] : ["ok": true, "seq": 0]
        }

        // An upload the NAS couldn't send yet isn't forgotten, also not by a restart.
        let upload: [String: Any] = ["seq": 1, "upload": ["link": link.id.uuidString, "name": "Notes.png", "path": "uploads/\(link.id.uuidString)/n.png", "size": 4]]
        await ReviewPublish(store: store).importUploads([upload], project: project, host: nas)
        let none = store.content(project).assets.isEmpty
        answers = true
        let publish = ReviewPublish(store: store)
        await publish.importUploads([], project: project, host: nas)
        let arrived = store.content(project).assets.first
        check("deliver next: a NAS's upload waits until it's here", none && ops == ["get", "delete"] && arrived?.name == "Notes"
              && arrived.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0.current.path)) } == Data([1, 2, 3, 4]), "\(none) \(ops)")
        await publish.importUploads([], project: project, host: nas)
        check("deliver next: and is taken once", ops == ["get", "delete"] && store.content(project).assets.count == 1, "\(ops)")

        // Not answering: the publication stays, marked, also after a restart; the server isn't forgotten either.
        answers = false
        if let id = publish.publications.first?.id { await publish.remove(id) }
        let restarted = ReviewPublish(store: store)
        check("deliver next: not off a host that didn't say so", publish.publications.first?.removing == true && restarted.publications.first?.removing == true
              && publish.problem == String(localized: "The host didn’t answer."), "\(publish.publications) \(publish.problem ?? "-")")
        var gone = false
        restarted.removeHost(nas.id) { gone = true }
        try? await Task.sleep(for: .milliseconds(1500))
        let stays = restarted.host(nas.id)?.leaving == true && !gone && ReviewHostClient.key(nas) != nil && !restarted.choices.contains { $0.id == nas.id }
        answers = true
        ops = []
        await restarted.pull()
        await waitFor { restarted.host(nas.id) == nil }
        check("deliver next: a server goes once its links are off", stays && ops.contains("publish") && restarted.publications.isEmpty && restarted.host(nas.id) == nil
              && ReviewHostClient.key(nas) == nil, "\(stays) \(ops) \(restarted.publications.count)")

        // One that's gone for good: only when the owner says so.
        answers = false
        guard deliverNextStore(root, on: nas) != nil else { return }
        let last = ReviewPublish(store: store)
        last.removeHost(nas.id, anyway: true) { gone = true }
        check("deliver next: a server let go of anyway", gone && last.host(nas.id) == nil && last.publications.isEmpty)
    }

    /// An always-on Mac: links off, then what clients sent fetched (carrying on where it was cut off), only then its folder.
    private static func deliverNextMac(_ base: URL) async {
        let fm = FileManager.default, root = base.appendingPathComponent("Mac", isDirectory: true)
        let mac = Deliver.Host(name: "Office Mac", kind: .mac, address: UUID().uuidString)
        guard let (store, project, link) = deliverNextStore(root, on: mac) else { return check("deliver next: Mac", false) }
        let publish = ReviewPublish(store: store)
        let office = base.appendingPathComponent("Office/" + ReviewPublish.dataName(host: mac.id, project: project), isDirectory: true)
        let path = "uploads/\(link.id.uuidString)/big.mov", file = office.appendingPathComponent(path)
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data(repeating: 7, count: OfficeLink.fileChunk) + Data("tail".utf8)
        fm.createFile(atPath: file.path, contents: bytes)
        let sum = RemotePullManager.sha256(file) ?? "", raw = stride(from: 0, to: sum.count, by: 2).compactMap { UInt8(sum.dropFirst($0).prefix(2), radix: 16) }
        let entry: [String: Any] = ["seq": 1, "upload": ["link": link.id.uuidString, "name": "Big.mov", "path": path, "size": bytes.count, "sha256": DeliverKeys.base64url(Data(raw))]]
        var asks: [String] = [], cut = true, hashed = false
        ReviewHostUploads.ask = { action, arguments in
            guard action == ReviewHostUploads.action else {
                asks.append(action)
                if action == "reviewUnhost" { ReviewHosting.clear(office) }
                return action == "reviewPull" ? ["entries": arguments["since"] as? Int == 0 ? [entry] : [], "seq": 1] : ["ok": true]
            }
            let offset = (arguments["offset"] as? NSNumber)?.int64Value ?? 0
            asks.append("\(arguments["step"] ?? "")" + (arguments["step"] as? String == "data" ? "\(offset)" : ""))
            if cut, offset > 0 { cut = false; throw OfficeLink.Failure.unreachable }
            let answer = try await ReviewHostUploads.answer(arguments, in: office)
            if answer["sha256"] != nil { hashed = true }
            return answer
        }
        let half = "data\(OfficeLink.fileChunk)"
        if let id = publish.publications.first?.id { await publish.remove(id) }
        await waitFor { !cut }
        try? await Task.sleep(for: .milliseconds(200))
        check("deliver next: an upload still there keeps the review there", publish.publications.first?.removing == true && fm.fileExists(atPath: file.path)
              && asks == ["reviewLinks", "reviewPull", "info", "data0", half], "\(asks)")
        asks = []
        await ReviewPublish(store: store).importUploads([], project: project, host: mac)
        let made = store.content(project).assets.first
        check("deliver next: a cut-off fetch carries on, checked", asks == ["info", half, "delete"] && !hashed && made?.name == "Big"
              && made.flatMap { RemotePullManager.sha256(URL(fileURLWithPath: $0.current.path)) } == sum, "\(asks) \(hashed)")
        asks = []
        await publish.pull()
        check("deliver next: then it's off the always-on Mac", asks == ["reviewLinks", "reviewPull", "reviewUnhost"]
              && publish.publications.isEmpty && !fm.fileExists(atPath: office.path), "\(asks)")
    }

    /// The first client upload on a data NAS whose log was still empty becomes an asset; the log's history doesn't.
    private static func deliverNextFirstUpload(_ base: URL) async {
        let fake = ReviewFakeHost()
        ReviewHostClient.fake = { fake.answer($0, $1) }
        let store = DeliverStore(root: base.appendingPathComponent("Data", isDirectory: true)), publish = ReviewPublish(store: store)
        let pairing = "pluck-host:" + DeliverKeys.base64url(DeliverKeys.random(32)) + "@" + Array(repeating: "AB", count: 32).joined(separator: ":")
        guard let host = publish.addNAS(name: "Data NAS", address: "nas-data.test:8790", pairing: pairing), let project = try? store.newProject("Spring"),
              let link = try? store.newLink(scope: .project(project.id), title: "Client") else { return check("deliver next: data NAS", false) }
        defer { DeliverKeychain.delete("nas-data.test:8790", service: DeliverKeychain.hostService) }
        publish.update(host: host.id) { $0.outageLevel = 1 }
        let sync = DeliverSync(store: store, publish: publish)
        sync.manual = true
        do { try await sync.migrate(to: host) } catch { return check("deliver next: data NAS", false, "\(error)") }
        await sync.refresh()
        let empty = sync.state.logSeq == 0 && fake.entries.isEmpty
        fake.entries.append(["seq": 1, "upload": ["id": UUID().uuidString, "for": "asset", "link": link.id.uuidString, "name": "First.mov",
                                                  "path": "uploads/\(link.id.uuidString)/f.mov", "size": 4]])
        await sync.refresh()
        check("deliver next: the first upload on a data NAS arrives", empty && store.content(project.id).assets.map(\.name) == ["First"],
              "\(empty) \(sync.state.logSeq) \(store.content(project.id).assets.map(\.name))")
    }
}
