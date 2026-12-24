import Foundation

/// Every source's photos (the sidebar's rows, the grid), kept until something they come from changes. The page asks for all
/// of them at every redraw: worked out each time, 50,000 photos made each step of a slider wait.
///
/// The one place they're renewed is `refresh()`: the catalogue names each record that changed (`changed`), and only those are
/// looked at again.
@MainActor
@Observable
final class PhotoLists {
    static let shared = PhotoLists()

    /// Records changed since the last look.
    @ObservationIgnored private var dirty: Set<String> = []
    @ObservationIgnored private var begun = false
    /// The records (by key) that are each of these; `versions` goes up when one of them changes.
    @ObservationIgnored private var marked: [PhotoCatalog.Source: Set<String>] = [.picks: [], .rejects: [], .fiveStars: [], .edited: []]
    @ObservationIgnored private var versions: [PhotoCatalog.Source: Int] = [:]
    /// The virtual copies by their file, in order.
    @ObservationIgnored private var copies: [String: [String]] = [:]

    /// What every list is made from: the albums and copies, and the watched folders. `base` goes up when it changes.
    private struct Inputs: Equatable {
        var lists: Int, folders: [UUID], photos: [UUID: [String]], sorted: Int
    }
    @ObservationIgnored private var inputs: Inputs?
    @ObservationIgnored private var base = 0
    @ObservationIgnored private var all: [String] = []

    /// A watched folder's photos in name order (they come in the order the disk gives them). A big folder is sorted off the
    /// main thread: until then, as they came.
    @ObservationIgnored private var named: [UUID: (from: [String], sorted: [String])] = [:]
    @ObservationIgnored private var naming: Set<UUID> = []
    private var sortedVersion = 0

    private struct Key: Equatable { var base: Int, version = 0, other = 0 }
    @ObservationIgnored private var kept: [PhotoCatalog.Source: (key: Key, photos: [String])] = [:]
    @ObservationIgnored private var byDate: (key: Key, photos: [String])?

    /// The catalogue's record for this photo changed (or came, or went).
    func changed(_ key: String) { if begun { dirty.insert(key) } }

    private func refresh() {
        let catalog = PhotoCatalog.shared, folders = FootageFolders.shared
        // (Read, so views showing these follow changes.)
        _ = catalog.marks
        let photos = folders.photos, order = folders.folders.map(\.id)
        if !begun { begun = true; dirty = Set(catalog.records.keys) }
        if !dirty.isEmpty {
            for key in dirty { look(at: key, in: catalog) }
            dirty = []
        }
        let now = Inputs(lists: catalog.lists, folders: order, photos: photos, sorted: sortedVersion)
        guard now != inputs else { return }
        inputs = now
        base += 1
        kept = [:]
        named = named.filter { photos[$0.key] != nil }
        var seen: Set<String> = []
        all = withCopies((catalog.albums.flatMap(\.paths) + order.flatMap { inNameOrder($0) }).filter { seen.insert($0).inserted })
    }

    private func look(at key: String, in catalog: PhotoCatalog) {
        let record = catalog.records[key]
        func put(_ source: PhotoCatalog.Source, _ yes: Bool) {
            let was = marked[source]!.contains(key)
            guard was != yes else { return }
            if yes { marked[source]!.insert(key) } else { marked[source]!.remove(key) }
            versions[source, default: 0] += 1
        }
        put(.picks, record?.flag == .pick)
        put(.rejects, record?.flag == .reject)
        put(.fiveStars, record?.rating == 5)
        put(.edited, record?.isEdited == true)
        guard PhotoCatalog.isCopy(key) else { return }
        let file = PhotoCatalog.file(of: key)
        var mine = (copies[file] ?? []).filter { $0 != key }
        if record != nil { mine.append(key); mine.sort { (PhotoCatalog.copyNumber($0) ?? 0) < (PhotoCatalog.copyNumber($1) ?? 0) } }
        copies[file] = mine.isEmpty ? nil : mine
    }

    /// The copies of a file, in order.
    func copies(of file: String) -> [String] { refresh(); return copies[file] ?? [] }

    /// A list with each photo's copies right after it (a copy only where its original is).
    func listed(_ list: [String]) -> [String] { refresh(); return withCopies(list) }

    private func withCopies(_ list: [String]) -> [String] {
        copies.isEmpty ? list : list.filter { !PhotoCatalog.isCopy($0) }.flatMap { [$0] + (copies[$0] ?? []) }
    }

    func photos(in source: PhotoCatalog.Source) -> [String] {
        let list = plain(source)
        guard source == .edited else { return list }
        // Edited: the last one edited first.
        let catalog = PhotoCatalog.shared, key = Key(base: base, version: versions[.edited] ?? 0, other: catalog.dates)
        if let byDate, byDate.key == key { return byDate.photos }
        let sorted = list.map { ($0, catalog.record($0).edited ?? .distantPast) }.sorted { $0.1 > $1.1 }.map(\.0)
        byDate = (key, sorted)
        return sorted
    }

