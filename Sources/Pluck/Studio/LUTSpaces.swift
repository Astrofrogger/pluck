import Foundation
import simd

/// The encodings a LUT is made for, as an app like DaVinci Resolve hands them over: full-range code values (0…1),
/// each with its curve to linear light and its colours (primaries, D65 white unless said). Scene-referred ones (a
/// camera's log, DaVinci Intermediate, ACEScct) keep 0.18 as mid grey; display ones are a finished picture.
enum LUTSpace: Hashable, Sendable, Identifiable, Codable {
    case davinci, acescct, rec709, sRGB
    case log(CameraLog)

    /// What a LUT can start from, and what it can end in (Rec.709 for a finished picture, DaVinci for a look only).
    static let inputs: [LUTSpace] = [.davinci, .acescct, .rec709, .sRGB] + CameraLog.allCases.map { .log($0) }
    static let outputs: [LUTSpace] = [.rec709, .davinci]

    var id: String {
        switch self {
        case .davinci: "davinci"
        case .acescct: "acescct"
        case .rec709: "rec709"
        case .sRGB: "srgb"
        case .log(let camera): "log:" + camera.rawValue
        }
    }

    init?(id: String) {
        switch id {
        case "davinci": self = .davinci
        case "acescct": self = .acescct
        case "rec709": self = .rec709
        case "srgb": self = .sRGB
        default:
            guard id.hasPrefix("log:"), let camera = CameraLog(rawValue: String(id.dropFirst(4))) else { return nil }
            self = .log(camera)
        }
    }

    init(from decoder: Decoder) throws {
        let id = try decoder.singleValueContainer().decode(String.self)
        self = LUTSpace(id: id) ?? .davinci
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(id)
    }

    var title: String {
        switch self {
        case .davinci: "DaVinci Wide Gamut · Intermediate"
        case .acescct: "ACES AP1 · ACEScct"
        case .rec709: "Rec.709 · Gamma 2.4"
        case .sRGB: "sRGB"
        case .log(let camera): camera.title
        }
    }

    /// A few letters for the LUTs page's steps ("DWG → … → 709").
    var short: String {
        switch self {
        case .davinci: "DWG"
        case .acescct: "ACEScct"
        case .rec709: "709"
        case .sRGB: "sRGB"
        case .log(let camera):
            switch camera {
            case .sLog3Cine: "S-Log3 Cine"
            case .sLog3: "S-Log3"
            case .vLog: "V-Log"
            case .canonLog2: "C-Log2"
            case .canonLog3: "C-Log3"
            case .logC3: "LogC3"
            case .logC4: "LogC4"
            case .log3G10: "Log3G10"
            case .blackmagicFilm: "BMD Film"
            case .fLog: "F-Log"
            case .fLog2: "F-Log2"
            case .nLog: "N-Log"
            }
        }
    }

    /// Light from a camera (mid grey at 0.18), not a finished picture.
    var sceneReferred: Bool {
        switch self {
        case .rec709, .sRGB: false
        default: true
        }
    }

    // MARK: - The curves

    /// A code value (0…1, full range) to linear light in the space's own colours.
    func decode(_ v: Double) -> Double {
        switch self {
        case .davinci:
            return v <= Self.diLogCut ? v / Self.diM : pow(2, v / Self.diC - Self.diB) - Self.diA
        case .acescct:
            if v <= 0.155251141552511 { return (v - 0.0729055341958355) / 10.5402377416545 }
            return v < (log2(65504) + 9.72) / 17.52 ? pow(2, v * 17.52 - 9.72) : 65504
        case .rec709:
            return v.sign == .minus ? -pow(-v, 2.4) : pow(v, 2.4)
        case .sRGB:
            return v.sign == .minus ? -LookTable.fromSRGB(-v) : LookTable.fromSRGB(v)
        case .log(let camera):
            // Canon writes its curve over video's black to white (64…940 of 1023); the others over the whole code range.
            switch camera {
            case .canonLog2, .canonLog3: return camera.linear((v * 1023 - 64) / 876)
            default: return camera.linear(v)
            }
        }
    }

