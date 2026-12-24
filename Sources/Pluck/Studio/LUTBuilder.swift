import CoreImage
import Foundation
import simd

/// A grade made to become a LUT (the LUTs page's): the Photo page's adjustments and film, from one encoding to another.
struct LUTGrade: Codable, Hashable {
    var name = "Look"
    var from: LUTSpace = .davinci
    var to: LUTSpace = .rec709
    var size = 65
    var adjust = PhotoAdjustments()
    var filmOn = false
    var film = FilmSettings()

    /// A look only (DaVinci in and out): scene light to scene light, so no film and no display tone.
    var lookOnly: Bool { to.sceneReferred }
}

extension LUTGrade {
    // Saved before a setting existed, or with one that can't be read: it keeps its default (LUTs never vanish after an update).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        name = value(.name, name); from = value(.from, from); to = value(.to, to); size = value(.size, size)
        adjust = value(.adjust, adjust); filmOn = value(.filmOn, filmOn); film = value(.film, film)
    }
}

/// A 3D table: `size`³ colours, red fastest (the .cube order), in the output's code values.
struct LUTCube {
    let size: Int
    var values: [SIMD3<Float>]

    func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> { SIMD3<Double>(values[(b * size + g) * size + r]) }

    private func cell(_ c: SIMD3<Double>) -> (SIMD3<Int>, SIMD3<Double>) {
        let s = simd_clamp(c, .zero, .one) * Double(size - 1)
        let i = SIMD3<Int>(min(Int(s.x), size - 2), min(Int(s.y), size - 2), min(Int(s.z), size - 2))
        return (i, s - SIMD3<Double>(i))
    }

