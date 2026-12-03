import Foundation

/// A clip's sound, fetched from a network share into a small local movie: its sound tracks only, their chunks packed one
/// after another and its index pointing at them there. ffmpeg reading a clip's sound on a share reads it in small pieces,
/// each a trip over the network (a 70-minute clip: minutes); this reads the same bytes in large pieces, several at once
/// (seconds), and the copy holds the sound only. MP4 and MOV only; anything else (or a fragmented MP4) gives nil.
enum SoundCopy {
    /// Chunks this close read as one span; this many spans read at once.
    nonisolated(unsafe) static var gap: Int64 = 262_144
    nonisolated(unsafe) static var workers = 12

    /// On a network share (where reading in small pieces is slow).
    static func isRemote(_ url: URL) -> Bool {
        pretendRemote || (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
    }
    /// Tests: every file treated as on a share (its sound copied), to check that path without one.
    nonisolated(unsafe) static var pretendRemote = false

    /// `parts`: only the sound within these times (seconds from the clip's start; a chunk either side too), the rest of it
    /// silent nothing: for a first listen to a long clip in parts (read those times only, with -ss and -t).
    static func make(of file: URL, in folder: URL, parts: [ClosedRange<Double>]? = nil) -> URL? {
        guard ["mp4", "mov", "m4v", "m4a"].contains(file.pathExtension.lowercased()) else { return nil }
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var info = stat()
        guard fstat(fd, &info) == 0, let layout = layout(size: Int64(info.st_size), read: { read(fd, $0, $1) }, parts: parts) else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let out = folder.appendingPathComponent(UUID().uuidString + "." + file.pathExtension)
        let target = open(out.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard target >= 0 else { return nil }
        defer { close(target) }
        func fail() -> URL? { try? FileManager.default.removeItem(at: out); return nil }
        let head = layout.head
        guard head.withUnsafeBytes({ pwrite(target, $0.baseAddress, head.count, 0) }) == head.count,
              ftruncate(target, off_t(layout.length)) == 0 else { return fail() }
        // The chunks, read in large spans (chunks near each other read as one), several spans at once: a share answers each
        // read after a round trip, so they overlap.
        var spans: [(source: Range<Int64>, chunks: [(source: Range<Int64>, to: Int64)])] = []
        for chunk in layout.chunks {
            if let last = spans.last, chunk.source.lowerBound <= last.source.upperBound + gap,
               chunk.source.upperBound - last.source.lowerBound <= 8 << 20 {
                spans[spans.count - 1].source = last.source.lowerBound..<max(last.source.upperBound, chunk.source.upperBound)
                spans[spans.count - 1].chunks.append(chunk)
            } else {
                spans.append((chunk.source, [chunk]))
            }
        }
        let failed = Flag()
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for k in stride(from: worker, to: spans.count, by: workers) where !failed.isSet {
                let span = spans[k]
                guard let data = read(fd, span.source.lowerBound, Int(span.source.count)), data.count == span.source.count else { failed.set(); return }
                for chunk in span.chunks {
                    let from = Int(chunk.source.lowerBound - span.source.lowerBound), count = Int(chunk.source.count)
                    let written = data.withUnsafeBytes { pwrite(target, $0.baseAddress! + from, count, off_t(chunk.to)) }
                    if written != count { failed.set(); return }
                }
            }
        }
        return failed.isSet ? fail() : out
    }

    /// How many separate reads a clip's sound takes (its chunks, near ones read as one): many means slow on a share.
    static func reads(of file: URL) -> Int? {
        guard ["mp4", "mov", "m4v", "m4a"].contains(file.pathExtension.lowercased()) else { return nil }
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, let layout = layout(size: Int64(info.st_size), read: { read(fd, $0, $1) }) else { return nil }
        var count = 0, end: Int64 = -1 << 40
        for chunk in layout.chunks {
            if chunk.source.lowerBound > end + gap { count += 1 }
            end = chunk.source.upperBound
        }
        return count
    }

    /// The copy: its start (the file type, the movie box with only the sound tracks, pointing at their chunks after it, and
    /// the media data box's header), and where each sound chunk is in the clip and goes in the copy. Nil when it isn't a
    /// plain MP4/MOV with a sound track.
    static func layout(size: Int64, read: (Int64, Int) -> Data?, parts: [ClosedRange<Double>]? = nil)
        -> (head: Data, chunks: [(source: Range<Int64>, to: Int64)], length: Int64)? {
        var position: Int64 = 0
        var media: [Range<Int64>] = []
        var moov: Data?, ftyp: Data?
        while position + 8 <= size {
            guard let header = read(position, 16), header.count >= 8 else { return nil }
            var length = Int64(header.uint32(at: 0)), headerLength: Int64 = 8
            let type = header.fourCC(at: 4)
            if length == 1 {
                guard header.count >= 16 else { return nil }
                length = Int64(bitPattern: header.uint64(at: 8)); headerLength = 16
            } else if length == 0 {
                length = size - position
            }
            guard length >= headerLength else { return nil }
            let range = position..<min(position + length, size)
            switch type {
            case "mdat": media.append(range)
            case "moof": return nil
            case "moov":
                guard range.count < 256 << 20, let data = read(position, Int(range.count)) else { return nil }
                moov = data
            case "ftyp":
                guard range.count < 4096 else { return nil }
                ftyp = read(position, Int(range.count))
            default: break
            }
            position += length
        }
        guard let moov, !media.isEmpty else { return nil }
        let tracks = Self.tracks(in: moov)
        guard tracks.contains(where: \.sound) else { return nil }
        // Each sound chunk runs to the next chunk of any track (or the end of the media data).
        let all = (tracks.flatMap(\.offsets) + media.map(\.upperBound)).sorted()
        func end(of offset: Int64) -> Int64? {
            guard let box = media.first(where: { $0.contains(offset) }) else { return nil }
            var low = 0, high = all.count
            while low < high { let mid = (low + high) / 2; if all[mid] <= offset { low = mid + 1 } else { high = mid } }
            let end = min(low < all.count ? all[low] : box.upperBound, box.upperBound)
            return end > offset ? end : nil
        }
        // The copy's chunks one after another, in the clip's order; each track's table pointing at its own.
        var sources = tracks.filter(\.sound).flatMap(\.offsets).compactMap { offset in end(of: offset).map { offset..<$0 } }
        guard !sources.isEmpty else { return nil }
        // Only some times: the chunks over them (and one either side, for the decoder to start from); the others all point
        // at one stretch of silence after the copied ones, never read (only those times are).
        let widest = sources.map(\.count).max() ?? 0
        if let parts {
            var keep = Set<Int64>()
            for track in tracks where track.sound {
                guard track.times.count == track.offsets.count else { return nil }
                for k in track.offsets.indices {
                    let from = track.times[k], to = k + 1 < track.times.count ? track.times[k + 1] : .infinity
                    guard parts.contains(where: { $0.lowerBound <= to && from <= $0.upperBound }) else { continue }
                    for n in max(k - 1, 0)...min(k + 1, track.offsets.count - 1) { keep.insert(track.offsets[n]) }
                }
            }
            sources = sources.filter { keep.contains($0.lowerBound) }
        }
        sources = Array(Set(sources)).sorted { $0.lowerBound < $1.lowerBound }
        let movie = rebuilt(moov, offsets: { $0.map { _ in 0 } })
        let start = Int64((ftyp?.count ?? 0) + movie.count + 16)
        var places: [Int64: Int64] = [:]
        var chunks: [(source: Range<Int64>, to: Int64)] = []
        var at = start
        for source in sources {
            places[source.lowerBound] = at
            chunks.append((source, at))
            at += Int64(source.count)
        }
        // (The stretch of silence the chunks left out point at.)
        let silence = at
        if parts != nil { at += Int64(widest) }
        let final = rebuilt(moov, offsets: { $0.map { places[$0] ?? (parts != nil ? silence : start) } })
        guard final.count == movie.count else { return nil }
        var head = ftyp ?? Data()
        head += final
        var mdat = Data()
        mdat.append(be32: 1); mdat += Data("mdat".utf8); mdat.append(be64: UInt64(16 + at - start))
        head += mdat
        return (head, chunks, at)
    }

    /// The movie box with only its sound tracks, each one's chunk table (stco/co64) written as a co64 of `offsets(old)`.
    static func rebuilt(_ moov: Data, offsets: ([Int64]) -> [Int64]) -> Data {
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]
        func node(_ type: String, _ body: Data) -> Data {
            var box = Data()
            box.append(be32: UInt32(8 + body.count)); box += Data(type.utf8); box += body
            return box
        }
        func walk(_ range: Range<Int>, sound: Bool) -> Data {
            var body = Data()
            for box in boxes(in: moov, range) {
                switch box.type {
                case "trak":
                    // (A track that isn't sound is left out.)
                    guard tracks(in: node("moov", node("trak", moov.subdata(in: box.body)))).first?.sound == true else { continue }
                    body += node("trak", walk(box.body, sound: true))
                case "stco", "co64":
                    let wide = box.type == "co64", step = wide ? 8 : 4
                    let count = box.body.count >= 8 ? Int(moov.uint32(at: box.body.lowerBound + 4)) : 0
                    let old = (0..<count).compactMap { k -> Int64? in
                        let at = box.body.lowerBound + 8 + k * step
                        guard at + step <= box.body.upperBound else { return nil }
                        return wide ? Int64(bitPattern: moov.uint64(at: at)) : Int64(moov.uint32(at: at))
                    }
                    var table = Data(count: 4)
                    table.append(be32: UInt32(old.count))
                    for value in offsets(old) { table.append(be64: UInt64(value)) }
                    body += node("co64", table)
                default:
                    body += containers.contains(box.type) ? node(box.type, walk(box.body, sound: sound)) : moov.subdata(in: box.start..<box.body.upperBound)
                }
            }
            return body
        }
        return node("moov", walk(8..<moov.count, sound: false))
    }

