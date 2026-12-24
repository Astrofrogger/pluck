import Foundation
import UniformTypeIdentifiers

struct PhotoRecord: Codable, Hashable {
    enum Flag: String, Codable { case none, pick, reject }

    var rating = 0
    var flag = Flag.none
    /// A colour label's name ("red", "green"…), like in Lightroom.
    var label: String?
    var adjust = PhotoAdjustments()
    var filmOn = false
    var film = FilmSettings()
    var edited: Date?
    /// Denoise (0: off, else its Amount, 1…100), by AI or not: the noise is worked out once per file
    /// (PhotoRender.denoise) and the Amount mixed in live. (Before version 2 this was the strength
    /// a file was worked out at: the same scale, so an old edit reads as on, at that Amount.)
    var denoise = 0
    var denoiseAI = false
    /// Looks kept along the way, to go back to.
    var snapshots: [PhotoSnapshot] = []
    /// Who made it and what it is (from an import template or the Info tab).
    var meta: PhotoMeta?
    /// Edited in HDR (brighter than white, on a screen that shows it).
    var hdr: Bool?

    var isEdited: Bool { !adjust.isDefault || filmOn || denoise > 0 }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Each field on its own: one that can't be read keeps its default instead of losing the whole record.
        rating = (try? c.decodeIfPresent(Int.self, forKey: .rating)) ?? 0
        flag = (try? c.decodeIfPresent(Flag.self, forKey: .flag)) ?? .none
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        adjust = (try? c.decodeIfPresent(PhotoAdjustments.self, forKey: .adjust)) ?? PhotoAdjustments()
        filmOn = (try? c.decodeIfPresent(Bool.self, forKey: .filmOn)) ?? false
        film = (try? c.decodeIfPresent(FilmSettings.self, forKey: .film)) ?? FilmSettings()
        edited = try? c.decodeIfPresent(Date.self, forKey: .edited)
        denoise = (try? c.decodeIfPresent(Int.self, forKey: .denoise)) ?? 0
        denoiseAI = (try? c.decodeIfPresent(Bool.self, forKey: .denoiseAI)) ?? false
        snapshots = ((try? c.decodeIfPresent([Lossy<PhotoSnapshot>].self, forKey: .snapshots)) ?? []).compactMap(\.value)
        meta = try? c.decodeIfPresent(PhotoMeta.self, forKey: .meta)
        hdr = try? c.decodeIfPresent(Bool.self, forKey: .hdr)
    }
}

/// A look kept to go back to: the adjustments and film at one moment.
struct PhotoSnapshot: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var date = Date.now
    var adjust: PhotoAdjustments
    var filmOn: Bool
    var film: FilmSettings
    /// Denoise then (nil: kept before snapshots had it, so the photo's stays).
    var denoise: Int?, denoiseAI: Bool?
}

struct PhotoAlbum: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var paths: [String] = []
    var created = Date.now
    /// The folder it's filed in (nil: at the top).
    var folder: UUID?
}

/// A folder of albums, to keep them in order.
struct AlbumFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
}

/// Saved adjustments and film, to give other photos the same look.
struct PhotoPreset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var adjust: PhotoAdjustments
    var filmOn: Bool
    var film: FilmSettings
    /// The Lightroom preset it came from (imported again: replaced), and its own settings: only
    /// those are applied, on top of a photo's edit.
    var source: String?
    var lightroom: [String: String]?

    /// Adaptive presets: an edit's masks kept only as far as they're found again on each photo (sky, subject, people, faces,
    /// gradients, ranges, a description); what was painted or clicked on this one photo (brushes, a picked object, a matched
    /// area) is left out, and a mask with nothing else left goes.
    static func adaptive(_ adjust: PhotoAdjustments) -> PhotoAdjustments {
        var a = adjust
        a.masks = a.masks.compactMap { mask in
            var m = mask
            m.parts.removeAll { [.brush, .object, .match].contains($0.kind) }
            return m.parts.isEmpty && !mask.parts.isEmpty ? nil : m
        }
        return a
    }
}

/// Every photo Pluck knows: their ratings, flags, labels and edits, and the albums they're in.
/// Kept in Pluck's folder; the photos themselves are never changed.
@MainActor
@Observable
final class PhotoCatalog {
    static let shared = PhotoCatalog()

    enum Source: Hashable {
        case all, picks, rejects, fiveStars, edited, album(UUID), folder(UUID), smart(UUID), person(UUID), map

        /// As text, to remember which one was open.
        var key: String {
            switch self {
            case .all: "all"
            case .picks: "picks"
            case .rejects: "rejects"
            case .fiveStars: "fiveStars"
            case .edited: "edited"
            case .album(let id): "album:\(id.uuidString)"
            case .folder(let id): "folder:\(id.uuidString)"
            case .smart(let id): "smart:\(id.uuidString)"
            case .person(let id): "person:\(id.uuidString)"
            case .map: "map"
            }
        }

        init(key: String) {
            let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
            switch parts.first {
            case "picks": self = .picks
            case "rejects": self = .rejects
            case "fiveStars": self = .fiveStars
            case "edited": self = .edited
            case "album": self = parts.count > 1 ? UUID(uuidString: parts[1]).map(Source.album) ?? .all : .all
            case "folder": self = parts.count > 1 ? UUID(uuidString: parts[1]).map(Source.folder) ?? .all : .all
            case "smart": self = parts.count > 1 ? UUID(uuidString: parts[1]).map(Source.smart) ?? .all : .all
            case "person": self = parts.count > 1 ? UUID(uuidString: parts[1]).map(Source.person) ?? .all : .all
            case "map": self = .map
            default: self = .all
            }
        }
    }

