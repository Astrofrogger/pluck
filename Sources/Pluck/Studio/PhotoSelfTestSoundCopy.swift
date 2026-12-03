import Foundation

extension PhotoSelfTest {
    /// A clip's sound copy (what Sync fetches for a clip on a share): only its sound tracks, much smaller, and its sound the
    /// same as the clip's, whole and on its own channels, for an MP4 with AAC and a MOV with PCM on two tracks.
    static func soundCopyTest() async {
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return check("sound copy: ffmpeg", false) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pluck-soundcopy-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func run(_ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-v", "error", "-y"] + arguments
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let noise = ["-f", "lavfi", "-i", "testsrc2=s=1280x720:r=25:d=40", "-f", "lavfi", "-i", "sine=f=440:d=40",
                     "-f", "lavfi", "-i", "anoisesrc=d=40:c=pink:a=0.3:seed=7"]
        let mp4 = folder.appendingPathComponent("A.MP4"), mov = folder.appendingPathComponent("B.MOV")
        guard run(noise + ["-filter_complex", "[1:a][2:a]amerge=inputs=2[a]", "-map", "0:v", "-map", "[a]", "-c:v", "libx264", "-b:v", "8M", "-c:a", "aac", mp4.path]),
              run(noise + ["-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-b:v", "8M", "-c:a", "pcm_s24le", mov.path]) else {
            return check("sound copy: test clips made", false)
        }
        var results: [String] = []
        for file in [mp4, mov] {
            guard let copy = SoundCopy.make(of: file, in: folder.appendingPathComponent("copies")) else { results.append("\(file.lastPathComponent): no copy"); continue }
            let size = { (url: URL) in (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
            var same = size(copy) * 4 < size(file)
            for map: [String]? in [nil, ["-map", "0:a:0", "-af", "pan=mono|c0=c1"], ["-map", "0:a:\(file == mov ? 1 : 0)"]] {
                let a = (try? await AudioFeatures.samples(of: file, ffmpeg: ffmpeg, map: map)) ?? []
                let b = (try? await AudioFeatures.samples(of: copy, ffmpeg: ffmpeg, map: map)) ?? []
                if a.isEmpty || a != b { same = false }
            }
            results.append("\(file.lastPathComponent): \(same ? "same" : "different") \(size(copy) / 1000) of \(size(file) / 1000) KB")
        }
        check("sound copy: only the sound, the same", results.allSatisfy { $0.contains(": same") }, results.joined(separator: ", "))
        // Only some times: the sound there the same, the copy smaller still.
        var partly: [String] = []
        for file in [mp4, mov] {
            guard let whole = SoundCopy.make(of: file, in: folder.appendingPathComponent("whole")),
                  let some = SoundCopy.make(of: file, in: folder.appendingPathComponent("parts"), parts: [3...13, 25...33]) else { partly.append("\(file.lastPathComponent): no copy"); continue }
            var same = true
            for (from, length) in [(5.0, 6.0), (26.0, 5.0)] {
                for map: [String]? in [nil, ["-map", "0:a:\(file == mov ? 1 : 0)"]] {
                    let a = (try? await AudioFeatures.samples(of: file, ffmpeg: ffmpeg, from: from, duration: length, map: map)) ?? []
                    let b = (try? await AudioFeatures.samples(of: some, ffmpeg: ffmpeg, from: from, duration: length, map: map)) ?? []
                    // (AAC decodes a little differently for its first frames after a jump: from 0.1 s on, the same; no shift.)
                    let settle = 800
                    if a.count <= settle || a.count != b.count || zip(a.dropFirst(settle), b.dropFirst(settle)).contains(where: { abs($0 - $1) > 1e-3 }) {
                        same = false
                        partly.append("at \(from) \(a.count)/\(b.count) max \(zip(a.dropFirst(settle), b.dropFirst(settle)).map { abs($0 - $1) }.max() ?? -1)")
                    }
                }
            }
            let size = { (url: URL) in (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 }
            partly.append("\(file.lastPathComponent): \(same ? "same" : "different") \(size(some) / 1000) of \(size(whole) / 1000) KB")
            if size(some) >= size(whole) { same = false; partly.append("not smaller") }
        }
        check("sound copy: only some times, the same there", partly.allSatisfy { $0.contains(": same") }, partly.joined(separator: ", "))
    }
}