    /// Each track of a movie box: whether it's sound, and where its chunks are in the file.
    /// Each track of a movie box: whether it's sound, where its chunks are in the file, and when each starts (seconds, from
    /// its sample table; empty when that can't be read).
    static func tracks(in moov: Data) -> [(sound: Bool, offsets: [Int64], times: [Double])] {
        var found: [(sound: Bool, offsets: [Int64], times: [Double])] = []
        for trak in boxes(in: moov, 8..<moov.count) where trak.type == "trak" {
            var sound = false, offsets: [Int64] = []
            var scale = 0.0, durations: [(count: Int, delta: Int)] = [], perChunk: [(first: Int, samples: Int)] = []
            func walk(_ range: Range<Int>) {
                for box in boxes(in: moov, range) {
                    switch box.type {
                    case "mdia", "minf", "stbl": walk(box.body)
                    case "hdlr": if box.body.count >= 12, moov.fourCC(at: box.body.lowerBound + 8) == "soun" { sound = true }
                    case "mdhd":
                        let at = box.body.lowerBound, wide = box.body.count > 0 && moov[moov.startIndex + at] == 1
                        let field = at + (wide ? 20 : 12)
                        if field + 4 <= box.body.upperBound { scale = Double(moov.uint32(at: field)) }
                    case "stts", "stsc":
                        guard box.body.count >= 8 else { continue }
                        let count = Int(moov.uint32(at: box.body.lowerBound + 4)), step = box.type == "stts" ? 8 : 12
                        let first = box.body.lowerBound + 8
                        guard first + count * step <= box.body.upperBound else { continue }
                        for k in 0..<count {
                            let a = Int(moov.uint32(at: first + k * step)), b = Int(moov.uint32(at: first + k * step + 4))
                            if box.type == "stts" { durations.append((a, b)) } else { perChunk.append((a, b)) }
                        }
                    case "stco", "co64":
                        guard box.body.count >= 8 else { continue }
                        let count = Int(moov.uint32(at: box.body.lowerBound + 4)), wide = box.type == "co64"
                        let first = box.body.lowerBound + 8, step = wide ? 8 : 4
                        guard first + count * step <= box.body.upperBound else { continue }
                        offsets = (0..<count).map { k in wide ? Int64(bitPattern: moov.uint64(at: first + k * step)) : Int64(moov.uint32(at: first + k * step)) }
                    default: break
                    }
                }
            }
            walk(trak.body)
            // Each chunk's first sample (from how many samples each run of chunks has), and that sample's time.
            var times: [Double] = []
            // (Sound tracks only; one pass over each table: a long clip has tens of thousands of chunks.)
            if sound, scale > 0, !durations.isEmpty, !perChunk.isEmpty {
                var sample = 0, run = 0, runStart = 0, elapsed = 0.0, entry = 0
                for chunk in 1...max(offsets.count, 1) where chunk <= offsets.count {
                    while entry + 1 < perChunk.count, perChunk[entry + 1].first <= chunk { entry += 1 }
                    // (The time of `sample`, walking the durations table on from where the last chunk was.)
                    while run < durations.count, sample >= runStart + durations[run].count {
                        elapsed += Double(durations[run].count * durations[run].delta)
                        runStart += durations[run].count
                        run += 1
                    }
                    let delta = run < durations.count ? durations[run].delta : (durations.last?.delta ?? 0)
                    times.append((elapsed + Double((sample - runStart) * delta)) / scale)
                    sample += perChunk[entry].samples
                }
            }
            found.append((sound, offsets, times))
        }
        return found
    }