    /// Linear light to a code value (what a LUT ends in; a camera's log only for the test chart).
    func encode(_ x: Double) -> Double {
        switch self {
        case .davinci:
            return x <= Self.diLinCut ? x * Self.diM : (log2(x + Self.diA) + Self.diB) * Self.diC
        case .acescct:
            return x <= 0.0078125 ? 10.5402377416545 * x + 0.0729055341958355 : (log2(x) + 9.72) / 17.52
        case .rec709:
            return x.sign == .minus ? -pow(-x, 1 / 2.4) : pow(x, 1 / 2.4)
        case .sRGB:
            return x.sign == .minus ? -LookTable.toSRGB(-x) : LookTable.toSRGB(x)
        case .log:
            // (Never a LUT's output; for the test chart: the curve rises, so halve the code range until it's found.)
            var low = 0.0, high = 1.0
            for _ in 0..<40 { let mid = (low + high) / 2; if decode(mid) < x { low = mid } else { high = mid } }
            return (low + high) / 2
        }
    }

    // DaVinci Intermediate (Blackmagic's "DaVinci Wide Gamut Intermediate" white paper).
    static let diA = 0.0075, diB = 7.0, diC = 0.07329248, diM = 10.44426855
    static let diLinCut = 0.00262409, diLogCut = 0.02740668

    /// How far above mid grey the top code value reaches, in stops (the range a LUT on this input covers).
    var stopsOverGrey: Double { log2(max(decode(1), 1e-6) / 0.18) }

    // MARK: - The colours

    /// The space's primaries and white (xy).
    var primaries: (r: SIMD2<Double>, g: SIMD2<Double>, b: SIMD2<Double>, white: SIMD2<Double>) {
        let d65 = SIMD2(0.3127, 0.3290)
        switch self {
        case .davinci: return (SIMD2(0.8000, 0.3130), SIMD2(0.1682, 0.9877), SIMD2(0.0790, -0.1155), d65)
        case .acescct: return (SIMD2(0.713, 0.293), SIMD2(0.165, 0.830), SIMD2(0.128, 0.044), SIMD2(0.32168, 0.33767))
        case .rec709, .sRGB: return (SIMD2(0.64, 0.33), SIMD2(0.30, 0.60), SIMD2(0.15, 0.06), d65)
        case .log(let camera):
            let p = camera.primaries
            return (SIMD2(p[0].0, p[0].1), SIMD2(p[1].0, p[1].1), SIMD2(p[2].0, p[2].1), d65)
        }
    }

    /// The space's linear RGB to XYZ (its own white).
    var toXYZ: simd_double3x3 { Self.rgbToXYZ(primaries) }

    /// The space's linear RGB to linear sRGB (Rec.709 primaries, D65), with a Bradford adaptation when its white isn't D65
    /// (ACES), as colour management in Resolve does.
    var toLinearSRGB: simd_double3x3 {
        let p = primaries
        let adapt = Self.bradford(from: p.white, to: SIMD2(0.3127, 0.3290))
        return LUTSpace.rec709.toXYZ.inverse * adapt * toXYZ
    }

    static func xyz(_ xy: SIMD2<Double>) -> SIMD3<Double> { SIMD3(xy.x / xy.y, 1, (1 - xy.x - xy.y) / xy.y) }

    static func rgbToXYZ(_ p: (r: SIMD2<Double>, g: SIMD2<Double>, b: SIMD2<Double>, white: SIMD2<Double>)) -> simd_double3x3 {
        let m = simd_double3x3(columns: (xyz(p.r), xyz(p.g), xyz(p.b)))
        let s = m.inverse * xyz(p.white)
        return simd_double3x3(columns: (m.columns.0 * s.x, m.columns.1 * s.y, m.columns.2 * s.z))
    }

    static func bradford(from: SIMD2<Double>, to: SIMD2<Double>) -> simd_double3x3 {
        guard from != to else { return matrix_identity_double3x3 }
        let b = simd_double3x3(rows: [SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367), SIMD3(0.0389, -0.0685, 1.0296)])
        let s = b * xyz(from), d = b * xyz(to)
        return b.inverse * simd_double3x3(diagonal: d / s) * b
    }

    // MARK: - Whole colours

    /// A code-value colour to linear sRGB light.
    func toLinear(_ code: SIMD3<Double>) -> SIMD3<Double> {
        toLinearSRGB * SIMD3(decode(code.x), decode(code.y), decode(code.z))
    }

    /// Linear sRGB light to code values (`clip`: a display's 0…1).
    func fromLinear(_ rgb: SIMD3<Double>, clip: Bool) -> SIMD3<Double> {
        var own = toLinearSRGB.inverse * rgb
        if clip { own = simd_clamp(own, .zero, .one) }
        return SIMD3(encode(own.x), encode(own.y), encode(own.z))
    }
}
