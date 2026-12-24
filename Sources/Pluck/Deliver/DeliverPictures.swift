import ImageIO
import SwiftUI

/// The pictures of review copies (cards, covers, the asset view): read and made small off the main thread and kept in
/// memory. One this Mac hasn't got (footage on the NAS, another Mac's) comes from the server once, into the version's copies.
@MainActor
enum DeliverPictures {
    private static let kept: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 300 << 20
        return cache
    }()

    /// What a picture is now: another key once its copy is made (again).
    static func key(_ name: String, _ version: Deliver.Version, side: Int) -> String {
        let state = switch version.copy { case .ready: "ready"; case .failed: "failed"; case .pending, .making: "" }
        return "\(version.id) \(name) \(side) \(state)"
    }

    static func known(_ key: String) -> CGImage? { kept.object(forKey: key as NSString) }

    /// `side`: the longest side in pixels (0: as it is).
    static func load(_ name: String, _ asset: Deliver.Asset, _ version: Deliver.Version, side: Int, store: DeliverStore = .shared) async -> CGImage? {
        let key = key(name, version, side: side)
        if let known = known(key) { return known }
        let file = store.copies(version.id).appendingPathComponent(name)
        var image = await read(file, side: side)
        if image == nil, await fetch(name, asset.id, version, store: store) { image = await read(file, side: side) }
        if image == nil, asset.kind == .image, let original = store.reachable(version) { image = await read(original, side: side) }
        if let image { kept.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height) }
        return image
    }

    nonisolated private static func read(_ file: URL, side: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            guard side > 0 else { return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                   kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
        }.value
    }

    // MARK: - From the server

    /// One kept connection per server for all pictures (a page of photos doesn't open one each), closed 30 s after the last.
    private static var readers: [UUID: (ranges: DeliverPlayback.HostRanges, used: Date)] = [:]
    private static var away: [UUID: Date] = [:]

    /// Whether its copies are made elsewhere: nothing here will make them.
    static func isElsewhere(_ version: Deliver.Version) -> Bool { ReviewPublish.browsed(version.path) != nil || version.path.hasPrefix("host:") }

    /// A picture this Mac hasn't got, from a server the asset is on. False: not there (yet), or no server answers.
    @discardableResult
    static func fetch(_ name: String, _ asset: UUID, _ version: Deliver.Version, store: DeliverStore = .shared) async -> Bool {
        let file = store.copies(version.id).appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return true }
        guard isElsewhere(version) else { return false }
        for host in DeliverPlayback.candidates(asset) where Date.now.timeIntervalSince(away[host.id] ?? .distantPast) > 30 {
            let ranges = readers[host.id]?.ranges ?? DeliverPlayback.HostRanges(hosts: [host])
            readers[host.id] = (ranges, .now)
            closeLater(host.id)
            do {
                let data = try await ranges.read("copies/\(version.id.uuidString)/\(name)", 0, 64 << 20)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                return true
            } catch where (error as? Deliver.Failure)?.code == "not found" {
                continue
            } catch {
                away[host.id] = .now
                if readers[host.id]?.ranges === ranges { readers[host.id] = nil }
                ranges.close()
            }
        }
        return false
    }

    private static func closeLater(_ host: UUID) {
        Task {
            try? await Task.sleep(for: .seconds(31))
            guard let reader = readers[host], Date.now.timeIntervalSince(reader.used) > 30 else { return }
            readers[host] = nil
            reader.ranges.close()
        }
    }
}

/// One picture of a version's review copy, with `empty` until it's there.
struct DeliverPicture<Empty: View>: View {
    let name: String
    let asset: Deliver.Asset
    let version: Deliver.Version
    var side: Int
    var fill = false
    @ViewBuilder var empty: () -> Empty
    @State private var shown: (key: String, image: CGImage)?

    var body: some View {
        let key = DeliverPictures.key(name, version, side: side)
        ZStack {
            if let image = shown?.key == key ? shown?.image : DeliverPictures.known(key) {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
            } else { empty() }
        }
        .task(id: key) {
            // (A server that's still making it is asked again while this shows.)
            while !Task.isCancelled {
                if let image = await DeliverPictures.load(name, asset, version, side: side) { shown = (key, image); return }
                guard DeliverPictures.isElsewhere(version) else { return }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
}
