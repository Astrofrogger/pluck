import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Screen-size previews made ahead (as Lightroom's standard previews): every photo of the album open gets its picture at the
/// screen's size saved, one at a time in the background, so the large view shows it the moment a photo is chosen and the
/// exact picture that follows looks the same. Waits while the large view is working.
@MainActor
final class PhotoPreviewBuilder {
    static let shared = PhotoPreviewBuilder()
    private var waiting: [String] = []
    private var working = false
    /// When the large view last asked for a picture: the builder keeps out of its way for a moment after.
    var lastAsked = Date.distantPast

    /// The screen-size preview next to the grid's copy.
    nonisolated static func screenFile(_ cached: URL) -> URL {
        cached.deletingPathExtension().appendingPathExtension("screen.jpg")
    }

    /// Writes a screen-size preview (JPEG, high quality).
    nonisolated static func save(_ image: CGImage, to url: URL) {
        PhotoRender.writeJPEG(image, to: url, quality: 0.92)
        // (url is "<grid name>.screen.jpg": the grid name's older ones go.)
        PhotoRender.removeOlderPreviews(than: url.deletingPathExtension().deletingPathExtension().appendingPathExtension("jpg"))
    }

    /// How many photos ahead of the one in view, and behind it, get theirs (each is a megabyte or two: not a whole library's).
    nonisolated static let ahead = 150, behind = 50
    /// Below this much room on the disk none are made.
    nonisolated static let leastFree: Int64 = 10_000_000_000

    /// The photos of `paths` near this one: it and the ones after it, then the ones before.
    nonisolated static func near(_ focus: String?, in paths: [String]) -> [String] {
        let at = focus.flatMap(paths.firstIndex(of:)) ?? 0
        return Array(paths[at..<min(at + ahead, paths.count)] + paths[max(at - behind, 0)..<at].reversed())
    }

    nonisolated private static var hasRoom: Bool {
        let free = try? PhotoCatalog.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        return free.map { $0 > leastFree } ?? true
    }

    /// The photos (of the album shown) near the one in view.
    func enqueue(_ paths: [String], around focus: String?) {
        waiting = Self.near(focus, in: paths)
        guard !working else { return }
        working = true
        Task {
            while !waiting.isEmpty {
                // (Photos whose previews are made already go by without waiting: the main thread gets its turn between them.)
                await Task.yield()
                let path = waiting.removeFirst()
                // Out of the large view's way.
                while Date.now.timeIntervalSince(lastAsked) < 1.5 { try? await Task.sleep(for: .milliseconds(300)) }
                let record = PhotoCatalog.shared.record(path)
                let screen = Self.screenFile(PhotoRender.cachedPreview(path, record: record))
                guard !FileManager.default.fileExists(atPath: screen.path) else { continue }
                // (Films made by the helper come when shown; the shipped ones here.)
                let film = record.film
                if record.filmOn, await Task.detached(priority: .utility, operation: { FilmRoute.resolved(film) }).value != .instant { continue }
                let size = PhotoRender.previewSize
                await Task.detached(priority: .utility) {
                    guard Self.hasRoom, let image = PhotoRender.image(path, record: record, maxSize: size),
                          let picture = PhotoRender.picture(image, maxSize: size, space: PhotoRender.screenSpace) else { return }
                    Self.save(picture, to: screen)
                }.value
            }
            working = false
        }
    }
}
