import CoreImage
import CoreML
import CryptoKit
import Foundation
import Vision

/// How far each place in a photo is (Depth Anything V2 Small, Apple's Core ML version; Apache-2.0),
/// for the Depth Range and Sky masks. An optional download (about 50 MB), checked as it comes
/// in and kept in Pluck's folder; it runs on this Mac.
@MainActor
@Observable
final class PhotoDepth {
    static let shared = PhotoDepth()

    enum State: Equatable { case notInstalled, downloading(Double), ready, failed(String) }
    private(set) var state = State.notInstalled
    nonisolated(unsafe) private static var model: VNCoreMLModel?

    static let downloadMB = 50
    /// The files, pinned to one revision of Apple's model, with their checksums.
    private static let revision = "cfef6f6f2a70783dedc0bfae40cecbc2052285d3"
    private static let files: [(path: String, sha256: String, size: Int)] = [
        ("Manifest.json", "2883ae290c48fe916dc5ececac03a7d847fa277165a49ef5652fa1d2b9cb55f7", 617),
        ("Data/com.apple.CoreML/model.mlmodel", "44ac97a3efcfd52113183fb2862ff59cd0368e9ec2e30a90a54980dd11407042", 399_433),
        ("Data/com.apple.CoreML/weights/weight.bin", "fa60d9b6a155734f59029ebb882fd54e549bfaee3539c1a9cbd2cbbab64a0fed", 49_419_072),
    ]

