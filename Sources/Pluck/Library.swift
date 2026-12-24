import AppKit
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Everything Pluck has saved, kept for good (the download list only keeps the latest 200):
/// downloads, conversions and files from this Mac, with tags. Stored in
/// Application Support/Pluck/library.json.
@MainActor
@Observable
final class LibraryStore {
    static let shared = LibraryStore()

    struct Entry: Codable, Identifiable, Hashable {
        /// The file's path, which is what makes an entry unique.
        var id: String { path }
        var path: String
        var title: String
        var uploader: String?
        /// The page it came from (nil for files from this Mac).
        var source: String?
        var duration: Double?
        var size: Int64?
        var thumbnail: URL?
        var added: Date
        var tags: [String] = []
        var transcriptID: String?

        var file: URL { URL(fileURLWithPath: path) }

        enum Kind: String { case video, audio, photo, other }

        /// From the file name alone, so filtering a big library stays quick (folders of
        /// chapters have no extension and count as other).
        var kind: Kind {
            guard let type = UTType(filenameExtension: file.pathExtension) else { return .other }
            if type.conforms(to: .movie) { return .video }
            if type.conforms(to: .audio) { return .audio }
            if type.conforms(to: .image) { return .photo }
            return .other
        }

        /// "YouTube", "Reddit"…, from the page it came from.
        var site: String? {
            guard let source, let host = URL(string: source)?.host?.lowercased(), !host.isEmpty else { return nil }
            let parts = host.split(separator: ".").filter { !["www", "m", "old", "music", "v", "i"].contains($0) }
            guard parts.count >= 2 else { return host }
            let name = String(parts[parts.count - 2])
            let known = ["youtube": "YouTube", "youtu": "YouTube", "redd": "Reddit", "reddit": "Reddit", "tiktok": "TikTok",
                         "instagram": "Instagram", "vimeo": "Vimeo", "soundcloud": "SoundCloud", "x": "X", "twitter": "X",
                         "facebook": "Facebook", "twitch": "Twitch", "bandcamp": "Bandcamp", "dailymotion": "Dailymotion",
                         "spotify": "Spotify", "apple": "Apple Music"]
            return known[name] ?? name.prefix(1).uppercased() + name.dropFirst()
        }
    }

    private(set) var entries: [Entry] = [] {
        didSet { changed() }
    }
    /// Goes up whenever the entries change (what the views keep worked-out lists by).
    private(set) var version = 0
    /// Entries saved more than once (worked out off the main thread after a change: it looks
    /// at every file).
    private(set) var duplicates: [Entry] = []
    @ObservationIgnored private var duplicatesTask: Task<Void, Never>?
    @ObservationIgnored private var countsCache: (version: Int, counts: Counts)?
    @ObservationIgnored private var linksCache: (version: Int, byLink: [String: [Int]])?
    @ObservationIgnored private var saveScheduled = false
    /// Files taken out of the Library, and when: the download list doesn't put them back (only
    /// downloading them again does).
    @ObservationIgnored private var removedPaths: [String: Date] = [:]

