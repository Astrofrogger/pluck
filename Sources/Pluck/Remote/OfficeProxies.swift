import CryptoKit
import Foundation
import os

/// Proxies for Edit Anywhere, on the host Mac: light copies of a shared footage folder, made one
/// file at a time, that paired Macs fetch to edit with at home and relink to the originals later.
/// They're kept in Pluck's own folder (never next to the footage), with the folder structure and
/// file names of the originals, so Resolve can link them as proxy media.
@MainActor
@Observable
final class OfficeProxies {
    static let shared = OfficeProxies()
    private static let requestsKey = "officeProxyRequests"
    private static let folderKey = "officeProxyFolder"
    private static let keptKey = "officeProxyKept"
    private static let usedKey = "officeProxyUsed"
    /// Days proxies in Pluck's own folder stay unused before they go (0: never). Proxies → Delete unused after.
    static let keepDaysKey = "editAnywhereProxyKeepDays"
    static var keepDays: Int { UserDefaults.standard.object(forKey: keepDaysKey) as? Int ?? 21 }

    enum Format: String, Codable, CaseIterable, Identifiable {
        /// H.265 at up to 1080p: small enough to fetch over the internet.
        case light
        /// H.265 at up to 720p, about 3 Mbit/s: streamed instead of Light when the link is too slow for that.
        case stream
        /// ProRes Proxy at up to 1080p: bigger, and the smoothest to edit with.
        case prores
        /// The footage itself, unconverted (to finish at full quality, or grade, elsewhere).
        case original

        var id: String { rawValue }

        var label: String {
            switch self {
            case .light: String(localized: "Light (H.265)")
            case .stream: String(localized: "Streaming (H.265, 720p)")
            case .prores: String(localized: "ProRes Proxy")
            case .original: String(localized: "Originals")
            }
        }

        var detail: String {
            switch self {
            case .light: String(localized: "About 3 GB an hour of footage. Best over the internet.")
            case .stream: String(localized: "About 1.4 GB an hour, for slow connections. Streaming uses them when Light would stutter.")
            case .prores: String(localized: "About 20 GB an hour, and the smoothest to edit with.")
            case .original: String(localized: "The footage itself, at full quality, unconverted.")
            }
        }

        /// The formats made here (in the order the Proxies tab lists them).
        static let made: [Format] = [.light, .stream, .prores]

        /// About how many bytes a second of footage takes (what encode asks of the encoder; originals vary).
        var bytesPerSecond: Double {
            switch self {
            case .light: (8_000_000 + 192_000) / 8
            case .stream: (3_000_000 + 128_000) / 8
            case .prores, .original: 20e9 / 3600
            }
        }

        /// The tallest picture it's made at.
        var height: Int { self == .stream ? 720 : 1080 }

        /// A saved list holding formats goes in two: the streaming ones under `key + "Stream"`. Older builds can't read
        /// that format, so one in the main list would make them lose the whole list (and save it over as empty).
        static func save<T: Encodable>(_ items: [T], key: String, format: (T) -> Format) {
            for (name, stream) in [(key, false), (key + "Stream", true)] {
                if let data = try? JSONEncoder().encode(items.filter { (format($0) == .stream) == stream }) { UserDefaults.standard.set(data, forKey: name) }
            }
        }

        static func load<T: Decodable>(_ key: String) -> [T] {
            [key, key + "Stream"].flatMap { name in
                UserDefaults.standard.data(forKey: name).flatMap { try? JSONDecoder().decode([T].self, from: $0) } ?? []
            }
        }
    }

    /// A folder a paired Mac asked proxies of.
    struct Request: Codable, Hashable {
        var folder: String
        var format: Format
        var lastUsed: Date
    }

    private(set) var requests: [Request] = []
    /// Where the proxies go on this Mac, chosen here (paired Macs can't choose paths on this
    /// Mac); nil keeps them in Pluck's own folder.
    private(set) var chosenFolder: URL?
    /// The file being made now, how far along, and how many wait.
    private(set) var working: String?
    /// Why proxies can't be made right now (a missing tool), for the Macs asking.
    private(set) var problem: String?
    private(set) var progress = 0.0
    private(set) var queued = 0
    /// Proxy folders of folders no longer shared (they stay until deleted): path → [share id, folder name, format].
    @ObservationIgnored private var kept: [String: [String]] = [:]
    /// When each share's proxies in a format were last fetched or listed ("<id>-<format>"), whoever asked them made.
    @ObservationIgnored private var lastUsed: [String: Date] = [:]
    /// The whole folder being made now (Stop drops it).
    @ObservationIgnored private var making: Request?

    @ObservationIgnored weak var manager: DownloadManager?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The footage in each shared folder, looked up now and then rather than on every question.
    @ObservationIgnored private var listings: [String: (files: [String], at: Date)] = [:]
    /// Per folder of footage, the videos whose name (not extension) another one there has too, looked up now and then.
    @ObservationIgnored private var clashes: [String: (names: Set<String>, at: Date)] = [:]
    /// One proxy made at a time on this Mac, whichever worker asks (this one or RemoteProxyJobs).
    @ObservationIgnored private var encoding = false
    @ObservationIgnored private var encodeQueue: [CheckedContinuation<Void, Never>] = []

    private init() {
        chosenFolder = UserDefaults.standard.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        requests = Format.load(Self.requestsKey)
        kept = UserDefaults.standard.dictionary(forKey: Self.keptKey) as? [String: [String]] ?? [:]
        lastUsed = UserDefaults.standard.dictionary(forKey: Self.usedKey) as? [String: Date] ?? [:]
    }