    nonisolated private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Pluck/Models", isDirectory: true)
    }
    nonisolated private static var compiled: URL { folder.appendingPathComponent("DepthAnythingV2SmallF16.mlmodelc") }

    private init() {
        if Self.isReady { state = .ready }
    }

    /// Whether the depth finder is here (from anywhere).
    nonisolated static var isReady: Bool { FileManager.default.fileExists(atPath: compiled.path) }

    /// Downloads, checks and compiles the model.
    func install() {
        if case .downloading = state { return }
        state = .downloading(0)
        Task {
            do {
                let package = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-depth-\(UUID().uuidString).mlpackage")
                defer { try? FileManager.default.removeItem(at: package) }
                let total = Double(Self.files.reduce(0) { $0 + $1.size })
                var done = 0.0
                for file in Self.files {
                    let source = URL(string: "https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/\(Self.revision)/DepthAnythingV2SmallF16.mlpackage/\(file.path)")!
                    let (download, _) = try await URLSession.shared.download(from: source)
                    let data = try Data(contentsOf: download, options: .mappedIfSafe)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard digest == file.sha256 else {
                        throw NSError(domain: "Pluck", code: 30, userInfo: [NSLocalizedDescriptionKey: String(localized: "The download didn’t check out. Try again.")])
                    }
                    let target = package.appendingPathComponent(file.path)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: download, to: target)
                    done += Double(file.size)
                    state = .downloading(done / total)
                }
                let made = try await MLModel.compileModel(at: package)
                try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: Self.compiled)
                try FileManager.default.moveItem(at: made, to: Self.compiled)
                state = .ready
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: Self.compiled)
        Self.modelLock.withLock { Self.model = nil }
        state = .notInstalled
    }

    /// (Renders on several threads ask at once: one loads it.)
    nonisolated private static let modelLock = NSLock()

    nonisolated private static func loaded() -> VNCoreMLModel? {
        modelLock.withLock {
            if let model { return model }
            guard FileManager.default.fileExists(atPath: compiled.path) else { return nil }
            guard let ml = try? MLModel(contentsOf: compiled), let vision = try? VNCoreMLModel(for: ml) else {
                // A damaged copy: taken away, so it can be downloaded again (as PhotoRemove's).
                try? FileManager.default.removeItem(at: compiled)
                let message = String(localized: "The download didn’t check out. Try again.")
                Task { @MainActor in shared.state = .failed(message) }
                return nil
            }
            model = vision
            return vision
        }
    }

    // MARK: - Depth

    nonisolated(unsafe) private static var maps: [String: CIImage] = [:]
    nonisolated private static let lock = NSLock()

    /// How near each place is (1 nearest … 0 farthest), small, for this photo; nil without the model.
    /// (The owner, 2026-11-13: the map needed work. The model sees 518 pixels: run once on the whole photo it gives soft,
    /// blobby edges. So it also runs on a 3 × 3 grid of overlapping tiles of a larger copy, each tile's depth put on the whole
    /// photo's scale (least squares over the tile) and blended in with soft seams, and on a mirrored copy, averaged: finer
    /// edges, steadier depth, the whole photo's sense of near and far.)
    nonisolated static func nearness(_ path: String, from image: CIImage, context: CIContext) -> CIImage? {
        let scale = min(1, 1536 / max(image.extent.width, image.extent.height))
        // By the size it's worked out at too: a small picture's map is never used for a larger one.
        let key = path + "|\(Int(max(image.extent.width, image.extent.height) * scale))"
        if let known = lock.withLock({ maps[key] }) { return known }
        guard let model = loaded() else { return nil }
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        let W = cg.width, H = cg.height
        // The model's depth for a picture, at that picture's own size (rows from the top).
        func run(_ picture: CGImage, flipped: Bool = false) -> [Float]? {
            let request = VNCoreMLRequest(model: model)
            request.imageCropAndScaleOption = .scaleFill
            try? VNImageRequestHandler(cgImage: picture, orientation: flipped ? .upMirrored : .up).perform([request])
            guard let buffer = (request.results?.first as? VNPixelBufferObservation)?.pixelBuffer else { return nil }
            // (Numbers, not colours: no colour space, so nothing converts them.)
            let depth = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
            let e = depth.extent, w = picture.width, h = picture.height
            var fitted = depth.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height))
            // (A mirrored run comes back mirrored: turned back here.)
            if flipped { fitted = fitted.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(w), y: 0)) }
            var values = [Float](repeating: 0, count: w * h)
            context.render(fitted, toBitmap: &values, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .Lf, colorSpace: nil)
            return values
        }
        guard var whole = run(cg) else { return nil }
        if let mirrored = run(cg, flipped: true) { for i in whole.indices { whole[i] = (whole[i] + mirrored[i]) / 2 } }
        // The tiles: 45% of each side, three across and three down, overlapping.
        var sum = [Float](repeating: 0, count: W * H), weight = [Float](repeating: 0, count: W * H)
        let tw = Int(Double(W) * 0.45), th = Int(Double(H) * 0.45)
        if tw >= 128, th >= 128 {
            for ty in 0..<3 {
                for tx in 0..<3 {
                    let x0 = (W - tw) * tx / 2, y0 = (H - th) * ty / 2
                    guard let tile = cg.cropping(to: CGRect(x: x0, y: y0, width: tw, height: th)), let d = run(tile) else { continue }
                    // Put on the whole photo's scale: a·d + b closest to the whole photo's depth there.
                    var sd = 0.0, sw = 0.0, sdd = 0.0, sdw = 0.0
                    for y in 0..<th { for x in 0..<tw {
                        let a = Double(d[y * tw + x]), b = Double(whole[(y0 + y) * W + x0 + x])
                        sd += a; sw += b; sdd += a * a; sdw += a * b
                    } }
                    let n = Double(tw * th), varD = sdd - sd * sd / n
                    guard varD > 1e-9 else { continue }
                    let gain = (sdw - sd * sw / n) / varD, offset = (sw - gain * sd) / n
                    guard gain > 0 else { continue }
                    // Soft seams: the weight falls to 0 at a tile edge inside the photo (not at the photo's own edge).
                    let feather = Float(0.2)
                    for y in 0..<th { for x in 0..<tw {
                        func ramp(_ p: Int, _ size: Int, _ atStart: Bool, _ atEnd: Bool) -> Float {
                            let u = (Float(p) + 0.5) / Float(size)
                            return min(atStart ? 1 : min(u / feather, 1), atEnd ? 1 : min((1 - u) / feather, 1))
                        }
                        let w = ramp(x, tw, tx == 0, tx == 2) * ramp(y, th, ty == 0, ty == 2)
                        let i = (y0 + y) * W + x0 + x
                        sum[i] += w * Float(gain * Double(d[y * tw + x]) + offset)
                        weight[i] += w
                    } }
                }
            }
        }
        // The tiles where they cover, the whole photo's under a little (and where they don't).
        var fused = [Float](repeating: 0, count: W * H)
        for i in fused.indices { fused[i] = (sum[i] + 0.15 * whole[i]) / (weight[i] + 0.15) }
        // Made 0 (farthest) to 1 (nearest) for this photo; the model gives nearness as disparity, which crowds everything far
        // off into the last few percent: a square root spreads the distance out (far-off things apart from the sky).
        let sorted = fused.sorted()
        let low = sorted[Int(Double(sorted.count) * 0.002)], high = max(sorted[Int(Double(sorted.count - 1) * 0.998)], low + 1e-4)
        let values = fused.map { min(max(($0 - low) / (high - low), 0), 1).squareRoot() }
        let map = CIImage(bitmapData: values.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: W * 4,
                          size: CGSize(width: W, height: H), format: .Lf, colorSpace: nil)
        lock.withLock {
            maps[key] = map
            if maps.count > 16 { maps.removeValue(forKey: maps.keys.first!) }
        }
        return map
    }
}
