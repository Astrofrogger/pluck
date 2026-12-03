import AppKit
import CoreImage
import CoreText
import SwiftUI

/// A border around the photo: a solid one, a keyline, a black film edge or a 35mm frame with its sprocket holes and edge
/// print. Added on export (before sizing) and drawn around the photo in the editor; the photo itself is never changed.
/// Sizes are shares of the photo's long side, so the preview and the file look the same.
struct PhotoBorder: Codable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case solid, keyline, filmEdge, frame35
        var id: String { rawValue }
        var title: String {
            switch self {
            case .solid: String(localized: "Border")
            case .keyline: String(localized: "Keyline")
            case .filmEdge: String(localized: "Film Edge")
            case .frame35: String(localized: "35mm Frame")
            }
        }
    }

    var kind = Kind.solid
    /// The border's width, as a share of the long side (a 35mm frame's comes from the film).
    var width = 0.04
    /// The border's colour (sRGB, 0…1).
    var red = 1.0, green = 1.0, blue = 1.0
    /// The keyline's width, as a share of the long side, and its colour.
    var line = 0.003
    var lineRed = 0.0, lineGreen = 0.0, lineBlue = 0.0
    /// Printed along a 35mm frame's edge, and the frame's number.
    var edgeText = "PLUCK 200"
    var frameNumber = 12

    init(kind: Kind = .solid) {
        self.kind = kind
        if kind == .filmEdge { width = 0.025 }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PhotoBorder()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        kind = value(.kind, d.kind); width = value(.width, d.width)
        red = value(.red, d.red); green = value(.green, d.green); blue = value(.blue, d.blue)
        line = value(.line, d.line); lineRed = value(.lineRed, d.lineRed); lineGreen = value(.lineGreen, d.lineGreen); lineBlue = value(.lineBlue, d.lineBlue)
        edgeText = value(.edgeText, d.edgeText); frameNumber = value(.frameNumber, d.frameNumber)
    }

    // MARK: - Shape

    /// How far the border reaches past each side of a picture this size, in its pixels (whole ones, so the photo isn't
    /// shifted by half a pixel): left and right, then top and bottom.
    static func insets(picture: CGSize, _ b: PhotoBorder) -> CGSize {
        let long = max(picture.width, picture.height), short = min(picture.width, picture.height)
        switch b.kind {
        case .solid, .keyline, .filmEdge:
            let w = (max(b.width, 0) * long).rounded()
            return CGSize(width: w, height: w)
        case .frame35:
            // The picture is the film's 24 mm across; 5.5 mm of film each side (the holes, the edge print), 2 mm at each end.
            let u = short / 24
            let across = (5.5 * u).rounded(), along = (2 * u).rounded()
            return picture.width >= picture.height ? CGSize(width: along, height: across) : CGSize(width: across, height: along)
        }
    }

    /// The bordered size of a picture this size.
    static func outerSize(picture: CGSize, _ b: PhotoBorder) -> CGSize {
        let i = insets(picture: picture, b)
        return CGSize(width: picture.width + 2 * i.width, height: picture.height + 2 * i.height)
    }

    /// Where the picture sits inside `outer` (the bordered picture placed in a view, top-left origin).
    static func inner(of outer: CGRect, picture: CGSize, _ b: PhotoBorder) -> CGRect {
        let size = outerSize(picture: picture, b)
        guard size.width > 0, size.height > 0 else { return outer }
        let i = insets(picture: picture, b)
        let sx = outer.width / size.width, sy = outer.height / size.height
        return outer.insetBy(dx: i.width * sx, dy: i.height * sy)
    }

    /// The bordered photo's frame around the photo's own `inner` (in a view).
    static func outer(of inner: CGRect, picture: CGSize, _ b: PhotoBorder) -> CGRect {
        guard picture.width > 0 else { return inner }
        let i = insets(picture: picture, b), s = inner.width / picture.width
        return inner.insetBy(dx: -i.width * s, dy: -i.height * s)
    }

    // MARK: - Drawing

    /// The picture with its border; its extent starts at 0, 0.
    static func apply(_ image: CIImage, _ b: PhotoBorder) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0, !e.isInfinite else { return image }
        let i = insets(picture: e.size, b)
        let size = CGSize(width: e.width + 2 * i.width, height: e.height + 2 * i.height)
        let window = CGRect(x: i.width, y: i.height, width: e.width, height: e.height)
        let picture = image.transformed(by: CGAffineTransform(translationX: i.width - e.minX, y: i.height - e.minY))
        let all = CGRect(origin: .zero, size: size)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func colour(_ r: Double, _ g: Double, _ bl: Double) -> CIImage {
            CIImage(color: CIColor(red: r, green: g, blue: bl, colorSpace: space) ?? .black)
        }
        switch b.kind {
        case .solid, .keyline:
            // Plain colour: no bitmap needed, however big the photo.
            var under = colour(b.red, b.green, b.blue).cropped(to: all)
            if b.kind == .keyline {
                let t = max((b.line * max(e.width, e.height)).rounded(), 1)
                under = colour(b.lineRed, b.lineGreen, b.lineBlue).cropped(to: window.insetBy(dx: -t, dy: -t)).composited(over: under)
            }
            return picture.composited(over: under).cropped(to: all)
        case .filmEdge, .frame35:
            guard let overlay = cachedOverlay(size: size, window: window, b) else { return picture }
            return CIImage(cgImage: overlay).composited(over: picture.composited(over: colour(0, 0, 0).cropped(to: all))).cropped(to: all)
        }
    }

    /// The editor draws the same border on every redraw: the last one is kept.
    nonisolated(unsafe) private static var last: (key: String, image: CGImage)?
    private static let lock = NSLock()

    private static func cachedOverlay(size: CGSize, window: CGRect, _ b: PhotoBorder) -> CGImage? {
        let key = "\(size.width)x\(size.height)|\(window)|\(b.hashValue)"
        lock.lock(); let kept = last; lock.unlock()
        if let kept, kept.key == key { return kept.image }
        guard let made = overlay(size: size, window: window, b) else { return nil }
        lock.lock(); last = (key, made); lock.unlock()
        return made
    }

    /// The border as a picture: opaque around the photo, clear where it shows (a film edge reaches in a little, unevenly).
    static func overlay(size: CGSize, window: CGRect, _ b: PhotoBorder) -> CGImage? {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let all = CGRect(origin: .zero, size: size)
        switch b.kind {
        case .solid, .keyline:
            return nil
        case .filmEdge:
            ctx.setFillColor(CGColor(srgbRed: 0.02, green: 0.02, blue: 0.02, alpha: 1))
            let path = CGMutablePath()
            path.addRect(all)
            path.addLines(between: roughEdge(window))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        case .frame35:
            drawFrame35(ctx, size: size, window: window, b)
        }
        return ctx.makeImage()
    }

    /// The window's edge, unevenly in from the straight line (as a film gate's edge prints): the same at every size.
    static func roughEdge(_ r: CGRect) -> [CGPoint] {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> CGFloat {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return CGFloat((seed >> 33) % 10_000) / 10_000
        }
        let long = max(r.width, r.height), amp = long * 0.003
        let steps = 140
        func edge(from a: CGPoint, to z: CGPoint, inward: CGVector) -> [CGPoint] {
            let n = max(Int((hypot(z.x - a.x, z.y - a.y) / long * CGFloat(steps)).rounded()), 4)
            var smooth = 0.5 as CGFloat
            return (0..<n).map { k in
                let t = CGFloat(k) / CGFloat(n)
                smooth = smooth * 0.6 + next() * 0.4
                let d = amp * (0.2 + smooth)
                return CGPoint(x: a.x + (z.x - a.x) * t + inward.dx * d, y: a.y + (z.y - a.y) * t + inward.dy * d)
            }
        }
        let bl = CGPoint(x: r.minX, y: r.minY), br = CGPoint(x: r.maxX, y: r.minY)
        let tr = CGPoint(x: r.maxX, y: r.maxY), tl = CGPoint(x: r.minX, y: r.maxY)
        return edge(from: bl, to: br, inward: CGVector(dx: 0, dy: 1)) + edge(from: br, to: tr, inward: CGVector(dx: -1, dy: 0))
            + edge(from: tr, to: tl, inward: CGVector(dx: 0, dy: -1)) + edge(from: tl, to: bl, inward: CGVector(dx: 1, dy: 0))
    }

    /// The colours of a 35mm frame: the film base, the light through its holes, the edge print.
    static let filmBase = CGColor(srgbRed: 0.035, green: 0.03, blue: 0.028, alpha: 1)
    static let holeLight = CGColor(srgbRed: 0.96, green: 0.94, blue: 0.89, alpha: 1)
    static let edgeInk = CGColor(srgbRed: 0.93, green: 0.6, blue: 0.2, alpha: 1)

    /// A strip of 35mm film around the window: drawn along the strip (x along, y across, in mm-sized units), turned upright
    /// for a portrait photo.
    private static func drawFrame35(_ ctx: CGContext, size: CGSize, window: CGRect, _ b: PhotoBorder) {
        let all = CGRect(origin: .zero, size: size)
        ctx.setFillColor(filmBase)
        let base = CGMutablePath()
        base.addRect(all)
        base.addRect(window)
        ctx.addPath(base)
        ctx.fillPath(using: .evenOdd)
        let landscape = window.width >= window.height
        let length = landscape ? size.width : size.height, across = landscape ? size.height : size.width
        let u = across / 35
        if !landscape {
            // Along the strip runs up the picture; the print reads bottom to top.
            ctx.translateBy(x: size.width, y: 0)
            ctx.rotate(by: .pi / 2)
        }
        // Sprocket holes: 1.98 mm along, 2.79 mm across, every 4.75 mm, 2 mm in from each edge.
        let pitch = 4.75 * u, holeAlong = 1.98 * u, holeAcross = 2.79 * u
        let count = max(Int((length - 2 * u) / pitch) + 1, 1)
        let start = (length - CGFloat(count - 1) * pitch) / 2
        ctx.setFillColor(holeLight)
        for k in 0..<count {
            let x = start + CGFloat(k) * pitch - holeAlong / 2
            for y in [2 * u, across - 2 * u - holeAcross] {
                ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: holeAlong, height: holeAcross),
                                   cornerWidth: 0.45 * u, cornerHeight: 0.45 * u, transform: nil))
            }
        }
        ctx.fillPath()
        // The edge print, in the 2 mm outside the holes.
        let font = CTFontCreateWithName(("HelveticaNeue-CondensedBold" as CFString), 1.05 * u, nil)
        func text(_ s: String, at x: CGFloat, band y: CGFloat) {
            let attributed = NSAttributedString(string: s, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, ctx)
        }
        ctx.setFillColor(edgeInk)
        let number = "\(b.frameNumber)"
        let low = 0.62 * u, high = across - 1.38 * u
        text(number, at: 0.06 * length, band: low)
        text(b.edgeText, at: 0.3 * length, band: low)
        text(number, at: 0.08 * length, band: high)
        text("▶\(number)A", at: 0.62 * length, band: high)
        // A short code beside the number (its bits as long and short marks).
        var x = 0.18 * length
        for bit in 0..<12 {
            let long = (b.frameNumber >> (bit % 7)) & 1 == 1
            ctx.fill(CGRect(x: x, y: high + 0.1 * u, width: (long ? 0.5 : 0.22) * u, height: 0.8 * u))
            x += 0.75 * u
        }
    }
}