    private func save() {
        Format.save(requests, key: Self.requestsKey) { $0.format }
    }

    nonisolated static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pluck/Edit Anywhere/Proxies", isDirectory: true)
    }

    /// A shared folder's id for paired Macs (never its path).
    /// A shared folder's id: the one RemoteShares keeps for it (so it stays when the folder moves or a
    /// NAS remounts under another name), else made from its path as before.
    /// It never changes when an office group (OfficeGroup) forms or breaks up (saved jobs, watches, proxy paths and home
    /// Macs' manifests use it); the other office Macs accept it for the same NAS folder through isShare.
    nonisolated static func id(_ folder: URL) -> String {
        ownID(folder)
    }

    nonisolated static func ownID(_ folder: URL) -> String {
        RemoteShares.ids.withLock { $0[folder.path] } ?? pathID(folder.path)
    }

    /// Whether an id a paired Mac (or a request from before a group) uses is this share: its own, or another office
    /// Mac's for the same NAS folder.
    nonisolated static func isShare(_ folder: URL, id: String) -> Bool {
        let own = ownID(folder)
        return id == own || OfficeGroup.sameShare.withLock { $0[own]?.contains(id) == true }
    }

    nonisolated static func pathID(_ path: String) -> String {
        SHA256.hash(data: Data("pluck-proxies:\(path)".utf8)).prefix(9).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ id: String) throws -> URL {
        guard let folder = OfficeArchive.shared.folders.first(where: { Self.isShare($0, id: id) }) else {
            throw OfficeLink.Failure.office(String(localized: "That folder isn’t shared on the host Mac any more."))
        }
        return folder
    }

    /// The videos in a shared folder, by their path inside it.
    private func files(in id: String) async throws -> [String] {
        if let listing = listings[id], Date.now.timeIntervalSince(listing.at) < 120 { return listing.files }
        let folder = try folder(id), inbox = OfficeInbox.shared.folder
        let files = await Task.detached {
            OfficeArchive.videoFiles(in: [folder], skipping: inbox).map { String($0.path.dropFirst(folder.path.count + 1)) }.sorted()
        }.value
        listings[id] = (files, .now)
        return files
    }

    enum ChoiceProblem: LocalizedError {
        case insideFootage, overlapsFootage, notWritable
        var errorDescription: String? {
            switch self {
            case .insideFootage: String(localized: "Choose a folder outside the shared footage, so proxies aren’t mixed in with it.")
            case .overlapsFootage: String(localized: "Choose a folder apart from the shared footage, so what other Macs send stays out of it.")
            case .notWritable: String(localized: "Pluck can’t write to that folder.")
            }
        }
    }

    /// Chooses where proxies go (nil: Pluck's own folder). Proxies made before stay where they
    /// are; the ones still missing are made in the new place.
    func choose(_ folder: URL?) throws {
        if let folder {
            let path = folder.standardizedFileURL.path + "/"
            guard !OfficeArchive.shared.folders.contains(where: { path.hasPrefix($0.standardizedFileURL.path + "/") }) else {
                throw ChoiceProblem.insideFootage
            }
            guard FileManager.default.isWritableFile(atPath: folder.path) else { throw ChoiceProblem.notWritable }
        }
        chosenFolder = folder
        UserDefaults.standard.set(folder?.path, forKey: Self.folderKey)
        OfficeGroup.shared.proxyFolderChosen(folder)
        // Each proxy's place is worked out when it's made, so the next one goes to the new folder.
        run()
    }

    /// The office group's NAS proxy folder, where this Mac mounted it (chosen on another office Mac).
    func adopt(_ folder: URL) {
        guard folder != chosenFolder, FileManager.default.isWritableFile(atPath: folder.path) else { return }
        chosenFolder = folder
        UserDefaults.standard.set(folder.path, forKey: Self.folderKey)
        run()
    }

    /// A shared folder's proxies in one format: "<folder> – Proxies (H.265)" in the chosen folder,
    /// or a folder of Pluck's own.
    private func directory(_ id: String, format: Format) -> URL {
        guard let chosenFolder, let footage = try? folder(id) else {
            return Self.root.appendingPathComponent("\(id)-\(format.rawValue)", isDirectory: true)
        }
        let suffix = switch format {
        case .light: String(localized: "Proxies (H.265)")
        case .stream: String(localized: "Proxies (H.265 720p)")
        default: String(localized: "Proxies (ProRes)")
        }
        var name = Folders.sanitize(footage.lastPathComponent) + " – " + suffix
        // Two shared folders with the same name each get their own.
        if OfficeArchive.shared.folders.filter({ $0.lastPathComponent == footage.lastPathComponent }).count > 1 {
            name += " " + id.prefix(6)
        }
        return chosenFolder.appendingPathComponent(name, isDirectory: true)
    }

    func proxy(_ relative: String, folder: String, format: Format) -> URL {
        // Originals are served as they are, straight from the footage.
        if format == .original, let footage = try? self.folder(folder) { return footage.appendingPathComponent(relative) }
        return directory(folder, format: format).appendingPathComponent(proxyName(relative, folder: folder))
    }

    /// A proxy's path inside its folder: the original's as .mov ("A001.mov"). When another video beside it has
    /// the same name (A001.MXF and A001.MP4) each keeps its extension too ("A001.MXF.mov"), so they never share
    /// one. Only then: proxies made before keep their names, and Resolve's Link Proxy Media, which matches by
    /// name, still finds them (the reel and timecode inside are the original's either way).
    func proxyName(_ relative: String, folder: String) -> String {
        guard let footage = try? self.folder(folder) else { return Self.proxyName(relative, clashes: false) }
        let original = footage.appendingPathComponent(relative), place = original.deletingLastPathComponent().path
        if clashes[place].map({ Date.now.timeIntervalSince($0.at) > 30 }) ?? true {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: place)) ?? []
            clashes[place] = (Self.clashing(names.filter { !$0.hasPrefix(".") && Converting.isVideo(URL(fileURLWithPath: $0)) }), .now)
        }
        return Self.proxyName(relative, clashes: clashes[place]?.names.contains(original.lastPathComponent) == true)
    }

    nonisolated static func proxyName(_ relative: String, clashes: Bool) -> String {
        (clashes ? relative : (relative as NSString).deletingPathExtension) + ".mov"
    }

    /// The files among `paths` that share their folder and name (not extension) with another one.
    nonisolated static func clashing(_ paths: [String]) -> Set<String> {
        Set(Dictionary(grouping: paths) { ($0 as NSString).deletingPathExtension.lowercased() }.values.filter { $0.count > 1 }.joined())
    }

    /// A share's proxies in this format were fetched or listed: kept from tidying for another `keepDays`.
    func used(_ id: String, format: Format) {
        let key = "\(id)-\(format.rawValue)"
        guard Date.now.timeIntervalSince(lastUsed[key] ?? .distantPast) > 3600 else { return }
        lastUsed[key] = .now
        UserDefaults.standard.set(lastUsed, forKey: Self.usedKey)
        if let index = requests.firstIndex(where: { $0.folder == id && $0.format == format }) {
            requests[index].lastUsed = .now
            save()
        }
    }

    // MARK: - Made here

    /// One folder's proxies in one format, as Proxies → Made lists them.
    struct Made: Identifiable, Hashable {
        var url: URL
        var name: String
        var format: Format
        var share: String
        var clips: Int
        var bytes: Int64
        var lastUsed: Date?
        var id: String { url.path }
    }

    /// Keeps a share's proxy folders listed after it stops being shared (call before it goes).
    func remember(_ folder: URL) {
        let id = Self.id(folder)
        for format in Format.made {
            kept[directory(id, format: format).path] = [id, folder.lastPathComponent, format.rawValue]
        }
        UserDefaults.standard.set(kept, forKey: Self.keptKey)
    }

    /// Snapshot scenes only: shown instead of what's on disk.
    @ObservationIgnored var sampleMade: [Made]?

    /// The proxies made on this Mac, per folder of footage and format, counted on disk (nil when that takes over
    /// `timeout`: a chosen folder on a NAS that hangs).
    func made(timeout: Double = 20) async -> [Made]? {
        if let sampleMade, ScreenshotMode.scene != nil { return sampleMade }
        var places = kept.compactMapValues { info in info.count == 3 ? Format(rawValue: info[2]).map { (info[0], info[1], $0) } : nil }
        for folder in OfficeArchive.shared.folders {
            let id = Self.id(folder)
            for format in Format.made { places[directory(id, format: format).path] = (id, folder.lastPathComponent, format) }
        }
        // Every folder in Pluck's own ("<id>-<format>"), also from before a folder was chosen.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: Self.root.path)) ?? [] {
            guard let dash = name.lastIndex(of: "-"), let format = Format(rawValue: String(name[name.index(after: dash)...])) else { continue }
            let id = String(name[..<dash]), path = Self.root.appendingPathComponent(name, isDirectory: true).path
            if places[path] == nil {
                places[path] = (id, OfficeArchive.shared.folders.first { Self.isShare($0, id: id) }?.lastPathComponent
                                    ?? kept.values.first { $0.first == id && $0.count == 3 }?[1] ?? String(localized: "A removed folder"), format)
            }
        }
        var used = lastUsed
        for request in requests { used["\(request.folder)-\(request.format.rawValue)"] = max(used["\(request.folder)-\(request.format.rawValue)"] ?? .distantPast, request.lastUsed) }
        let (frozen, looked) = (used, places)
        let found = await RemoteShares.withTimeout("officeProxies.made", nil, timeout: timeout) { () -> [Made]? in
            looked.compactMap { path, info in
                let url = URL(fileURLWithPath: path, isDirectory: true)
                var clips = 0, bytes: Int64 = 0, newest: Date?
                let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                           options: [.skipsHiddenFiles])
                while let file = items?.nextObject() as? URL {
                    guard file.pathExtension == "mov", !file.lastPathComponent.hasSuffix(".part.mov"),
                          let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                    clips += 1
                    bytes += Int64(values.fileSize ?? 0)
                    if let date = values.contentModificationDate, date > newest ?? .distantPast { newest = date }
                }
                guard clips > 0 else { return nil }
                return Made(url: url, name: info.1, format: info.2, share: info.0, clips: clips, bytes: bytes,
                            lastUsed: frozen["\(info.0)-\(info.2.rawValue)"] ?? newest)
            }
        }
        guard let found = found ?? nil else { return nil }
        return found.sorted { ($0.name, $0.format.rawValue) < ($1.name, $1.format.rawValue) }
    }

    /// Whether a folder is in Pluck's own proxies folder (the owner's chosen one is theirs: never tidied or removed).
    nonisolated static func isOwn(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
    }

    /// The watched folders that keep making these proxies (Delete offers to stop them too).
    func watches(of made: Made) -> [(folder: URL, watch: RemoteShares.Watch)] {
        OfficeArchive.shared.folders.filter { Self.isShare($0, id: made.share) }.flatMap { folder in
            (RemoteShares.shared.share(folder)?.watch ?? []).filter { $0.format == made.format }.map { (folder, $0) }
        }
    }

    /// Deletes one folder's proxies (paired Macs can ask for them again): only the proxies counted, to the Trash (`trash`)
    /// or gone; the folder itself only when that leaves it empty and it's Pluck's own.
    /// (Gives back where the trashed files went.)
    @discardableResult
    func delete(_ made: Made, trash: Bool = true) async -> [URL] {
        let url = made.url
        let trashed = await Task.detached { () -> [URL] in
            let fm = FileManager.default
            var trashed: [URL] = []
            let items = fm.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            while let file = items?.nextObject() as? URL {
                guard file.pathExtension == "mov", !file.lastPathComponent.hasSuffix(".part.mov") else { continue }
                if trash {
                    var went: NSURL?
                    if (try? fm.trashItem(at: file, resultingItemURL: &went)) != nil, let went { trashed.append(went as URL) }
                } else {
                    try? fm.removeItem(at: file)
                }
            }
            guard Self.isOwn(url) else { return trashed }
            let left = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
            while let file = left?.nextObject() as? URL {
                if file.lastPathComponent != ".DS_Store", (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return trashed }
            }
            try? fm.removeItem(at: url)
            return trashed
        }.value
        kept[url.path] = nil
        UserDefaults.standard.set(kept, forKey: Self.keptKey)
        lastUsed["\(made.share)-\(made.format.rawValue)"] = nil
        UserDefaults.standard.set(lastUsed, forKey: Self.usedKey)
        requests.removeAll { $0.folder == made.share && $0.format == made.format }
        save()
        return trashed
    }

    // MARK: - For paired Macs

    /// The shared footage folders, with how many videos each has.
    func sharedFolders() async -> [[String: Any]] {
        var answer: [[String: Any]] = []
        for folder in OfficeArchive.shared.folders {
            let id = Self.id(folder)
            let count = (try? await files(in: id).count) ?? 0
            answer.append(["id": id, "name": folder.lastPathComponent, "files": count])
        }
        return answer
    }

    /// Starts making proxies of a folder (if they aren't being made already).
    func make(_ id: String, format: Format) throws {
        _ = try folder(id)
        if let index = requests.firstIndex(where: { $0.folder == id && $0.format == format }) {
            requests[index].lastUsed = .now
        } else {
            requests.append(Request(folder: id, format: format, lastUsed: .now))
        }
        save()
        run()
    }

    /// What's ready of a folder's proxies: each video by its path inside the folder, with its
    /// proxy's size once it's made.
    func status(_ id: String, format: Format) async throws -> [String: Any] {
        let files = try await files(in: id)
        if let index = requests.firstIndex(where: { $0.folder == id && $0.format == format }) {
            requests[index].lastUsed = .now
            save()
        }
        let list: [[String: Any]] = files.map { relative in
            let proxy = proxy(relative, folder: id, format: format)
            let size = (try? FileManager.default.attributesOfItem(atPath: proxy.path)[.size] as? NSNumber)?.int64Value
            var item: [String: Any] = ["path": relative]
            if let size { item["size"] = size }
            return item
        }
        var answer: [String: Any] = ["files": list, "asked": requests.contains { $0.folder == id && $0.format == format }]
        if let working { answer["working"] = working; answer["progress"] = progress }
        if let problem { answer["problem"] = problem }
        return answer
    }

    /// A piece of a made proxy (for fetching in pieces). Only proxies of videos in the folder.
    func data(_ id: String, format: Format, path relative: String, offset: Int) async throws -> (data: Data, size: Int64) {
        guard try await files(in: id).contains(relative) else {
            throw OfficeLink.Failure.office(String(localized: "That video isn’t in the folder on the host Mac."))
        }
        let proxy = proxy(relative, folder: id, format: format)
        used(id, format: format)
        guard let handle = FileHandle(forReadingAtPath: proxy.path) else {
            throw OfficeLink.Failure.office(String(localized: "That proxy isn’t ready on the host Mac yet."))
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(max(offset, 0)))
        let data = try handle.read(upToCount: OfficeLink.proxyChunk) ?? Data()
        let size = (try? FileManager.default.attributesOfItem(atPath: proxy.path)[.size] as? NSNumber)?.int64Value ?? 0
        return (data, size)
    }

    // MARK: - Making them

    /// Works through every asked folder, one video at a time, skipping what's made. Waits while
    /// the host renders, so a render always has the Mac to itself.
    func run() {
        runRemake()
        guard task == nil, !requests.isEmpty else { return }
        task = Task {
            defer { task = nil; working = nil; queued = 0; making = nil }
            await tidy()
            // Without ffprobe a proxy can't be checked (its container), so none would be made: say so.
            guard let ffmpeg = manager?.tool("ffmpeg"), let ffprobe = manager?.tool("ffprobe") else {
                problem = String(localized: "ffmpeg isn’t fully installed on the host Mac, so proxies can’t be made.")
                return
            }
            problem = nil
            var made = true
            // Again from the top after each pass, for footage added while it worked.
            while made, !Task.isCancelled {
                made = false
                for request in requests {
                    guard let folder = try? folder(request.folder), let files = try? await files(in: request.folder) else { continue }
                    let missing = files.filter { !FileManager.default.fileExists(atPath: proxy($0, folder: request.folder, format: request.format).path) }
                    making = request
                    // (Dropped by Stop: it ends before its next file.)
                    for (number, relative) in missing.enumerated() where !Task.isCancelled
                        && requests.contains(where: { $0.folder == request.folder && $0.format == request.format }) {
                        while OfficeRenderServer.shared.jobs.contains(where: { $0.state == .rendering }), !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(20))
                        }
                        working = (relative as NSString).lastPathComponent
                        queued = missing.count - number - 1
                        progress = 0
                        let source = folder.appendingPathComponent(relative)
                        let target = proxy(relative, folder: request.folder, format: request.format)
                        if await makeOne(source, to: target, format: request.format, ffmpeg: ffmpeg, ffprobe: ffprobe,
                                         look: OfficeLook.setting(request.folder), progress: { value in
                            Task { @MainActor in OfficeProxies.shared.progress = value }
                        }) {
                            made = true
                        }
                    }
                }
            }
        }
    }

    // MARK: - Remaking with a new viewing look

    /// Proxies waiting to be made again because their folder's viewing look changed.
    struct Remake: Hashable { var share: String; var path: String; var format: Format }
    private(set) var remaking: [Remake] = []
    @ObservationIgnored private var remakeTask: Task<Void, Never>?

    /// Queues every proxy already made of a share (each format) to be made again with its folder's look now. One at a time
    /// with the other encodes; each is made beside the old one and only then replaces it, so the old one serves meanwhile.
    func remake(_ id: String) async {
        guard let files = try? await files(in: id) else { return }
        for format in Format.made {
            for relative in files where FileManager.default.fileExists(atPath: proxy(relative, folder: id, format: format).path) {
                let item = Remake(share: id, path: relative, format: format)
                if !remaking.contains(item) { remaking.append(item) }
            }
        }
        runRemake()
    }

    private func runRemake() {
        guard remakeTask == nil, !remaking.isEmpty else { return }
        remakeTask = Task {
            defer { remakeTask = nil }
            guard let ffmpeg = manager?.tool("ffmpeg"), let ffprobe = manager?.tool("ffprobe") else { remaking = []; return }
            while let item = remaking.first, !Task.isCancelled {
                while OfficeRenderServer.shared.isRendering, !Task.isCancelled { try? await Task.sleep(for: .seconds(10)) }
                if let footage = try? folder(item.share) {
                    let source = footage.appendingPathComponent(item.path), target = proxy(item.path, folder: item.share, format: item.format)
                    let look = OfficeLook.setting(item.share)
                    // (Already with that look, or none either way: RAW, Off, nothing found by Automatic.)
                    let same = await Task.detached { OfficeLook.tagged(target, ffprobe: ffprobe) == OfficeLook.look(for: source, setting: look, ffprobe: ffprobe)?.name }.value
                    if FileManager.default.fileExists(atPath: target.path), !same {
                        working = (item.path as NSString).lastPathComponent
                        progress = 0
                        let fresh = Self.remakeFile(target)
                        try? FileManager.default.removeItem(at: fresh)
                        if await makeOne(source, to: fresh, format: item.format, ffmpeg: ffmpeg, ffprobe: ffprobe, look: look, progress: { value in
                            Task { @MainActor in OfficeProxies.shared.progress = value }
                        }) {
                            _ = try? FileManager.default.replaceItemAt(target, withItemAt: fresh)
                        }
                        try? FileManager.default.removeItem(at: fresh)
                        OfficeProxies.mismatches.withLock { _ = $0.removeValue(forKey: fresh.path) }
                        working = nil
                    }
                }
                remaking.removeAll { $0 == item }
            }
        }
    }

    /// Where a proxy is made again before it replaces the old one ("A001.remake.part.mov": never listed or served).
    nonisolated static func remakeFile(_ proxy: URL) -> URL {
        proxy.deletingPathExtension().appendingPathExtension("remake.part.mov")
    }

    /// Pauses (the server stopping); the requests stay and carry on with the next run.
    func stop() {
        task?.cancel()
        remakeTask?.cancel()
    }

    /// Stop in the Proxies tab: the whole folder being made now is dropped (before its next file), so it doesn't start again.
    func stopMaking() {
        guard let making else { return }
        requests.removeAll { $0.folder == making.folder && $0.format == making.format }
        save()
    }

    /// Every proxy folder in Pluck's own folder (whole folders, selections, watches, streaming stand-ins) that nobody
    /// fetched or listed for `keepDays` goes; never one still being made or kept up to date, never the owner's chosen folder.
    func tidy() async {
        guard Self.keepDays > 0, let made = await made() else { return }
        let limit = Date.now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
        let jobs = RemoteProxyJobs.shared.requests
        for item in made where Self.isOwn(item.url) && (item.lastUsed ?? .distantPast) < limit && watches(of: item).isEmpty
            && !jobs.contains(where: { $0.share == item.share && $0.format == item.format && ($0.watch || $0.state == .queued || $0.state == .making) }) {
            await delete(item, trash: false)
        }
        let keep = Self.keepDays
        await Task.detached { RemotePieces.tidy(keepDays: keep) }.value
    }

    /// One proxy, waiting its turn (one encode at a time on this Mac); one the other worker made meanwhile counts as made.
    func makeOne(_ source: URL, to target: URL, format: Format, ffmpeg: String, ffprobe: String?, look: OfficeLook = .off,
                 progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        await makeClaimed(source, to: target, format: format, ffmpeg: ffmpeg, ffprobe: ffprobe, look: look, progress: progress) ?? false
    }

    /// makeOne, and nil when another office Mac of the group is making it (its claim, see OfficeGroup.claim).
    func makeClaimed(_ source: URL, to target: URL, format: Format, ffmpeg: String, ffprobe: String?, look: OfficeLook = .off,
                     progress: @escaping @Sendable (Double) -> Void) async -> Bool? {
        while encoding { await withCheckedContinuation { encodeQueue.append($0) } }
        encoding = true
        defer {
            encoding = false
            if !encodeQueue.isEmpty { encodeQueue.removeFirst().resume() }
        }
        if FileManager.default.fileExists(atPath: target.path) { return true }
        // Several office Macs make into the same NAS folder: the clip is this Mac's only once it's claimed.
        var claim: OfficeGroup.Claim?
        if OfficeGroup.shared.isGrouped {
            let mac = Host.current().localizedName ?? "Mac"
            guard let taken = await Task.detached(operation: { OfficeGroup.claim(target, mac: mac) }).value else { return nil }
            claim = taken
            // (Finished by another Mac just before.)
            if FileManager.default.fileExists(atPath: target.path) { OfficeGroup.release(taken); return true }
        }
        let renewing = claim.map { claim in
            Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(OfficeGroup.claimRenewal))
                    if !Task.isCancelled { OfficeGroup.renew(claim) }
                }
            }
        }
        defer {
            renewing?.cancel()
            if let claim { Task.detached { OfficeGroup.release(claim) } }
        }
        // Parts a quit left behind (only this encode runs now, and the claim keeps the other office Macs off it).
        let base = target.deletingPathExtension().lastPathComponent + ".", place = target.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? [] where name.hasPrefix(base) && name.hasSuffix(".part.mov") {
            try? FileManager.default.removeItem(at: place.appendingPathComponent(name))
        }
        return await Self.encode(source, to: target, format: format, ffmpeg: ffmpeg, ffprobe: ffprobe, look: look, progress: progress)
    }

    /// One proxy: same frame rate, length and timecode as the original, at up to 1080p (720p to stream), written
    /// next to its final name (a name of its own) and moved there when it's complete.
    nonisolated static func encode(_ source: URL, to target: URL, format: Format, ffmpeg: String, ffprobe: String?, look setting: OfficeLook = .off,
                                           progress: @escaping @Sendable (Double) -> Void) async -> Bool {
        // (Detached, so Stop is handed on: it ends ffmpeg.)
        let job = Task.detached {
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if RemoteEditHost.isRawClip(source, directory: RemoteEditHost.isDirectory(source)) {
                return encodeRaw(source, to: target, format: format, ffmpeg: ffmpeg, ffprobe: ffprobe, progress: progress)
            }
            let partial = target.deletingPathExtension().appendingPathExtension(UUID().uuidString.prefix(8) + ".part.mov")
            let (duration, timecode, container, reel) = probe(source, ffprobe: ffprobe)
            guard let demuxer = demuxer(container) else { return false }
            // A viewing look (OfficeLook) goes on before the scale; the proxy says which one it has.
            let look = OfficeLook.look(for: source, setting: setting, ffprobe: ffprobe)
            let cube = look?.file()
            var common = ["-nostdin", "-y", "-loglevel", "error", "-progress", "pipe:1", "-f", demuxer, "-i", source.path,
                          "-map", "0:v:0", "-map", "0:a?", "-map_metadata", "0",
                          "-vf", (cube.map { "lut3d=file='\($0.path)'," } ?? "") + "scale=-2:'min(\(format.height),ih)'"]
            if let look, cube != nil { common += ["-metadata", "comment=" + OfficeLook.tagPrefix + look.name] }
            if let timecode { common += ["-timecode", timecode] }
            // Resolve and editors know a clip by its reel: the original's, else its file name.
            common += ["-metadata:s:v:0", "reel_name=" + (reel ?? source.deletingPathExtension().lastPathComponent)]
            let attempts: [[String]] = switch format {
            case .light:
                [["-c:v", "hevc_videotoolbox", "-b:v", "8M", "-tag:v", "hvc1", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k"],
                 ["-c:v", "h264_videotoolbox", "-b:v", "10M", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k"]]
            case .stream:
                [["-c:v", "hevc_videotoolbox", "-b:v", "3M", "-tag:v", "hvc1", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k"],
                 ["-c:v", "h264_videotoolbox", "-b:v", "4M", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k"]]
            case .original: []
            case .prores:
                [["-c:v", "prores_videotoolbox", "-profile:v", "proxy", "-c:a", "pcm_s16le"],
                 ["-c:v", "prores_ks", "-profile:v", "0", "-pix_fmt", "yuv422p10le", "-c:a", "pcm_s16le"]]
            }
            for attempt in attempts where !Task.isCancelled {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpeg)
                process.arguments = common + attempt + ["-f", "mov", partial.path]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    guard let duration, duration > 0, let text = String(data: handle.availableData, encoding: .utf8) else { return }
                    for line in text.split(separator: "\n") where line.hasPrefix("out_time_us=") {
                        if let micro = Double(line.dropFirst("out_time_us=".count)) { progress(min(1, micro / 1_000_000 / duration)) }
                    }
                }
                guard (try? process.run()) != nil else { continue }
                await withTaskCancellationHandler { process.waitUntilExit() } onCancel: { process.terminate() }
                pipe.fileHandleForReading.readabilityHandler = nil
                if process.terminationStatus == 0 && !Task.isCancelled {
                    // Resolve links a proxy to its original by frame rate, timecode, picture shape and audio channels:
                    // a proxy that differs fails loudly instead of linking wrong.
                    if let problem = attachProblem(source, partial, ffprobe: ffprobe) {
                        mismatches.withLock { $0[target.path] = problem }
                        try? FileManager.default.removeItem(at: partial)
                        return false
                    }
                    // Into place only if nothing is there: one Resolve or another Mac wrote meanwhile is kept.
                    if moveIfFree(partial, to: target) { return true }
                    try? FileManager.default.removeItem(at: partial)
                    return FileManager.default.fileExists(atPath: target.path)
                }
                try? FileManager.default.removeItem(at: partial)
            }
            return false
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    /// Renamed only if nothing is at `target`. A NAS that can't do that in one step (`exclusive` fails with "not supported")
    /// gets the name taken with an empty file of our own first (as RemoteSendInto.place).
    nonisolated static func moveIfFree(_ file: URL, to target: URL,
                                       exclusive: (String, String) -> Int32 = { renamex_np($0, $1, UInt32(RENAME_EXCL)) == 0 ? 0 : errno }) -> Bool {
        let problem = exclusive(file.path, target.path)
        if problem == 0 { return true }
        guard [ENOTSUP, EOPNOTSUPP, EINVAL].contains(problem) else { return false }
        let made = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard made >= 0 else { return false }
        close(made)
        if rename(file.path, target.path) == 0 { return true }
        unlink(target.path)
        return false
    }

    /// Why a proxy made last didn't match its original (by the proxy's path), for the request's problem.
    nonisolated static let mismatches = OSAllocatedUnfairLock(initialState: [String: String]())

    /// The stream facts Resolve relinking relies on: frame rate, timecode, display aspect, audio channels per stream.
    nonisolated static func attachFacts(_ file: URL, ffprobe: String) -> (fps: String, timecode: String?, aspect: Double?, audio: [Int]) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-v", "error", "-show_entries", "stream=codec_type,r_frame_rate,width,height,sample_aspect_ratio,channels:stream_tags=timecode:format_tags=timecode",
                             "-of", "json", file.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return ("", nil, nil, []) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let streams = json["streams"] as? [[String: Any]] ?? []
        let video = streams.first { $0["codec_type"] as? String == "video" } ?? [:]
        var aspect: Double?
        if let w = video["width"] as? Int, let h = video["height"] as? Int, h > 0 {
            let sar = (video["sample_aspect_ratio"] as? String)?.split(separator: ":").compactMap { Double($0) } ?? []
            aspect = Double(w) / Double(h) * (sar.count == 2 && sar[0] > 0 && sar[1] > 0 ? sar[0] / sar[1] : 1)
        }
        let timecode = ((json["format"] as? [String: Any])?["tags"] as? [String: Any])?["timecode"] as? String
            ?? streams.lazy.compactMap { ($0["tags"] as? [String: Any])?["timecode"] as? String }.first
        return (video["r_frame_rate"] as? String ?? "", timecode,
                aspect, streams.filter { $0["codec_type"] as? String == "audio" }.map { $0["channels"] as? Int ?? 0 })
    }

    /// nil when the proxy can stand in for the original in DaVinci Resolve, else what differs.
    nonisolated static func attachProblem(_ original: URL, _ proxy: URL, ffprobe: String?) -> String? {
        guard let ffprobe else { return nil }
        let a = attachFacts(original, ffprobe: ffprobe), b = attachFacts(proxy, ffprobe: ffprobe)
        func rate(_ text: String) -> Double? {
            let parts = text.split(separator: "/").compactMap { Double($0) }
            return parts.count == 2 && parts[1] > 0 ? parts[0] / parts[1] : nil
        }
        if let x = rate(a.fps), let y = rate(b.fps), abs(x - y) > x * 0.005 { return String(localized: "The proxy’s frame rate (\(b.fps)) isn’t the original’s (\(a.fps)).") }
        if a.timecode?.replacingOccurrences(of: ";", with: ":") != b.timecode?.replacingOccurrences(of: ";", with: ":") {
            return String(localized: "The proxy’s timecode isn’t the original’s.")
        }
        if let x = a.aspect, let y = b.aspect, abs(x - y) > 0.01 { return String(localized: "The proxy’s picture shape isn’t the original’s.") }
        if a.audio != b.audio { return String(localized: "The proxy’s audio channels aren’t the original’s.") }
        return nil
    }

    /// A raw clip (RED, Blackmagic RAW, a CinemaDNG folder) through pluck-raw, which ffmpeg can't read: at the
    /// format's height or less, with the clip's sound (every channel, from the decoder), start timecode and reel, so
    /// Resolve links it. (Proxies older Macs made have no sound: they're still accepted, see RemoteResolveProject.conform.)
    /// `open`: the raw decoder (tests put a stand-in here).
    nonisolated static func encodeRaw(_ source: URL, to target: URL, format: Format, ffmpeg: String, ffprobe: String?,
                                      open: (URL) throws -> RawSource = { try RawFormats.open($0) }, progress: @escaping @Sendable (Double) -> Void) -> Bool {
        guard let raw = try? open(source) else { return false }
        defer { raw.close() }
        let info = raw.info
        guard info.frames > 0, info.height > 0 else { return false }
        var scale = 1
        while scale < 16, info.height / scale > format.height { scale *= 2 }
        // Written under a name of its own and renamed into place: on a shared NAS folder nobody serves it half made.
        // (The picture first, then sound, timecode and reel put with it; both names cleaned up by makeClaimed if left.)
        let stem = target.deletingPathExtension().appendingPathExtension(String(UUID().uuidString.prefix(8)))
        let picture = stem.appendingPathExtension("picture.part.mov"), partial = stem.appendingPathExtension("part.mov")
        defer { try? FileManager.default.removeItem(at: picture) }
        do {
            try RawExport.write(raw, to: picture, codec: format == .prores ? .proresProxy : .h264, scale: scale, settings: RawSettings(),
                                frames: 0...(info.frames - 1), stop: RawExport.Stop(), progress: { progress($0 * 0.95) },
                                bitRate: format == .stream ? 3_000_000 : 8_000_000)
        } catch {
            return false
        }
        let sound = info.audioChannels > 0 ? (try? raw.audio()) ?? nil : nil
        if info.audioChannels > 0 && sound == nil { return false }
        var arguments = ["-nostdin", "-y", "-loglevel", "error", "-i", picture.path]
        if let sound {
            // AAC up to stereo in the small formats; more channels (a camera's 4 to 16) as PCM, which keeps every one.
            let pcm = format == .prores || info.audioChannels > 2
            arguments += ["-i", sound.path, "-map", "0:v:0", "-map", "1:a:0", "-c:a"] + (pcm ? ["pcm_s16le"] : ["aac", "-b:a", format == .stream ? "128k" : "192k"])
        }
        arguments += ["-c:v", "copy"]
        if let timecode = info.timecode { arguments += ["-timecode", timecode] }
        let reel = ["reel_name", "reel_id_full", "reel_id"].lazy.compactMap { info.meta[$0] }.first { !$0.isEmpty }
        arguments += ["-metadata:s:v:0", "reel_name=" + (reel ?? source.deletingPathExtension().lastPathComponent), "-f", "mov", partial.path]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            try? FileManager.default.removeItem(at: partial)
            return false
        }
        if let ffprobe, let problem = rawAttachProblem(info, partial, ffprobe: ffprobe) {
            mismatches.withLock { $0[target.path] = problem }
            try? FileManager.default.removeItem(at: partial)
            return false
        }
        progress(1)
        guard moveIfFree(partial, to: target) else {
            try? FileManager.default.removeItem(at: partial)
            return FileManager.default.fileExists(atPath: target.path)
        }
        return true
    }

    /// attachProblem for a raw original (which ffprobe can't read): its decoder's frame rate, timecode and channels.
    nonisolated static func rawAttachProblem(_ info: RawClipInfo, _ proxy: URL, ffprobe: String) -> String? {
        let b = attachFacts(proxy, ffprobe: ffprobe)
        let parts = b.fps.split(separator: "/").compactMap { Double($0) }
        if parts.count == 2, parts[1] > 0, abs(parts[0] / parts[1] - info.fps) > info.fps * 0.005 {
            return String(localized: "The proxy’s frame rate (\(b.fps)) isn’t the original’s (\(String(format: "%g", info.fps))).")
        }
        if let code = info.timecode, code.replacingOccurrences(of: ";", with: ":") != b.timecode?.replacingOccurrences(of: ";", with: ":") {
            return String(localized: "The proxy’s timecode isn’t the original’s.")
        }
        if b.audio != (info.audioChannels > 0 ? [info.audioChannels] : []) { return String(localized: "The proxy’s audio channels aren’t the original’s.") }
        return nil
    }

    /// Containers that open other files (playlists, manifests, scripts): a file named .mov can be one.
    nonisolated static let refusedContainers: Set<String> = ["concat", "hls", "applehttp", "dash", "webm_dash_manifest", "imf", "sdp",
                                                             "rtp", "rtsp", "image2", "lavfi", "avisynth", "vapoursynth", "ffmetadata", "tee"]

    /// The demuxer to pin for a shared file, or nil to refuse it. (Refusing playlist formats stops a
    /// planted manifest reading other local files; pinning -f stops the file being swapped after the look.)
    nonisolated static func demuxer(_ container: String?) -> String? {
        guard let names = container?.split(separator: ",").map(String.init), let first = names.first,
              !names.contains(where: refusedContainers.contains) else { return nil }
        return first
    }

    /// The original's length, its starting timecode if it has one, its container (ffprobe's format_name) and its reel name.
    nonisolated static func probe(_ file: URL, ffprobe: String?) -> (Double?, String?, String?, String?) {
        guard let ffprobe else { return (nil, nil, nil, nil) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-v", "error", "-show_entries", "format=duration,format_name:format_tags=timecode:stream_tags=timecode,reel_name", "-of", "json", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (nil, nil, nil, nil) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil, nil, nil) }
        let format = json["format"] as? [String: Any]
        let duration = (format?["duration"] as? String).flatMap(Double.init)
        let streams = json["streams"] as? [[String: Any]] ?? []
        let timecode = ((format?["tags"] as? [String: Any])?["timecode"] as? String)
            ?? streams.lazy.compactMap { ($0["tags"] as? [String: Any])?["timecode"] as? String }.first
        let reel = streams.lazy.compactMap { ($0["tags"] as? [String: Any])?["reel_name"] as? String }.first { !$0.isEmpty }
        return (duration, timecode, format?["format_name"] as? String, reel)
    }
}
