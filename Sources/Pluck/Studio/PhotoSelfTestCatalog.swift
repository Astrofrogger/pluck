import CoreImage
import Foundation
import ImageIO

/// The catalogue under load and beside other apps: sidecars shared with Lightroom, saving, lists kept instead of worked out at
/// every redraw, files moved through Pluck.
extension PhotoSelfTest {
    private static func folder(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A sidecar as another app writes it.
    private static func otherApp(_ attributes: String, to url: URL, at date: Date = .now) {
        let text = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" \
        xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" \(attributes)/></rdf:RDF></x:xmpmeta>
        """
        try? Data(text.utf8).write(to: url)
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// Another app's value for a tag in the sidecar there now changed (whatever else is in it stays).
    private static func change(_ url: URL, _ tag: String, _ value: String?, at date: Date = .now) {
        guard let data = try? Data(contentsOf: url), let found = CGImageMetadataCreateFromXMPData(data as CFData),
              let metadata = CGImageMetadataCreateMutableCopy(found) else { return }
        if let value { CGImageMetadataSetValueWithPath(metadata, nil, tag as CFString, value as CFString) }
        else { CGImageMetadataRemoveTagWithPath(metadata, nil, tag as CFString) }
        try? (CGImageMetadataCreateXMPData(metadata, nil) as Data?)?.write(to: url)
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: - Sidecars and saving (safety)

    static func sidecarSafety() {
        let fm = FileManager.default, base = folder("sidecars")
        defer { try? fm.removeItem(at: base) }
        let photo = base.appendingPathComponent("A.cr3").path, sidecar = base.appendingPathComponent("A.xmp")
        var record = PhotoRecord()
        record.rating = 3
        record.adjust.exposure = 0.5
        try? PhotoXMP.write(photo, record: record)
        // Five stars and a label in Lightroom, then only a slider in Pluck.
        change(sidecar, "xmp:Rating", "5"); change(sidecar, "xmp:Label", "Green")
        record.adjust.exposure = 0.7
        let merged = try? PhotoXMP.write(photo, record: record)
        let there = PhotoXMP.read(photo)
        check("sidecar: another app's stars and label stay when Pluck saves an edit", there?.rating == 5 && there?.label == "green"
              && there?.record?.adjust.exposure == 0.7 && merged?.rating == 5 && merged?.label == "green", "\(there?.rating ?? -9) \(there?.label ?? "-")")
        // Rated in Pluck after that: Pluck's.
        record = merged ?? record
        record.rating = 2
        try? PhotoXMP.write(photo, record: record, given: .init(rating: .now.addingTimeInterval(1)))
        check("sidecar: a rating given in Pluck since goes over it", PhotoXMP.read(photo)?.rating == 2 && PhotoXMP.read(photo)?.label == "green")
        // Rated in Pluck first, then in the other app before Pluck wrote it: the newer one.
        record.rating = 1
        change(sidecar, "xmp:Rating", "4")
        try? PhotoXMP.write(photo, record: record, given: .init(rating: .now.addingTimeInterval(-60)))
        check("sidecar: the newest rating wins", PhotoXMP.read(photo)?.rating == 4, "\(PhotoXMP.read(photo)?.rating ?? -9)")
        // No stars in Pluck, some in a sidecar it never wrote: they stay and come in.
        let other = base.appendingPathComponent("B.cr3").path
        otherApp(#"xmp:Rating="4" crs:Exposure2012="+1.00""#, to: base.appendingPathComponent("B.xmp"))
        var edited = PhotoRecord()
        edited.adjust.contrast = 10
        let taken = try? PhotoXMP.write(other, record: edited)
        let text = (try? String(contentsOf: base.appendingPathComponent("B.xmp"), encoding: .utf8)) ?? ""
        check("sidecar: stars Pluck doesn't know come in with the first edit", taken?.rating == 4 && PhotoXMP.read(other)?.rating == 4 && text.contains("Exposure2012"))
        // The same again: not written (its date would change for nothing).
        let old = Date.now.addingTimeInterval(-500)
        try? fm.setAttributes([.modificationDate: old], ofItemAtPath: sidecar.path)
        if let same = PhotoXMP.read(photo)?.record { try? PhotoXMP.write(photo, record: same) }
        let when = (try? fm.attributesOfItem(atPath: sidecar.path)[.modificationDate]) as? Date
        check("sidecar: the same again isn't written", when.map { abs($0.timeIntervalSince(old)) < 2 } == true)

        // Unreadable: never replaced.
        let broken = base.appendingPathComponent("C.xmp"), damaged = Data("<x:xmpmeta half a file".utf8)
        try? damaged.write(to: broken)
        var failed = false
        do { try PhotoXMP.write(base.appendingPathComponent("C.cr3").path, record: record) } catch { failed = true }
        check("sidecar: one that can't be read is never replaced", failed && (try? Data(contentsOf: broken)) == damaged)

        // A RAW and its JPEG: each its own.
        let pair = folder("pair")
        defer { try? fm.removeItem(at: pair) }
        let raw = pair.appendingPathComponent("D.CR3"), jpeg = pair.appendingPathComponent("D.JPG")
        fm.createFile(atPath: raw.path, contents: Data("r".utf8)); fm.createFile(atPath: jpeg.path, contents: Data("j".utf8))
        var kept = PhotoRecord(), out = PhotoRecord()
        kept.rating = 5; out.flag = .reject
        try? PhotoXMP.write(raw.path, record: kept)
        try? PhotoXMP.write(jpeg.path, record: out)
        check("sidecar: rejecting the JPEG leaves its RAW's stars", PhotoXMP.read(raw.path)?.rating == 5 && PhotoXMP.read(raw.path)?.rejected == false
              && PhotoXMP.read(jpeg.path)?.rejected == true && fm.fileExists(atPath: pair.appendingPathComponent("D.JPG.xmp").path))
        // Up to 4.1.7 both wrote the RAW's: a rating there may be the JPEG's, so the RAW doesn't take it over (and it stays).
        let old1 = pair.appendingPathComponent("E.CR3")
        for name in ["E.CR3", "E.JPG"] { fm.createFile(atPath: pair.appendingPathComponent(name).path, contents: Data("e".utf8)) }
        otherApp(#"xmp:Rating="-1""#, to: pair.appendingPathComponent("E.xmp"))
        let mine = try? PhotoXMP.write(old1.path, record: edited)
        check("sidecar: a RAW doesn't take its JPEG's old rating", mine?.flag == PhotoRecord().flag && mine?.rating == 0 && PhotoXMP.read(old1.path)?.rejected == true)
    }

    /// Another app's stars reach the catalogue, and taking the edit back doesn't put the old ones over them.
    static func sidecarCatalog() async {
        let fm = FileManager.default, base = folder("adopt"), defaults = UserDefaults.standard, wrote = defaults.bool(forKey: "photoWriteXMP")
        let catalog = PhotoCatalog.shared
        let photo = base.appendingPathComponent("A.jpg"), sidecar = base.appendingPathComponent("A.xmp")
        fm.createFile(atPath: photo.path, contents: Data("x".utf8))
        defer { try? fm.removeItem(at: base); defaults.set(wrote, forKey: "photoWriteXMP") }
        defaults.set(true, forKey: "photoWriteXMP")
        catalog.update([photo.path]) { $0.rating = 3 }
        catalog.endStep()
        catalog.writeWaitingSidecars()
        change(sidecar, "xmp:Rating", "5", at: .now.addingTimeInterval(2))
        catalog.update([photo.path]) { $0.adjust.exposure = 0.3 }
        catalog.writeWaitingSidecars()
        let after = catalog.record(photo.path)
        catalog.undo()
        catalog.writeWaitingSidecars()
        check("sidecar: another app's stars reach the photo, and stay after Undo", after.rating == 5 && after.adjust.exposure == 0.3
              && catalog.record(photo.path).rating == 5 && catalog.record(photo.path).adjust.exposure == 0 && PhotoXMP.read(photo.path)?.rating == 5,
              "\(after.rating) \(catalog.record(photo.path).rating) \(PhotoXMP.read(photo.path)?.rating ?? -9)")
        // The photo's drive not there: no sidecar without its photo, still to write, also after a restart.
        let gone = base.appendingPathComponent("away/B.jpg").path
        catalog.update([gone]) { $0.rating = 4 }
        catalog.writeWaitingSidecars()
        catalog.saveNow()
        let file = PhotoCatalog.folder.appendingPathComponent("catalog.json")
        let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["owedSidecars"] as? [String: Any]
        check("sidecar: one that can't be written yet is remembered in the catalogue", catalog.sidecarsFailed.contains(gone) && saved?[gone] != nil
              && catalog.sidecarProblem != URL(fileURLWithPath: gone).deletingLastPathComponent().path, "\(saved?.keys.sorted() ?? [])")
        try? fm.createDirectory(atPath: (gone as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: gone, contents: Data("x".utf8))
        catalog.update([gone]) { $0.label = "red" }
        catalog.writeWaitingSidecars()
        catalog.saveNow()
        check("sidecar: written once its drive is back", PhotoXMP.read(gone)?.rating == 4 && !catalog.sidecarsFailed.contains(gone))
        // Looked for while its drive was away: looked at again once it's there (not only after a restart).
        let late = base.appendingPathComponent("late.jpg")
        await catalog.adoptSidecars(of: [late.path])
        fm.createFile(atPath: late.path, contents: Data("x".utf8))
        otherApp(#"xmp:Rating="4""#, to: base.appendingPathComponent("late.xmp"))
        catalog.readSidecars([late.path])
        for _ in 0..<30 where catalog.record(late.path).rating != 4 { try? await Task.sleep(for: .milliseconds(100)) }
        check("sidecar: read once the photo's drive is there", catalog.record(late.path).rating == 4)
        _ = catalog.testPut([photo.path: nil, gone: nil, late.path: nil])
        catalog.saveNow()
    }

    static func savingSafety() async {
        let fm = FileManager.default, base = folder("saving")
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path); try? fm.removeItem(at: base) }
        // Saves asked for while the disk is busy: only the newest is written.
        let busy = DispatchSemaphore(value: 0), url = base.appendingPathComponent("a.json")
        PhotoSaving.writer.async { busy.wait() }
        let before = PhotoSaving.writes
        for number in 1...50 { PhotoSaving.write(url) { Data("\(number)".utf8) } }
        busy.signal()
        PhotoSaving.writer.sync {}
        check("saving: a queue of saves writes only the newest", PhotoSaving.writes == before + 1 && (try? Data(contentsOf: url)) == Data("50".utf8),
              "\(PhotoSaving.writes - before) written")
        // A save that fails says so.
        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: base.path)
        let problem = PhotoSaving.writeNow(base.appendingPathComponent("b.json")) { Data("x".utf8) }
        var told: String?
        PhotoSaving.write(base.appendingPathComponent("c.json"), done: { told = $0 }) { Data("x".utf8) }
        PhotoSaving.writer.sync {}
        check("saving: a save that fails is told", problem != nil && told != nil && PhotoSaving.writeNow(url, { nil }) != nil)
    }

    // MARK: - Lists of 50,000 photos (smartalbums)

    static func bigCatalogTest() async {
        let catalog = PhotoCatalog.shared, lists = PhotoLists.shared
        let paths = (0..<50_000).map { "/tmp/pluck-big/Shoot \($0 / 1000)/IMG_\($0).CR3" }
        var made: [String: PhotoRecord?] = [:]
        for (index, path) in paths.enumerated() where index % 2 == 0 {
            var record = PhotoRecord()
            record.rating = index % 6
            record.flag = index % 10 == 0 ? .pick : index % 14 == 0 ? .reject : .none
            if index % 8 == 0 { record.adjust.exposure = 0.2; record.edited = Date(timeIntervalSince1970: Double(index * 7919 % 100_003)) }
            made[path] = record
        }
        let album = catalog.testPut(made, album: "Big", order: paths)
        var rule = SmartRule(field: .rating)
        rule.number = 5
        let smart = SmartAlbum(name: "Five", rules: [rule])
        catalog.save(smart: smart)
        defer {
            catalog.deleteAlbum(album.id)
            catalog.deleteSmartAlbum(smart.id)
            _ = catalog.testPut(Dictionary(uniqueKeysWithValues: catalog.records.keys.filter { $0.hasPrefix("/tmp/pluck-big/") }.map { ($0, nil) }))
            catalog.saveNow()
        }
        let sources: [PhotoCatalog.Source] = [.all, .picks, .rejects, .fiveStars, .edited, .album(album.id), .smart(smart.id)]

        // As it was worked out before, at every redraw: also what the lists must be.
        func withCopies(_ list: [String]) -> [String] {
            var copies: [String: [String]] = [:]
            for key in catalog.records.keys where PhotoCatalog.isCopy(key) { copies[PhotoCatalog.file(of: key), default: []].append(key) }
            guard !copies.isEmpty else { return list }
            return list.filter { !PhotoCatalog.isCopy($0) }.flatMap { path in
                [path] + (copies[path] ?? []).sorted { (PhotoCatalog.copyNumber($0) ?? 0) < (PhotoCatalog.copyNumber($1) ?? 0) }
            }
        }
        func everything() -> [String] {
            var seen: Set<String> = []
            let folders = FootageFolders.shared.folders.flatMap { PhotoLists.byName(FootageFolders.shared.photos[$0.id] ?? []) }
            return withCopies((catalog.albums.flatMap(\.paths) + folders).filter { seen.insert($0).inserted })
        }
        func plain(_ source: PhotoCatalog.Source) -> [String] {
            switch source {
            case .picks: everything().filter { catalog.record($0).flag == .pick }
            case .rejects: everything().filter { catalog.record($0).flag == .reject }
            case .fiveStars, .smart: everything().filter { catalog.record($0).rating == 5 }
            case .edited: everything().filter { catalog.record($0).isEdited }.sorted { (catalog.record($0).edited ?? .distantPast) > (catalog.record($1).edited ?? .distantPast) }
            case .album(let id): withCopies(catalog.albums.first { $0.id == id }?.paths ?? [])
            default: everything()
            }
        }
        func wrong() -> [String] {
            sources.filter { source in
                let want = plain(source), got = lists.photos(in: source)
                // (Edited: equal dates in any order.)
                let same = source == .edited ? Set(got) == Set(want) && got.map { catalog.record($0).edited } == want.map { catalog.record($0).edited } : got == want
                return !same || lists.count(source) != want.count
            }.map(\.key)
        }
        func milliseconds(_ body: () -> Void) -> Double {
            let start = ContinuousClock.now
            body()
            let took = ContinuousClock.now - start
            return Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
        }
        // One redraw asks for each source's count and the open one's photos.
        let before = milliseconds { for source in sources { _ = plain(source).count } }
        let first = milliseconds { for source in sources { _ = lists.count(source) }; _ = lists.photos(in: .all) }
        var steps: [Double] = []
        for step in 1...40 {
            steps.append(milliseconds {
                catalog.update([paths[8]]) { $0.adjust.exposure = 0.2 + Double(step) / 100; $0.edited = .now }
                for source in sources { _ = lists.count(source) }
                _ = lists.photos(in: .all)
            })
        }
        catalog.endStep()
        let rating = milliseconds { catalog.update([paths[1]]) { $0.rating = 5 }; for source in sources { _ = lists.count(source) } }
        let step = steps.sorted()[steps.count / 2]
        let numbers = String(format: "worked out each time %.1f ms; now the first time %.1f ms, each step of a slider %.2f ms (most %.2f), after a rating %.1f ms",
                             before, first, step, steps.max() ?? 0, rating)
        note("lists of 50,000: \(numbers)")
        check("lists: a slider doesn't work 50,000 photos out again", step < before / 20 && step < 5, numbers)

        var bad: [String] = []
        func look(_ what: String) { let found = wrong(); if !found.isEmpty { bad.append("\(what): \(found)") } }
        look("start")
        catalog.endStep(); catalog.update([paths[3], paths[4]]) { $0.rating = 5 }; look("rating")
        catalog.endStep(); catalog.update([paths[5]]) { $0.flag = .pick }; look("flag")
        catalog.undo(); look("undo"); catalog.redo(); look("redo")
        catalog.endStep(); catalog.update([paths[7]]) { $0.adjust.exposure = 1; $0.edited = .now }; look("edit")
        let copy = catalog.makeCopy(of: paths[9]); look("copy"); catalog.removeCopy(copy); look("copy removed")
        catalog.undo(); look("copy back"); catalog.removeCopy(copy)
        let extra = catalog.testPut([:], album: "Extra", order: ["/tmp/pluck-big/new.CR3", paths[10]]); look("album added")
        catalog.remove([paths[11], paths[12]], from: album.id); look("removed from album")
        catalog.deleteAlbum(extra.id); look("album deleted")
        var changed = smart
        changed.name = "Five stars"
        catalog.save(smart: changed); look("smart album")
        // A watched folder: added, and gone again.
        let base = folder("watched")
        for name in ["IMG_10.jpg", "IMG_9.jpg", "img_1.jpg"] { FileManager.default.createFile(atPath: base.appendingPathComponent(name).path, contents: Data("x".utf8)) }
        if let watched = FootageFolders.shared.add(base) {
            for _ in 0..<50 where FootageFolders.shared.photos[watched.id]?.count != 3 { try? await Task.sleep(for: .milliseconds(100)) }
            look("folder added")
            let names = lists.photos(in: .folder(watched.id)).map { URL(fileURLWithPath: $0).lastPathComponent }
            check("lists: a folder is in name order", names == ["img_1.jpg", "IMG_9.jpg", "IMG_10.jpg"], "\(names)")
            FootageFolders.shared.remove(watched.id)
            look("folder removed")
        }
        try? FileManager.default.removeItem(at: base)
        check("lists: right after every kind of change", bad.isEmpty, bad.joined(separator: "; "))
    }

    // MARK: - The page

    static func pageRules() {
        // Keys and paste reach only what can be seen.
        let seen = ["/a", "/b", "/c"]
        check("page: keys leave photos the filter hides alone", PhotoPage.targets(selection: ["/b", "/z"], focus: "/z", photos: seen, large: false) == ["/b"]
              && PhotoPage.targets(selection: ["/z"], focus: "/z", photos: seen, large: false) == []
              && PhotoPage.targets(selection: [], focus: "/z", photos: seen, large: true) == ["/z"]
              && PhotoPage.targets(selection: [], focus: "/a", photos: seen, large: false) == ["/a"])
        // Previews made near the photo shown, not of the whole album.
        let many = (0..<5000).map { "/p/\($0)" }, near = PhotoPreviewBuilder.near("/p/2000", in: many)
        check("page: previews are made near the photo shown", near.count == PhotoPreviewBuilder.ahead + PhotoPreviewBuilder.behind && near.first == "/p/2000"
              && near.contains("/p/1999") && !near.contains("/p/3000") && PhotoPreviewBuilder.near(nil, in: seen) == seen, "\(near.count)")
        // The Sort menu.
        let catalog = PhotoCatalog.shared, names = ["/s/IMG_10.jpg", "/s/img_2.jpg", "/t/IMG_1.jpg"]
        catalog.update([names[1]]) { $0.rating = 5 }
        catalog.update([names[2]]) { $0.rating = 1 }
        check("page: sorted by name and rating", PhotoSort.name.sorted(names) == [names[2], names[1], names[0]]
              && PhotoSort.rating.sorted(names) == [names[1], names[2], names[0]] && PhotoSort.standard.sorted(names) == names)
        catalog.update(names) { $0 = PhotoRecord() }
    }

    /// Auto Cull never throws a whole moment away while one of its photos is fine.
    static func cullLeavesOne() {
        let (a, b, c) = ("/tmp/pluck-cull/k1.jpg", "/tmp/pluck-cull/k2.jpg", "/tmp/pluck-cull/k3.jpg"), checks = PhotoChecks.shared
        func made(_ sharpness: Double, closed: Bool = false) -> PhotoCheck { PhotoCheck(sharpness: sharpness, faces: [], eyesClosed: closed, taken: nil) }
        checks.testPut([a: made(0.05, closed: true), b: made(0.02), c: made(0.03)])
        defer { checks.testPut([a: nil, b: nil, c: nil]) }
        let moment = [CullMoment(id: a, members: [a, b, c], top: a, onTop: [a])]
        for strictness in [CullStrictness.strict, .balanced] {
            let found = autoCull(moment, strictness: strictness, checks: checks, catalog: PhotoCatalog.shared)
            check("cull: the best out for closed eyes, the sharpest good one is kept (\(strictness.rawValue))", found.keep == [c] && Set(found.reject) == [a, b], "\(found)")
        }
    }

    // MARK: - Moved and renamed files (finderfiles)

    static func photosMoveTest() async {
        let fm = FileManager.default, base = folder("moved"), catalog = PhotoCatalog.shared, library = LibraryStore.shared
        defer { try? fm.removeItem(at: base) }
        let photo = base.appendingPathComponent("A.cr3")
        fm.createFile(atPath: photo.path, contents: Data("raw".utf8))
        var stars = PhotoRecord()
        stars.rating = 4
        try? PhotoXMP.write(photo.path, record: stars)
        catalog.endStep()
        let spot = CGPoint(x: 0.3, y: 0.7)
        var picked = MaskPart(kind: .object)
        picked.a = spot
        catalog.update([photo.path]) { $0.rating = 4; $0.flag = .pick; $0.adjust.masks = [PhotoMask(part: picked)] }
        PhotoMasks.keep(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4)), as: PhotoMasks.objectKey(photo.path, spot))
        let copy = catalog.makeCopy(of: photo.path)
        let album = catalog.testPut([:], album: "Moved", order: [photo.path])
        PhotoChecks.shared.testPut([photo.path: PhotoCheck(sharpness: 0.05, faces: [], eyesClosed: false, taken: nil)])
        let renamed = try? FinderFiles.rename(photo, to: "Best.cr3")
        let now = base.appendingPathComponent("Best.cr3").path
        func follows(_ to: String) -> Bool {
            catalog.record(to).rating == 4 && catalog.record(to).flag == .pick && catalog.copies(of: to) == [to + PhotoCatalog.copyMark + "2"]
                && catalog.albums.first { $0.id == album.id }?.paths == [to] && PhotoChecks.shared.check(to) != nil && !catalog.history(of: to).isEmpty
        }
        check("move: a renamed photo keeps its edit, copies, album and history", renamed != nil && follows(now) && catalog.records[photo.path] == nil && catalog.records[copy] == nil)
        check("move: an object picked as a mask goes along", PhotoMasks.hasObject(now, at: spot))
        check("move: its sidecar goes along", fm.fileExists(atPath: base.appendingPathComponent("Best.xmp").path) && !fm.fileExists(atPath: base.appendingPathComponent("A.xmp").path))
        FileUndo.shared.undo()
        check("move: and back with Undo", follows(photo.path) && fm.fileExists(atPath: base.appendingPathComponent("A.xmp").path))
        // A whole folder.
        let shoot = base.appendingPathComponent("Shoot", isDirectory: true), later = base.appendingPathComponent("Later", isDirectory: true)
        try? fm.createDirectory(at: shoot, withIntermediateDirectories: true)
        library.relocate(from: photo.path, to: shoot.appendingPathComponent("A.cr3").path)
        try? fm.moveItem(at: shoot, to: later)
        library.relocate(from: shoot.path, to: later.path)
        check("move: a moved folder's photos too", follows(later.appendingPathComponent("A.cr3").path))
        PhotoChecks.shared.testPut([later.appendingPathComponent("A.cr3").path: nil])
        catalog.deleteAlbum(album.id)
        _ = catalog.testPut(Dictionary(uniqueKeysWithValues: catalog.records.keys.filter { $0.hasPrefix(base.path) }.map { ($0, nil) }))
    }
}