/// The Border section of the Adjust panel: none or a style, then its width, colours and edge print.
struct PhotoBorderControls: View {
    let border: PhotoBorder?
    let change: (@escaping (inout PhotoBorder?) -> Void) -> Void

    var body: some View {
        row("Style") {
            Picker("Style", selection: Binding(get: { border?.kind }, set: { kind in
                change { b in
                    guard let kind else { b = nil; return }
                    // A new style starts as made; the colours stay when going between Border and Keyline.
                    var fresh = PhotoBorder(kind: kind)
                    if let old = b, [.solid, .keyline].contains(old.kind), [.solid, .keyline].contains(kind) {
                        fresh.red = old.red; fresh.green = old.green; fresh.blue = old.blue; fresh.width = old.width
                    }
                    b = fresh
                }
            })) {
                Text("None").tag(PhotoBorder.Kind?.none)
                ForEach(PhotoBorder.Kind.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .labelsHidden()
            .fixedSize()
        }
        if let border {
            switch border.kind {
            case .solid, .keyline, .filmEdge:
                AdjustSlider(title: "Width", value: border.width * 100, range: 0...15, neutral: border.kind == .filmEdge ? 2.5 : 4, format: "%.1f") { v in
                    change { $0?.width = v / 100 }
                }
                if border.kind != .filmEdge {
                    row("Colour") { colour(border.red, border.green, border.blue) { r, g, b in change { $0?.red = r; $0?.green = g; $0?.blue = b } } }
                }
                if border.kind == .keyline {
                    AdjustSlider(title: "Line", value: border.line * 100, range: 0.05...2, neutral: 0.3, format: "%.2f") { v in change { $0?.line = v / 100 } }
                    row("Line Colour") {
                        colour(border.lineRed, border.lineGreen, border.lineBlue) { r, g, b in change { $0?.lineRed = r; $0?.lineGreen = g; $0?.lineBlue = b } }
                    }
                }
            case .frame35:
                row("Edge") {
                    TextField(String("PLUCK 200"), text: Binding(get: { border.edgeText }, set: { text in change { $0?.edgeText = String(text.prefix(24)) } }))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 130)
                }
                row("Frame") {
                    Stepper(value: Binding(get: { border.frameNumber }, set: { n in change { $0?.frameNumber = n } }), in: 0...99) {
                        Text(verbatim: "\(border.frameNumber)").monospacedDigit()
                    }
                }
            }
        }
    }

    private func row<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            content()
        }
        .font(Design.Studio.body)
        .controlSize(.small)
        .padding(.horizontal, Design.Sidebar.rowPadding)
        .frame(minHeight: 26)
    }

    private func colour(_ r: Double, _ g: Double, _ b: Double, set: @escaping (Double, Double, Double) -> Void) -> some View {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        return ColorPicker("", selection: Binding(get: { CGColor(colorSpace: space, components: [r, g, b, 1]) ?? .white }, set: { picked in
            guard let c = picked.converted(to: space, intent: .defaultIntent, options: nil)?.components, c.count >= 3 else { return }
            set(Double(c[0]), Double(c[1]), Double(c[2]))
        }), supportsOpacity: false)
        .labelsHidden()
    }
}
