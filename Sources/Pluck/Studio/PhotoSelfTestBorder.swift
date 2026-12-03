import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension PhotoSelfTest {
    /// Borders: sizes, the export (a white border, a keyline, a 35mm frame), saved and read back, never part of the preview.
    static func borderTest() async {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Border-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // Sizes.
        var solid = PhotoBorder()
        solid.width = 0.05
        check("border: solid insets", PhotoBorder.insets(picture: CGSize(width: 1200, height: 800), solid) == CGSize(width: 60, height: 60))
        let frame = PhotoBorder(kind: .frame35)
        let wide = PhotoBorder.insets(picture: CGSize(width: 1200, height: 800), frame), tall = PhotoBorder.insets(picture: CGSize(width: 800, height: 1200), frame)
        check("border: 35mm runs along the long side", wide.height > wide.width && tall.width > tall.height && wide.height == tall.width, "\(wide) \(tall)")
        let outer = CGRect(x: 10, y: 20, width: 1320, height: 920)
        check("border: inner frame", PhotoBorder.inner(of: outer, picture: CGSize(width: 1200, height: 800), solid) == CGRect(x: 70, y: 80, width: 1200, height: 800))

        // The editor: the bordered picture drawn in the outer frame puts the photo exactly in its own frame.
        let photoFrame = CGRect(x: 100, y: 50, width: 300, height: 200)
        let shownOuter = PhotoBorder.outer(of: photoFrame, picture: CGSize(width: 1200, height: 800), solid)
        let greyPhoto = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 1200, height: 800))
        let drawn = PhotoComposite.compose(after: PhotoBorder.apply(greyPhoto, solid), before: nil, frame: shownOuter, mode: .off, split: 0.5,
                                           view: CGSize(width: 500, height: 300), scale: 1, surround: 0)
        var px = [UInt8](repeating: 0, count: 4)
        func at(_ x: Int, _ yTop: Int) -> Int {
            CIContext().render(drawn, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: x, y: 300 - 1 - yTop, width: 1, height: 1), format: .RGBA8,
                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return Int(px[0])
        }
        check("border: editor draws border round the photo's frame", shownOuter == CGRect(x: 85, y: 35, width: 330, height: 230)
              && at(90, 40) > 240 && abs(at(102, 52) - 128) < 12 && at(80, 40) < 10, "\(shownOuter) \(at(90, 40)) \(at(102, 52)) \(at(80, 40))")

        // Saved and read back; old settings without it read as none; the preview's key ignores it.
        var a = PhotoAdjustments()
        a.border = frame
        let data = try? JSONEncoder().encode(a)
        let back = data.flatMap { try? JSONDecoder().decode(PhotoAdjustments.self, from: $0) }
        check("border: saved and read back", back?.border == frame && back?.isDefault == false)
        let old = try? JSONDecoder().decode(PhotoAdjustments.self, from: Data("{\"exposure\":0.5}".utf8))
        check("border: old settings have none", old != nil && old?.border == nil)

        // A plain grey photo to export.
        let photo = base.appendingPathComponent("grey.jpg")
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 400))
        if let cg = CIContext().createCGImage(grey, from: grey.extent),
           let dest = CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cg, nil)
            _ = CGImageDestinationFinalize(dest)
        }
        var record = PhotoRecord()
        record.adjust.border = solid
        var plain = record
        plain.adjust.border = nil
        check("border: preview key ignores it", PhotoRender.cachedPreview(photo.path, record: record) == PhotoRender.cachedPreview(photo.path, record: plain))

        func exported(_ border: PhotoBorder, settings: PhotoExportSettings = PhotoExportSettings()) async -> CGImage? {
            var r = PhotoRecord()
            r.adjust.border = border
            let out = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
            guard let url = try? await PhotoRender.export(photo.path, record: r, to: out, settings: settings),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        /// A pixel's red, green and blue (0…255), from the top left.
        func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [Int] {
            let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
            return [Int(p[0]), Int(p[1]), Int(p[2])]
        }
        func near(_ p: [Int], _ v: [Int]) -> Bool { zip(p, v).allSatisfy { abs($0 - $1) < 14 } }

        if let image = await exported(solid) {
            check("border: export grows by the border", image.width == 660 && image.height == 460, "\(image.width)x\(image.height)")
            check("border: white edge, photo inside", near(pixel(image, 5, 5), [255, 255, 255]) && near(pixel(image, 330, 230), [128, 128, 128]),
                  "\(pixel(image, 5, 5)) \(pixel(image, 330, 230))")
        } else { check("border: solid export", false) }

        var key = PhotoBorder(kind: .keyline)
        key.width = 0.05; key.line = 0.01
        if let image = await exported(key) {
            // Line 6 px wide just outside the photo (which starts 30 px in).
            check("border: keyline dark next to the photo", near(pixel(image, 27, 200), [0, 0, 0]) && near(pixel(image, 10, 200), [255, 255, 255]),
                  "\(pixel(image, 27, 200)) \(pixel(image, 10, 200))")
        } else { check("border: keyline export", false) }

        if let image = await exported(frame) {
            let i = PhotoBorder.insets(picture: CGSize(width: 600, height: 400), frame)
            check("border: 35mm size", image.width == 600 + 2 * Int(i.width) && image.height == 400 + 2 * Int(i.height), "\(image.width)x\(image.height)")
            // A sprocket hole is light, the film between is dark: some light pixels along the row through the holes.
            let u = 400.0 / 24, row = Int((2 + 2.79 / 2) * u * 35 / 35)
            let lights = stride(from: 0, to: image.width, by: 2).filter { pixel(image, $0, row)[0] > 200 }.count
            check("border: 35mm holes and dark film", lights > 20 && pixel(image, 2, 2)[0] < 30, "lights \(lights), corner \(pixel(image, 2, 2))")
        } else { check("border: 35mm export", false) }

        // Long side 330: the bordered picture is sized, border included.
        var small = PhotoExportSettings()
        small.longSide = 330
        if let image = await exported(solid, settings: small) {
            check("border: long side counts the border", image.width == 330, "\(image.width)x\(image.height)")
        } else { check("border: sized export", false) }

        if let image = await exported(PhotoBorder(kind: .filmEdge)) {
            check("border: film edge black", pixel(image, 3, 3)[0] < 20 && near(pixel(image, image.width / 2, image.height / 2), [128, 128, 128]))
        } else { check("border: film edge export", false) }
    }

    /// The four borders on a landscape and a portrait gradient, saved in the test home's BorderShots, to look at.
    static func borderShots() async {
        let fm = FileManager.default
        let out = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("BorderShots", isDirectory: true)
        try? fm.removeItem(at: out)
        try? fm.createDirectory(at: out, withIntermediateDirectories: true)
        for (name, size) in [("wide", CGSize(width: 1500, height: 1000)), ("tall", CGSize(width: 1000, height: 1500))] {
            let photo = out.appendingPathComponent("\(name)-source.jpg")
            let ramp = CIFilter(name: "CILinearGradient", parameters: ["inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: size.width, y: size.height),
                                                                   "inputColor0": CIColor(red: 0.15, green: 0.35, blue: 0.6), "inputColor1": CIColor(red: 0.95, green: 0.7, blue: 0.4)])!
                .outputImage!.cropped(to: CGRect(origin: .zero, size: size))
            guard let cg = CIContext().createCGImage(ramp, from: ramp.extent),
                  let dest = CGImageDestinationCreateWithURL(photo as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, cg, nil)
            _ = CGImageDestinationFinalize(dest)
            for kind in PhotoBorder.Kind.allCases {
                var r = PhotoRecord()
                r.adjust.border = PhotoBorder(kind: kind)
                var settings = PhotoExportSettings()
                settings.naming = .custom; settings.name = "\(name)-\(kind.rawValue)"
                let url = try? await PhotoRender.export(photo.path, record: r, to: out, settings: settings)
                check("border shot \(name) \(kind.rawValue)", url != nil)
            }
        }
    }
}