    private static var removedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pluck/library-removed.json")
    }

    private static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pluck/library.json")
    }

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // A file that can't be read is put aside, rather than written over with an empty list.
        func putAside(_ file: URL) {
            // (Its own name each time: an earlier one is never written over.)
            let aside = file.appendingPathExtension("\(Int(Date.now.timeIntervalSince1970 * 1000)).broken")
            try? FileManager.default.moveItem(at: file, to: aside)
        }
        if let data = try? Data(contentsOf: Self.fileURL) {
            if let saved = try? decoder.decode([Entry].self, from: data) { entries = saved } else { putAside(Self.fileURL) }
        }
        if let data = try? Data(contentsOf: Self.removedURL) {
            if let saved = try? decoder.decode([String: Date].self, from: data) { removedPaths = saved } else { putAside(Self.removedURL) }
        }
    }

    /// Adds finished items from the download list (or updates them), called whenever the list is saved.
    func record(_ items: [DownloadItem]) {
        var changed = false
        // (A file listed twice, from an older version, must not stop the Library.)
        var index = Dictionary(entries.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { first, _ in first })
        for item in items where item.state == .finished {
            guard let file = item.fileURL else { continue }
            let source = item.conversion == nil && !item.isLocalFile ? item.url : nil
            if let position = index[file.path] {
                var entry = entries[position]
                let before = entry
                entry.title = item.title
                entry.uploader = item.uploader ?? entry.uploader
                entry.duration = item.duration ?? entry.duration
                entry.size = item.fileSize ?? entry.size
                entry.thumbnail = item.thumbnail ?? entry.thumbnail
                entry.transcriptID = item.transcriptID ?? entry.transcriptID
                if entry != before { entries[position] = entry; changed = true }
            } else {
                // Taken out of the Library (and not downloaded again since), or not there any more.
                if let removed = removedPaths[file.path], (item.finishedAt ?? .distantPast) <= removed { continue }
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                removedPaths[file.path] = nil
                entries.append(Entry(path: file.path, title: item.title, uploader: item.uploader, source: source,
                                     duration: item.duration, size: item.fileSize, thumbnail: item.thumbnail,
                                     added: item.finishedAt ?? .now, transcriptID: item.transcriptID))
                index[file.path] = entries.count - 1
                changed = true
            }
        }
        if changed { scheduleSave() }
    }

    func setTags(_ tags: [String], for entry: Entry) {
        guard let position = entries.firstIndex(where: { $0.path == entry.path }) else { return }
        entries[position].tags = tags
        scheduleSave()
    }

    func remove(_ removed: [Entry]) {
        let paths = Set(removed.map(\.path))
        entries.removeAll { paths.contains($0.path) }
        for path in paths { removedPaths[path] = .now }
        scheduleSave()
    }

    /// A file (or a folder) moved or renamed through Pluck: its entries follow it.
    func relocate(from old: String, to new: String) {
        guard old != new else { return }
        #if STUDIO
        PhotoCatalog.shared.relocate(from: old, to: new)
        #endif
        var list = entries, moved = Set<Int>()
        var pairs: [(String, String)] = []
        for index in list.indices {
            let path = list[index].path
            if path == old { list[index].path = new; moved.insert(index) }
            else if path.hasPrefix(old + "/") { list[index].path = new + path.dropFirst(old.count); moved.insert(index) }
            else { continue }
            pairs.append((path, list[index].path))
        }
        guard !moved.isEmpty else { return }
        #if STUDIO
        // (A transcript is matched by its file's path: it goes where the file went.)
        for (from, to) in pairs { TranscriptStore.move(from: from, to: to); AppDelegate.shared?.manager.fileMoved(from: from, to: to) }
        #endif
        // (An entry already where they went gives way: never two for one file.)
        let arrived = Set(moved.map { list[$0].path })
        entries = list.enumerated().filter { moved.contains($0.offset) || !arrived.contains($0.element.path) }.map(\.element)
        scheduleSave()
    }

    /// A new entry (a file duplicated through Pluck), unless its file is already in.
    func insert(_ entry: Entry) {
        guard !entries.contains(where: { $0.path == entry.path }) else { return }
        removedPaths[entry.path] = nil
        entries.append(entry)
        scheduleSave()
    }

    func setTitle(_ title: String, for path: String) {
        guard let position = entries.firstIndex(where: { $0.path == path }) else { return }
        entries[position].title = title
        // (Its row in the download list too: that one's title comes back here with every save.)
        for item in AppDelegate.shared?.manager.items ?? [] where item.fileURL?.path == path { item.title = title }
        scheduleSave()
    }

    var allTags: [String] {
        Array(Set(entries.flatMap(\.tags))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var sites: [String] {
        Array(Set(entries.compactMap(\.site))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// How many entries of each kind, site and tag (for the sidebar), counted once per change.
    struct Counts {
        var kinds: [Entry.Kind: Int] = [:]
        var sites: [String: Int] = [:]
        var tags: [String: Int] = [:]
        var recent = 0
        var sized = 0
    }

    var counts: Counts {
        if let cache = countsCache, cache.version == version { return cache.counts }
        var counts = Counts()
        let week = Date.now.addingTimeInterval(-7 * 86_400)
        for entry in entries {
            counts.kinds[entry.kind, default: 0] += 1
            if let site = entry.site { counts.sites[site, default: 0] += 1 }
            for tag in entry.tags { counts.tags[tag, default: 0] += 1 }
            if entry.added > week { counts.recent += 1 }
            if (entry.size ?? 0) > 0 { counts.sized += 1 }
        }
        countsCache = (version, counts)
        return counts
    }

    /// The entries downloaded from any of these links (as `Links.identity`), in the Library's order.
    func entries(from links: some Sequence<String>) -> [Entry] {
        if linksCache?.version != version {
            var byLink: [String: [Int]] = [:]
            for (index, entry) in entries.enumerated() { if let source = entry.source { byLink[Links.identity(source), default: []].append(index) } }
            linksCache = (version, byLink)
        }
        return Set(links).flatMap { linksCache?.byLink[$0] ?? [] }.sorted().map { entries[$0] }
    }

    private func changed() {
        version += 1
        duplicatesTask?.cancel()
        let all = entries
        duplicatesTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .utility) { Self.findDuplicates(all) }.value
            guard !Task.isCancelled else { return }
            duplicates = found
        }
    }

    /// Entries that look like the same thing saved more than once: the same page as the same kind (its video and its
    /// sound are two things, and so is each clip of it), or the same size and length. Grouped together, newest first
    /// within a group.
    nonisolated static func findDuplicates(_ entries: [Entry]) -> [Entry] {
        var groups: [String: [Entry]] = [:]
        for entry in entries where FileManager.default.fileExists(atPath: entry.path) {
            let key: String
            let isClip = entry.file.deletingPathExtension().lastPathComponent.range(of: #" \(clip [^()]+\)$"#, options: .regularExpression) != nil
            if let source = entry.source, !isClip { key = "page:\(entry.kind.rawValue):\(source)" }
            else if let size = entry.size, size > 0 { key = "size:\(size):\(Int((entry.duration ?? 0).rounded()))" }
            else { continue }
            groups[key, default: []].append(entry)
        }
        return groups.values.filter { $0.count > 1 }
            .sorted { ($0.first?.title ?? "") < ($1.first?.title ?? "") }
            .flatMap { $0.sorted { $0.added > $1.added } }
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try? FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? encoder.encode(self.entries).write(to: Self.fileURL, options: .atomic)
            try? encoder.encode(self.removedPaths).write(to: Self.removedURL, options: .atomic)
        }
    }
}

// MARK: - Missing files

extension LibraryStore {
    /// Forgets the files that are no longer where Pluck saved them, after asking. Files on a
    /// drive that isn't connected aren't missing, only offline: they stay.
    func removeMissingAfterAsking() {
        let all = entries
        Task {
            let (gone, offline) = await Task.detached(priority: .userInitiated) { () -> ([Entry], Int) in
                let absent = all.filter { !FileManager.default.fileExists(atPath: $0.path) }
                let offline = absent.filter { Self.isOnDisconnectedDrive($0.path) }
                return (absent.filter { !Self.isOnDisconnectedDrive($0.path) }, offline.count)
            }.value
            let alert = NSAlert()
            guard !gone.isEmpty else {
                alert.messageText = String(localized: "No Missing Files")
                alert.informativeText = offline > 0
                    ? String(localized: "Every file is where Pluck saved it, or on a drive that isn’t connected.")
                    : String(localized: "Every file is where Pluck saved it.")
                alert.runModal()
                return
            }
            alert.messageText = String(localized: "Remove \(gone.count) missing files from the Library?")
            var text = String(localized: "They’re no longer where Pluck saved them. Nothing is deleted.")
            if offline > 0 { text += " " + String(localized: "\(offline) more are on drives that aren’t connected: they stay.") }
            alert.informativeText = text
            alert.addButton(withTitle: String(localized: "Remove"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn { remove(gone) }
        }
    }

    /// Whether a path is on a drive that isn't connected now (/Volumes/Name/… without the drive).
    nonisolated static func isOnDisconnectedDrive(_ path: String) -> Bool {
        let parts = (path as NSString).standardizingPath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Volumes" else { return false }
        let volume = "/Volumes/" + parts[1]
        var info = statfs()
        // The drive's folder is gone, or only a leftover folder on the Mac's own disk.
        guard statfs(volume, &info) == 0 else { return true }
        let mountedAt = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        // (The Mac's own disk is in /Volumes as a link to /.)
        return mountedAt != URL(fileURLWithPath: volume).resolvingSymlinksInPath().path
    }
}

/// File ▸ Remove Missing Files from Library…
struct RemoveMissingCommand: View {
    var body: some View {
        Button("Remove Missing Files from Library…") { LibraryStore.shared.removeMissingAfterAsking() }
    }
}
