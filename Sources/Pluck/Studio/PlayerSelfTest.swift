import AppKit
import CoreGraphics

/// Tests for the Raw Player (screenshot mode "playertest"): each check is a line in
/// -PluckScreenshotLog <file>, "PASS name" or "FAIL name: detail", then "done".
@MainActor
enum PlayerSelfTest {
    private static var lines: [String] = []
    private static var log = ""

    static func run(defaults: UserDefaults) async {
        guard let logPath = defaults.string(forKey: "PluckScreenshotLog") else { return }
        log = logPath
        lines = []
        await scopes()
        falseColour()
        compare()
        rawNumbers()
        await stuckDecoder()
        thumbnailDecoderRestarts()
        await closingIsOff()
        logNumbers()
        await exports()
        lines.append("done")
        write()
        NSApp.terminate(nil)
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        lines.append(ok ? "PASS \(name)" : "FAIL \(name): \(detail())")
        write()
    }

    private static func write() { try? lines.joined(separator: "\n").write(toFile: log, atomically: true, encoding: .utf8) }

    /// A flat picture of one Rec.709 colour (components 0...1).
    static func flat(_ r: Double, _ g: Double, _ b: Double, size: Int = 64) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.itur_709)!
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(colorSpace: space, components: [r, g, b, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    /// The middle pixel of an image, as 8-bit RGB.
    private static func centre(_ image: CGImage) -> (r: Int, g: Int, b: Int) {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }

    /// The compare layer drawn into an image, and the pixel at a fraction of its width (half way down).
    private static func render(_ layer: ComparePictureLayer, size: Int) -> (CGFloat) -> (r: Int, g: Int, b: Int) {
        layer.frame = CGRect(x: 0, y: 0, width: size, height: size)
        layer.layoutIfNeeded()
        let space = CGColorSpace(name: CGColorSpace.itur_709)!
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        layer.render(in: context)
        return { fraction in
            let data = context.data!.assumingMemoryBound(to: UInt8.self)
            let offset = (size / 2 * size + Int(fraction * CGFloat(size))) * 4
            return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]))
        }
    }

    private static func compare() {
        let layer = ComparePictureLayer()
        layer.setA(flat(1, 0, 0))
        layer.setCompare(mode: .split, b: flat(0, 0, 1), splitAt: 0.5)
        var pixel = render(layer, size: 200)
        var left = pixel(0.25), right = pixel(0.75)
        check("split shows B left", left.b > 200 && left.r < 60 && right.r > 200 && right.b < 60, "left \(left) right \(right)")

        layer.setCompare(mode: .split, b: flat(0, 0, 1), splitAt: 0.25)
        pixel = render(layer, size: 200)
        left = pixel(0.1); right = pixel(0.4)
        check("split follows the line", left.b > 200 && right.r > 200, "left \(left) right \(right)")

        layer.setCompare(mode: .sideBySide, b: flat(0, 0, 1), splitAt: 0.5)
        pixel = render(layer, size: 200)
        left = pixel(0.25); right = pixel(0.75)
        check("side by side shows both", left.b > 200 && left.r < 60 && right.r > 200 && right.b < 60, "left \(left) right \(right)")

        layer.setCompare(mode: .off, b: flat(0, 0, 1), splitAt: 0.5)
        pixel = render(layer, size: 200)
        left = pixel(0.25)
        check("compare off shows only A", left.r > 200 && left.b < 60, "left \(left)")

        // B of another shape lines up with A's picture: a 16:9 A in a square view, B fitted into where A is.
        let view = CGSize(width: 200, height: 200)
        let wide = CGSize(width: 1920, height: 1080)
        let split = CompareLayout.rects(mode: .split, splitAt: 0.5, size: view, aPicture: wide)
        let picture = CompareLayout.fit(wide, in: CGRect(origin: .zero, size: view))
        check("compare fits B into A's picture", split.b == picture && abs(picture.height - 112.5) < 0.01 && abs(picture.midY - 100) < 0.01, "b \(split.b)")
        check("compare split keeps the whole height visible", split.bVisible.height == view.height && split.bVisible.width == 100, "visible \(split.bVisible)")
        let beside = CompareLayout.rects(mode: .sideBySide, splitAt: 0.5, size: view, aPicture: wide)
        check("compare side by side gives B A's size", abs(beside.b.width - 100) < 0.01 && abs(beside.b.height - 56.25) < 0.01 && abs(beside.b.midY - 100) < 0.01, "b \(beside.b)")
        let unknown = CompareLayout.rects(mode: .split, splitAt: 0.5, size: view)
        check("compare without A's size fills the view", unknown.b == CGRect(origin: .zero, size: view))

        // Same timecode when it is inside the other clip, else the same offset.
        let inside = RawPlayer.matchingFrame(index: 10, startTimecode: "01:00:00:00", otherTimecode: "01:00:00:05", otherFrames: 100, rate: 24)
        check("compare uses the same timecode", inside == 5, "frame \(inside)")
        let outside = RawPlayer.matchingFrame(index: 10, startTimecode: "01:00:00:00", otherTimecode: "02:00:00:00", otherFrames: 100, rate: 24)
        check("compare falls back to the same offset", outside == 10, "frame \(outside)")
        let clamped = RawPlayer.matchingFrame(index: 50, startTimecode: nil, otherTimecode: nil, otherFrames: 20, rate: 24)
        check("compare offset stays in the clip", clamped == 19, "frame \(clamped)")
    }

    private static func falseColour() {
        let clipped = centre(FalseColour.apply(flat(1, 1, 1)))
        check("false colour clipped is red", clipped.r > 200 && clipped.g < 60 && clipped.b < 60, "rgb \(clipped)")
        // 42 IRE: 0.42 of full range, in the 18 % grey band.
        let mid = centre(FalseColour.apply(flat(0.42, 0.42, 0.42)))
        check("false colour mid grey is green", mid.g > mid.r + 60 && mid.g > mid.b + 60, "rgb \(mid)")
        // Band edges are crisp: 99.5 IRE is already the clipped red (not blended with the yellow below),
        // and 37 IRE, just under the 38 band, is no green at all.
        let edge = centre(FalseColour.apply(flat(0.995, 0.995, 0.995)))
        check("false colour 99.5 IRE is red", edge.r > 200 && edge.g < 60 && edge.b < 60, "rgb \(edge)")
        let below = centre(FalseColour.apply(flat(0.37, 0.37, 0.37)))
        check("false colour 37 IRE is not green", !(below.g > below.r + 20 && below.g > below.b + 20), "rgb \(below)")
        let above = centre(FalseColour.apply(flat(0.385, 0.385, 0.385)))
        check("false colour 38.5 IRE is green", above.g > above.r + 60 && above.g > above.b + 60, "rgb \(above)")
    }

    private static func scopes() async {
        let analyzer = ScopeAnalyzer()

        let grey = await analyzer.analyze(flat(0.5, 0.5, 0.5))
        let peaks = (0..<grey.width).map { ScopeAnalyzer.peak(grey.luma, column: $0) }
        check("waveform of grey", peaks.allSatisfy { $0 == 127 || $0 == 128 }, "peaks \(Set(peaks).sorted())")

        let red = await analyzer.analyze(flat(1, 0, 0))
        let r = ScopeAnalyzer.peak(red.red, column: 10), g = ScopeAnalyzer.peak(red.green, column: 10), b = ScopeAnalyzer.peak(red.blue, column: 10)
        check("parade of red", r == 255 && g == 0 && b == 0, "r \(r) g \(g) b \(b)")

        func peakBin(_ data: ScopeData) -> (cb: Int, cr: Int) {
            var best = 0
            for i in data.vector.indices where data.vector[i] > data.vector[best] { best = i }
            return (best % 256, best / 256)
        }
        let centre = peakBin(grey)
        check("vectorscope of grey is centre", centre.cb == 128 && centre.cr == 128, "peak \(centre)")

        let target = ScopeAnalyzer.vectorPoint(red: 0.75, green: 0, blue: 0)
        let seen = peakBin(await analyzer.analyze(flat(0.75, 0, 0)))
        check("vectorscope of 75% red", abs(Double(seen.cb) - target.cb) <= 4 && abs(Double(seen.cr) - target.cr) <= 4,
              "peak \(seen), target \(Int(target.cb)), \(Int(target.cr))")

        // Not part of the plan's four: nothing is analysed while off; a hidden panel costs nothing.
        let feed = ScopeFeed()
        feed.offer(flat(0.5, 0.5, 0.5), playing: true)
        try? await Task.sleep(for: .milliseconds(200))
        check("scopes off analyse nothing", feed.analysed == 0 && feed.data == nil)
        feed.enabled = true
        var offered = 0
        let start = Date.now
        while Date.now.timeIntervalSince(start) < 1 { feed.offer(flat(0.5, 0.5, 0.5), playing: true); offered += 1; try? await Task.sleep(for: .milliseconds(2)) }
        check("scopes analyse at most 12 a second", feed.analysed > 0 && feed.analysed <= 13, "\(feed.analysed) of \(offered)")
    }

    /// A damaged clip's NaN, infinite or absurd numbers don't crash reading what the clip is.
    private static func rawNumbers() {
        let info = RawHelperSource.info(from: ["width": Double.nan, "height": 1e300, "frames": Double.infinity, "fps": Double.nan,
                                               "iso": -5.0, "isos": [800, Double.nan], "kelvin": Double.infinity,
                                               "tintRange": [Double.nan, 5]], url: URL(fileURLWithPath: "/x.r3d"))
        check("raw clip with impossible numbers", info.width == 0 && info.height == 0 && info.frames == 0 && info.fps == 24
              && info.iso == nil && info.isos == [800] && info.kelvin == nil && info.tintRange == nil,
              "\(info.width)x\(info.height) \(info.frames) frames \(info.fps) fps")
    }

    /// A raw decoder that stops answering (a damaged clip, a network drive gone): the frame fails
    /// in time, the next request starts the decoder again, and closing never waits for it.
    private static func stuckDecoder() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-stuck-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("pluck-raw")
        // Opens the clip, then never answers again.
        try? """
        #!/bin/sh
        read line
        echo '{"ok":true,"format":"r3d","width":16,"height":16,"fps":24,"frames":10}'
        exec sleep 600
        """.write(to: stub, atomically: true, encoding: .utf8)
        chmod(stub.path, 0o755)
        let saved = RawHelperSource.frameTimeout
        defer { RawHelperSource.frameTimeout = saved }
        guard let source = try? RawHelperSource(url: folder.appendingPathComponent("a.r3d"), helper: stub) else {
            return check("stuck decoder opens", false, "the stub didn't open")
        }
        func frame() async -> (error: String?, seconds: Double) {
            let start = Date.now
            let result = await Task.detached { Result { try source.frame(0, scale: 1, settings: RawSettings()) } }.value
            if case .failure(let error) = result { return (error.localizedDescription, Date.now.timeIntervalSince(start)) }
            return (nil, Date.now.timeIntervalSince(start))
        }
        RawHelperSource.frameTimeout = 1
        let first = await frame(), second = await frame()
        check("stuck decoder: frame fails in time", first.error != nil && first.seconds < 3, "\(first)")
        check("stuck decoder: started again for the next frame", second.error != nil && second.seconds < 3, "\(second)")

        RawHelperSource.frameTimeout = 60
        let start = Date.now
        let blocked = Task.detached { await frame() }
        try? await Task.sleep(for: .milliseconds(500))
        let closing = Date.now
        source.close()
        let closed = Date.now.timeIntervalSince(closing)
        let after = await blocked.value
        check("stuck decoder: close doesn't wait", closed < 0.5 && after.error != nil && Date.now.timeIntervalSince(start) < 3,
              "close \(closed) s, frame \(after)")
    }

    /// Closing decoders that wait for a frame still being read doesn't hold up the app.
    private static func closingIsOff() async {
        final class Slow: RawSource, @unchecked Sendable {
            let info = RawClipInfo(format: "r3d", width: 16, height: 16, fps: 24, frames: 1)
            let closed = DispatchSemaphore(value: 0)
            func frame(_ index: Int, scale: Int, settings: RawSettings) throws -> CGImage { throw RawProblem(text: "") }
            func close() { Thread.sleep(forTimeInterval: 1); closed.signal() }
        }
        let slow = Slow(), start = Date.now
        RawPlayer.close([slow])
        let took = Date.now.timeIntervalSince(start)
        let done = await Task.detached { slow.closed.wait(timeout: .now() + 5) == .success }.value
        check("closing a slow decoder doesn't wait", took < 0.5 && done, "\(took) s, closed \(done)")
    }

    /// A log frame's numbers stay as the decoder gave them, into an export's Rec.709 too.
    private static func logNumbers() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-lognumbers-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("pluck-raw")
        // Every sample 0x6666: 40 %.
        try? """
        #!/bin/sh
        read line
        echo '{"ok":true,"format":"r3d","width":16,"height":16,"fps":24,"frames":10}'
        while read line; do
          file=$(echo "$line" | sed 's/.*"buffer":"\\([^"]*\\)".*/\\1/; s/\\\\//g')
          head -c 2048 /dev/zero | tr '\\000' 'f' | dd of="$file" conv=notrunc 2>/dev/null
          echo '{"ok":true,"width":16,"height":16}'
        done
        """.write(to: stub, atomically: true, encoding: .utf8)
        chmod(stub.path, 0o755)
        var settings = RawSettings()
        settings.look = .log
        guard let source = try? RawHelperSource(url: folder.appendingPathComponent("a.r3d"), helper: stub),
              let image = try? source.frame(0, scale: 1, settings: settings) else { return check("log frame keeps its numbers", false, "no frame") }
        defer { source.close() }
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.itur_709)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        check("log frame keeps its numbers", abs(Int(pixel[0]) - 102) <= 1, "102; got \(pixel[0])")
    }

    /// An export of a part has the part's length, its sound and its timecode; a stopped one isn't "done" and leaves an older
    /// file alone; the out point set while playing holds.
    private static func exports() async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-export-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        RawTools.prepare()
        guard let ffmpeg = RawTools.ffmpeg else { return check("export has sound and timecode", false, "no ffmpeg") }
        let clip = folder.appendingPathComponent("A001.mov")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-y", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc=s=320x180:r=30000/1001:d=4", "-f", "lavfi", "-i", "sine=d=4",
                             "-ac", "2", "-c:v", "prores_ks", "-c:a", "pcm_s16le", "-timecode", "01:00:58;00", clip.path]
        try? process.run()
        process.waitUntilExit()
        let player = RawPlayer()
        player.open(clip)
        for _ in 0..<80 where player.info == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard player.info != nil else { return check("export has sound and timecode", false, "the clip didn't open") }
        // 01:01:00;02 is frame 60: the drop-frame count leaves ;00 and ;01 out.
        let found = player.jump(to: "01:01:00:02")
        check("a drop-frame clip's timecode typed with colons", found && player.index == 60, "60; got \(player.index)")
        player.markIn()
        player.show(89)
        player.markOut()
        for codec in [RawExport.Codec.h264, .proresHQ] {
            let out = folder.appendingPathComponent("out-\(codec.rawValue)." + codec.fileExtension)
            player.export(to: out, codec: codec, scale: 1)
            for _ in 0..<150 where player.exportProgress != nil { try? await Task.sleep(for: .milliseconds(200)) }
            let made = try? MovieSource(url: out)
            check("export has sound and timecode (\(codec.rawValue))", player.exported == out && made?.info.audioChannels == 2 && made?.info.timecode == "01:01:00;02"
                  && made?.info.frames == 30, "\(player.exportProblem ?? "") \(String(describing: made?.info))")
        }
        // Stopped straight away, over an older file.
        let old = folder.appendingPathComponent("old.mov")
        try? Data("old".utf8).write(to: old)
        player.export(to: old, codec: .proresHQ, scale: 1)
        player.stopExport()
        for _ in 0..<150 where player.exportProgress != nil { try? await Task.sleep(for: .milliseconds(200)) }
        check("a stopped export isn't done", player.exported == nil && (try? Data(contentsOf: old)) == Data("old".utf8), "\(String(describing: player.exported))")

        player.clearIn()
        player.clearOut()
        player.show(0)
        player.play()
        try? await Task.sleep(for: .milliseconds(400))
        player.markOut()
        let end = player.outPoint ?? 0
        var past = 0
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(50)); past = max(past, player.index) }
        player.close()
        check("an out point set while playing holds", past <= end, "\(end); got to \(past)")
    }

    /// The helper answers a stuck frame and ends: the thumbnail decoder must not write to it again
    /// (that ended Pluck), but start a new one for the next clip.
    private static func thumbnailDecoderRestarts() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-thumbstuck-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("pluck-raw")
        try? """
        #!/bin/sh
        echo x >> "$(dirname "$0")/launches"
        read line
        echo '{"ok":true,"format":"r3d","width":16,"height":16,"fps":24,"frames":10}'
        read line
        echo '{"ok":false,"problem":"stuck","stopped":true}'
        exit 3
        """.write(to: stub, atomically: true, encoding: .utf8)
        chmod(stub.path, 0o755)
        let clip = folder.appendingPathComponent("a.r3d")
        let decoder = ThumbnailDecoder()
        decoder.helper = stub
        defer { decoder.close() }
        var errors = 0
        for _ in 0..<2 {
            guard let info = try? decoder.open(clip) else { continue }
            if (try? decoder.frame(0, info: info)) == nil { errors += 1 }
            usleep(200_000) // the helper has ended
        }
        let launches = (try? String(contentsOf: folder.appendingPathComponent("launches"), encoding: .utf8))?.split(separator: "\n").count ?? 0
        check("thumbnails: a stopped helper is started again", errors == 2 && launches == 2, "errors \(errors), launches \(launches)")
    }
}
