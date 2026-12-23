import Foundation

/// `.pluck-project.json` in a Deliver project's NAS folder (plan 407b's Deliver → Archive interface). Deliver writes
/// `delivered`, `approvedFinal` and `reviewArchived`; Archive writes its own keys. Always merged: read, set ours, write
/// atomically, every other key kept.
@MainActor
enum DeliverProjectFile {
    static let name = ".pluck-project.json"

    /// The project's folder on a NAS share, found from its originals as Archive finds projects (ShrinkFolders.detect).
    /// Only when they all agree on one folder on a share; else nil, and nothing is written.
    static func folder(_ project: UUID, store: DeliverStore = .shared) -> URL? {
        place(project, store: store).map { URL(fileURLWithPath: $0.folder, isDirectory: true) }
    }

    /// The project's client as Archive names it (the share's first folder), when its folder is known.
    static func client(_ project: UUID, store: DeliverStore = .shared) -> String? { place(project, store: store)?.client }

    /// The clients of these projects, looked up off the main thread (a NAS that's asleep or gone takes seconds to answer).
    static func clients(_ projects: [UUID], store: DeliverStore = .shared) async -> [UUID: String] {
        let asked = projects.map { ($0, versions($0, store: store)) }
        return await Task.detached {
            asked.reduce(into: [UUID: String]()) { found, project in found[project.0] = place(project.1, store: store)?.client }
        }.value
    }

    private static func place(_ project: UUID, store: DeliverStore) -> (client: String, folder: String)? {
        place(versions(project, store: store), store: store)
    }

    static func versions(_ project: UUID, store: DeliverStore) -> [Deliver.Version] { store.content(project).assets.flatMap(\.versions) }

    nonisolated static func place(_ versions: [Deliver.Version], store: DeliverStore) -> (client: String, folder: String)? {
        let rules = ShrinkFolders.Rules.load()   // (the owner's corrections, as Archive reads them)
        let found = Set(versions.compactMap { version -> [String]? in
            guard let url = store.original(version), onShare(url),
                  let place = ShrinkFolders.detect(url.path, share: ShrinkFolders.shareRoot(of: url.deletingLastPathComponent()), rules: rules) else { return nil }
            return [place.client, place.folder]
        })
        return found.count == 1 ? (found.first![0], found.first![1]) : nil
    }

    /// On a network volume (or a self-test's stand-in for one), never this Mac's own disk.
    nonisolated static func onShare(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        if OfficeGroup.testVolumes.contains(where: { path.hasPrefix($0.prefix + "/") }) { return true }
        return (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
    }

    /// Sets `values` (nil removes the key) in the folder's file, keeping every other key (Archive's writer: a file that
    /// can't be read is never written over, its Hold kept). False when it couldn't be written.
    @discardableResult
    nonisolated static func merge(_ values: [String: Any?], into folder: URL) -> Bool {
        ArchiveProject.write(folder.path) { json in for (key, value) in values { json[key] = value } }
    }

    nonisolated static func read(_ folder: URL) -> [String: Any] { ArchiveProject.json(folder.path) ?? [:] }

    private static let queue = DispatchQueue(label: "pluck.deliver.projectfile", qos: .utility)

    /// Work on a project's file: off the main thread, one after the other (a self-test's own store: at once).
    // shortcut: what still waits for a NAS that doesn't answer is lost when Pluck quits; keep a list on disk if that matters.
    static func run(_ store: DeliverStore, _ work: @escaping @Sendable () -> Void) {
        if store === DeliverStore.shared { queue.async(execute: work) } else { work() }
    }

    /// One of Deliver's dates for a project, when its folder is known (a key already there is left: the first date counts;
    /// taking one out never makes a file).
    static func mark(_ key: String, _ date: Date?, project: UUID, store: DeliverStore = .shared, replace: Bool = false) {
        let versions = versions(project, store: store), value = date.map { DeliverProof.iso($0) }
        run(store) {
            guard let place = place(versions, store: store) else { return }
            let folder = URL(fileURLWithPath: place.folder, isDirectory: true), there = read(folder)[key] != nil
            if value == nil ? !there : !replace && there { return }
            merge([key: value], into: folder)
        }
    }

    /// Every asset of the project approved: `approvedFinal` (once).
    static func approvedIfAll(_ project: UUID, store: DeliverStore = .shared) {
        let assets = store.content(project).assets
        guard !assets.isEmpty, assets.allSatisfy({ $0.status == .approved }) else { return }
        mark("approvedFinal", .now, project: project, store: store)
    }
}