    /// Between the nodes as most apps do by default (Resolve's "Trilinear").
    func trilinear(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let (i, f) = cell(c)
        func p(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> { at(i.x + r, i.y + g, i.z + b) }
        let x00 = p(0, 0, 0) + (p(1, 0, 0) - p(0, 0, 0)) * f.x, x10 = p(0, 1, 0) + (p(1, 1, 0) - p(0, 1, 0)) * f.x
        let x01 = p(0, 0, 1) + (p(1, 0, 1) - p(0, 0, 1)) * f.x, x11 = p(0, 1, 1) + (p(1, 1, 1) - p(0, 1, 1)) * f.x
        let y0 = x00 + (x10 - x00) * f.y, y1 = x01 + (x11 - x01) * f.y
        return y0 + (y1 - y0) * f.z
    }

    /// Between the nodes by tetrahedra (Resolve's "Tetrahedral").
    func tetrahedral(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let (i, f) = cell(c)
        func p(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> { at(i.x + r, i.y + g, i.z + b) }
        let (c1, c2, f1, f2, f3): (SIMD3<Double>, SIMD3<Double>, Double, Double, Double) =
            f.y >= f.x
            ? (f.z >= f.y ? (p(0, 0, 1), p(0, 1, 1), f.z, f.y, f.x) : f.z >= f.x ? (p(0, 1, 0), p(0, 1, 1), f.y, f.z, f.x) : (p(0, 1, 0), p(1, 1, 0), f.y, f.x, f.z))
            : (f.z >= f.x ? (p(0, 0, 1), p(1, 0, 1), f.z, f.x, f.y) : f.z >= f.y ? (p(1, 0, 0), p(1, 0, 1), f.x, f.z, f.y) : (p(1, 0, 0), p(1, 1, 0), f.x, f.y, f.z))
        return (1 - f1) * p(0, 0, 0) + (f1 - f2) * c1 + (f2 - f3) * c2 + f3 * p(1, 1, 1)
    }
}

/// Bakes a grade into a LUT: each node's colour run through the same develop as a photo (only what works on one colour
/// at a time) and the film (spektrafilm itself, through pluck-spektra, with every stage that looks at neighbours off).
@MainActor
enum LUTBuilder {
    enum Engine { case spektra, gpu }

    enum Failure: LocalizedError {
        case filmNeedsPicture, engine, unreadable
        var errorDescription: String? {
            switch self {
            case .filmNeedsPicture: String(localized: "Film makes a finished picture: choose Rec.709 as the output.")
            case .engine: String(localized: "The film engine isn't available.")
            case .unreadable: String(localized: "The LUT couldn't be worked out.")
            }
        }
    }

    /// The adjustments without the tools that look at neighbouring pixels or at a pixel's place (they can't be in a LUT).
    static func pointwise(_ adjust: PhotoAdjustments) -> PhotoAdjustments {
        var a = adjust.rendered
        a.highlights = 0; a.shadows = 0; a.clarity = 0; a.texture = 0; a.dehaze = 0
        a.sharpen = 0; a.sharpenMask = 0; a.noise = 0; a.colorNoise = 0; a.moire = 0
        a.vignette = 0; a.grain = 0; a.glow = 0
        a.straighten = 0; a.crop = .original; a.cropRect = nil; a.perspective = nil; a.lens = nil
        a.masks = []; a.spots = nil; a.depth = nil; a.liquify = nil; a.skin = nil; a.fillEdges = nil
        return a
    }

    /// The LUTs page's tools that aren't always there: each is offered only where it changes the LUT (measured by the
    /// `lut reach` self-test). The rest (exposure, contrast, whites, white balance, saturation, vibrance) always are.
    enum Tool: CaseIterable {
        case wheels, mixer, curves, hueCurves, warper, film, blacks
    }

    static func offers(_ tool: Tool, _ grade: LUTGrade) -> Bool {
        switch tool {
        case .wheels, .mixer: true
        // (A look stays scene light: the tone curves and colour tools work on the finished picture.)
        case .curves, .film: !grade.lookOnly
        // (The colour tools and Blacks work on the finished picture too, which film makes itself.)
        case .hueCurves, .warper: !grade.lookOnly && !grade.filmOn
        case .blacks: !grade.filmOn
        }
    }

    /// The film's settings with its spatial stages off: halation and scatter, the diffusion filters, the couplers'
    /// spread, grain, the scanner's blur and sharpening, the print's glare. What's left works on one colour at a time.
    static let filmSpatialOff: [String: SettingValue] = [
        "halation_on": .flag(false), "diffusion_on": .flag(false), "print_diffusion_on": .flag(false), "grain_on": .flag(false),
        "couplers_diffusion_um": .number(0), "couplers_tail_weight": .number(0), "glare_percent": .number(0),
        "scan_blur": .number(0), "scan_usm_sigma": .number(0), "grain_usm_sigma": .number(0),
    ]

    static func filmSettings(_ grade: LUTGrade) -> FilmSettings {
        var film = FilmHalation.rendered(grade.film, process: grade.adjust.process)
        for (key, value) in filmSpatialOff { film.changed[key] = value }
        return film
    }

    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private static func floats(_ image: CIImage, width: Int, height: Int) -> [Float] {
        var px = [Float](repeating: 0, count: width * height * 4)
        px.withUnsafeMutableBytes {
            PhotoEngine.context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 16,
                                       bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: linear)
        }
        return px
    }

    private static func image(_ px: [Float], width: Int, height: Int) -> CIImage {
        CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: width * 16,
                size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }

    /// The grade on colours given as the input's code values: the output's code values, each worked out on its own.
    static func run(_ grade: LUTGrade, codes: [SIMD3<Float>], engine: Engine = .spektra) async throws -> [SIMD3<Float>] {
        guard !(grade.lookOnly && grade.filmOn) else { throw Failure.filmNeedsPicture }
        guard !codes.isEmpty else { return [] }
        let width = min(codes.count, 4096), height = (codes.count + width - 1) / width
        var px = [Float](repeating: 1, count: width * height * 4)
        for k in 0..<(width * height) {
            let light = grade.from.toLinear(SIMD3<Double>(codes[min(k, codes.count - 1)]))
            px[k * 4] = Float(light.x); px[k * 4 + 1] = Float(light.y); px[k * 4 + 2] = Float(light.z)
        }
        let a = pointwise(grade.adjust)
        var picture = PhotoRender.adjusted(image(px, width: width, height: height), a, isRaw: grade.from.sceneReferred, kelvin: 5500,
                                           scene: grade.filmOn || grade.lookOnly, crop: false)
        if grade.filmOn {
            let film = filmSettings(grade)
            let scene = floats(picture, width: width, height: height)
            var gpu: FilmStock?
            if engine == .gpu { gpu = await FilmRoute.stockWaiting(grade.film) }
            if let stock = gpu {
                picture = PhotoRender.filmed(image(scene, width: width, height: height), stock: stock, film: film,
                                             geometry: FilmGeometry(fullLongEdge: max(width, height)), curves: a.curves)
            } else {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-film", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let input = folder.appendingPathComponent("\(UUID().uuidString)-lut-in.raw"), output = folder.appendingPathComponent("\(UUID().uuidString)-lut-out.raw")
                defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: output) }
                try scene.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: input)
                try await FilmEngine.shared.render(input, to: output, width: width, height: height, film: film, fullLongEdge: max(width, height))
                let developed = try Data(contentsOf: output)
                guard developed.count == width * height * 16 else { throw Failure.engine }
                let made = developed.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                picture = PhotoRender.curved(image(made, width: width, height: height).applyingFilter("CIColorClamp"), a.curves)
            }
        } else if !grade.lookOnly {
            picture = PhotoRender.output(picture, a, p3: false)
        }
        let out = floats(picture, width: width, height: height)
        return codes.indices.map { k in
            let light = SIMD3<Double>(Double(out[k * 4]), Double(out[k * 4 + 1]), Double(out[k * 4 + 2]))
            let code = grade.to.fromLinear(light, clip: !grade.lookOnly)
            return SIMD3<Float>(simd_clamp(code, .zero, .one))
        }
    }

    /// The grid of a cube's nodes, red fastest.
    static func nodes(_ size: Int) -> [SIMD3<Float>] {
        let n = Float(size - 1)
        var codes: [SIMD3<Float>] = []
        codes.reserveCapacity(size * size * size)
        for b in 0..<size { for g in 0..<size { for r in 0..<size { codes.append(SIMD3(Float(r), Float(g), Float(b)) / n) } } }
        return codes
    }

    static func bake(_ grade: LUTGrade, engine: Engine = .spektra) async throws -> LUTCube {
        let size = min(max(grade.size, 2), 129)
        let values = try await run(grade, codes: nodes(size), engine: engine)
        guard values.count == size * size * size, values.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { throw Failure.unreadable }
        return LUTCube(size: size, values: values)
    }

    // MARK: - The check

    /// How far the LUT, looked up as Resolve does (tetrahedral), is from the grade worked out on each colour of the test
    /// chart: the mean ΔE in OkLab × 100 (under 1 can't be seen).
    static func check(_ cube: LUTCube, grade: LUTGrade, engine: Engine) async throws -> Double {
        let codes = LUTFrames.chartCodes(grade.from).map { SIMD3<Float>($0) }
        let exact = try await run(grade, codes: codes, engine: engine)
        let errors = zip(codes, exact).map { delta(cube.tetrahedral(SIMD3<Double>($0)), SIMD3<Double>($1), grade.to) }
        return errors.reduce(0, +) / Double(max(errors.count, 1))
    }

    /// ΔE in OkLab × 100 between two of the output's code values (a look's scene light gently rolled off above white,
    /// so differences up there still count).
    static func delta(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ to: LUTSpace) -> Double {
        func shown(_ code: SIMD3<Double>) -> SIMD3<Double> {
            guard to.sceneReferred else { return to.toLinear(code) }
            let light = simd_clamp(to.toLinear(code), .zero, SIMD3(repeating: 64))
            return light / (light + 1)
        }
        func lab(_ c: SIMD3<Double>) -> SIMD3<Double> {
            let l = cbrt(0.4122214708 * c.x + 0.5363325363 * c.y + 0.0514459929 * c.z)
            let m = cbrt(0.2119034982 * c.x + 0.6806995451 * c.y + 0.1073969566 * c.z)
            let s = cbrt(0.0883024619 * c.x + 0.2817188376 * c.y + 0.6299787005 * c.z)
            return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                         1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                         0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
        }
        return simd_length(lab(shown(a)) - lab(shown(b))) * 100
    }

    // MARK: - The file

    /// A stock's id as a name ("kodak_portra_400" → "Kodak Portra 400").
    static func stockName(_ id: String) -> String {
        id.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// The .cube text (Adobe's format, as Resolve reads it), with what it was made from and, for film, its credit and licence.
    static func cubeText(_ cube: LUTCube, grade: LUTGrade) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let title = grade.name.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
        var lines = ["TITLE \"\(title)\"",
                     "# Made with Pluck Studio \(version): \(grade.from.title) in, \(grade.to.title) out.".replacingOccurrences(of: "  ", with: " ")]
        if grade.from.sceneReferred {
            lines.append(String(format: "# Input covers up to %+.1f stops over mid grey (0.18).", grade.from.stopsOverGrey))
        }
        if grade.filmOn {
            lines += ["# Film: \(stockName(grade.film.film))" + (grade.film.paper.isEmpty || grade.film.number("scan_film") == 1 ? ", scanned." : ", printed on \(stockName(grade.film.paper))."),
                      "# Film simulation by spektrafilm (Andrea Volpato, https://github.com/andreavolpato/spektrafilm), in darktable's port.",
                      "# Film data CC BY-SA 4.0: this LUT is shared under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).",
                      "# Not in this LUT: grain, halation, diffusion (they work across the picture, not on one colour)."]
        }
        lines += ["LUT_3D_SIZE \(cube.size)", "DOMAIN_MIN 0.0 0.0 0.0", "DOMAIN_MAX 1.0 1.0 1.0"]
        var text = lines.joined(separator: "\n") + "\n"
        text.reserveCapacity(text.count + cube.values.count * 27)
        for v in cube.values { text += String(format: "%.6f %.6f %.6f\n", v.x, v.y, v.z) }
        return text
    }

    /// Bakes and writes the LUT (atomically).
    static func export(_ grade: LUTGrade, to url: URL, engine: Engine = .spektra) async throws {
        let cube = try await bake(grade, engine: engine)
        try cubeText(cube, grade: grade).write(to: url, atomically: true, encoding: .utf8)
    }
}
