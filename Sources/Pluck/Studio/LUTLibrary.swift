import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd

/// A frame to judge a LUT on: a still or a moment of a clip, kept as its code values in the LUT's input encoding.
struct LUTFrame: Codable, Hashable, Identifiable {
    var id = UUID()
    /// The clip's or picture's name ("A003_C012").
    var name: String
    /// The clip's timecode at that moment, when it has one.
    var timecode: String?
    /// The log it was shot in, when not the LUT's input (a C-Log2 clip for a DWG LUT): converted to the input to be seen.
    var shotIn: LUTSpace?
}

/// One LUT on the LUTs page: its grade and the frames it's judged on.
struct LUTProject: Codable, Hashable, Identifiable {
    var id = UUID()
    var grade: LUTGrade
    var frames: [LUTFrame] = []
}

/// The LUTs page's LUTs (App Support/Pluck/LUTs/luts.json) and their frames (frames/<id>.heic, 10-bit code values).
@MainActor
@Observable
final class LUTLibrary {
    static let shared = LUTLibrary()

    private(set) var projects: [LUTProject] = []
    var currentID: LUTProject.ID?

    nonisolated static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Pluck/LUTs", isDirectory: true)
    }
    nonisolated private static var file: URL { folder.appendingPathComponent("luts.json") }
    nonisolated static func frameURL(_ id: LUTFrame.ID) -> URL { folder.appendingPathComponent("frames/\(id.uuidString).heic") }

    init() {
        projects = Self.read(Self.file)
        if projects.isEmpty { projects = [Self.fresh(named: String(localized: "Look"))] }
        currentID = projects.first?.id
    }

    /// The LUTs in a file; one that can't be read is kept beside it, so the next save doesn't write over it.
    nonisolated static func read(_ file: URL) -> [LUTProject] {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([LUTProject].self, from: data) { return saved }
        PhotoSaving.setAside(file, move: true)
        return []
    }

    var current: LUTProject {
        get { projects.first { $0.id == currentID } ?? projects[0] }
        set {
            guard let index = projects.firstIndex(where: { $0.id == newValue.id }) else { return }
            projects[index] = newValue
            save()
        }
    }

    /// A new LUT: DaVinci Wide Gamut in, Rec.709 out, on the neutral profile (nothing added the grade didn't ask for).
    static func fresh(named name: String) -> LUTProject {
        var grade = LUTGrade()
        grade.name = name
        grade.adjust.profile = .neutral
        return LUTProject(grade: grade)
    }

    func add() {
        var project = Self.fresh(named: String(localized: "Look"))
        project.grade.from = current.grade.from
        project.frames = current.frames
        projects.append(project)
        currentID = project.id
        save()
    }

    func duplicate() {
        var copy = current
        copy.id = UUID()
        copy.grade.name += " " + String(localized: "Copy")
        projects.append(copy)
        currentID = copy.id
        save()
    }

    func delete() {
        guard projects.count > 1 else { return }
        let gone = current
        projects.removeAll { $0.id == gone.id }
        currentID = projects.first?.id
        removeUnused(gone.frames)
        save()
    }

    func removeFrame(_ frame: LUTFrame) {
        var project = current
        project.frames.removeAll { $0.id == frame.id }
        current = project
        removeUnused([frame])
    }

    /// Frame files no LUT uses any more.
    private func removeUnused(_ frames: [LUTFrame]) {
        let used = Set(projects.flatMap(\.frames).map(\.id))
        for frame in frames where !used.contains(frame.id) { try? FileManager.default.removeItem(at: Self.frameURL(frame.id)) }
    }

    private var saving: Task<Void, Never>?

    /// Written a moment after the last change (a drag changes the grade many times a second).
    func save() {
        saving?.cancel()
        let projects = projects
        saving = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            Self.write(projects)
            Self.waiting = nil
        }
        Self.waiting = projects
    }

    /// A change not written yet.
    private static var waiting: [LUTProject]?

    /// Written now, when a change still waits (Pluck quits).
    static func saveNow() {
        guard let projects = waiting else { return }
        waiting = nil
        write(projects)
    }

    nonisolated private static func write(_ projects: [LUTProject]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(projects) { try? data.write(to: file, options: .atomic) }
    }

    // MARK: - Frames

    /// Keeps a picture (code values, no colour management) as a frame of the current LUT.
    func addFrame(_ codes: CIImage, name: String, timecode: String? = nil, shotIn: LUTSpace? = nil) throws {
        let frame = LUTFrame(name: name, timecode: timecode, shotIn: shotIn == current.grade.from ? nil : shotIn)
        try LUTFrames.store(codes, at: Self.frameURL(frame.id))
        var project = current
        project.frames.append(frame)
        current = project
    }

    func setShotIn(_ id: LUTFrame.ID, _ space: LUTSpace) {
        var project = current
        guard let index = project.frames.firstIndex(where: { $0.id == id }) else { return }
        project.frames[index].shotIn = space == project.grade.from ? nil : space
        current = project
    }

    /// Stills (TIFF, PNG, EXR, …) as they are: their code values are the input encoding's.
    /// The ones that couldn't be read.
    func addStills(_ urls: [URL]) -> [URL] {
        urls.filter { url in
            guard let codes = LUTFrames.still(url) else { return true }
            return (try? addFrame(codes, name: url.deletingPathExtension().lastPathComponent)) == nil
        }
    }
}