    private(set) var records: [String: PhotoRecord] = [:]
    private(set) var albums: [PhotoAlbum] = [] { didSet { lists += 1 } }
    private(set) var folders: [AlbumFolder] = []
    private(set) var presets: [PhotoPreset] = []
    private(set) var smartAlbums: [SmartAlbum] = []
    /// Goes up when the copies or albums change, when a rating, flag, label, keyword or "edited" does, and when an edit's date
    /// does: what's worked out from them (PhotoLists) is worked out again then, not at every step of a slider.
    private(set) var lists = 0
    private(set) var marks = 0
    private(set) var dates = 0
    /// What Vision sees in each file (PhotoTagger), by file: copies share their original's. Apart from the
    /// records, so it's never in an edit, an undo step or a sidecar.
    private(set) var tags: [String: PhotoTags] = [:]
    /// When a photo was last changed (a slider dragged), so background work waits.
    @ObservationIgnored private(set) var lastEdit = Date.distantPast
    @ObservationIgnored private var saveScheduled = false

    private struct Saved: Codable {
        var records: [String: PhotoRecord]
        var albums: [PhotoAlbum]
        var folders: [AlbumFolder]?
        var presets: [PhotoPreset]?
        /// Left out while there are none, so a catalogue without tags is saved as before.
        var tags: [String: PhotoTags]?
        /// Left out when there are none, so a catalogue without them saves as before.
        var smartAlbums: [SmartAlbum]?
        /// The sidecars still to write (a drive not plugged in, a locked card), left out when there are none; an older Pluck skips it.
        var owedSidecars: [String: Owed]?
        /// How many elements couldn't be read (never saved).
        var dropped = 0

        private enum CodingKeys: String, CodingKey { case records, albums, folders, presets, tags, smartAlbums, owedSidecars }

        init(records: [String: PhotoRecord], albums: [PhotoAlbum], folders: [AlbumFolder]?, presets: [PhotoPreset]?,
             tags: [String: PhotoTags]?, smartAlbums: [SmartAlbum]?, owedSidecars: [String: Owed]?) {
            self.records = records; self.albums = albums; self.folders = folders; self.presets = presets
            self.tags = tags; self.smartAlbums = smartAlbums; self.owedSidecars = owedSidecars
        }