    private static func boxes(in data: Data, _ range: Range<Int>) -> [(type: String, start: Int, body: Range<Int>)] {
        var list: [(type: String, start: Int, body: Range<Int>)] = []
        var at = range.lowerBound
        while at + 8 <= range.upperBound {
            var length = Int(data.uint32(at: at)), header = 8
            if length == 1, at + 16 <= range.upperBound { length = Int(data.uint64(at: at + 8)); header = 16 }
            if length == 0 { length = range.upperBound - at }
            guard length >= header, at + length <= range.upperBound else { break }
            list.append((data.fourCC(at: at + 4), at, (at + header)..<(at + length)))
            at += length
        }
        return list
    }

    private static func read(_ fd: Int32, _ offset: Int64, _ count: Int) -> Data? {
        var data = Data(count: count)
        var done = 0
        let ok = data.withUnsafeMutableBytes { buffer -> Bool in
            while done < count {
                let n = pread(fd, buffer.baseAddress! + done, count - done, off_t(offset) + off_t(done))
                if n < 0 { return false }
                if n == 0 { break }
                done += n
            }
            return true
        }
        guard ok else { return nil }
        return done == count ? data : data.prefix(done)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}

private extension Data {
    mutating func append(be32 value: UInt32) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
    mutating func append(be64 value: UInt64) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
    func uint32(at index: Int) -> UInt32 {
        let i = startIndex + index
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
    func uint64(at index: Int) -> UInt64 { UInt64(uint32(at: index)) << 32 | UInt64(uint32(at: index + 4)) }
    func fourCC(at index: Int) -> String {
        let i = startIndex + index
        return String(decoding: self[i..<(i + 4)], as: UTF8.self)
    }
}