/// Reading frames as code values and keeping them small.
enum LUTFrames {
    /// No colour management anywhere: what's read, kept and drawn are the files' own code values.
    static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .workingFormat: CIFormat.RGBAh,
                                             .cacheIntermediates: false])
    /// Frames are kept at most this wide (plenty to judge a look; small on disk).
    static let width: CGFloat = 1920

    static let videoTypes: Set<String> = ["mov", "mp4", "m4v", "mxf"]

    static func still(_ url: URL) -> CIImage? {
        guard let image = CIImage(contentsOf: url, options: [.colorSpace: NSNull(), .applyOrientationProperty: true]) else { return nil }
        return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    static func store(_ codes: CIImage, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scale = min(1, width / max(codes.extent.width, 1))
        var image = codes.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1])
            .cropped(to: CGRect(x: 0, y: 0, width: (codes.extent.width * scale).rounded(), height: (codes.extent.height * scale).rounded()))
        image = image.applyingFilter("CIColorClamp")
        // (The colour space is only the file's label: with no working space nothing is converted.)
        try context.writeHEIF10Representation(of: image, to: url, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:])
    }

    static func load(_ id: LUTFrame.ID) -> CIImage? {
        CIImage(contentsOf: LUTLibrary.frameURL(id), options: [.colorSpace: NSNull()])
    }

    /// A clip's length, rate and timecode at its first frame.
    struct Clip {
        let url: URL
        let duration: Double
        let fps: Double
        let start: (frame: Int, rate: Int, dropFrame: Bool)?

        init?(_ url: URL) async {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let duration = try? await asset.load(.duration).seconds, duration > 0 else { return nil }
            self.url = url
            self.duration = duration
            fps = Double((try? await track.load(.nominalFrameRate)) ?? 25)
            start = MovieSource.startFrame(asset)
        }

        func timecode(at seconds: Double) -> String? {
            guard let start else { return nil }
            return RawPlayer.timecode(start.frame + Int((seconds * fps + 0.001).rounded(.down)), rate: start.rate, dropFrame: start.dropFrame)
        }

        /// The frame at a moment as code values: decoded to RGB as the file says (its matrix), its curve left alone.
        func frame(at seconds: Double) async -> CIImage? {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return nil }
            reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, seconds), preferredTimescale: 600), duration: CMTime(seconds: 2, preferredTimescale: 600))
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }
            guard let sample = output.copyNextSampleBuffer(), let buffer = sample.imageBuffer else { return nil }
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()]).transformed(by: transform)
            return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
    }

    /// A small picture of a clip for the frame chooser (as stored: through no colour management).
    static func thumbnail(_ codes: CIImage, width: CGFloat) -> CGImage? {
        let scale = min(1, width / max(codes.extent.width, 1))
        let small = codes.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1])
        return context.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// The test chart in the input's code values: the 24 patches of a colour checker, each at four exposures (-2, 0, +2
    /// and +4 stops), so a LUT's look on known colours and its highlights can be seen.
    static func chart(_ from: LUTSpace) -> CIImage {
        let codes = chartCodes(from)
        // (The four exposures as four charts, two by two: -2 and 0 stops above, +2 and +4 below.)
        let cell = 40, columns = 12, rows = 8
        let w = columns * cell, h = rows * cell
        var px = [Float](repeating: 0, count: w * h * 4)
        for (k, code) in codes.enumerated() {
            let patch = k / 4, e = k % 4
            let x0 = (patch % 6 + (e % 2) * 6) * cell, y0 = (patch / 6 + (e / 2) * 4) * cell
            for y in y0 + 2..<y0 + cell - 2 { for x in x0 + 2..<x0 + cell - 2 {
                let i = ((h - 1 - y) * w + x) * 4
                px[i] = Float(code.x); px[i + 1] = Float(code.y); px[i + 2] = Float(code.z); px[i + 3] = 1
            } }
        }
        return CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16,
                       size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: nil)
    }

    /// The chart's colours as the input's code values: each patch at -2, 0, +2 and +4 stops, in that order.
    static func chartCodes(_ from: LUTSpace) -> [SIMD3<Double>] {
        let patches: [SIMD3<Double>] = [
            [115, 82, 68], [194, 150, 130], [98, 122, 157], [87, 108, 67], [133, 128, 177], [103, 189, 170],
            [214, 126, 44], [80, 91, 166], [193, 90, 99], [94, 60, 108], [157, 188, 64], [224, 163, 46],
            [56, 61, 150], [70, 148, 73], [175, 54, 60], [231, 199, 31], [187, 86, 149], [8, 133, 161],
            [243, 243, 242], [200, 200, 200], [160, 160, 160], [122, 122, 121], [85, 85, 85], [52, 52, 52],
        ].map { SIMD3($0[0], $0[1], $0[2]) / 255 }
        return patches.flatMap { patch in
            [-2.0, 0, 2, 4].map { stops in
                let light = SIMD3(LookTable.fromSRGB(patch.x), LookTable.fromSRGB(patch.y), LookTable.fromSRGB(patch.z)) * pow(2, stops)
                return simd_clamp(from.fromLinear(light, clip: !from.sceneReferred), .zero, .one)
            }
        }
    }
}

