import Foundation

extension EditSelfTest {
    /// Several cards at once (one per card reader, a backup alone), and cards into camera folders.
    static func offloadMulti() async {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-offload-multi-\(UUID().uuidString)", isDirectory: true)
        let before = Set(OffloadCenter.shared.jobs.map(\.id))
        defer {
            for job in OffloadCenter.shared.jobs where !before.contains(job.id) { OffloadCenter.shared.remove(job.id) }
            try? FileManager.default.removeItem(at: base)
        }
        whichStartsNext()
        destinationPanelStart()
        cameraFolderNames()
        cardFolderNumbers(base)
        roomForEveryCard()
        personaFixes(base)
        await cardsIntoCameraFolders(base)
        await threeCards(base)
        await sameNameCards(base)
        await swappedCard(base)
        await shuttleWithMHL(base)
        ascMHL(base)
    }

    private static func job(_ name: String, source: String, backup: Bool = false) -> OffloadJob {
        var job = OffloadJob(name: name, source: source, sourceVolume: source, roots: ["/tmp/x"], rootVolumes: ["x"], files: [])
        if backup { job.backup = UUID() }
        return job
    }

    /// The panel for a place to copy to opens at the last one chosen, the nearest folder above it when it's gone, the list of
    /// drives when its drive isn't connected or it's on a card being copied from.
    private static func destinationPanelStart() {
        let there: Set<String> = ["/", "/Volumes", "/Volumes/NAS", "/Volumes/NAS/Footage", "/Volumes/CARD", "/Volumes/CARD/DCIM", "/Users", "/Users/me"]
        func start(_ remembered: String?, sources: [String] = []) -> String {
            OffloadCenter.destinationStart(remembered: remembered, sources: sources, exists: there.contains)
        }
        let got = [start("/Volumes/NAS/Footage"), start("/Volumes/NAS/Footage/Old/Gone"), start("/Volumes/SSD/Shoot"), start(nil),
                   start("/Volumes/CARD/DCIM", sources: ["/Volumes/CARD"]), start("/Volumes/CARD", sources: ["/Volumes/CARD/"]),
                   start("/Users/me/Gone"), start("/Volumes/NAS/Footage", sources: ["/Volumes/CARD"]), start("/Gone/Away")]
        check("offload: the drive panel opens at the last place copies went",
              got == ["/Volumes/NAS/Footage", "/Volumes/NAS/Footage", "/Volumes", "/Volumes", "/Volumes", "/Volumes", "/Users/me", "/Volumes/NAS/Footage", "/Volumes"],
              "\(got)")
    }

    /// Cards on different readers copy together; two from one reader wait; a backup only runs alone; at most four.
    private static func whichStartsNext() {
        let drive: (OffloadJob) -> String = { $0.source }
        let a1 = job("a1", source: "A"), a2 = job("a2", source: "A"), b = job("b", source: "B"), backup = job("bk", source: "C", backup: true)
        // (Queued newest first, as the list is.)
        let second = OffloadCenter.nextJob(queued: [b, a2], running: [a1], drive: drive)
        let sameReader = OffloadCenter.nextJob(queued: [a2], running: [a1], drive: drive)
        let backupWaits = OffloadCenter.nextJob(queued: [backup], running: [a1], drive: drive)
        let backupAlone = OffloadCenter.nextJob(queued: [backup], running: [], drive: drive)
        let cardsFirst = OffloadCenter.nextJob(queued: [b, backup], running: [], drive: drive)
        let nothingBesideBackup = OffloadCenter.nextJob(queued: [b], running: [backup], drive: drive)
        let four = (0..<4).map { job("r\($0)", source: "R\($0)") }
        let full = OffloadCenter.nextJob(queued: [b], running: four, drive: drive)
        check("offload: cards from different readers copy together", second?.id == b.id && sameReader == nil,
              "second \(second?.name ?? "none"), same reader \(sameReader?.name ?? "none")")
        check("offload: a backup runs alone, after the cards", backupWaits == nil && backupAlone?.id == backup.id && cardsFirst?.id == b.id
              && nothingBesideBackup == nil,
              "\(backupWaits?.name ?? "-") \(backupAlone?.name ?? "-") \(cardsFirst?.name ?? "-") \(nothingBesideBackup?.name ?? "-")")
        check("offload: at most four at once", full == nil)
    }

