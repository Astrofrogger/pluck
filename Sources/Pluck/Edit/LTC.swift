import Foundation

/// Timecode recorded as sound (LTC: a Tentacle or a recorder's timecode out into a camera's audio input). Each channel of a
/// clip's sound is listened to; a channel that is LTC gives the clip's timecode, and is left out of the sound sync is matched by.
enum LTC {
    /// What was read: the timecode at the first sample (real seconds, as CameraSync counts), its rate and drop frame.
    struct Reading: Equatable, Sendable {
        var seconds: Double
        var fps: Double
        var drop: Bool
    }

    /// Where a clip's LTC is: which sound stream and channel (both from 0), and how to read the rest of its sound.
    struct Found: Sendable {
        var reading: Reading
        var stream: Int
        var channel: Int
        /// ffmpeg arguments that read the clip's sound without the LTC channel (nil: there's no other sound).
        var soundMap: [String]?
    }

    static let rate = 48000.0
    /// Listened to from the start: LTC repeats every frame, a few seconds are plenty.
    static let listen = 6.0
    static let sync: [UInt8] = [0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1]

    // MARK: - Reading the bits

    /// The timecode in one channel's samples, when a run of at least three frames counts on one by one. `fps`: the clip's
    /// picture rate, which tells 29.97 from 30 and 23.976 from 24 (the sound alone can't, over a few seconds).
    static func decode(_ x: [Float], rate: Double, fps: Double = 0) -> Reading? {
        guard x.count > Int(rate * 0.3) else { return nil }
        // Edges: the signal crossing zero, past a small margin either side (noise doesn't make edges).
        var sorted = x.map { abs($0) }
        sorted.sort()
        let level = sorted[Int(Double(sorted.count) * 0.95)]
        guard level > 0.005 else { return nil }
        let margin = level * 0.15
        var edges: [Double] = []
        var high = x[0] >= 0
        for i in 1..<x.count {
            let flip = high ? x[i] < -margin : x[i] > margin
            guard flip else { continue }
            // Where it crossed the margin, between the two samples.
            let target = high ? -margin : margin, a = x[i - 1], b = x[i]
            edges.append(Double(i - 1) + (a == b ? 0 : Double((target - a) / (b - a))))
            high.toggle()
        }
        guard edges.count > 200 else { return nil }
        let gaps = zip(edges.dropFirst(), edges).map { $0 - $1 }
        // The bit length: the long gaps (a 0) are about twice the short ones (half a 1).
        let ordered = gaps.sorted()
        var bit = ordered[Int(Double(ordered.count) * 0.9)]
        // LTC is 80 bits a frame at 23.976 to 30 frames: about 1,900 to 2,400 bits a second.
        guard (rate / 2600...rate / 1700).contains(bit) else { return nil }
        var bits: [UInt8] = [], at: [Double] = []
        var k = 0
        while k < gaps.count {
            let d = gaps[k]
            if d > bit * 0.75, d < bit * 1.25 {
                bits.append(0); at.append(edges[k])
                bit = bit * 0.95 + d * 0.05
                k += 1
            } else if d > bit * 0.25, d <= bit * 0.75, k + 1 < gaps.count, gaps[k + 1] > bit * 0.25, gaps[k + 1] <= bit * 0.75 {
                bits.append(1); at.append(edges[k])
                bit = bit * 0.95 + (d + gaps[k + 1]) * 0.05
                k += 2
            } else {
                // Not a clean bit: start over (a gap in the sound, a click).
                bits.append(2); at.append(edges[k])
                k += 1
            }
        }
        // Frames: 80 bits ending in the sync word.
        struct Frame { var at: Double; var count: Int; var drop: Bool; var frame: Int }
        var frames: [Frame] = []
        if bits.count >= 80 {
            for end in 79..<bits.count where Array(bits[(end - 15)...end]) == sync {
                let f = Array(bits[(end - 79)...end])
                guard !f.contains(2) else { continue }
                func bcd(_ from: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 + Int(f[from + $1]) << $1 } }
                let frame = bcd(0, 4) + 10 * bcd(8, 2), second = bcd(16, 4) + 10 * bcd(24, 3)
                let minute = bcd(32, 4) + 10 * bcd(40, 3), hour = bcd(48, 4) + 10 * bcd(56, 2)
                guard frame < 30, second < 60, minute < 60, hour < 24, bcd(0, 4) < 10, bcd(16, 4) < 10, bcd(32, 4) < 10, bcd(48, 4) < 10 else { continue }
                frames.append(Frame(at: at[end - 79], count: ((hour * 60 + minute) * 60 + second), drop: f[10] == 1, frame: frame))
            }
        }
        // A run of frames one after another (by their place in the sound): its frame rate from their spacing.
        guard frames.count >= 3 else { return nil }
        let spacing = median(zip(frames.dropFirst(), frames).map { $0.at - $1.at })
        guard spacing > 0 else { return nil }
        let measured = rate / spacing
        let nominal = [23.976, 24, 25, 29.97, 30].min { abs($0 - measured) < abs($1 - measured) }!
        guard abs(nominal - measured) < 0.5 else { return nil }
        // The clip's picture rate tells the NTSC ones apart; drop frame is only ever 29.97 (or 59.94's LTC at 29.97).
        let real: Double
        if frames[0].drop { real = 30000.0 / 1001 }
        else if nominal >= 29, fps > 0, abs(fps - 30000.0 / 1001) < 0.01 || abs(fps - 60000.0 / 1001) < 0.01 { real = 30000.0 / 1001 }
        else if nominal < 25, fps > 0, abs(fps - 24000.0 / 1001) < 0.01 || abs(fps - 48000.0 / 1001) < 0.01 { real = 24000.0 / 1001 }
        else { real = nominal.rounded() }
        let base = real.rounded()
        func index(_ f: Frame) -> Int { f.count * Int(base) + f.frame }
        // At least three frames in a row counting on by one (a broken or reversed run doesn't count).
        var best: (start: Int, length: Int) = (0, 1)
        var runStart = 0
        for n in 1..<frames.count {
            let steady = index(frames[n]) - index(frames[n - 1]) == 1 && abs(frames[n].at - frames[n - 1].at - spacing) < spacing * 0.1
            if !steady { runStart = n }
            if n - runStart + 1 > best.length { best = (runStart, n - runStart + 1) }
        }
        guard best.length >= 3 else { return nil }
        let first = frames[best.start]
        let text = String(format: "%02d:%02d:%02d%@%02d", first.count / 3600, first.count / 60 % 60, first.count % 60, first.drop ? ";" : ":", first.frame)
        guard let seconds = CameraSync.seconds(timecode: text, fps: real) else { return nil }
        return Reading(seconds: seconds - first.at / rate, fps: real, drop: first.drop)
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }

    // MARK: - A clip's channels

    /// The sound streams of a file and how many channels each has (ffprobe).
    static func layout(_ file: URL, ffprobe: String) -> [Int] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-v", "error", "-select_streams", "a", "-show_entries", "stream=channels", "-of", "csv=p=0", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The arguments that read one channel of one stream.
    static func channel(_ stream: Int, _ channel: Int) -> [String] { ["-map", "0:a:\(stream)", "-af", "pan=mono|c0=c\(channel)"] }

    /// How to read the sound without that channel: the same stream's other channels, else another stream, else none.
    static func others(_ layout: [Int], stream: Int, channel: Int) -> [String]? {
        if layout[stream] > 1 {
            let rest = (0..<layout[stream]).filter { $0 != channel }.map { "c\($0)" }.joined(separator: "+")
            return ["-map", "0:a:\(stream)", "-af", "pan=mono|c0=\(rest)"]
        }
        if let other = layout.indices.first(where: { $0 != stream }) { return ["-map", "0:a:\(other)"] }
        return nil
    }

    /// The LTC in a clip, if a channel holds it (up to eight channels listened to). The reading is the timecode at the clip's
    /// first frame (its sound's start less `audioOffset`).
    /// A channel silent at the start (the timecode box plugged in once rolling) is listened to further on too, at most five
    /// more reads a clip, all its channels together (`duration`, when known); one with sound at the start is sound, not LTC.
    static func find(in file: URL, layout: [Int], fps: Double, audioOffset: Double, ffmpeg: String, duration: Double = 0) async -> Found? {
        var listened = 0, further = 5
        let later = Array(Set([listen, 30, 120, duration / 2, duration - listen - 1].filter { $0 >= listen && $0 + listen <= duration })).sorted()
        for (stream, count) in layout.enumerated() {
            for channel in 0..<count {
                guard listened < 8 else { return nil }
                listened += 1
                guard let samples = try? await AudioFeatures.samples(of: file, ffmpeg: ffmpeg, duration: listen, rate: rate, map: Self.channel(stream, channel)) else { continue }
                var found = decode(samples, rate: rate, fps: fps)
                if found == nil, silent(samples) {
                    for at in later where further > 0 {
                        further -= 1
                        guard let more = try? await AudioFeatures.samples(of: file, ffmpeg: ffmpeg, from: at, duration: listen, rate: rate, map: Self.channel(stream, channel)),
                              var reading = decode(more, rate: rate, fps: fps) else { continue }
                        // (Read from `at`: the timecode at the first sample is that much earlier.)
                        reading.seconds -= at
                        if reading.seconds < 0 { reading.seconds += 86400 }
                        found = reading
                        break
                    }
                }
                guard var reading = found else { continue }
                reading.seconds -= audioOffset
                return Found(reading: reading, stream: stream, channel: channel, soundMap: others(layout, stream: stream, channel: channel))
            }
        }
        return nil
    }

    /// Nothing on a channel but a little noise (under -40 dB nearly all the time): no sound, no timecode yet.
    static func silent(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        return samples.filter { abs($0) > 0.01 }.count < samples.count / 100
    }
}