/// The page's picture through the LUT: a small cube baked from the grade, put on the frame's code values.
enum LUTPreview {
    static let size = 33

    /// The cube as Core Image wants it (RGBA floats, red fastest, as the .cube).
    static func data(_ cube: LUTCube) -> Data {
        var floats = [Float](repeating: 1, count: cube.values.count * 4)
        for (k, v) in cube.values.enumerated() { floats[k * 4] = v.x; floats[k * 4 + 1] = v.y; floats[k * 4 + 2] = v.z }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func apply(_ data: Data, size: Int, to codes: CIImage) -> CIImage {
        let filter = CIFilter.colorCube()
        filter.inputImage = codes.applyingFilter("CIColorClamp")
        filter.cubeDimension = Float(size)
        filter.cubeData = data
        return filter.outputImage ?? codes
    }

    /// What the screen shows of Rec.709 gamma 2.4 code values: linear light, labelled as such.
    static func shown(_ codes: CIImage, width: CGFloat) -> CGImage? {
        let scale = min(1, width / max(codes.extent.width, 1))
        let small = codes.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 2.4])
        return LUTFrames.context.createCGImage(small, from: small.extent.integral, format: .RGBAh,
                                               colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
    }

    /// The scopes of Rec.709 code values.
    static func scope(_ codes: CIImage) -> ScopeData? {
        let scale = min(1, 256 / max(codes.extent.width, codes.extent.height, 1))
        let small = codes.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1]).applyingFilter("CIColorClamp")
        guard let cg = LUTFrames.context.createCGImage(small, from: small.extent.integral, format: .RGBA8,
                                                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        return ScopeAnalyzer.analyzed(cg, columns: 128)
    }

    /// The view for a look (DaVinci out): Pluck's neutral develop from DaVinci Wide Gamut to Rec.709, so a look can be judged.
    /// One encoding's code values as another's (a camera log into the LUT's input), as a cube: the same light, nothing
    /// graded.
    static func conversion(from: LUTSpace, to: LUTSpace, size: Int = size) -> LUTCube {
        var values = [SIMD3<Float>](repeating: .zero, count: size * size * size)
        let step = 1 / Double(size - 1)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let code = SIMD3(Double(r), Double(g), Double(b)) * step
            values[(b * size + g) * size + r] = SIMD3<Float>(to.fromLinear(from.toLinear(code), clip: !to.sceneReferred))
        } } }
        return LUTCube(size: size, values: values)
    }

    static func viewGrade(_ to: LUTSpace) -> LUTGrade {
        var view = LUTGrade()
        view.from = to
        view.to = .rec709
        view.adjust.profile = .neutral
        return view
    }
}