        // Element by element: one record, album or preset that can't be read is left out, never the whole catalogue.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            var dropped = 0
            func list<T: Decodable>(_ key: CodingKeys) throws -> [T]? {
                guard let all = try c.decodeIfPresent([Lossy<T>].self, forKey: key) else { return nil }
                let kept = all.compactMap(\.value)
                dropped += all.count - kept.count
                return kept
            }
            func map<T: Decodable>(_ key: CodingKeys) throws -> [String: T]? {
                guard let all = try c.decodeIfPresent([String: Lossy<T>].self, forKey: key) else { return nil }
                let kept = all.compactMapValues(\.value)
                dropped += all.count - kept.count
                return kept
            }
            records = try map(.records) ?? [:]
            albums = try list(.albums) ?? []
            folders = try list(.folders)
            presets = try list(.presets)
            tags = try map(.tags)
            smartAlbums = try list(.smartAlbums)
            self.dropped = dropped
            owedSidecars = (try? c.decodeIfPresent([String: Lossy<Owed>].self, forKey: .owedSidecars))?.compactMapValues(\.value)
        }
    }

    nonisolated private static var file: URL {
        // Tests keep their own catalogue.
        if let test = UserDefaults.standard.string(forKey: "PluckScreenshotCatalog") { return URL(fileURLWithPath: test) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Pluck/Photos/catalog.json")
    }

    /// The folder the catalogue is kept in (tests: their own).
    nonisolated static var folder: URL { file.deletingLastPathComponent() }

    /// A catalogue there that couldn't be read nor kept aside: never written over.
    @ObservationIgnored private var saveBlocked = false

    private init() {
        let (saved, blocked) = Self.load(Self.file)
        if let saved {
            records = saved.records
            albums = saved.albums
            folders = saved.folders ?? []
            presets = saved.presets ?? []
            smartAlbums = saved.smartAlbums ?? []
            tags = saved.tags ?? [:]
            owed = saved.owedSidecars ?? [:]
        }
        saveBlocked = blocked
        if blocked { saveProblem = String(localized: "The catalogue there can’t be read.") }
        pastHistory = Self.readHistory()
        retryOwed()
    }

    /// A catalogue file read. One that's there but unreadable is kept aside (moved), so the first save doesn't replace it
    /// with an empty catalogue; one read only in part is copied aside. `blocked`: unreadable and it couldn't be kept aside.
    nonisolated private static func load(_ url: URL) -> (saved: Saved?, blocked: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (nil, false) }
        guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
            return (nil, !PhotoSaving.setAside(url, move: true))
        }
        if saved.dropped > 0 { PhotoSaving.setAside(url, move: false) }
        return (saved, false)
    }

    /// A catalogue file read as at launch (tests): its records and albums, and whether saving would be held back.
    nonisolated static func testLoad(_ url: URL) -> (records: [String: PhotoRecord], albums: [PhotoAlbum], blocked: Bool) {
        let (saved, blocked) = load(url)
        return (saved?.records ?? [:], saved?.albums ?? [], blocked)
    }

    /// Many made-up photos at once (tests): their records, and an album of them (no file of theirs is looked at).
    func testPut(_ put: [String: PhotoRecord?], album name: String? = nil, order: [String] = []) -> PhotoAlbum {
        for (path, record) in put { set(path, record) }
        let album = PhotoAlbum(name: name ?? "", paths: order)
        if name != nil { albums.append(album) }
        return album
    }

    func record(_ path: String) -> PhotoRecord { records[path] ?? PhotoRecord() }

    /// The one place a record changes (undo, copies and sidecars too), so what's counted from them is never old. `byUser`: given
    /// in Pluck now, so a rating or label goes over an older one in the sidecar.
    private func set(_ path: String, _ new: PhotoRecord?, byUser: Bool = false) {
        let known = records[path], was = known ?? PhotoRecord(), now = new ?? PhotoRecord()
        records[path] = new
        if (known == nil) != (new == nil), Self.isCopy(path) { lists += 1 }
        let rated = was.rating != now.rating || (was.flag == .reject) != (now.flag == .reject), labelled = was.label != now.label
        if rated || labelled || was.flag != now.flag || was.meta != now.meta || was.isEdited != now.isEdited { marks += 1 }
        if was.edited != now.edited { dates += 1 }
        PhotoLists.shared.changed(path)
        guard byUser else { return }
        if rated { given[path, default: .init()].rating = .now }
        if labelled { given[path, default: .init()].label = .now }
    }

    func update(_ paths: [String], _ change: (inout PhotoRecord) -> Void) {
        var before: [String: PhotoRecord?] = [:]
        var changedAny = false, unnoted: [String] = []
        for path in paths {
            before[path] = records[path]
            var record = records[path] ?? PhotoRecord()
            change(&record)
            // A RAW keeps the decoder it was first edited with, so it looks the same after macOS updates.
            // (Of many at once in the background: asking opens each file.)
            if record.adjust.rawDecoder == nil, !record.adjust.isDefault {
                if paths.count > 20 { unnoted.append(path) } else { record.adjust.rawDecoder = PhotoRender.currentDecoder(path) }
            }
            // (No record and a default one are the same: nothing changed.)
            if (records[path] ?? PhotoRecord()) != record { changedAny = true; set(path, record, byUser: true) }
        }
        // Nothing changed: no undo step (which would also throw the redo steps away).
        guard changedAny else { return }
        lastEdit = .now
        remember(before)
        changed(paths)
        noteDecoders(unnoted)
    }

    /// The RAW decoder of each, in its record and its steps to undo (no step of its own: the photo looks the same).
    private func noteDecoders(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        Task {
            let found = await Task.detached(priority: .utility) {
                Dictionary(paths.compactMap { path in PhotoRender.currentDecoder(path).map { (path, $0) } }, uniquingKeysWith: { a, _ in a })
            }.value
            guard !found.isEmpty else { return }
            func noted(_ record: PhotoRecord?, _ decoder: String) -> PhotoRecord? {
                guard var new = record, new.adjust.rawDecoder == nil, !new.adjust.isDefault else { return record }
                new.adjust.rawDecoder = decoder
                return new
            }
            for (path, decoder) in found {
                if let record = records[path] { set(path, noted(record, decoder)) }
                for index in undoSteps.indices {
                    if let before = undoSteps[index].before[path] { undoSteps[index].before.updateValue(noted(before, decoder), forKey: path) }
                    if let after = undoSteps[index].after[path] { undoSteps[index].after.updateValue(noted(after, decoder), forKey: path) }
                }
            }
            changed(Array(found.keys))
        }
    }

    /// The photo is shown anew (its clean decode came): no edit, so nothing to undo and Redo stays.
    func touch(_ path: String) {
        guard var record = records[path] else { return }
        record.edited = .now
        set(path, record)
        changed([path])
    }

    func tags(of key: String) -> PhotoTags? { tags[Self.file(of: key)] }

    /// A file's tags (not a change to undo).
    func setTags(_ found: PhotoTags, for file: String) {
        tags[file] = found
        // (Tags come many a second while tagging runs: saved every 15 s, not after each; an edit's save takes them too.)
        guard !tagSaveScheduled else { return }
        tagSaveScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(15))
            tagSaveScheduled = false
            scheduleSave()
        }
    }

    @ObservationIgnored private var tagSaveScheduled = false

    // MARK: - Undo

    /// One change: the photos' records before and after it.
    private struct Step {
        var before: [String: PhotoRecord?]
        var after: [String: PhotoRecord?]
    }

    /// Each photo's steps from earlier sessions (History after a restart), oldest first; kept in History.json beside the
    /// catalogue, at most `historyKept` per photo.
    struct PastStep: Codable {
        var before: PhotoRecord?
        var after: PhotoRecord?
    }
    @ObservationIgnored private var pastHistory: [String: [PastStep]] = [:]
    nonisolated static let historyKept = 40

    /// Compressed (LZFSE): a step keeps the whole record before and after, which repeats a lot (about 14 times smaller).
    nonisolated static var historyFile: URL { file.deletingLastPathComponent().appendingPathComponent("History.lzfse") }
    /// At most this much history in all (before compressing); the photos edited longest ago lose theirs first.
    nonisolated static let historyBudget = 16_000_000

    nonisolated private static func readHistory() -> [String: [PastStep]] {
        let data = (try? Data(contentsOf: historyFile)).flatMap { try? (($0 as NSData).decompressed(using: .lzfse)) as Data }
            // (Or the first sessions' plain History.json.)
            ?? (try? Data(contentsOf: historyFile.deletingLastPathComponent().appendingPathComponent("History.json")))
        guard let data, let saved = try? JSONDecoder().decode([String: [Lossy<PastStep>]].self, from: data) else {
            // There but unreadable: kept aside rather than replaced by this session's steps alone.
            PhotoSaving.setAside(historyFile, move: true)
            return [:]
        }
        return saved.mapValues { $0.compactMap(\.value) }
    }

    nonisolated private static func packedHistory(_ history: [String: [PastStep]]) -> Data? {
        guard let data = try? JSONEncoder().encode(history) else { return nil }
        return try? (data as NSData).compressed(using: .lzfse) as Data
    }

    /// Earlier sessions' steps and this session's done ones, per photo (the ones undone aren't kept). Worked out off the
    /// main thread (it encodes every photo's steps to keep within the budget).
    nonisolated private static func historyToSave(past: [String: [PastStep]], steps undoSteps: [Step], records: [String: PhotoRecord]) -> [String: [PastStep]] {
        var all = past
        for step in undoSteps {
            for (path, before) in step.before {
                guard let after = step.after[path], records[path] != nil || after != nil else { continue }
                all[path, default: []].append(PastStep(before: before, after: after))
            }
        }
        // (Photos no longer in the catalogue go.)
        let kept = all.filter { records[$0.key] != nil }.mapValues { Array($0.suffix(Self.historyKept)) }
        // Within the budget: the most recently edited photos keep theirs.
        var total = 0, within: [String: [PastStep]] = [:]
        for path in kept.keys.sorted(by: { (records[$0]?.edited ?? .distantPast) > (records[$1]?.edited ?? .distantPast) }) {
            let size = (try? JSONEncoder().encode(kept[path]!).count) ?? 0
            guard total + size <= Self.historyBudget else { continue }
            total += size
            within[path] = kept[path]
        }
        return within
    }

    @ObservationIgnored private var undoSteps: [Step] = []
    @ObservationIgnored private var redoSteps: [Step] = []
    @ObservationIgnored private var lastStep = Date.distantPast
    private(set) var canUndo = false
    private(set) var canRedo = false
    /// Grows with every change, undo and redo (the History panel follows it).
    private(set) var historyVersion = 0

    /// Each photo's metadata, as one step to undo (empty: taken away).
    func setMeta(_ byPath: [String: PhotoMeta]) {
        guard !byPath.isEmpty else { return }
        var before: [String: PhotoRecord?] = [:]
        for (path, meta) in byPath {
            before[path] = records[path]
            var record = records[path] ?? PhotoRecord()
            record.meta = meta.isEmpty ? nil : meta
            set(path, record)
        }
        endStep()
        remember(before)
        endStep()
        changed(Array(byPath.keys))
    }

    /// Keeps the change to undo it. A slider's drag (the same photos, changes close together)
    /// is one step.
    private func remember(_ before: [String: PhotoRecord?]) {
        if var grouped = grouping {
            // (Within `group`: each photo's first state before it is kept; the step is made at the end.)
            for (path, record) in before where grouped.index(forKey: path) == nil { grouped.updateValue(record, forKey: path) }
            grouping = grouped
            return
        }
        let after = Dictionary(uniqueKeysWithValues: before.keys.map { ($0, records[$0]) })
        if let last = undoSteps.last, Set(last.before.keys) == Set(before.keys), Date.now.timeIntervalSince(lastStep) < 0.6 {
            undoSteps[undoSteps.count - 1].after = after
        } else {
            undoSteps.append(Step(before: before, after: after))
            if undoSteps.count > 300 { undoSteps.removeFirst() }
        }
        lastStep = .now
        redoSteps = []
        canUndo = true
        canRedo = false
        historyVersion += 1
        scheduleHistory()
    }

    /// The next change is a step of its own (not merged into the drag before it).
    func endStep() { lastStep = .distantPast }

    @ObservationIgnored private var grouping: [String: PhotoRecord?]?

    /// The changes made in `body` (to different photos, say keep one and reject the rest) as one step to undo.
    func group(_ body: () -> Void) {
        guard grouping == nil else { body(); return }
        grouping = [:]
        body()
        let before = grouping ?? [:]
        grouping = nil
        guard !before.isEmpty else { return }
        endStep()
        remember(before)
        endStep()
    }

    /// Takes back the last change; the photos it touched.
    @discardableResult
    func undo() -> [String] {
        guard let step = undoSteps.popLast() else { return [] }
        apply(step.before)
        redoSteps.append(step)
        lastStep = .distantPast
        canUndo = !undoSteps.isEmpty
        canRedo = true
        historyVersion += 1
        return Array(step.before.keys)
    }

    @discardableResult
    func redo() -> [String] {
        guard let step = redoSteps.popLast() else { return [] }
        apply(step.after)
        undoSteps.append(step)
        lastStep = .distantPast
        canUndo = true
        canRedo = !redoSteps.isEmpty
        historyVersion += 1
        return Array(step.after.keys)
    }

    /// One photo's steps this session, oldest first: its record before and after each, and whether it's been undone (still
    /// to redo). For the History panel.
    func history(of path: String) -> [(before: PhotoRecord?, after: PhotoRecord?, undone: Bool)] {
        let done = undoSteps.compactMap { step -> (PhotoRecord?, PhotoRecord?, Bool)? in
            guard let before = step.before[path], let after = step.after[path] else { return nil }
            return (before, after, false)
        }
        let undone = redoSteps.reversed().compactMap { step -> (PhotoRecord?, PhotoRecord?, Bool)? in
            guard let before = step.before[path], let after = step.after[path] else { return nil }
            return (before, after, true)
        }
        let past = (pastHistory[path] ?? []).map { ($0.before, $0.after, false) }
        return (past + done + undone).map { (before: $0.0, after: $0.1, undone: $0.2) }
    }

    private func apply(_ state: [String: PhotoRecord?]) {
        for (path, record) in state { set(path, record, byUser: true) }
        changed(Array(state.keys))
        scheduleHistory()
    }

    // MARK: - Snapshots

    func takeSnapshot(of path: String) {
        update([path]) { record in
            let name = Date.now.formatted(date: .abbreviated, time: .shortened)
            record.snapshots.append(PhotoSnapshot(name: name, adjust: record.adjust, filmOn: record.filmOn, film: record.film,
                                                  denoise: record.denoise, denoiseAI: record.denoiseAI))
        }
    }

    func restore(_ snapshot: PhotoSnapshot, on path: String) {
        update([path]) { record in
            record.adjust = snapshot.adjust
            record.filmOn = snapshot.filmOn
            record.film = snapshot.film
            if let denoise = snapshot.denoise { record.denoise = denoise; record.denoiseAI = snapshot.denoiseAI ?? false }
            record.edited = .now
        }
    }

    func deleteSnapshot(_ id: UUID, of path: String) {
        update([path]) { $0.snapshots.removeAll { $0.id == id } }
    }

    // MARK: - Sidecars

    @ObservationIgnored private var sidecarsWaiting: Set<String> = []
    @ObservationIgnored private var sidecarsScheduled = false
    @ObservationIgnored private var sidecarsRead: Set<String> = []

    /// Whether ratings, labels and edits go into XMP sidecars next to the photos (Settings).
    static var writesSidecars: Bool { UserDefaults.standard.bool(forKey: "photoWriteXMP") }

    /// After any change: saved, and the sidecars written (a moment later, in the background).
    private func changed(_ paths: [String]) {
        scheduleSave()
        guard Self.writesSidecars else { return }
        // Only the original goes into the file's sidecar; copies live in the catalogue.
        sidecarsWaiting.formUnion(paths.filter { !Self.isCopy($0) })
        scheduleSidecars()
    }

    private func scheduleSidecars() {
        guard !sidecarsScheduled else { return }
        sidecarsScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            sidecarsScheduled = false
            let waiting = takeWaiting()
            sidecarsDone(await Task.detached(priority: .utility) { waiting.map(Self.writeSidecar) }.value)
        }
    }

    /// When a rating and a label were last given here, until the sidecar has them.
    @ObservationIgnored private var given: [String: PhotoXMP.Given] = [:]

    private struct SidecarJob: Sendable {
        var path: String, record: PhotoRecord, given: PhotoXMP.Given
        /// What the photo has now (another app's rating or label may have come from the file); nil when it couldn't be written.
        var result: PhotoRecord?
        /// The photo isn't there now (its drive isn't plugged in): no sidecar is made without it.
        var missing = false
    }

    private func takeWaiting() -> [SidecarJob] {
        defer { sidecarsWaiting = [] }
        return sidecarsWaiting.map { SidecarJob(path: $0, record: record($0), given: given[$0] ?? .init()) }
    }

    nonisolated private static func writeSidecar(_ job: SidecarJob) -> SidecarJob {
        var job = job
        job.missing = !FileManager.default.fileExists(atPath: job.path)
        if !job.missing { job.result = try? PhotoXMP.write(job.path, record: job.record, given: job.given) }
        return job
    }

    /// A sidecar still to write: since when, and what was given in Pluck.
    private struct Owed: Codable {
        var since = Date.now
        var given = PhotoXMP.Given()
    }
    /// Sidecars that couldn't be written (a locked card, a read-only share, a drive not plugged in): the edit stays in the
    /// catalogue, they're tried again every `sidecarRetry`, after a restart too (a photo gone for 30 days is let go).
    @ObservationIgnored private var owed: [String: Owed] = [:]
    var sidecarsFailed: Set<String> { Set(owed.keys) }
    @ObservationIgnored private var sidecarRetryScheduled = false
    @ObservationIgnored private var sidecarFoldersTold: Set<String> = []
    static var sidecarRetry = Duration.seconds(60)
    /// A folder sidecars couldn't be written in, said once per folder (the Photo page shows it until closed).
    var sidecarProblem: String?

    private func sidecarsDone(_ jobs: [SidecarJob]) {
        let owedBefore = Set(owed.keys)
        for job in jobs {
            let folder = URL(fileURLWithPath: job.path).deletingLastPathComponent().path
            if let result = job.result {
                owed[job.path] = nil
                if given[job.path] == job.given { given[job.path] = nil }
                adopt(result, over: job.record, on: job.path)
                sidecarFoldersTold.remove(folder)
                if sidecarProblem == folder { sidecarProblem = nil }
            } else if job.missing, let since = owed[job.path]?.since, Date.now.timeIntervalSince(since) > 30 * 86400 {
                owed[job.path] = nil
            } else {
                owed[job.path] = Owed(since: owed[job.path]?.since ?? .now, given: given[job.path] ?? job.given)
                if !job.missing, sidecarFoldersTold.insert(folder).inserted { sidecarProblem = folder }
            }
        }
        if Set(owed.keys) != owedBefore { scheduleSave() }
        retryOwed()
    }

    private func retryOwed() {
        guard !owed.isEmpty, !sidecarRetryScheduled else { return }
        sidecarRetryScheduled = true
        Task {
            try? await Task.sleep(for: Self.sidecarRetry)
            sidecarRetryScheduled = false
            guard Self.writesSidecars else { owed = [:]; return }
            for (path, one) in owed where given[path] == nil { given[path] = one.given }
            sidecarsWaiting.formUnion(owed.keys)
            scheduleSidecars()
        }
    }

    /// Another app's rating or label the sidecar had, on the photo; in its steps to undo too, so taking an edit back
    /// doesn't put the old rating over it.
    private func adopt(_ found: PhotoRecord, over sent: PhotoRecord, on path: String) {
        func same(_ a: PhotoRecord, _ b: PhotoRecord) -> Bool { a.rating == b.rating && a.flag == b.flag && a.label == b.label }
        guard !same(found, sent) else { return }
        func taking(_ record: PhotoRecord?) -> PhotoRecord? {
            guard var new = record ?? (same(PhotoRecord(), sent) ? PhotoRecord() : nil), same(new, sent) else { return record }
            new.rating = found.rating; new.flag = found.flag; new.label = found.label
            return new
        }
        guard same(record(path), sent) else { return }
        set(path, taking(record(path)))
        func patch(_ steps: inout [Step]) {
            for index in steps.indices {
                if let before = steps[index].before[path] { steps[index].before.updateValue(taking(before), forKey: path) }
                if let after = steps[index].after[path] { steps[index].after.updateValue(taking(after), forKey: path) }
            }
        }
        patch(&undoSteps)
        patch(&redoSteps)
        scheduleSave()
    }

    /// The sidecars still waiting for their moment, written now (when Pluck quits). False: there were none.
    @discardableResult
    func writeWaitingSidecars() -> Bool {
        let waiting = takeWaiting()
        sidecarsDone(waiting.map(Self.writeSidecar))
        return !waiting.isEmpty
    }

    /// Writes the sidecars of every photo with something to say (when writing is turned on).
    func writeAllSidecars() {
        changed(records.filter { $0.value.rating > 0 || $0.value.flag != .none || $0.value.label != nil || $0.value.isEdited || $0.value.meta != nil }.map(\.key))
    }

    /// Ratings, labels and flags other apps wrote (or Pluck's own edit from a sidecar), for
    /// photos Pluck knows nothing about yet. In the background, the first ones first and shown as they come; once per photo per
    /// launch (one whose drive isn't there: again next time).
    func readSidecars(_ paths: [String]) {
        let unknown = paths.filter { records[$0] == nil && !Self.isCopy($0) && sidecarsRead.insert($0).inserted }
        guard !unknown.isEmpty else { return }
        Task {
            for start in stride(from: 0, to: unknown.count, by: 200) {
                await adoptSidecars(of: Array(unknown[start..<min(start + 200, unknown.count)]))
            }
        }
    }

    /// Reads these photos' sidecars now (in the background) and takes what they say for photos
    /// Pluck hasn't anything of its own for yet (a record with only metadata counts as nothing).
    func adoptSidecars(of paths: [String]) async {
        let useLightroom = UserDefaults.standard.bool(forKey: LightroomPresets.useEditsKey)
        sidecarsRead.formUnion(paths)
        let (found, missing) = await Task.detached(priority: .utility) {
            var missing: [String] = []
            let found = paths.filter { !Self.isCopy($0) }.compactMap { path -> (String, PhotoXMP.Found, Double)? in
                guard let metadata = PhotoXMP.read(path) else {
                    if !FileManager.default.fileExists(atPath: path) { missing.append(path) }
                    return nil
                }
                let kelvin = metadata.lightroom != nil && useLightroom ? PhotoRender.asShotKelvin(path) : 6500
                return (path, metadata, kelvin)
            }
            return (found, missing)
        }.value
        sidecarsRead.subtract(missing)
        var changed = false
        for (path, metadata, kelvin) in found {
            var record = records[path] ?? PhotoRecord()
            var bare = record
            bare.meta = nil
            guard bare == PhotoRecord() else { continue }
            let lightroom = metadata.record == nil && useLightroom ? metadata.lightroom : nil
            // Nothing Pluck uses (Lightroom's edit with that setting off): no record, so turning it
            // on later still brings the edit in.
            guard metadata.record != nil || lightroom != nil || metadata.rating != nil || metadata.label != nil || metadata.rejected else { continue }
            if var own = metadata.record {
                if own.meta == nil { own.meta = record.meta }
                record = own
            }
            // Lightroom's edit, when asked for and Pluck has none of its own for the photo.
            if let lightroom { record.adjust = LightroomPresets.adjustments(lightroom, asShotKelvin: kelvin).0 }
            // (Stars another app gave a photo rejected in Pluck: no longer rejected.)
            if let rating = metadata.rating { record.rating = rating; if !metadata.rejected, record.flag == .reject { record.flag = .none } }
            if metadata.label != nil { record.label = metadata.label }
            if metadata.rejected { record.flag = .reject }
            set(path, record)
            changed = true
        }
        if changed { scheduleSave() }
    }

    /// Every photo in the albums and the watched folders.
    var allPhotos: [String] { PhotoLists.shared.photos(in: .all) }

    /// The source's photos, kept until something they come from changes (PhotoLists).
    func photos(in source: Source) -> [String] { PhotoLists.shared.photos(in: source) }

    // MARK: - Virtual copies

    /// A copy's key: its file's path and its number ("<path>#copy-2"). Its own record, its own
    /// edit; the same file.
    nonisolated static let copyMark = "#copy-"

    /// The file a key stands for (a copy's original).
    nonisolated static func file(of key: String) -> String {
        guard copyNumber(key) != nil, let range = key.range(of: copyMark, options: .backwards) else { return key }
        return String(key[..<range.lowerBound])
    }

    nonisolated static func isCopy(_ key: String) -> Bool { copyNumber(key) != nil }

    /// The files these keys stand for (copies as their originals), each once, in order.
    nonisolated static func files(of keys: [String]) -> [String] {
        var seen: Set<String> = []
        return keys.map(file(of:)).filter { seen.insert($0).inserted }
    }

    /// A copy's number (2 for the first copy), nil for the original.
    nonisolated static func copyNumber(_ key: String) -> Int? {
        // Only "#copy-" and digits at the very end (a file may be named "x#copy-1.jpg").
        guard let range = key.range(of: copyMark, options: .backwards), !key[range.upperBound...].isEmpty,
              key[range.upperBound...].allSatisfy(\.isASCII), key[range.upperBound...].allSatisfy(\.isNumber) else { return nil }
        return Int(key[range.upperBound...])
    }

    /// The name to show: the file's, and a copy's number.
    nonisolated static func displayName(_ key: String) -> String {
        let name = URL(fileURLWithPath: file(of: key)).lastPathComponent
        return copyNumber(key).map { "\(name) (\($0))" } ?? name
    }

    /// The copies of a file, in order.
    func copies(of path: String) -> [String] { PhotoLists.shared.copies(of: Self.file(of: path)) }

    /// A new copy of the photo, starting from its edit (one step to undo); its key.
    @discardableResult
    func makeCopy(of key: String) -> String {
        let file = Self.file(of: key)
        // Never a number used before this session (an undo step may still bring that copy back).
        let number = max(copies(of: file).compactMap(Self.copyNumber).max() ?? 1, copyNumbersGiven[file] ?? 1) + 1
        copyNumbersGiven[file] = number
        let copy = file + Self.copyMark + "\(number)"
        let from = records[key] ?? PhotoRecord()
        update([copy]) { record in
            record = from
            record.snapshots = []
        }
        return copy
    }

    @ObservationIgnored private var copyNumbersGiven: [String: Int] = [:]

    /// Takes a copy away: its record only, never the file.
    func removeCopy(_ key: String) { removeCopies([key]) }

    /// Takes copies away (their records only, never the files), as one step to undo.
    func removeCopies(_ keys: [String]) {
        var seen: Set<String> = []
        let gone = keys.filter { Self.isCopy($0) && records[$0] != nil && seen.insert($0).inserted }
        guard !gone.isEmpty else { return }
        endStep()
        let before: [String: PhotoRecord?] = Dictionary(uniqueKeysWithValues: gone.map { ($0, records[$0]) })
        for key in gone { set(key, nil) }
        remember(before)
        endStep()
        scheduleSave()
    }


    func withCopies(_ list: [String]) -> [String] { PhotoLists.shared.listed(list) }

    /// A file (or a folder) moved or renamed through Pluck: its edit, copies, albums, history and what's known of it go with it.
    func relocate(from old: String, to new: String) {
        guard old != new else { return }
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: new, isDirectory: &isFolder)
        guard isFolder.boolValue || Self.isPhoto(URL(fileURLWithPath: new)) || records[old] != nil else { return }
        /// Where a key goes; nil when it's another file's.
        func moved(_ key: String) -> String? {
            if isFolder.boolValue { return key.hasPrefix(old + "/") ? new + key.dropFirst(old.count) : nil }
            guard key.hasPrefix(old) else { return nil }
            return key.count == old.count ? new : Self.file(of: key) == old ? new + key.dropFirst(old.count) : nil
        }
        // (One file: its own keys, not a look at every photo there is.)
        let keys = isFolder.boolValue ? records.keys.filter { moved($0) != nil } : ([old] + copies(of: old)).filter { records[$0] != nil }
        let files = isFolder.boolValue ? Set(tags.keys).union(pastHistory.keys).union(owed.keys).union(given.keys).union(sidecarsWaiting).filter { moved($0) != nil }
            : Set([old] + keys)
        for key in keys {
            guard let to = moved(key) else { continue }
            let record = records[key]
            if let record { PhotoMasks.moveObjects(record, from: key, to: to) }
            set(key, nil)
            set(to, record)
        }
        for key in files.union(keys) {
            guard let to = moved(key) else { continue }
            if let tag = tags.removeValue(forKey: key) { tags[to] = tag }
            if let past = pastHistory.removeValue(forKey: key) { pastHistory[to] = past }
            if let one = owed.removeValue(forKey: key) { owed[to] = one }
            if let one = given.removeValue(forKey: key) { given[to] = one }
            if sidecarsWaiting.remove(key) != nil { sidecarsWaiting.insert(to) }
        }
        var changed = !keys.isEmpty || !files.isEmpty
        for index in albums.indices where albums[index].paths.contains(where: { moved($0) != nil }) {
            var seen: Set<String> = []
            albums[index].paths = albums[index].paths.map { moved($0) ?? $0 }.filter { seen.insert($0).inserted }
            changed = true
        }
        func follow(_ state: inout [String: PhotoRecord?]) {
            for key in Array(state.keys) { if let to = moved(key), let record = state.removeValue(forKey: key) { state.updateValue(record, forKey: to) } }
        }
        for index in undoSteps.indices { follow(&undoSteps[index].before); follow(&undoSteps[index].after) }
        for index in redoSteps.indices { follow(&redoSteps[index].before); follow(&redoSteps[index].after) }
        let one = isFolder.boolValue ? nil : old
        PhotoChecks.shared.relocate(moved, one: one)
        PhotoFacts.shared.relocate(moved, one: one)
        PhotoPeople.shared.relocate(moved, one: one)
        PhotoClientShare.relocate(moved)
        if changed { scheduleSave(); scheduleHistory() }
    }

    // MARK: - Albums

    @discardableResult
    func newAlbum(named name: String, with keys: [String] = []) -> PhotoAlbum {
        let paths = Self.files(of: keys)
        let album = PhotoAlbum(name: name, paths: paths)
        albums.append(album)
        scheduleSave()
        PhotoIndex.shared.enqueue(paths)
        PhotoChecks.shared.enqueue(paths)
        PhotoFacts.shared.enqueue(paths)
        PhotoPeople.shared.enqueue(paths)
        readSidecars(paths)
        return album
    }

    func add(_ keys: [String], to id: UUID) {
        let paths = Self.files(of: keys)
        guard let index = albums.firstIndex(where: { $0.id == id }) else { return }
        let existing = Set(albums[index].paths)
        albums[index].paths += paths.filter { !existing.contains($0) }
        scheduleSave()
        PhotoIndex.shared.enqueue(paths)
        PhotoChecks.shared.enqueue(paths)
        PhotoFacts.shared.enqueue(paths)
        PhotoPeople.shared.enqueue(paths)
        readSidecars(paths)
    }

    func remove(_ keys: [String], from id: UUID) {
        guard let index = albums.firstIndex(where: { $0.id == id }) else { return }
        let gone = Set(Self.files(of: keys))
        albums[index].paths.removeAll { gone.contains($0) }
        scheduleSave()
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = albums.firstIndex(where: { $0.id == id }) else { return }
        albums[index].name = name
        scheduleSave()
    }

    func deleteAlbum(_ id: UUID) {
        albums.removeAll { $0.id == id }
        scheduleSave()
    }

    // MARK: - Smart albums

    /// Adds the smart album, or changes the one with its id.
    func save(smart album: SmartAlbum) {
        if let index = smartAlbums.firstIndex(where: { $0.id == album.id }) { smartAlbums[index] = album } else { smartAlbums.append(album) }
        scheduleSave()
    }

    func deleteSmartAlbum(_ id: UUID) {
        smartAlbums.removeAll { $0.id == id }
        scheduleSave()
    }

    // MARK: - Folders of albums

    @discardableResult
    func newFolder(named name: String) -> AlbumFolder {
        let folder = AlbumFolder(name: name)
        folders.append(folder)
        scheduleSave()
        return folder
    }

    func renameFolder(_ id: UUID, to name: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = name
        scheduleSave()
    }

    /// Removes the folder; its albums move to the top.
    func deleteFolder(_ id: UUID) {
        folders.removeAll { $0.id == id }
        for index in albums.indices where albums[index].folder == id { albums[index].folder = nil }
        scheduleSave()
    }

    func move(album id: UUID, to folder: UUID?) {
        guard let index = albums.firstIndex(where: { $0.id == id }) else { return }
        albums[index].folder = folder
        scheduleSave()
    }

    // MARK: - Presets

    func savePreset(named name: String, from record: PhotoRecord) {
        presets.append(PhotoPreset(name: name, adjust: PhotoPreset.adaptive(record.adjust), filmOn: record.filmOn, film: record.film))
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        scheduleSave()
    }

    /// A look from another app (a Lightroom preset): one from the same file is replaced.
    func importPreset(named name: String, adjust: PhotoAdjustments, source: String, lightroom: [String: String]? = nil) {
        var preset = PhotoPreset(name: name, adjust: adjust, filmOn: false, film: FilmSettings(), source: source, lightroom: lightroom)
        if let index = presets.firstIndex(where: { $0.source == source }) {
            preset.id = presets[index].id
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        scheduleSave()
    }

    func deletePreset(_ id: UUID) {
        presets.removeAll { $0.id == id }
        scheduleSave()
    }

    /// The same, off the main thread (a big folder, a slow drive).
    nonisolated static func found(in urls: [URL]) async -> [String] {
        await Task.detached(priority: .userInitiated) { photos(in: urls) }.value
    }

    /// Photos in these files and folders (folders are looked through, with their folders).
    nonisolated static func photos(in urls: [URL]) -> [String] {
        var found: [String] = []
        for url in urls {
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
            if isFolder.boolValue {
                if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    for case let file as URL in walker where isPhoto(file) { found.append(file.path) }
                }
            } else if isPhoto(url) {
                found.append(url.path)
            }
        }
        // (Once each: a folder and a photo in it, or a folder inside another, both on the list.)
        return Array(Set(found)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    nonisolated static func isPhoto(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image) && !type.conforms(to: .gif)
    }

    // MARK: - Saving

    /// The catalogue couldn't be saved (a full disk), why; shown until it's saved again, and quitting asks first.
    private(set) var saveProblem: String? {
        didSet { AppDelegate.runningWork["photoSave"] = saveProblem.map { String(localized: "Your last photo edits aren’t saved yet: \($0)") } }
    }
    @ObservationIgnored private var historyScheduled = false

    private func scheduleSave(after seconds: Double = 1) {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            saveScheduled = false
            save()
        }
    }

    /// The history goes to disk apart from the catalogue and less often: it takes far longer to make.
    private func scheduleHistory() {
        guard !historyScheduled else { return }
        historyScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(15))
            historyScheduled = false
            guard !saveBlocked else { return }
            PhotoSaving.write(Self.historyFile, historyMaker())
            // (The first sessions' plain History.json goes.)
            PhotoSaving.writer.async { try? FileManager.default.removeItem(at: Self.historyFile.deletingLastPathComponent().appendingPathComponent("History.json")) }
        }
    }

    private func historyMaker() -> () -> Data? {
        let past = pastHistory, steps = undoSteps, records = records
        return { Self.packedHistory(Self.historyToSave(past: past, steps: steps, records: records)) }
    }

    private func catalogMaker() -> () -> Data? {
        // (A sidecar waiting its second is owed too, should Pluck stop before it's written.)
        var owed = owed
        if Self.writesSidecars { for path in sidecarsWaiting { owed[path] = Owed(since: owed[path]?.since ?? .now, given: given[path] ?? .init()) } }
        let saved = Saved(records: records, albums: albums, folders: folders, presets: presets, tags: tags.isEmpty ? nil : tags,
                          smartAlbums: smartAlbums.isEmpty ? nil : smartAlbums, owedSidecars: owed.isEmpty ? nil : owed)
        return { try? JSONEncoder().encode(saved) }
    }

    /// Writes the catalogue and its history now and waits (tests, and when Pluck quits). Nil, or why it couldn't.
    @discardableResult
    func saveNow() -> String? {
        guard !saveBlocked else { return saveProblem }
        saveProblem = PhotoSaving.writeNow(Self.file, catalogMaker())
        PhotoSaving.writeNow(Self.historyFile, historyMaker())
        PhotoSaving.writer.async { try? FileManager.default.removeItem(at: Self.historyFile.deletingLastPathComponent().appendingPathComponent("History.json")) }
        return saveProblem
    }

    /// The catalogue as it is now, handed to the one writer (in order with every save before it), encoded there.
    private func save() {
        // (Set again: quitting asks once there's an edit that can't be kept; at launch there was none.)
        guard !saveBlocked else { let problem = saveProblem; saveProblem = problem; return }
        PhotoSaving.write(Self.file, done: { problem in
            Task { @MainActor in
                let catalog = PhotoCatalog.shared
                if catalog.saveProblem != problem { catalog.saveProblem = problem }
                if problem != nil { catalog.scheduleSave(after: 60) }
            }
        }, catalogMaker())
    }

    /// History.json read back as a new session would (tests: History after a restart).
    func reloadHistory() {
        pastHistory = Self.readHistory()
        undoSteps = []; redoSteps = []
        canUndo = false; canRedo = false
        historyVersion += 1
    }

    /// A catalogue file read and written again, keys sorted (tests).
    nonisolated static func reencoded(_ data: Data) -> Data? {
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(saved)
    }

    /// The tags as they are in the file (tests).
    nonisolated static func readTags() -> [String: PhotoTags]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (try? JSONDecoder().decode(Saved.self, from: data))?.tags
    }

    /// The records as they are in the file (tests).
    nonisolated static func readFile() -> [String: PhotoRecord]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (try? JSONDecoder().decode(Saved.self, from: data))?.records
    }
}
