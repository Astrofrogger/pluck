import Foundation

/// Keeping what's saved safe (-PluckScreenshotOnly safety): an unreadable catalogue is kept aside, not replaced; a record or
/// rule that can't be read costs only itself; History brings back only the edit; changes grouped are one undo step; an
/// empty change keeps the redo steps; a film failing on another thread doesn't fail this one.
extension PhotoSelfTest {
    static func safetyTest() async {
        // All secrets in ONE keychain item: an old item moves in once and is deleted; save/load/delete; reopened from storage.
        do {
            let store = PluckVault.MemoryBackend()
            store.write(Data("old-key".utf8), service: "tools.pluck.review.host", account: "nas:8790")
            let vault = PluckVault(backend: store)
            let moved = vault.load("nas:8790", service: "tools.pluck.review.host")
            check("vault: an old keychain item moves in, then it's deleted",
                  moved == Data("old-key".utf8) && store.items["tools.pluck.review.host/nas:8790"] == nil
                  && store.items["\(PluckVault.service)/\(PluckVault.account)"] != nil)
            vault.save(Data("a".utf8), as: "link1", service: "tools.pluck.review")
            vault.save(Data("b".utf8), as: "mac", service: "Pluck Edit Anywhere")
            vault.delete("link1", service: "tools.pluck.review")
            let others = store.items.keys.filter { $0 != "\(PluckVault.service)/\(PluckVault.account)" }
            check("vault: everything sits in one item", others.isEmpty, "\(others)")
            let reopened = PluckVault(backend: store)
            store.reads = 0
            let both = (reopened.load("mac", service: "Pluck Edit Anywhere"), reopened.load("nas:8790", service: "tools.pluck.review.host"))
            check("vault: reopened from the one item, read once",
                  both.0 == Data("b".utf8) && both.1 == Data("old-key".utf8) && reopened.load("link1", service: "tools.pluck.review") == nil
                  && store.reads <= 2, "reads \(store.reads)")

            // The keychain can't be read (locked, refused): nothing is lost, and what was made meanwhile never replaces what's stored.
            let whole = "\(PluckVault.service)/\(PluckVault.account)", stored = store.items[whole]
            func kept(_ account: String, _ service: String) -> String? {
                PluckVault(backend: store).load(account, service: service).map { String(decoding: $0, as: UTF8.self) }
            }
            let locked = PluckVault(backend: store)
            store.readsFail = true
            let none = locked.load("mac", service: "Pluck Edit Anywhere")
            locked.save(Data("new identity".utf8), as: "mac", service: "Pluck Edit Anywhere", replacing: false)
            locked.save(Data("c".utf8), as: "link3", service: "tools.pluck.review")
            check("vault: unreadable is left as it was", none == nil && store.items[whole] == stored)
            check("vault: a secret saved meanwhile still works", locked.load("link3", service: "tools.pluck.review") == Data("c".utf8))
            store.readsFail = false
            locked.save(Data("d".utf8), as: "link4", service: "tools.pluck.review")
            check("vault: readable again, everything is there", kept("mac", "Pluck Edit Anywhere") == "b" && kept("link3", "tools.pluck.review") == "c"
                  && kept("link4", "tools.pluck.review") == "d" && kept("nas:8790", "tools.pluck.review.host") == "old-key"
                  && locked.load("mac", service: "Pluck Edit Anywhere") == Data("b".utf8))
            // The new identity is still in memory and saved again: twice, and with something else after it.
            locked.save(Data("new identity".utf8), as: "mac", service: "Pluck Edit Anywhere", replacing: false)
            locked.save(Data("new identity 2".utf8), as: "mac", service: "Pluck Edit Anywhere", replacing: false)
            locked.save(Data("g".utf8), as: "link7", service: "tools.pluck.review")
            check("vault: the stored identity stays all session", kept("mac", "Pluck Edit Anywhere") == "b" && kept("link7", "tools.pluck.review") == "g")
            // A key typed after the stored one couldn't be read does replace it.
            let typing = PluckVault(backend: store)
            store.readsFail = true
            _ = typing.load("link7", service: "tools.pluck.review")
            store.readsFail = false
            typing.save(Data("typed".utf8), as: "link7", service: "tools.pluck.review")
            check("vault: a typed secret replaces one that couldn't be read", kept("link7", "tools.pluck.review") == "typed")

            // A write that fails: the old item stays until its secret is in the vault.
            _ = store.write(Data("old".utf8), service: "tools.pluck.review", account: "older")
            store.writesFail = true
            let failing = PluckVault(backend: store)
            let moving = failing.load("older", service: "tools.pluck.review")
            check("vault: a failed write keeps the old item", moving == Data("old".utf8) && store.items["tools.pluck.review/older"] != nil)
            store.writesFail = false
            failing.save(Data("e".utf8), as: "link5", service: "tools.pluck.review")
            check("vault: stored with the next change that works", kept("older", "tools.pluck.review") == "old" && kept("link5", "tools.pluck.review") == "e")

            // Two copies of Pluck: neither writes its older copy over the other's change.
            let first = PluckVault(backend: store), second = PluckVault(backend: store)
            _ = (first.load("mac", service: "Pluck Edit Anywhere"), second.load("mac", service: "Pluck Edit Anywhere"))
            first.save(Data("one".utf8), as: "copy1", service: "Pluck Library")
            second.save(Data("two".utf8), as: "copy2", service: "Pluck Library")
            check("vault: two copies keep each other's secrets", kept("copy1", "Pluck Library") == "one" && kept("copy2", "Pluck Library") == "two")

            // Not JSON this version reads: put aside, not written over.
            store.items[whole] = Data("{ not json".utf8)
            PluckVault(backend: store).save(Data("f".utf8), as: "link6", service: "tools.pluck.review")
            check("vault: unreadable contents put aside", kept("link6", "tools.pluck.review") == "f"
                  && store.items.contains { $0.key.hasPrefix(whole + " unreadable") && $0.value == Data("{ not json".utf8) })
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-safety-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func kept(_ name: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(name) && $0.contains("unreadable") }
        }

        // Unreadable: moved aside, nothing read, saving not held back (the file is safe).
        let broken = folder.appendingPathComponent("catalog.json")
        try? Data("{ not json".utf8).write(to: broken)
        let read = PhotoCatalog.testLoad(broken)
        check("safety: unreadable catalogue kept aside", read.records.isEmpty && !read.blocked && !FileManager.default.fileExists(atPath: broken.path)
              && kept("catalog").count == 1, "\(kept("catalog"))")

        // In part: the good records kept (a bad field takes its default), a bad element dropped, a copy kept.
        let partial = folder.appendingPathComponent("partial.json")
        let json = """
        {"records": {"/a.jpg": {"rating": 4, "flag": "pick"}, "/b.jpg": {"rating": 2, "flag": "someday", "adjust": 7}, "/c.jpg": 12},
         "albums": [{"id": "\(UUID().uuidString)", "name": "Kept", "paths": ["/a.jpg"], "created": 0}, {"name": 3}]}
        """
        try? Data(json.utf8).write(to: partial)
        let some = PhotoCatalog.testLoad(partial)
        check("safety: one bad record costs only itself", some.records.count == 2 && some.records["/a.jpg"]?.rating == 4
              && some.records["/a.jpg"]?.flag == .pick && some.records["/b.jpg"]?.rating == 2 && some.records["/b.jpg"]?.flag == PhotoRecord.Flag.none
              && some.albums.map(\.name) == ["Kept"], "\(some.records.keys.sorted()) \(some.albums.map(\.name))")
        check("safety: a catalogue read in part is copied aside", FileManager.default.fileExists(atPath: partial.path) && kept("partial").count == 1)

        // A smart album with a rule of a kind it doesn't know keeps the rest.
        let album = try? JSONDecoder().decode(SmartAlbum.self, from: Data("""
        {"id": "\(UUID().uuidString)", "name": "Best", "matchAll": true,
         "rules": [{"id": "\(UUID().uuidString)", "field": "colourCast", "number": 1, "text": ""}, {"id": "\(UUID().uuidString)", "field": "rating", "number": 4, "text": ""}]}
        """.utf8))
        check("safety: an unknown rule costs only itself", album?.rules.map(\.field) == [.rating] && album?.rules.first?.number == 4, "\(album?.rules.map(\.field) ?? [])")

        // History: going back brings the edit, never the rating or flag given since.
        let catalog = PhotoCatalog.shared
        let path = "/tmp/pluck-safety/test-\(UUID().uuidString).jpg"
        catalog.endStep(); catalog.update([path]) { $0.adjust.exposure = 0.4 }
        catalog.endStep(); catalog.update([path]) { $0.adjust.exposure = 0.8 }
        catalog.endStep(); catalog.update([path]) { $0.rating = 4; $0.flag = .pick }
        catalog.endStep()
        if let first = catalog.history(of: path).first {
            PhotoHistory.restore(first.after, on: path)
            let now = catalog.record(path)
            check("safety: History keeps the rating", now.adjust.exposure == 0.4 && now.rating == 4 && now.flag == .pick,
                  "exposure \(now.adjust.exposure), rating \(now.rating), flag \(now.flag)")
        } else {
            check("safety: History keeps the rating", false, "no steps")
        }

        // Grouped: one undo step for two sets of photos.
        let a = path + "-a", b = path + "-b"
        catalog.group {
            catalog.update([a]) { $0.flag = .pick }
            catalog.update([b]) { $0.flag = .reject }
        }
        catalog.undo()
        check("safety: grouped changes are one undo step", catalog.record(a).flag == .none && catalog.record(b).flag == .none,
              "\(catalog.record(a).flag) \(catalog.record(b).flag)")

        // A change of nothing keeps the redo steps.
        catalog.update([]) { $0.rating = 1 }
        catalog.update([a]) { $0.flag = .none }
        check("safety: an empty change keeps redo", catalog.canRedo)
        catalog.redo()

        // A film failing on another thread doesn't count here.
        let before = FilmHalation.failures
        let done = DispatchSemaphore(value: 0)
        Thread { FilmHalation.Watch.current.note(); done.signal() }.start()
        done.wait()
        check("safety: film failures are per render", FilmHalation.failures == before)
        catalog.saveNow()
        sidecarSafety()
        await sidecarCatalog()
        await savingSafety()
    }
}
