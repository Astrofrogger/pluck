import Foundation

/// Archive's sixth review (part of shrinksafety): Put Back never drops the only picture left and finishes one cut short,
/// a clip replaced or put on hold after its master was made stays, what a master can't keep is left as it is, a mount that
/// can't be read back never counts, nothing moves unsaved, one copy of Pluck at a time, and two Macs agree on hold, checks and copies.
extension PhotoSelfTest {
    static func shrinkSafety6Test() async {
        typealias S = ShrinkFolders
        let fm = FileManager.default
        let made = fm.temporaryDirectory.appendingPathComponent("pluck-shrinksafe6-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: made, withIntermediateDirectories: true)
        let base = S.real(made), share = base.appendingPathComponent("Safe6")
        let testVolumes = OfficeGroup.testVolumes
        let copies = base.appendingPathComponent("Copies")
        OfficeGroup.testVolumes = [(copies.path, "smb://test/copies6"), (share.path, "smb://test/safe6"), (share.path.replacingOccurrences(of: "/private/var/", with: "/var/"), "smb://test/safe6")]
        let decide = S.decide
        S.decide = { _ in .none }
        defer { OfficeGroup.testVolumes = testVolumes; S.decide = decide; try? fm.removeItem(at: base) }
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("shrink safety 6: ffmpeg", false, "no ffmpeg")
        }
        let old = Date.now.addingTimeInterval(-2 * 365 * 86400)
        let hd = S.Settings.compact.with(size: .hd, quality: .high)
        let holding = share.appendingPathComponent(S.holdingName)
        func write(_ path: String, _ count: Int, _ byte: UInt8 = 5) {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? Data(repeating: byte, count: count).write(to: URL(fileURLWithPath: path))
            try? fm.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
        func size(_ path: String) -> Int64? { (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64 }
        func film(_ url: URL, _ video: [String], filter: String = "null") {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            ProjectArchive.run(ffmpeg, ["-nostdin", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=1,noise=alls=3:allf=t,\(filter)"] + video + ["-f", "mov", url.path])
            try? fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        func bin(_ name: String) -> (URL) throws -> Void {
            { try FileManager.default.moveItem(at: $0, to: base.appendingPathComponent("\(name)-" + UUID().uuidString)) }
        }
        func center(_ name: String) -> ShrinkCenter {
            let made = ShrinkCenter(store: base.appendingPathComponent("\(name)/runs.json"), mac: "Mac A")
            made.quiet = 0
            made.editing = { _ in false }
            made.trash = bin("Trash")
            return made
        }
        func say(_ file: S.File) -> String { "\(file.state) \(file.note ?? "") \(file.problem ?? "")" }

        // 1 Put Back of a run into another folder: the original gone means the master is the only one left.
        let rushes = share.appendingPathComponent("Client/Film/Rushes").path, far = base.appendingPathComponent("Far").path
        var sent = S.File(path: rushes + "/A001.mov", folder: rushes, size: 1000, modified: old)
        (sent.state, sent.master, sent.masterSize) = (.done, far + "/A001.mov", 300)
        write(far + "/A001.mov", 300)
        let gone = S.putBack(sent, settings: hd, trash: bin("Trash"))
        check("shrink safety 6: Put Back with the original deleted: the master, the only one left, stays",
              gone.state == .done && gone.problem != nil && size(far + "/A001.mov") == 300, say(gone))
        // … moved to the folder to delete by a Pluck that quit before saving it: it comes back, then the master goes.
        write(S.movedPath(sent.path, holding: holding), 1000)
        let unsaved = S.putBack(sent, settings: hd, trash: bin("Trash"))
        check("shrink safety 6: … moved just before a quit, not saved: found in the folder to delete and put back",
              unsaved.state == .restored && size(sent.path) == 1000 && size(far + "/A001.mov") == nil, say(unsaved))

        // 2 Put Back cut short after the original (or its first part) went back: the next one finishes it.
        for parts in [false, true] {
            let name = parts ? "A002" : "A003", path = "\(rushes)/\(name).mov", second = "\(rushes)/\(name)_2.mov"
            var file = S.File(path: path, folder: rushes, size: parts ? 1500 : 1000, modified: old)
            (file.state, file.master, file.masterSize, file.moved) = (.done, path, 300, S.movedPath(path, holding: holding))
            write(path, 1000)
            file.originalHead = S.headHash(path)
            write("\(rushes)/.pluck-removed-\(name).mov", 300)
            if parts { file.parts = [second]; write(S.movedPath(second, holding: holding), 500) }
            let again = S.putBack(file, settings: hd, trash: bin("Trash"))
            check("shrink safety 6: Put Back cut short by a quit is finished (\(parts ? "a part still to go back" : "one file"))",
                  again.state == .restored && size(path) == 1000 && (!parts || size(second) == 500) && size("\(rushes)/.pluck-removed-\(name).mov") == nil, say(again))
        }
        // … and a master alone under the original's name (its original deleted, as it should be) never counts as the original.
        var deleted = S.File(path: rushes + "/A004.mov", folder: rushes, size: 1000, modified: old)
        (deleted.state, deleted.master, deleted.masterSize, deleted.moved, deleted.originalHead) = (.done, deleted.path, 300, S.movedPath(deleted.path, holding: holding), "x")
        write(deleted.path, 300)
        let kept = S.putBack(deleted, settings: hd, trash: bin("Trash"))
        check("shrink safety 6: Put Back once the original is deleted: the master stays", kept.state == .done && size(deleted.path) == 300 && !S.originalBack(deleted), say(kept))

        // 3 Resumed: a clip replaced since its master was made, or its project held meanwhile, stays; its master goes.
        for (name, held) in [("A005", false), ("A006", true)] {
            for renamed in [false, true] {
                let path = "\(rushes)/\(name).\(renamed ? "mp4" : "mov")", master = "\(rushes)/\(name).mov", temp = "\(rushes)/.pluck-\(name)-\(renamed).mov"
                var file = S.File(path: path, folder: rushes, size: 1000, modified: old)
                write(path, 1000)
                (file.state, file.master, file.masterSize, file.moved, file.temp) = (.working, master, 300, S.movedPath(path, holding: holding), temp)
                if renamed { write(master, 300, 7); file.masterHash = S.readBack(master).hash } else { write(temp, 300, 7) }
                if !held { write(path, 1100, 9) }
                let left = S.finish(file, settings: hd, held: { held ? "On hold" : nil })
                check("shrink safety 6: Resume after the clip was \(held ? "put on hold" : "replaced") (\(renamed ? "master already in" : "master hidden")): the clip stays, its master goes",
                      left.state == .skipped && size(path) == (held ? 1000 : 1100) && size(file.moved!) == nil && size(temp) == nil && (!renamed || size(master) == nil), say(left))
                try? fm.removeItem(atPath: path)
            }
        }

        // 4 Something already at the original's place in the folder to delete: said before the master is made.
        let clip = share.appendingPathComponent("Client/Film/Rushes/B001.mov")
        film(clip, ["-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le"])
        guard let found = S.scan([clip.deletingLastPathComponent()], ffprobe: ffprobe, minimum: 200_000, quiet: 0).first(where: { $0.path == clip.path }) else {
            return check("shrink safety 6: the test clip is found", false, "")
        }
        func prepared(_ file: S.File) -> S.File { S.prepare(file, settings: hd, holding: holding, ffmpeg: ffmpeg, ffprobe: ffprobe, quiet: 0) }
        write(S.movedPath(clip.path, holding: holding), 42)
        let blocked = prepared(found)
        check("shrink safety 6: another file at its place in the folder to delete: skipped, nothing made", blocked.state == .skipped && blocked.master == nil, say(blocked))
        try? fm.removeItem(atPath: S.movedPath(clip.path, holding: holding))

        // 5 A mount that answers from its own cache (rclone, FUSE): no master there, and one there isn't safe.
        let fileSystem = S.fileSystem
        S.fileSystem = { _ in ("macfuse", "rclone") }
        let mounted = prepared(found)
        S.fileSystem = fileSystem
        check("shrink safety 6: no masters on an rclone or FUSE mount", mounted.state == .failed && size(clip.path) == found.size, say(mounted))

        // 6 Transparency and interlaced fields, which a master can't keep: left as they are.
        let odd = share.appendingPathComponent("Client/Odd/Rushes")
        film(odd.appendingPathComponent("Alpha.mov"), ["-c:v", "prores_ks", "-profile:v", "4", "-pix_fmt", "yuva444p10le", "-alpha_bits", "16"], filter: "format=yuva444p10le,colorchannelmixer=aa=0.5")
        film(odd.appendingPathComponent("Fields.mov"), ["-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", "-flags", "+ildct"], filter: "setfield=tff")
        film(odd.appendingPathComponent("Plain.mov"), ["-c:v", "prores_ks", "-profile:v", "4", "-pix_fmt", "yuv444p10le"])
        let unkept = Dictionary(uniqueKeysWithValues: ["Alpha", "Fields", "Plain"].map {
            ($0, ProjectArchive.streams(odd.appendingPathComponent("\($0).mov").path, ffprobe: ffprobe, count: false))
        })
        check("shrink safety 6: transparency and fields are seen, a plain 4:4:4 clip isn't held back",
              unkept["Alpha"]?.unkeepable != nil && unkept["Fields"]?.unkeepable != nil && unkept["Plain"]?.unkeepable == nil,
              unkept.map { "\($0.key) \($0.value.pixelFormat) \($0.value.fieldOrder)" }.joined(separator: " | "))
        let oddFiles = S.scan([odd], ffprobe: ffprobe, minimum: 100_000, quiet: 0).filter { !$0.path.hasSuffix("Plain.mov") }.map(prepared)
        check("shrink safety 6: … and no master is made of them", oddFiles.count == 2 && oddFiles.allSatisfy { $0.state == .skipped }, oddFiles.map(say).joined(separator: " | "))

        // 7 Nothing moves when this Mac can't save its runs.
        let full = center("full")
        let fullID = full.add([found], settings: hd, roots: [clip.deletingLastPathComponent().path])
        full.editing = { _ in
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: base.appendingPathComponent("full").path)
            return false
        }
        await full.resume(fullID, ffmpeg: ffmpeg, ffprobe: ffprobe)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.appendingPathComponent("full").path)
        check("shrink safety 6: runs that can't be saved: the original doesn't move, the run says so",
              size(clip.path) == found.size && size(S.movedPath(clip.path, holding: holding)) == nil && full.run(fullID)?.paused != nil, full.run(fullID)?.paused ?? "nil")

        // 8 Another copy of Pluck has the runs: nothing done or saved here until it quits; then its runs are read first.
        let twoStore = base.appendingPathComponent("two/runs.json")
        try? fm.createDirectory(at: twoStore.deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = Darwin.open(twoStore.path + ".lock", O_RDWR | O_CREAT, 0o600)
        flock(other, LOCK_EX | LOCK_NB)
        let two = ShrinkCenter(store: twoStore, mac: "Mac A")
        two.quiet = 0
        two.editing = { _ in false }
        let twoID = two.add([found], settings: hd, roots: [clip.deletingLastPathComponent().path])
        await two.resume(twoID, ffmpeg: ffmpeg, ffprobe: ffprobe)
        let refused = two.run(twoID)?.files.first?.state == .pending && two.run(twoID)?.paused != nil && !fm.fileExists(atPath: twoStore.path)
        let theirs = S.Run(settings: hd, files: [])
        try? JSONEncoder().encode([theirs]).write(to: twoStore)
        close(other)
        let mine = two.owned()
        check("shrink safety 6: two copies of Pluck: the second waits, then reads what the first saved",
              refused && mine && Set(two.runs.map(\.id)) == [theirs.id, twoID], "\(refused) \(mine) \(two.runs.count) \(two.run(twoID)?.paused ?? "nil")")

        // 9 A hold on the folder above counts, up to the share's top; once held, what waits isn't safe to delete.
        let filmFolder = share.appendingPathComponent("Client/Film").path
        let before = ArchiveProject.heldNow(filmFolder)
        ArchiveProject.write(share.appendingPathComponent("Client").path) { $0["hold"] = true }
        check("shrink safety 6: a hold on the folder above holds the project too", before == nil && ArchiveProject.heldNow(filmFolder) != nil && ArchiveProject.gateNow(filmFolder, months: nil).reason != nil)
        var waiting = S.File(path: rushes + "/C001.mov", folder: rushes, size: 1000, modified: old)
        (waiting.project, waiting.state, waiting.master, waiting.masterSize, waiting.moved) = (filmFolder, .done, waiting.path, 300, S.movedPath(waiting.path, holding: holding))
        write(waiting.path, 300)
        write(waiting.moved!, 1000)
        (waiting.checked, waiting.checkProblems, waiting.masterStamp) = (.now, [], S.stamp(waiting.path))
        let holdCenter = center("hold")
        func safe() -> Bool { ArchiveModel.checks(S.Run(settings: hd, files: [waiting]), rules: S.Rules(), center: holdCenter).first?.safe == true }
        let heldSafe = safe()
        ArchiveProject.write(share.appendingPathComponent("Client").path) { $0["hold"] = nil }
        check("shrink safety 6: held after its originals moved: not safe to delete; safe again once it's off hold", !heldSafe && safe(), "\(heldSafe)")

        // 10 The always-on Mac's check of a master this Mac has too comes in (its own file number aside); one of a changed master doesn't.
        var here = waiting
        (here.checked, here.checkProblems, here.masterStamp, here.masterHash) = (nil, nil, nil, "h")
        let twoMacs = center("macs"), macsID = twoMacs.add([here], settings: hd, roots: [filmFolder])
        twoMacs.set(here, in: macsID)
        var there = here
        (there.checked, there.checkProblems) = (.now, [])
        there.masterStamp = S.stamp(waiting.path).map { S.Stamp(size: $0.size + 1, modified: $0.modified, inode: $0.inode + 7) }
        ShrinkRemote.merge([there], into: macsID, center: twoMacs)
        let changed = twoMacs.run(macsID)?.files.first?.checked == nil
        there.masterStamp = S.stamp(waiting.path).map { S.Stamp(size: $0.size, modified: $0.modified, inode: $0.inode + 7) }
        ShrinkRemote.merge([there], into: macsID, center: twoMacs)
        check("shrink safety 6: the always-on Mac's check comes in, not one of another file", changed && twoMacs.run(macsID)?.files.first?.safeNow() == true)
        // … and a second copy only the other Mac can make keeps it unsafe here.
        var run = S.Run(settings: hd, files: [waiting])
        run.copyTargets = [filmFolder: S.otherMacsDisk + "/Backup"]
        check("shrink safety 6: a second copy only the other Mac can make: not safe until it's there",
              ArchiveModel.checks(run, rules: S.Rules(), center: holdCenter).first?.safe == false)

        // 11 A second copy damaged on its way is made again.
        try? fm.createDirectory(at: copies, withIntermediateDirectories: true)
        var damaged = 0
        S.copyWritten = { path in
            damaged += 1
            if damaged == 1, let handle = FileHandle(forWritingAtPath: path) { try? handle.write(contentsOf: Data([0])); try? handle.close() }
        }
        let copy = S.secondCopy(waiting, target: copies, token: "t")
        S.copyWritten = nil
        check("shrink safety 6: a second copy damaged on its way is made again", copy.file.copied != nil && damaged == 2, copy.file.copyProblem ?? "\(damaged)")

        check("shrink safety 6: a NAS by its .local name is the NAS its share is mounted from",
              ArchiveSnapshots.sameNAS("nas.local", remount: "smb://nas/footage") && ArchiveSnapshots.sameNAS("nas", remount: "smb://nas.local/footage") && !ArchiveSnapshots.sameNAS("nas2.local", remount: "smb://nas/footage"))
    }
}
