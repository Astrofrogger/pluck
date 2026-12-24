import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Several export presets at once, and the watermark (Task 17).
extension PhotoSelfTest {
    static func exportPresets() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-export-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        func black(_ name: String, _ width: Int, _ height: Int) -> URL {
            let url = folder.appendingPathComponent(name)
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, context.makeImage()!, nil)
                CGImageDestinationFinalize(destination)
            }
            return url
        }
        func size(of url: URL?) -> (Int, Int)? {
            guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
            return (w, h)
        }

        // Web and Social on one photo: two files, in their folders.
        let photo = black("street.png", 2400, 1600)
        let out = folder.appendingPathComponent("out", isDirectory: true)
        var web = PhotoExportPreset.builtIn.first { $0.settings.longSide == 2048 }?.settings ?? PhotoExportSettings()
        var social = PhotoExportPreset.builtIn.first { $0.settings.longSide == 1080 }?.settings ?? PhotoExportSettings()
        web.subfolder = "Web"
        social.subfolder = "Social"
        let a = try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: out, settings: web)
        let b = try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: out, settings: social)
        let sizeA = size(of: a), sizeB = size(of: b)
        check("two presets two files", sizeA?.0 == 2048 && sizeB?.0 == 1080 && a?.deletingLastPathComponent().lastPathComponent == "Web"
              && b?.deletingLastPathComponent().lastPathComponent == "Social" && a != b,
              "2048 in Web, 1080 in Social; got \(String(describing: sizeA)) in \(a?.deletingLastPathComponent().lastPathComponent ?? "-"), \(String(describing: sizeB)) in \(b?.deletingLastPathComponent().lastPathComponent ?? "-")")

        // A suffix, and a second export of the same name.
        var tagged = web
        tagged.suffix = "-web"
        let c = try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: out, settings: tagged)
        let d = try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: out, settings: tagged)
        check("suffix and name clash", c?.deletingPathExtension().lastPathComponent == "street-web" && d != nil && d != c,
              "street-web, then another name; got \(c?.lastPathComponent ?? "-"), \(d?.lastPathComponent ?? "-")")

        // Eight photos of the same name from different folders, saved at once: eight files.
        let many = folder.appendingPathComponent("many", isDirectory: true)
        let same: [URL] = (0..<8).map { i in
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent("card\(i)"), withIntermediateDirectories: true)
            return black("card\(i)/IMG_0001.png", 1200, 800)
        }
        let made8 = await withTaskGroup(of: URL?.self) { group in
            for photo in same { group.addTask { try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: many, settings: PhotoExportSettings()) } }
            return await group.reduce(into: Set<URL>()) { if let url = $1 { $0.insert(url) } }
        }
        let there = (try? FileManager.default.contentsOfDirectory(atPath: many.path)) ?? []
        check("same names saved at once keep every photo", made8.count == 8 && there.count == 8 && made8.allSatisfy { size(of: $0)?.0 == 1200 },
              "8 files; got \(made8.count) names, \(there)")

        // A "/" in the name given, and a folder that can't be written: what went wrong is said, nothing is left behind.
        var named = PhotoExportSettings()
        named.naming = .custom
        named.name = "Client A/B"
        let slashed = try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: out, settings: named)
        check("slash in the export name", slashed?.lastPathComponent == "Client A-B-001.jpg", "Client A-B-001.jpg; got \(slashed?.lastPathComponent ?? "-")")
        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        try? FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        var why = ""
        do { _ = try await PhotoRender.export(photo.path, record: PhotoRecord(), to: locked, settings: PhotoExportSettings()) } catch { why = error.localizedDescription }
        let two = PhotoEditing.exportFailure([("/x/one.jpg", "a"), ("/x/two.jpg", "b")]) ?? ""
        check("a failed export says where and which", why.contains("locked") && (try? FileManager.default.contentsOfDirectory(atPath: locked.path))?.isEmpty == true
              && two.contains("2") && two.contains("one.jpg") && PhotoEditing.exportFailure([]) == nil, "the folder's name, nothing in it; got “\(why)”, “\(two)”")

        PhotoEditing.shared.exporting = true
        let asks = AppDelegate.runningWork["photoExport"] != nil
        PhotoEditing.shared.exporting = false
        check("quitting during an export asks", asks && AppDelegate.runningWork["photoExport"] == nil)

        // A logo that's gone: not saved unmarked.
        var logoless = PhotoExportSettings()
        var gone = PhotoWatermark()
        gone.kind = .image
        gone.imagePath = folder.appendingPathComponent("gone.png").path
        logoless.watermark = gone
        let unmarked = try? await PhotoRender.export(photo.path, record: PhotoRecord(), to: out, settings: logoless)
        gone.imagePath = photo.path
        check("a missing logo stops the export", unmarked == nil && !gone.logoMissing, "no file; got \(unmarked?.lastPathComponent ?? "-")")

        // All but Location: no place names either; All keeps them.
        let placed8 = folder.appendingPathComponent("placed.jpg")
        if let to = CGImageDestinationCreateWithURL(placed8 as CFURL, UTType.jpeg.identifier as CFString, 1, nil),
           let from = CGImageSourceCreateWithURL(photo as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(from, 0, nil) {
            CGImageDestinationAddImage(to, image, [kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "Bruges", kCGImagePropertyIPTCHeadline: "Canal"]] as CFDictionary)
            CGImageDestinationFinalize(to)
        }
        func iptc(_ keeping: PhotoExportSettings.Metadata) async -> [CFString: Any] {
            var s = PhotoExportSettings()
            s.metadata = keeping
            guard let url = try? await PhotoRender.export(placed8.path, record: PhotoRecord(), to: out, settings: s), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [:] }
            return p[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]
        }
        let all = await iptc(.all), without = await iptc(.noLocation)
        check("no location, no place names", all[kCGImagePropertyIPTCCity] as? String == "Bruges" && without[kCGImagePropertyIPTCCity] == nil
              && without[kCGImagePropertyIPTCHeadline] as? String == "Canal", "the city only with All; got \(all) / \(without)")

        // A white mark on a black photo lands in the bottom right ninth.
        let dark = black("dark.png", 600, 400)
        var marked = PhotoExportSettings()
        marked.format = .png
        var mark = PhotoWatermark()
        mark.text = "Anna"
        mark.size = 0.05
        mark.opacity = 1
        marked.watermark = mark
        let made = try? await PhotoRender.export(dark.path, record: PhotoRecord(), to: out, settings: marked)
        var box: (x0: Int, y0: Int, x1: Int, y1: Int)?
        var width = 0, height = 0
        if let made, let source = CGImageSourceCreateWithURL(made as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            width = image.width; height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            for y in 0..<height {
                for x in 0..<width where pixels[(y * width + x) * 4] > 100 {
                    // Row 0 is the top.
                    box = (min(box?.x0 ?? x, x), min(box?.y0 ?? y, y), max(box?.x1 ?? x, x), max(box?.y1 ?? y, y))
                }
            }
        }
        check("watermark lands bottom right", box.map { $0.x0 >= width * 2 / 3 && $0.y0 >= height * 2 / 3 } ?? false,
              "bright pixels inside x >= \(width * 2 / 3), y >= \(height * 2 / 3); got \(String(describing: box))")

        // A long line on a small photo is made smaller, so it stays inside the picture's margins.
        var long = PhotoWatermark()
        long.text = "© 2026 Northwind Photography and Film Studio"
        long.size = 0.1
        long.opacity = 1
        long.position = .bottom
        let small = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 150))
        let placed = PhotoWatermark.apply(small, long)
        var dots = [UInt8](repeating: 0, count: 200 * 150 * 4)
        CIContext().render(placed, toBitmap: &dots, rowBytes: 800, bounds: small.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let lit = (0..<200).filter { x in (0..<150).contains { y in dots[(y * 200 + x) * 4] > 100 } }
        check("long watermark fits a small photo", (lit.first ?? 0) >= 3 && (lit.last ?? 199) <= 196 && !lit.isEmpty,
              "text inside 3…196; got \(lit.first ?? -1)…\(lit.last ?? -1)")

        // Settings saved by 3.6.2 have none of the new keys.
        let json = #"{"format":"jpeg","quality":0.85,"longSide":2048,"space":"srgb","sharpen":"screen","hdr":false,"metadata":"noLocation","naming":"original","name":""}"#
        let old = try? JSONDecoder().decode(PhotoExportSettings.self, from: Data(json.utf8))
        check("old export settings decode", old != nil && old?.watermark == nil && old?.suffix == "" && old?.subfolder == "" && old?.longSide == 2048,
              "watermark nil, suffix empty, 2048; got \(String(describing: old))")
        let round = try? JSONDecoder().decode(PhotoExportSettings.self, from: JSONEncoder().encode(marked))
        check("watermark survives saving", round?.watermark == mark, "the same mark; got \(String(describing: round?.watermark))")
    }
}
