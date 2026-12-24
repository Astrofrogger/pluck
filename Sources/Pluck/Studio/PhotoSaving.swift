import Foundation

/// The Photo page's files on disk: one writer for all of them, a file that can't be read kept aside, and everything saved at
/// once when Pluck quits.
enum PhotoSaving {
    /// One queue for every write, so a later save never lands before an earlier one.
    nonisolated static let writer = DispatchQueue(label: "Pluck.PhotoSaving", qos: .utility)

    private struct Waiting {
        let make: () -> Data?
        let done: ((String?) -> Void)?
    }
    nonisolated private static let lock = NSLock()
    /// The newest save of each file that hasn't started yet: a newer one takes its place, so saves never pile up.
    nonisolated(unsafe) private static var waiting: [URL: Waiting] = [:]
    /// Files written so far (tests).
    nonisolated(unsafe) private(set) static var writes = 0

    /// Writes in the background, after any write asked for before it. `done` (on the writer): nil, or why it couldn't be saved.
    nonisolated static func write(_ url: URL, done: ((String?) -> Void)? = nil, _ make: @escaping () -> Data?) {
        let first = lock.withLock { waiting.updateValue(Waiting(make: make, done: done), forKey: url) == nil }
        guard first else { return }
        writer.async {
            guard let next = lock.withLock({ waiting.removeValue(forKey: url) }) else { return }
            let problem = store(url, next.make)
            next.done?(problem)
        }
    }

    /// Writes now (and waits), instead of a write of this file still waiting. Nil, or why it couldn't be saved.
    @discardableResult
    nonisolated static func writeNow(_ url: URL, _ make: () -> Data?) -> String? {
        _ = lock.withLock { waiting.removeValue(forKey: url) }
        return writer.sync { store(url, make) }
    }

    nonisolated private static func store(_ url: URL, _ make: () -> Data?) -> String? {
        guard let data = make() else { return String(localized: "The file couldn’t be made.") }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            writes += 1
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A file that's there but couldn't be read (or only in part) is kept beside it under a new name, so the next save
    /// never replaces it with less. `move`: taken away (nothing of it was read); else copied. False when it couldn't be kept.
    @discardableResult
    nonisolated static func setAside(_ url: URL, move: Bool) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "-")
        let kept = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) (unreadable \(stamp)).\(url.pathExtension)")
        do {
            if move { try FileManager.default.moveItem(at: url, to: kept) } else { try FileManager.default.copyItem(at: url, to: kept) }
            return true
        } catch {
            return false
        }
    }

    /// Everything the Photo page keeps, written now (call when Pluck quits: a save waiting a moment would be lost).
    @MainActor static func saveAllNow() {
        // (The catalogue first: a sidecar on a drive that doesn't answer may never end. Then again, with what came of them.)
        PhotoCatalog.shared.saveNow()
        if PhotoCatalog.shared.writeWaitingSidecars() { PhotoCatalog.shared.saveNow() }
        PhotoPeople.shared.saveNow()
        PhotoFacts.shared.saveNow()
        LUTLibrary.saveNow()
    }
}

/// Decodes what it can: an element that can't be read (a newer kind, a damaged value) is left out instead of failing the
/// whole list.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}
