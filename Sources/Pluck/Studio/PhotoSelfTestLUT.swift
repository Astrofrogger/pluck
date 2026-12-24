import AVFoundation
import CoreImage
import Foundation
import simd

/// The LUT builder (LUTs page): the encodings against published values, a baked LUT against Pluck's own render of the
/// same colours, that nothing spatial leaks into a LUT, and the file.
extension PhotoSelfTest {
    static func lutChecks() async {
        lutCurves()
        await lutBakes()
        await lutReach()
        await lutPage()
        await lutKept()
    }

    /// Saved LUTs outlive an update or a damaged file, and a frame's timecode is right at 23.976.
    private static func lutKept() async {
        let decoder = JSONDecoder()
        let old = try? decoder.decode([LUTProject].self, from: Data(#"[{"id":"6D7C7C1E-0C5B-4C5E-9B5E-0E6E3B0C1A11","frames":[],"grade":{"name":"Old","size":33}}]"#.utf8))
        check("luts saved before a setting existed open", old?.first?.grade.name == "Old" && old?.first?.grade.size == 33 && old?.first?.grade.to == LUTGrade().to, "\(String(describing: old))")
        var grade = LUTGrade()
        grade.name = "Whole"; grade.size = 17; grade.filmOn = true; grade.adjust.contrast = 12
        let back = (try? JSONEncoder().encode(grade)).flatMap { try? decoder.decode(LUTGrade.self, from: $0) }
        check("luts are read as they were saved", back == grade)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-lut-kept-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("luts.json")
        try? Data("[{\"half\":".utf8).write(to: file)
        let none = LUTLibrary.read(file), names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        check("luts that can't be read are kept beside", none.isEmpty && names.count == 1 && names[0] != "luts.json", "\(names)")

        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return }
        let film = folder.appendingPathComponent("film.mov")
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=gray:s=64x64:r=24000/1001:d=45", "-timecode", "10:00:00:00",
                                 "-c:v", "libx264", "-pix_fmt", "yuv420p", film.path]
            try? process.run()
            process.waitUntilExit()
        }.value
        let clip = await LUTFrames.Clip(film)
        let code = clip?.timecode(at: 1050 * 1001 / 24000)
        check("luts frame timecode at 23.976", code == "10:00:43:18", "10:00:43:18; got \(code ?? "none")")
    }

    /// The LUTs page's pieces: frames kept as code values (stills and clips), the camera logs' way back for the chart,
    /// the preview's cube against the grade itself, and the export's check.
    private static func lutPage() async {
        // A frame kept (10-bit HEIF) comes back as the same code values, nothing colour-managed on the way.
        let ramp: [SIMD3<Float>] = (0..<128).map { k in SIMD3(Float(k) / 127, Float(127 - k) / 127, Float(k % 16) / 15) }
        func strip(_ colours: [SIMD3<Float>], height: Int = 8) -> CIImage {
            var px = [Float](repeating: 1, count: colours.count * height * 4)
            for y in 0..<height { for (x, c) in colours.enumerated() { let i = (y * colours.count + x) * 4; px[i] = c.x; px[i + 1] = c.y; px[i + 2] = c.z } }
            return CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: colours.count * 16,
                           size: CGSize(width: colours.count, height: height), format: .RGBAf, colorSpace: nil)
        }
        func values(_ image: CIImage) -> [SIMD3<Float>] {
            let w = Int(image.extent.width), h = Int(image.extent.height)
            var px = [Float](repeating: 0, count: w * h * 4)
            px.withUnsafeMutableBytes { LUTFrames.context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: image.extent, format: .RGBAf, colorSpace: nil) }
            let row = h / 2
            return (0..<w).map { x in let i = (row * w + x) * 4; return SIMD3(px[i], px[i + 1], px[i + 2]) }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-lut-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let file = folder.appendingPathComponent("frame.heic")
            // (In blocks of 8: the file keeps colour at half resolution, as video does; a frame's detail is its brightness.)
            try LUTFrames.store(strip(ramp.flatMap { [SIMD3<Float>](repeating: $0, count: 8) }), at: file)
            let read = CIImage(contentsOf: file, options: [.colorSpace: NSNull()]).map(values) ?? []
            let back = stride(from: 4, to: read.count, by: 8).map { read[$0] }
            let worst = zip(ramp, back).map { simd_reduce_max(simd_abs($0 - $1)) }.max() ?? 1
            check("luts frame kept as code values", back.count == ramp.count && worst < 4.0 / 1023, "worst \(worst * 1023) of 1023, \(back.count) read")
        } catch { check("luts frame kept as code values", false, "\(error)") }

        // A clip's frame: decoded to RGB by its own matrix, its code values not colour-managed.
        do {
            let movie = folder.appendingPathComponent("clip.mov")
            let colour = SIMD3<Float>(0.42, 0.31, 0.2)
            try await writeFlatClip(movie, colour: colour)
            if let clip = await LUTFrames.Clip(movie), let frame = await clip.frame(at: 0.5) {
                let got = values(frame)[0]
                let off = simd_reduce_max(simd_abs(got - colour))
                check("luts clip frame keeps code values", off < 6.0 / 1023, "wrote \(colour), read \(got)")
            } else { check("luts clip frame keeps code values", false, "couldn't read the clip back") }
        } catch { check("luts clip frame keeps code values", false, "\(error)") }

        // The camera logs go back the way they came (the chart in a log).
        var worstLog = 0.0
        for space in LUTSpace.inputs { if case .log = space { for v in [0.1, 0.3, 0.5, 0.7, 0.9] { worstLog = max(worstLog, abs(space.encode(space.decode(v)) - v)) } } }
        check("luts camera logs both ways", worstLog < 1e-6, "worst \(worstLog) of a code value")

        // A frame shot in another log, converted to the LUT's input: the same light (C-Log2 into DWG), and nothing
        // changed between the same encoding.
        let clog2 = LUTSpace.inputs.first { $0.short == "C-Log2" } ?? .acescct
        let convert = LUTPreview.conversion(from: clog2, to: .davinci)
        var worstConvert = 0.0
        for code in [SIMD3(0.2, 0.3, 0.4), SIMD3(0.45, 0.45, 0.45), SIMD3(0.6, 0.5, 0.35), SIMD3(0.8, 0.7, 0.75)] {
            let exact = LUTSpace.davinci.fromLinear(clog2.toLinear(code), clip: false)
            worstConvert = max(worstConvert, simd_reduce_max(simd_abs(convert.tetrahedral(code) - exact)))
        }
        let same = LUTPreview.conversion(from: .davinci, to: .davinci)
        let drift = same.values.indices.map { k in
            let s = same.size, code = SIMD3(Double(k % s), Double(k / s % s), Double(k / (s * s))) / Double(s - 1)
            return simd_reduce_max(simd_abs(SIMD3<Double>(same.values[k]) - code))
        }.max() ?? 1
        check("luts shot-in conversion", worstConvert < 2e-3 && drift < 1e-5,
              String(format: "C-Log2→DWG worst %.5f, DWG→DWG drift %.6f", worstConvert, drift))

        // The preview: the 33-point cube on the chart against the grade worked out on each colour.
        var grade = LUTGrade(); grade.adjust.profile = .neutral; grade.adjust.exposure = 0.3; grade.adjust.contrast = 20; grade.adjust.saturation = 15
        grade.adjust.wheels.primaries.gain.x = 0.1
        do {
            let cube = try await LUTBuilder.bake(grade.sized(LUTPreview.size), engine: .gpu)
            let codes = LUTFrames.chartCodes(grade.from).map { SIMD3<Float>($0) }
            let exact = try await LUTBuilder.run(grade, codes: codes, engine: .gpu)
            let shown = values(LUTPreview.apply(LUTPreview.data(cube), size: LUTPreview.size, to: strip(codes, height: 2)))
            let errors = zip(shown, exact).map { LUTBuilder.delta(SIMD3<Double>($0), SIMD3<Double>($1), grade.to) }
            let mean = errors.reduce(0, +) / Double(errors.count)
            check("luts preview matches the grade", mean < 1, String(format: "mean ΔE %.2f, worst %.2f", mean, errors.max() ?? -1))
            let checked = try await LUTBuilder.check(try await LUTBuilder.bake(grade, engine: .gpu), grade: grade, engine: .gpu)
            check("luts export check", checked < 0.3, String(format: "mean ΔE %.3f at 65", checked))
        } catch { check("luts preview matches the grade", false, "\(error)") }
    }

    /// A one-second ProRes 4444 clip of one colour (code values, tagged Rec.709 so nothing converts them).
    private static func writeFlatClip(_ url: URL, colour: SIMD3<Float>) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let size = 64
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes4444, AVVideoWidthKey: size, AVVideoHeightKey: size,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf, kCVPixelBufferWidthKey as String: size, kCVPixelBufferHeightKey as String: size])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<25 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buffer, [])
            let row = CVPixelBufferGetBytesPerRow(buffer) / 2
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt16.self)
            for y in 0..<size { for x in 0..<size {
                let i = y * row + x * 4
                base[i] = halfBits(Float(colour.x)); base[i + 1] = halfBits(Float(colour.y)); base[i + 2] = halfBits(Float(colour.z)); base[i + 3] = 0x3C00  // 1.0
            } }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 25))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// Which tools change a LUT on each route against what the LUTs page offers there:
    /// a tool that does nothing must not be offered, and one that works must be.
    private static func lutReach() async {
        typealias Tool = (String, LUTBuilder.Tool?, (inout LUTGrade) -> Void)
        let curve = [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.5, y: 0.62), CurvePoint(x: 1, y: 1)]
        var tools: [Tool] = [
            ("exposure", nil, { $0.adjust.exposure = 0.5 }), ("contrast", nil, { $0.adjust.contrast = 30 }),
            ("whites", nil, { $0.adjust.whites = 30 }), ("blacks", .blacks, { $0.adjust.blacks = -30 }),
            ("temperature", nil, { $0.adjust.temperature = 30 }), ("tint", nil, { $0.adjust.tint = 30 }),
            ("vibrance", nil, { $0.adjust.vibrance = 40 }), ("saturation", nil, { $0.adjust.saturation = 40 }),
            ("curve master", .curves, { $0.adjust.curves.master = curve }), ("curve red", .curves, { $0.adjust.curves.red = curve }),
            ("hue vs sat", .hueCurves, { var h = HueCurves(); h.hueSat = [CurvePoint(x: 0.08, y: 0.8), CurvePoint(x: 0.5, y: 0.5)]; $0.adjust.curves.hue = h }),
            ("warper", .warper, { var w = ColourWarp(); for k in w.turn.indices { w.turn[k] = 20 }; $0.adjust.curves.warp = w }),
            ("mixer", .mixer, { $0.adjust.mixer.saturation[0] = 60; $0.adjust.mixer.hue[4] = 40 }),
        ]
        for (name, wheel) in [("lift", \ColorWheels.Primaries.lift), ("gamma", \.gamma), ("gain", \.gain), ("offset", \.offset)] as [(String, WritableKeyPath<ColorWheels.Primaries, ColorWheels.Wheel>)] {
            tools.append(("wheel \(name)", .wheels, { $0.adjust.wheels.primaries[keyPath: wheel].x = 0.3; $0.adjust.wheels.primaries[keyPath: wheel].master = 0.2 }))
        }
        let filmTools: [Tool] = [("film exposure", .film, { $0.film.changed["exposure_ev"] = .number(1) }), ("push pull", .film, { $0.film.changed["push_pull_stops"] = .number(1) }),
                                 ("print exposure", .film, { $0.film.changed["print_exposure_ev"] = .number(0.5) }), ("print contrast", .film, { $0.film.changed["print_contrast"] = .number(1.3) }),
                                 ("filter y", .film, { $0.film.changed["filter_y"] = .number(20) }), ("filter m", .film, { $0.film.changed["filter_m"] = .number(20) }),
                                 ("pre-flash", .film, { $0.film.changed["preflash_exposure"] = .number(0.5) })]
        var base = LUTGrade(); base.adjust.profile = .neutral
        var film = base; film.filmOn = true
        var look = base; look.to = .davinci
        let codes = lutChart(base.from)
        for (route, grade, extra) in [("display", base, []), ("look", look, []), ("film", film, filmTools)] as [(String, LUTGrade, [Tool])] {
            do {
                let plain = try await LUTBuilder.run(grade, codes: codes, engine: .gpu)
                var wrong: [String] = []
                for (name, tool, change) in tools + extra {
                    var g = grade; change(&g)
                    let moved = try await LUTBuilder.run(g, codes: codes, engine: .gpu)
                    let worst = zip(plain, moved).map { lutDelta(SIMD3<Double>($0), SIMD3<Double>($1), grade.to) }.max() ?? 0
                    let offered = tool.map { LUTBuilder.offers($0, grade) } ?? true
                    if (worst > 0.3) != offered { wrong.append("\(name) \(offered ? "offered but does nothing" : "works but isn't offered") (\(String(format: "%.2f", worst)))") }
                }
                check("lut reach \(route)", wrong.isEmpty, wrong.joined(separator: "; "))
            } catch { check("lut reach \(route)", false, "\(error)") }
        }
    }

    /// Linear sRGB to OkLab (Björn Ottosson's matrices).
    private static func okLab(_ c: SIMD3<Double>) -> SIMD3<Double> {
        let l = 0.4122214708 * c.x + 0.5363325363 * c.y + 0.0514459929 * c.z
        let m = 0.2119034982 * c.x + 0.6806995451 * c.y + 0.1073969566 * c.z
        let s = 0.0883024619 * c.x + 0.2817188376 * c.y + 0.6299787005 * c.z
        let l3 = cbrt(l), m3 = cbrt(m), s3 = cbrt(s)
        return SIMD3(0.2104542553 * l3 + 0.7936177850 * m3 - 0.0040720468 * s3,
                     1.9779984951 * l3 - 2.4285922050 * m3 + 0.4505937099 * s3,
                     0.0259040371 * l3 + 0.7827717662 * m3 - 0.8086757660 * s3)
    }

    /// ΔE in OkLab × 100 between two of the output's code values (a display output: as shown; DaVinci: as scene light
    /// put through Rec.709's 2.4 so highlights count as they're seen).
    private static func lutDelta(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ to: LUTSpace) -> Double {
        func shown(_ code: SIMD3<Double>) -> SIMD3<Double> {
            guard to.sceneReferred else { return to.toLinear(code) }
            let light = simd_clamp(to.toLinear(code), .zero, SIMD3(repeating: 64))
            return light / (light + 1)   // a gentle roll-off, so differences above white still show
        }
        return simd_length(okLab(shown(a)) - okLab(shown(b))) * 100
    }

    /// Whether linear sRGB light is a colour inside Rec.2020 (all its Rec.2020 channels at or above 0).
    private static func inside2020(_ c: SIMD3<Double>) -> Bool {
        0.6274039 * c.x + 0.3292830 * c.y + 0.0433131 * c.z >= -1e-6 && 0.0690973 * c.x + 0.9195404 * c.y + 0.0113623 * c.z >= -1e-6
            && 0.0163914 * c.x + 0.0880133 * c.y + 0.8955953 * c.z >= -1e-6
    }

    private static func stats(_ e: [Double]) -> (mean: Double, p99: Double, max: Double) {
        let s = e.sorted()
        return (s.reduce(0, +) / Double(max(s.count, 1)), s[Int(Double(s.count - 1) * 0.99)], s.last ?? 0)
    }

    // MARK: - The encodings

    private static func lutCurves() {
        let di = LUTSpace.davinci, cct = LUTSpace.acescct
        check("lut davinci intermediate grey", abs(di.encode(0.18) - 0.336043) < 2e-6 && abs(di.decode(1) - 100) < 0.05,
              "0.18 → \(di.encode(0.18)) (0.336043), 1.0 → \(di.decode(1)) (100)")
        let trips = stride(from: -0.01, through: 100, by: 0.37).map { x in abs(di.decode(di.encode(x)) - x) / max(abs(x), 1e-3) }
            + stride(from: -0.01, through: 100, by: 0.37).map { x in abs(cct.decode(cct.encode(x)) - x) / max(abs(x), 1e-3) }
        check("lut encodings round trip", (trips.max() ?? 1) < 1e-9, "worst relative \(trips.max() ?? -1)")
        check("lut acescct grey", abs(cct.encode(0.18) - 0.4135884) < 1e-6, "0.18 → \(cct.encode(0.18)) (0.4135884)")
        let sLog3 = LUTSpace.log(.sLog3).decode(420 / 1023), logC3 = LUTSpace.log(.logC3).decode(0.391007)
        check("lut camera logs grey", abs(sLog3 - 0.18) < 1e-6 && abs(logC3 - 0.18) < 2e-4, "S-Log3 420 → \(sLog3), LogC3 0.391007 → \(logC3)")
        // Blackmagic's published DaVinci Wide Gamut to XYZ, row by row.
        let published: [[Double]] = [[0.70062239, 0.14877482, 0.10105872], [0.27411851, 0.87363190, -0.14775041], [-0.09896291, -0.13789533, 1.32591599]]
        let m = di.toXYZ
        let worst = (0..<3).flatMap { r in (0..<3).map { c in abs(m[c][r] - published[r][c]) } }.max() ?? 1
        check("lut davinci wide gamut matrix", worst < 2e-5, "largest difference \(worst)")
        let whites = [di, cct, .rec709, .log(.sLog3Cine), .log(.logC4)].map { simd_length($0.toLinearSRGB * SIMD3(1, 1, 1) - SIMD3(1, 1, 1)) }
        check("lut whites stay white", (whites.max() ?? 1) < 1e-6, "white off by \(whites)")
        check("lut davinci range", abs(di.stopsOverGrey - 9.118) < 0.01, "\(di.stopsOverGrey) stops over grey")
    }

    // MARK: - Baked against rendered

    /// A test chart in the input's encoding: the 24 patches of a colour checker (sRGB) at four exposures, a grey ramp
    /// over the whole range, and colours past sRGB (DaVinci's own primaries, half and fully saturated).
    private static func lutChart(_ from: LUTSpace) -> [SIMD3<Float>] {
        let patches: [UInt32] = [0x735244, 0xc29682, 0x627a9d, 0x576c43, 0x8580b1, 0x67bdaa, 0xd67e2c, 0x505ba6, 0xc15a63, 0x5e3c6c, 0x9dbc40, 0xe0a32e,
                                 0x383d96, 0x469449, 0xaf363c, 0xe7c71f, 0xbb5695, 0x0885a1, 0xf3f3f2, 0xc8c8c8, 0xa0a0a0, 0x7a7a79, 0x555555, 0x343434]
        var codes: [SIMD3<Float>] = []
        for stops in [-2.0, 0, 1.5, 3] {
            for hex in patches {
                let srgb = SIMD3(Double(hex >> 16 & 255), Double(hex >> 8 & 255), Double(hex & 255)) / 255
                let light = srgb.map(LookTable.fromSRGB) * pow(2, stops) * (from.sceneReferred ? 1 : 0.8)
                codes.append(SIMD3<Float>(simd_clamp(from.fromLinearOrClip(light), .zero, .one)))
            }
        }
        for k in 0...64 { codes.append(SIMD3<Float>(repeating: Float(k) / 64)) }
        let own = from.toLinearSRGB
        for e in [0.5, 1.0] {
            for axis in 0..<3 {
                var c = SIMD3<Double>(repeating: 0.18 * (1 - e)); c[axis] = 0.18 + 0.4 * e
                codes.append(SIMD3<Float>(simd_clamp(from.fromLinearOrClip(own * c), .zero, .one)))
            }
        }
        return codes
    }

    private static func lutBakes() async {
        // A grade with something of everything, spatial tools too (they must stay out).
        var busy = LUTGrade()
        busy.adjust.profile = .neutral
        busy.adjust.exposure = 0.4; busy.adjust.contrast = 15; busy.adjust.temperature = 12; busy.adjust.vibrance = 20
        busy.adjust.shadows = 60; busy.adjust.highlights = -50; busy.adjust.clarity = 40; busy.adjust.texture = 30
        busy.adjust.vignette = -40; busy.adjust.grain = 30; busy.adjust.sharpen = 40; busy.adjust.glow = 30
        var film = busy
        film.filmOn = true
        film.adjust.exposure = 0
        var look = busy
        look.to = .davinci

        // Nothing spatial: a colour gives the same answer in a dark or a bright surround.
        let random: [SIMD3<Float>] = (0..<2000).map { k in
            let h = UInt32(truncatingIfNeeded: k &* 2_654_435_761)
            return SIMD3(Float(h & 1023), Float(h >> 10 & 1023), Float(h >> 20 & 1023)) / 1023
        }
        let probes = Array(random.prefix(24))
        // 1500 surround pixels a side is far wider than any local-tone or blur radius at this size.
        func surrounded(_ code: Float) -> [SIMD3<Float>] {
            let side = [SIMD3<Float>](repeating: SIMD3(repeating: code), count: 1500)
            return side + probes + side
        }
        let dark = surrounded(0.12), bright = surrounded(0.8)
        func probeDifference(_ one: [SIMD3<Float>], _ two: [SIMD3<Float>]) -> Double {
            probes.indices.map { simd_length(SIMD3<Double>(one[1500 + $0]) - SIMD3<Double>(two[1500 + $0])) }.max() ?? 1
        }
        for (name, grade) in [("display", busy), ("film gpu", film), ("look", look)] {
            do {
                let worst = probeDifference(try await LUTBuilder.run(grade, codes: dark, engine: .gpu),
                                            try await LUTBuilder.run(grade, codes: bright, engine: .gpu))
                check("lut \(name) nothing spatial", worst < 2e-3, "the surround changed colours by up to \(worst)")
            } catch { check("lut \(name) nothing spatial", false, "\(error)") }
        }

        // (And this check sees a spatial tool: Shadows on the same strips, run without LUTBuilder's filter.)
        do {
            var shadows = PhotoAdjustments(); shadows.profile = .neutral; shadows.shadows = 60
            func strip(_ codes: [SIMD3<Float>]) -> [SIMD3<Float>] {
                var px = [Float](repeating: 1, count: codes.count * 4)
                for (k, c) in codes.enumerated() { let l = LUTSpace.davinci.toLinear(SIMD3<Double>(c)); px[k * 4] = Float(l.x); px[k * 4 + 1] = Float(l.y); px[k * 4 + 2] = Float(l.z) }
                let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
                let image = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: codes.count * 16,
                                    size: CGSize(width: codes.count, height: 1), format: .RGBAf, colorSpace: space)
                var out = [Float](repeating: 0, count: codes.count * 4)
                out.withUnsafeMutableBytes { PhotoEngine.context.render(PhotoRender.adjusted(image, shadows, isRaw: true, kelvin: 5500, crop: false),
                                                                       toBitmap: $0.baseAddress!, rowBytes: codes.count * 16,
                                                                       bounds: CGRect(x: 0, y: 0, width: codes.count, height: 1), format: .RGBAf, colorSpace: space) }
                return codes.indices.map { SIMD3(out[$0 * 4], out[$0 * 4 + 1], out[$0 * 4 + 2]) }
            }
            let worst = probeDifference(strip(dark), strip(bright))
            check("lut surround check sees spatial tools", worst > 1e-2, "Shadows +60 moved colours by up to \(worst) between surrounds")
        }

        // Baked and looked up (tetrahedral and trilinear, as Resolve offers) against the render, on the chart and random colours.
        let helper = FilmEngine.helper != nil && FilmEngine.shared.state == .ready
        var cases: [(String, LUTGrade, LUTBuilder.Engine)] = [("display", busy, .gpu), ("look", look, .gpu), ("film gpu", film, .gpu)]
        if helper { cases.append(("film spektra", film, .spektra)) } else { skip("lut film spektra matches", "needs the film helper and its pack") }
        for (name, grade, engine) in cases {
            let chart = lutChart(grade.from)
            do {
                let direct = try await LUTBuilder.run(grade, codes: chart + random, engine: engine)
                for size in [33, 65] {
                    var sized = grade; sized.size = size
                    let cube = try await LUTBuilder.bake(sized, engine: engine)
                    for (way, lookup) in [("tetrahedral", cube.tetrahedral), ("trilinear", cube.trilinear)] as [(String, (SIMD3<Double>) -> SIMD3<Double>)] {
                        let errors = zip(chart + random, direct).map { lutDelta(lookup(SIMD3<Double>($0)), SIMD3<Double>($1), grade.to) }
                        let onChart = stats(Array(errors.prefix(chart.count))), all = stats(errors)
                        // Colours a camera records (inside Rec.2020); past it, DaVinci's gamut reaches beyond any real colour.
                        let real = stats(zip(random, errors.suffix(random.count)).filter { inside2020(grade.from.toLinear(SIMD3<Double>($0.0))) }.map(\.1))
                        note(String(format: "lut %@ %d %@: chart mean %.3f p99 %.3f max %.3f; in Rec.2020 mean %.3f p99 %.3f max %.3f; any mean %.3f p99 %.3f max %.3f",
                                    name, size, way, onChart.mean, onChart.p99, onChart.max, real.mean, real.p99, real.max, all.mean, all.p99, all.max))
                        if size == 65 && way == "tetrahedral" {
                            check("lut \(name) matches the render", onChart.mean < 0.5 && onChart.max < 2 && real.p99 < 2,
                                  String(format: "ΔE_ok×100 chart mean %.3f (0.5) max %.3f (2), colours in Rec.2020 p99 %.3f (2)", onChart.mean, onChart.max, real.p99))
                        }
                    }
                }
            } catch { check("lut \(name) matches the render", false, "\(error)") }
        }

        // The film engines agree (the tables are a copy of spektrafilm).
        if helper {
            do {
                let chart = lutChart(film.from)
                let exact = try await LUTBuilder.run(film, codes: chart, engine: .spektra), tables = try await LUTBuilder.run(film, codes: chart, engine: .gpu)
                let e = stats(zip(exact, tables).map { lutDelta(SIMD3<Double>($0), SIMD3<Double>($1), film.to) })
                check("lut film tables match spektrafilm", e.mean < 0.5 && e.max < 2, String(format: "ΔE_ok×100 mean %.3f max %.3f", e.mean, e.max))
            } catch { check("lut film tables match spektrafilm", false, "\(error)") }
        }

        // A look: +1 stop doubles mid grey; no grade keeps grey grey.
        do {
            var plain = LUTGrade(); plain.to = .davinci; plain.adjust.profile = .neutral
            var brighter = plain; brighter.adjust.exposure = 1
            let grey = SIMD3<Float>(repeating: Float(LUTSpace.davinci.encode(0.18)))
            let kept = try await LUTBuilder.run(plain, codes: [grey], engine: .gpu)[0], up = try await LUTBuilder.run(brighter, codes: [grey], engine: .gpu)[0]
            let keptLight = LUTSpace.davinci.decode(Double(kept.y)), upLight = LUTSpace.davinci.decode(Double(up.y))
            check("lut look keeps grey", abs(keptLight / 0.18 - 1) < 0.03 && abs(kept.x - kept.z) < 0.003, "0.18 → \(keptLight), \(kept)")
            check("lut look exposure", abs(upLight / keptLight - 2) < 0.06, "+1 stop: \(keptLight) → \(upLight)")
        } catch { check("lut look keeps grey", false, "\(error)") }

        // Film needs a picture to end in.
        do { _ = try await LUTBuilder.run({ var g = film; g.to = .davinci; return g }(), codes: [SIMD3(0.3, 0.3, 0.3)]); check("lut film refuses a look output", false, "it ran") }
        catch { check("lut film refuses a look output", (error as? LUTBuilder.Failure) == .filmNeedsPicture, "\(error)") }

        // The file: Resolve's format, read back the same, with the film's credit and licence (and none without film).
        do {
            var small = film; small.size = 17; small.name = "Test \"look\""
            let cube = try await LUTBuilder.bake(small, engine: .gpu)
            let text = LUTBuilder.cubeText(cube, grade: small)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-lut-test-\(UUID().uuidString).cube")
            defer { try? FileManager.default.removeItem(at: url) }
            try text.write(to: url, atomically: true, encoding: .utf8)
            let read = LUTFile.read(url.path)
            let same = read.map { r in (0..<cube.values.count).allSatisfy { i in
                abs(r.values[i * 3] - Double(cube.values[i].x)) < 1e-6 && abs(r.values[i * 3 + 2] - Double(cube.values[i].z)) < 1e-6 } } ?? false
            let plainText = LUTBuilder.cubeText(cube, grade: busy)
            check("lut file", same && read?.size == 17 && text.hasPrefix("TITLE \"Test 'look'\"\n") && text.contains("Andrea Volpato")
                  && text.contains("https://github.com/andreavolpato/spektrafilm") && text.contains("CC BY-SA 4.0")
                  && !plainText.contains("spektrafilm") && !plainText.contains("CC BY-SA"),
                  "read back \(same), size \(read?.size ?? 0), header:\n" + text.split(separator: "\n").prefix(8).joined(separator: "\n"))
        } catch { check("lut file", false, "\(error)") }
    }
}

private extension LUTSpace {
    /// Light to code values; for a display input, as a finished picture (clipped).
    func fromLinearOrClip(_ light: SIMD3<Double>) -> SIMD3<Double> {
        switch self {
        case .log: return SIMD3(repeating: 0.4)   // (not used as a chart's input here)
        default: return fromLinear(light, clip: !sceneReferred)
        }
    }
}

private extension SIMD3 where Scalar == Double {
    func map(_ f: (Double) -> Double) -> SIMD3<Double> { SIMD3(f(x), f(y), f(z)) }
}