    /// Room is counted with what the other cards still write to the same drive: each fits alone, not all of them.
    private static func roomForEveryCard() {
        let gb: Int64 = 1_000_000_000
        func card(_ name: String, gb sizes: [Int64], roots: [String], done: Int = 0, skipped: Int = 0) -> OffloadJob {
            let files = sizes.enumerated().map { k, size in
                OffloadFile(path: "C\(k).MP4", size: size * gb, modified: .now, done: Array(repeating: k < done, count: roots.count),
                            skipped: k >= done && k < done + skipped ? true : nil)
            }
            return OffloadJob(name: name, source: "/Volumes/\(name)", sourceVolume: name, roots: roots, rootVolumes: roots.map { ($0 as NSString).lastPathComponent }, files: files)
        }
        // Drive "Big" has 500 GB, "Small" 100 GB; folders on Big share it.
        let free: (String) -> Int64? = { $0.hasPrefix("/Big") ? 500 * gb : $0.hasPrefix("/Small") ? 100 * gb : nil }
        let volume: (String) -> String = { $0.hasPrefix("/Big") ? "big" : $0.hasPrefix("/Small") ? "small" : $0 }
        let a = card("A", gb: [100, 100], roots: ["/Big/Shoot"]), b = card("B", gb: [200], roots: ["/Big/Other"])
        let c = card("C", gb: [150], roots: ["/Big/Shoot"])
        let alone = OffloadCenter.roomProblem(c, others: [], free: free, volume: volume)
        let third = OffloadCenter.roomProblem(c, others: [a, b], free: free, volume: volume)
        // Half of A already copied, and a card already on the drive: only what's still to write counts.
        let halfDone = card("A", gb: [100, 100], roots: ["/Big/Shoot"], done: 1)
        let later = OffloadCenter.roomProblem(c, others: [halfDone, b], free: free, volume: volume)
        let there = OffloadCenter.roomProblem(card("D", gb: [400, 80], roots: ["/Small/x"], skipped: 1), others: [], free: free, volume: volume)
        let otherDrive = OffloadCenter.roomProblem(card("E", gb: [90], roots: ["/Small/x"]), others: [a, b], free: free, volume: volume)
        let unknown = OffloadCenter.roomProblem(card("F", gb: [900], roots: ["/Elsewhere"]), others: [], free: free, volume: volume)
        // A card already on one of its two drives: only the other needs room for it.
        let twice = card("G", gb: [300], roots: ["/Small/x", "/Big/y"])
        let onSmall = OffloadCenter.roomProblem(twice, others: [], already: [[true, false]], free: free, volume: volume)
        let full = OffloadRunner.isFull(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError))
            && OffloadRunner.isFull(NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))]))
            && !OffloadRunner.isFull(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        check("offload: a card already on a drive needs no room there; a full drive is told apart", onSmall == nil && full, "\(onSmall ?? "-") \(full)")
        check("offload: room counts the other cards going to that drive",
              alone == nil && third?.contains("50 GB short") == true && later == nil && there == nil && otherDrive == nil && unknown == nil,
              "alone \(alone ?? "-") / third \(third ?? "-") / later \(later ?? "-") / there \(there ?? "-") / other \(otherDrive ?? "-") / unknown \(unknown ?? "-")")
    }

    /// Safe to format on two drives, a recorder's card kept by "Only video and sound", the shoot day from 5:00 to 5:00.
    private static func personaFixes(_ base: URL) {
        var one = OffloadJob(name: "A", source: "/c", sourceVolume: "c", roots: ["/x/a", "/x/b"], rootVolumes: ["X", "X"], files: [])
        one.rootUUIDs = ["u1", "u1"]
        var two = one; two.rootUUIDs = ["u1", "u2"]
        let old = OffloadJob(name: "A", source: "/c", sourceVolume: "c", roots: ["/x/a", "/y/a"], rootVolumes: ["X", "Y"], files: [])
        check("offload: two folders on one drive are one copy", one.drivesHolding == 1 && two.drivesHolding == 2 && old.drivesHolding == 2)
        // A server's shares give no UUID: two folders on one share are one copy, whatever the folders are called.
        var share = OffloadJob(name: "A", source: "/c", sourceVolume: "c", roots: ["/Volumes/N/a", "/Volumes/N/b"], rootVolumes: ["a", "b"], files: [])
        let oldShare = share.drivesHolding
        share.rootUUIDs = [nil, nil]
        var shareAndDisk = share; shareAndDisk.roots[1] = "/Volumes/D/b"; shareAndDisk.rootUUIDs = [nil, "u1"]
        var sameDisk = share; sameDisk.rootUUIDs = [nil, "u1"]
        var unknown = share; unknown.roots = ["/x/a", "/Volumes/D/b"]; unknown.rootUUIDs = [nil, "u1"]
        check("offload: two folders on one share are one copy", oldShare == 1 && share.drivesHolding == 1 && shareAndDisk.drivesHolding == 2
              && sameDisk.drivesHolding == 1 && unknown.drivesHolding == 1,
              "\(oldShare) \(share.drivesHolding) \(shareAndDisk.drivesHolding) \(sameDisk.drivesHolding) \(unknown.drivesHolding)")
        // Two shares of one NAS are one copy, also by address and by name; two NASes, or a NAS and a disk, are two.
        let mounts: [String: ShareVolumes.Share] = [
            "/Volumes/Footage": .init(server: "nas-1._smb._tcp.local", name: "Footage"), "/Volumes/Backup": .init(server: "192.0.2.1", name: "Backup"),
            "/Volumes/Other": .init(server: "192.0.2.2", name: "Other"), "/Volumes/Lost": .init(server: "gone.local", name: "Lost"),
            "/Volumes/Footage 2": .init(server: "nas-1.local", name: "Footage 2")]
        func holding(_ places: String...) -> Int {
            var job = OffloadJob(name: "A", source: "/c", sourceVolume: "c", roots: places.map { "/Volumes/\($0)/Rushes" }, rootVolumes: places, files: [])
            job.rootUUIDs = places.map { mounts["/Volumes/" + $0] == nil ? $0 : nil }
            job.rootServers = OffloadJob.servers(job.roots, mounts: mounts) { ["nas-1.local": ["192.0.2.1"], "192.0.2.1": ["192.0.2.1"], "192.0.2.2": ["192.0.2.2"]][$0] ?? [] }
            return job.drivesHolding
        }
        let counts = [holding("Footage", "Backup"), holding("Footage", "Footage 2"), holding("Footage", "Lost"), holding("Footage", "Other"),
                      holding("Footage", "SSD"), holding("SSD", "SSD2"), holding("Footage", "Backup", "SSD"), holding("Footage")]
        check("offload: two shares on one NAS are one copy", counts == [1, 1, 1, 2, 2, 2, 2, 1], "\(counts)")
        let zoom = base.appendingPathComponent("ZOOM", isDirectory: true)
        for path in ["FOLDER01/ZOOM0001.WAV", "FOLDER01/ZOOM0002.WAV", "SETTINGS.BIN"] + ["GS010001.360", "CAM_0001.OSV", "MOV001.MPG", "DV01.TS"].map({ "OTHER/" + $0 }) {
            let url = zoom.appendingPathComponent(path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("x".utf8).write(to: url)
        }
        let kept = OffloadCenter.files(in: zoom, onlyVideo: true).map(\.path).sorted()
        check("offload: a sound recorder's card is a card, its WAVs kept", OffloadCenter.isCameraCard(zoom) && kept.prefix(2) == ["FOLDER01/ZOOM0001.WAV", "FOLDER01/ZOOM0002.WAV"], "\(kept)")
        check("offload: 360 and older video kinds are video too", kept.dropFirst(2) == ["OTHER/CAM_0001.OSV", "OTHER/DV01.TS", "OTHER/GS010001.360", "OTHER/MOV001.MPG"], "\(kept)")
        let calendar = Calendar.current
        let evening = calendar.date(from: DateComponents(year: 2026, month: 6, day: 6, hour: 18))!
        let late = calendar.date(byAdding: .hour, value: 8, to: evening)!, morning = calendar.date(byAdding: .hour, value: 14, to: evening)!
        let project = OffloadProject(name: "Test")
        let folder = FolderTemplate.render("{date}", date: late, day: 1, letter: "A", operator: "", camera: "", card: 1)
        check("offload: a card after midnight is still that shoot day", project.day(of: late, firstOffload: evening) == 1
              && project.day(of: morning, firstOffload: evening) == 2 && folder == "2026-06-06" && OffloadWrap.range(of: late).contains(evening),
              "\(project.day(of: late, firstOffload: evening)) \(project.day(of: morning, firstOffload: evening)) \(folder)")
    }

    /// A shuttle drive's folder with its MHL: a file that changed since the list was made is a problem, not a good copy.
    private static func shuttleWithMHL(_ base: URL) async {
        let shuttle = base.appendingPathComponent("Shuttle/Day 1", isDirectory: true), nas = base.appendingPathComponent("NAS", isDirectory: true)
        try? FileManager.default.createDirectory(at: nas, withIntermediateDirectories: true)
        makeCard(shuttle, "good clip")
        let bad = shuttle.appendingPathComponent("CLIPS/C0002.MP4")
        try? Data("as it was".utf8).write(to: bad)
        func hash(_ url: URL) -> String { MHL.hash(url.path, kind: "xxhash64be", progress: { _ in }, stopped: { false }) ?? "" }
        let good = hash(shuttle.appendingPathComponent("CLIPS/C0001.MP4")), before = hash(bad)
        let mhl = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="1.1">
          <hash><file>CLIPS/C0001.MP4</file><size>9</size><xxhash64be>\(good)</xxhash64be></hash>
          <hash><file>CLIPS/C0002.MP4</file><size>9</size><xxhash64be>\(before)</xxhash64be></hash>
        </hashlist>
        """
        try? mhl.write(to: shuttle.appendingPathComponent("Day 1.mhl"), atomically: true, encoding: .utf8)
        try? Data("bit flip!".utf8).write(to: bad)
        let center = OffloadCenter.shared
        let problem = await center.add(source: shuttle, roots: [nas], name: "Day 1")
        let id = center.jobs.first?.id
        var job: OffloadJob?
        for _ in 0..<400 {
            job = center.jobs.first { $0.id == id }
            if let job, center.state(job) == .done || job.finished != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let problems = job?.problems.map(\.path) ?? []
        check("offload: a shuttle's files are checked against the MHL it came with", problem == nil && job?.checkedAgainstMHL == 2
              && problems == ["CLIPS/C0002.MP4"] && job?.cardIsFree == false,
              "\(problem ?? "-") seeded \(job?.checkedAgainstMHL ?? -1) problems \(problems) \(job?.problems.first?.problem ?? "")")
    }

    /// ASC MHL: C4 IDs as the spec gives them, a generation more each time, and read back by Check.
    private static func ascMHL(_ base: URL) {
        let empty = AscMHL.c4(Data())
        let folder = base.appendingPathComponent("Drive Cameras/Wedding/FX6/A001")
        let written = FileManager.default.fileExists(atPath: folder.appendingPathComponent("ascmhl/ascmhl_chain.xml").path)
        let entry = AscMHL.Entry(path: "CLIPS/C0001.MP4", size: 8, modified: .now, hash: "0123456789abcdef", hashed: .now, verified: false)
        let other = base.appendingPathComponent("Asc", isDirectory: true)
        try? AscMHL.write(into: other.path, entries: [entry], tool: "Pluck", version: "test")
        try? AscMHL.write(into: other.path, entries: [entry], tool: "Pluck", version: "test")
        let chain = (try? String(contentsOf: other.appendingPathComponent("ascmhl/ascmhl_chain.xml"), encoding: .utf8)).map(AscMHL.generations) ?? []
        let read = MHL.items(in: other)?.first
        check("offload: ASC MHL written, chained and read", empty == "c459dsjfscH38cYeXXYogktxf4Cd9ibshE3BHUo6a58hBXmRQdZrAkZzsWcbWtDg5oQstpDuni4Hirj75GEmTc1sFT"
              && written && chain.map(\.number) == [1, 2] && chain.allSatisfy { $0.c4.count == 90 && $0.path.hasPrefix(String(format: "%04d_Asc_", $0.number)) }
              && read?.path == "CLIPS/C0001.MP4" && read?.kind == "xxh64" && read?.hash == "0123456789abcdef",
              "c4 \(empty) written \(written) chain \(chain.map { "\($0.number) \($0.path) \($0.c4.count)" }) read \(read.map { "\($0.path) \($0.kind) \($0.hash)" } ?? "none")")
    }

    private static func makeCard(_ folder: URL, _ text: String) {
        let url = folder.appendingPathComponent("CLIPS/C0001.MP4")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    /// Two cards with one name into one folder at once: the second gets a folder of its own; the same card again waits.
    private static func sameNameCards(_ base: URL) async {
        let drive = base.appendingPathComponent("Drive Names", isDirectory: true)
        try? FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let one = base.appendingPathComponent("r1/Untitled", isDirectory: true), two = base.appendingPathComponent("r2/Untitled", isDirectory: true)
        makeCard(one, "first card"); makeCard(two, "second card")
        let center = OffloadCenter.shared
        let first = await center.add(source: one, roots: [drive], name: "Untitled")
        let id = center.jobs.first?.id
        if let id { center.pause(id) }
        let second = await center.add(source: two, roots: [drive], name: "Untitled")
        let names = center.jobs.prefix(2).map(\.name)
        let again = await center.add(source: one, roots: [drive], name: "Untitled")
        check("offload: two cards with one name don't share a folder", first == nil && second == nil && names == ["Untitled 2", "Untitled"]
              && again?.contains("still copying") == true, "\(first ?? "-") \(second ?? "-") \(names) \(again ?? "-")")
    }

    /// Three cards that are really drives of their own (disk images) copy at the same time; quitting asks meanwhile.
    private static func threeCards(_ base: URL) async {
        let drive = base.appendingPathComponent("Drive Three", isDirectory: true), fm = FileManager.default
        try? fm.createDirectory(at: drive, withIntermediateDirectories: true)
        func tool(_ path: String, _ arguments: [String]) async -> Bool {
            await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return false }
                for _ in 0..<80 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
                if process.isRunning { process.terminate(); return false }
                return process.terminationStatus == 0
            }.value
        }
        let hdiutil = "/usr/bin/hdiutil"
        var cards: [URL] = []
        for n in 1...3 {
            // (macOS's own formatter now and then hangs opening the new disk: ended, and made again.)
            for _ in 1...4 {
                let name = "C\(n)" + UUID().uuidString.prefix(8), image = base.appendingPathComponent("\(name).dmg")
                let mount = base.appendingPathComponent("Card \(name)", isDirectory: true)
                if await tool(hdiutil, ["create", "-size", "8m", "-fs", "ExFAT", "-volname", name, image.path]),
                   await tool(hdiutil, ["attach", image.path, "-mountpoint", mount.path, "-nobrowse"]) {
                    makeCard(mount, "card \(n)")
                    cards.append(mount)
                    break
                }
                _ = await tool("/usr/bin/pkill", ["-f", name])
            }
        }
        let center = OffloadCenter.shared, before = Set(center.jobs.map(\.id))
        // (Every copy takes a while to get onto the disk, so they'd overlap if they can.)
        OffloadRunner.failFlush = { _ in Thread.sleep(forTimeInterval: 1); return nil }
        var problems: [String] = []
        for (n, card) in cards.enumerated() { if let problem = await center.add(source: card, roots: [drive], name: "Three \(n)") { problems.append(problem) } }
        let ours = { center.jobs.filter { !before.contains($0.id) } }
        let together = ours().filter { center.state($0) == .copying }.count, asks = AppDelegate.allWork["offload"] != nil
        // Another from the first card waits its turn, and would carry on after a quit.
        if let card = cards.first {
            let next = OffloadJob(name: "Next", source: card.path, sourceVolume: "CARD1", roots: [drive.path], rootVolumes: ["Drive"], files: [])
            center.enqueue(next)
            check("offload: one waiting its turn carries on after a quit", center.state(next) == .queued
                  && center.jobs.first { $0.id == next.id }?.running == true, "\(center.state(next))")
            center.remove(next.id)
        }
        for _ in 0..<400 where ours().contains(where: { center.state($0) != .done }) { try? await Task.sleep(for: .milliseconds(50)) }
        OffloadRunner.failFlush = nil
        let done = ours().filter { center.state($0) == .done && $0.problems.isEmpty }.count
        for card in cards { _ = await tool(hdiutil, ["detach", card.path, "-force"]) }
        check("offload: three cards copy at the same time", together == 3 && done == 3, "\(cards.count) cards, \(together) at once, \(done) done, \(problems)")
        check("offload: quitting asks only while one copies", asks && AppDelegate.allWork["offload"] == nil)
    }

    /// Another card with the same name where the card was: waited for, nothing copied from it.
    private static func swappedCard(_ base: URL) async {
        let drive = base.appendingPathComponent("Drive Swap", isDirectory: true)
        try? FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let card = base.appendingPathComponent("Swap", isDirectory: true)
        makeCard(card, "not the card")
        var job = OffloadJob(name: "Swap", source: card.path, sourceVolume: "Swap", roots: [drive.path], rootVolumes: ["Drive"],
                             files: [OffloadFile(path: "CLIPS/C0001.MP4", size: 12, modified: .now, done: [false])])
        job.sourceUUID = "another-card"
        let center = OffloadCenter.shared
        center.enqueue(job)
        var state = center.state(job)
        for _ in 0..<200 {
            state = center.state(job)
            if case .waiting = state { break }
            if case .done = state { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let waits: Bool = { if case .waiting = state { return true }; return false }()
        let copied = FileManager.default.fileExists(atPath: drive.appendingPathComponent("Swap/CLIPS/C0001.MP4").path)
        check("offload: another card with the same name isn't copied", waits && !copied, "\(state) copied \(copied)")
    }

    /// The camera folder comes from the clips: the name chosen before for that camera (by serial, else by model), else its model.
    private static func cameraFolderNames() {
        let suite = "pluck-selftest-camera-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }
        let fx = CameraCard(brand: "Sony", model: "ILCE-FX6", key: "Sony 1001")
        let other = CameraCard(brand: "Sony", model: "ILCE-FX6", key: "Sony 2002")
        let drone = CameraCard(brand: "DJI", model: nil, key: nil)
        let fresh = OffloadCenter.cameraFolder(for: fx, defaults: defaults), droneFresh = OffloadCenter.cameraFolder(for: drone, defaults: defaults)
        OffloadCenter.remember(cameraFolder: "A-cam", for: fx, defaults: defaults)
        OffloadCenter.remember(cameraFolder: "Drone", for: drone, defaults: defaults)
        let known = OffloadCenter.cameraFolder(for: fx, defaults: defaults)
        OffloadCenter.remember(cameraFolder: "B-cam", for: other, defaults: defaults)
        check("offload: camera folder suggested and remembered", fresh == "ILCE-FX6" && droneFresh == "DJI" && known == "A-cam"
              && OffloadCenter.cameraFolder(for: other, defaults: defaults) == "B-cam" && OffloadCenter.cameraFolder(for: fx, defaults: defaults) == "A-cam"
              && OffloadCenter.cameraFolder(for: drone, defaults: defaults) == "Drone",
              "\(fresh) \(droneFresh) \(known)")
    }

    /// A card folder holding another card gets a number; the same card again goes back into its own; one a waiting card
    /// will use is skipped.
    private static func cardFolderNumbers(_ base: URL) {
        let drive = base.appendingPathComponent("Drive Numbers", isDirectory: true)
        func put(_ text: String, _ path: String) {
            let url = drive.appendingPathComponent(path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        put("another card's clip", "Shoot/FX6/Untitled/C0001.MP4")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let ours = [(path: "C0001.MP4", size: Int64(9), modified: date)]
        let fresh = OffloadCenter.cardFolder(shoot: "Shoot", camera: "FX6", card: "Untitled", roots: [drive], files: ours, taken: [])
        put("our clip!", "Shoot/FX6/Untitled 2/C0001.MP4")
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: drive.appendingPathComponent("Shoot/FX6/Untitled 2/C0001.MP4").path)
        let again = OffloadCenter.cardFolder(shoot: "Shoot", camera: "FX6", card: "Untitled", roots: [drive], files: ours, taken: [])
        let waiting = OffloadCenter.cardFolder(shoot: "Shoot", camera: "FX6", card: "Untitled", roots: [drive], files: ours,
                                               taken: ["shoot/fx6/untitled 2"])
        let noShoot = OffloadCenter.cardFolder(shoot: " ", camera: "Drone/Air", card: "DJI", roots: [drive], files: ours, taken: [])
        check("offload: card folders never mix two cards", fresh == "Shoot/FX6/Untitled 2" && again == "Shoot/FX6/Untitled 2"
              && waiting == "Shoot/FX6/Untitled 3" && noShoot == "Drone-Air/DJI",
              "\(fresh) / \(again) / \(waiting) / \(noShoot)")
    }

    /// Two cards started together land in <shoot>/<camera>/<card> on the drive, both checked.
    private static func cardsIntoCameraFolders(_ base: URL) async {
        let drive = base.appendingPathComponent("Drive Cameras", isDirectory: true)
        try? FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let first = base.appendingPathComponent("A001", isDirectory: true), second = base.appendingPathComponent("DJI 01", isDirectory: true)
        for (card, text) in [(first, "fx6 clip"), (second, "drone clip")] {
            let url = card.appendingPathComponent("CLIPS/C0001.MP4")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        let center = OffloadCenter.shared
        let before = Set(center.jobs.map(\.id))
        async let one = center.add(card: first, roots: [drive], shoot: "Wedding", camera: "FX6")
        async let two = center.add(card: second, roots: [drive], shoot: "Wedding", camera: "Drone")
        let problems = await [one, two].compactMap { $0 }
        let ids = center.jobs.filter { !before.contains($0.id) }.map(\.id)
        var settled: [OffloadJob] = []
        for _ in 0..<1200 {
            settled = center.jobs.filter { ids.contains($0.id) && center.state($0) == .done }
            if settled.count == ids.count { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        func text(_ path: String) -> String? { try? String(contentsOf: drive.appendingPathComponent(path), encoding: .utf8) }
        check("offload: cards land in their camera folders", problems.isEmpty && settled.count == 2 && settled.allSatisfy { $0.problems.isEmpty }
              && text("Wedding/FX6/A001/CLIPS/C0001.MP4") == "fx6 clip" && text("Wedding/Drone/DJI 01/CLIPS/C0001.MP4") == "drone clip"
              && Set(settled.compactMap(\.camera)) == ["FX6", "Drone"],
              "problems \(problems), ids \(ids.count), settled \(settled.count), states \(center.jobs.filter { ids.contains($0.id) }.map { "\($0.name): \(center.state($0)) \($0.problems.map { $0.problem ?? "" })" })")
        // Checked again later against its MHL: a copy changed since (one byte) is found; untouched, it's good.
        let folder = drive.appendingPathComponent("Wedding/FX6/A001")
        func checked() async -> OffloadCheck? {
            center.check(folder)
            guard let id = center.checks.first?.id else { return nil }
            for _ in 0..<400 {
                if let found = center.checks.first(where: { $0.id == id }), found.finished { center.removeCheck(id); return found }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return nil
        }
        let good = await checked()
        try? Data("fx6 clap".utf8).write(to: folder.appendingPathComponent("CLIPS/C0001.MP4"))
        let bad = await checked()
        check("offload: a later check finds a changed copy", good?.isGood == true && good?.matched == 1 && bad?.changed == ["CLIPS/C0001.MP4"] && bad?.isGood == false,
              "good \(good.map { "\($0.matched) \($0.changed) \($0.problem ?? "")" } ?? "none"), bad \(bad.map { "\($0.changed)" } ?? "none")")
        // A file that can't be read, checksums Pluck can't work out and a list cut off are never good.
        let clip = folder.appendingPathComponent("CLIPS/C0001.MP4")
        try? Data("fx6 clip".utf8).write(to: clip)
        try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: clip.path)
        let locked = await checked()
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: clip.path)
        let lists = [folder, folder.appendingPathComponent("ascmhl")]
            .flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }.filter { $0.pathExtension == "mhl" }
        let kept = lists.map { (try? Data(contentsOf: $0)) ?? Data() }
        for (list, data) in zip(lists, kept) { try? data.prefix(data.count - 12).write(to: list) }
        let cut = await checked()
        for list in lists { try? FileManager.default.removeItem(at: list) }
        try? Data("<hashlist version=\"1.1\"><hash><file>CLIPS/C0001.MP4</file><size>8</size><xxh128>00</xxh128></hash></hashlist>".utf8)
            .write(to: folder.appendingPathComponent("Other.mhl"))
        let unknown = await checked()
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("Other.mhl"))
        for (list, data) in zip(lists, kept) { try? data.write(to: list) }
        check("offload: a later check that couldn't read everything isn't good",
              locked?.unreadable == ["CLIPS/C0001.MP4"] && locked?.isGood == false && cut?.problem != nil && cut?.isGood == false
              && unknown?.unchecked == 1 && unknown?.isGood == false,
              "unreadable \(locked?.unreadable ?? []), cut \(cut?.problem ?? "none"), unknown \(unknown?.unchecked ?? -1)")
    }
}