    /// How many (Edited: without its order, which every step of a slider changes).
    func count(_ source: PhotoCatalog.Source) -> Int { plain(source).count }

    private func plain(_ source: PhotoCatalog.Source) -> [String] {
        refresh()
        let catalog = PhotoCatalog.shared
        var key = Key(base: base)
        switch source {
        case .all: return all
        case .smart(let id): return catalog.smartAlbums.first { $0.id == id }.map { SmartAlbumCache.shared.photos($0, from: all) } ?? []
        case .picks, .rejects, .fiveStars, .edited: key.version = versions[source] ?? 0
        case .person: _ = PhotoPeople.shared.faces; key.other = PhotoPeople.shared.revision
        case .map: _ = PhotoFacts.shared.facts; key.other = PhotoFacts.shared.revision
        case .album, .folder: break
        }
        if let known = kept[source], known.key == key { return known.photos }
        var made: [String] = []
        switch source {
        case .all, .smart: break
        case .picks, .rejects, .fiveStars, .edited:
            let mine = marked[source] ?? []
            if !mine.isEmpty { made = all.filter { mine.contains($0) } }
        case .album(let id): made = withCopies(catalog.albums.first { $0.id == id }?.paths ?? [])
        case .folder(let id): made = withCopies(inNameOrder(id))
        case .person(let id): made = withCopies(PhotoPeople.shared.photos(of: id))
        case .map: made = all.filter { PhotoFacts.shared.fact($0)?.place != nil }
        }
        kept[source] = (key, made)
        return made
    }

    // MARK: - Name order

    private func inNameOrder(_ folder: UUID) -> [String] {
        let list = FootageFolders.shared.photos[folder] ?? []
        if let known = named[folder], known.from == list { return known.sorted }
        if list.count < 2000 {
            let sorted = Self.byName(list)
            named[folder] = (list, sorted)
            return sorted
        }
        if naming.insert(folder).inserted {
            Task {
                let sorted = await Task.detached(priority: .userInitiated) { Self.byName(list) }.value
                naming.remove(folder)
                named[folder] = (list, sorted)
                sortedVersion += 1
            }
        }
        return list
    }

    nonisolated static func byName(_ paths: [String]) -> [String] {
        let keyed: [(path: String, key: String)] = paths.map { ($0, nameKey($0)) }
        return keyed.sorted { a, b in a.key == b.key ? a.path < b.path : a.key < b.key }.map(\.path)
    }

    /// A name to compare quickly, in Finder's order: no matter the case, and IMG_9 before IMG_10.
    nonisolated static func nameKey(_ name: String) -> String {
        var key = "", digits = ""
        func flush() {
            guard !digits.isEmpty else { return }
            let number = digits.drop { $0 == "0" }
            key += String(repeating: "0", count: max(0, 12 - number.count)) + number
            digits = ""
        }
        for character in name.lowercased() {
            if character.isASCII, character.isNumber { digits.append(character) } else { flush(); key.append(character) }
        }
        flush()
        return key
    }
}

/// Keeps the last result until what it was made from changes (a list that's still the same one compares at once).
@MainActor
final class PhotoMemo<Key: Equatable, Value> {
    private var last: (key: Key, value: Value)?
    func callAsFunction(_ key: Key, _ make: () -> Value) -> Value {
        if let last, last.key == key { return last.value }
        let value = make()
        last = (key, value)
        return value
    }
}

/// The order the photos are shown in. `standard`: the album's or folder's own.
enum PhotoSort: String {
    case standard, date, name, rating

    /// Photos that are the same for it stay in the order they were (a copy after its original).
    @MainActor func sorted(_ photos: [String]) -> [String] {
        func by<Value>(_ values: [Value], _ before: (Value, Value) -> Bool) -> [String] {
            let order = photos.indices.sorted { (a: Int, b: Int) -> Bool in
                if before(values[a], values[b]) { return true }
                return !before(values[b], values[a]) && a < b
            }
            return order.map { photos[$0] }
        }
        switch self {
        case .standard: return photos
        case .name: return by(photos.map { PhotoLists.nameKey(URL(fileURLWithPath: PhotoCatalog.file(of: $0)).lastPathComponent) }, <)
        case .rating: return by(photos.map { PhotoCatalog.shared.record($0).rating }, >)
        // (No date: at the end.)
        case .date: return by(photos.map { PhotoFacts.shared.fact($0)?.taken ?? PhotoChecks.shared.check(PhotoCatalog.file(of: $0))?.taken ?? .distantFuture }, <)
        }
    }
}
