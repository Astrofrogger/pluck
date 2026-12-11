import Foundation

extension PhotoSelfTest {
    /// Sync is reproducible (-PluckScreenshotOnly syncSame): sound scenarios (a track played twice, a soundcheck, timecode,
    /// a crowd camera, a short take in a long clip), flashes and a drone placed by changes of light, each synced three times,
    /// in the order found, reversed, and shuffled (the later ones from what the first remembered): the same places, methods
    /// and confidences every time.
    @MainActor static func syncSameTest() async {
        // The quick pick of the highest peaks (only the highest few hundred sorted) picks as sorting them all does.
        var state: UInt64 = 99
        var mismatched = 0
        for round in 0..<40 {
            let values = (0..<(round % 2 == 0 ? 6000 : 300_000)).map { _ -> Float in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Float((state >> 40) % (round % 3 == 0 ? 50 : 100_000)) / 100
            }
            var naive: [Int] = []
            for index in values.indices.sorted(by: { (values[$0], -$0) > (values[$1], -$1) }) {
                if naive.count == 8 { break }
                if naive.allSatisfy({ abs($0 - index) > (naive.count < 5 ? 3 : 8) }) { naive.append(index) }
            }
            if CameraSync.topPeaks(values, count: 5, apart: 3, more: 3, further: 8) != naive { mismatched += 1 }
        }
        check("same: the highest peaks picked quickly are the ones a full sort picks", mismatched == 0, "\(mismatched) of 40")
        await syncAdversarialTest(same: true)
        guard let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg"), let ffprobe = AppDelegate.shared?.manager.tool("ffprobe") else {
            return check("same: ffmpeg", false, "no ffmpeg")
        }
        await lightShow(ffmpeg: ffmpeg, ffprobe: ffprobe, same: true)
    }

    /// What a sync came out as, clip by clip (by name), to compare runs.
    static func syncSignature(_ cameras: [SyncCamera]) -> [String] {
        cameras.flatMap(\.clips).map { clip in
            [clip.name, clip.start.map { String(format: "%.6f", $0) } ?? "-", clip.method?.rawValue ?? "-", String(format: "%.4f %.9f", clip.confidence, clip.drift),
             clip.missed?.rawValue ?? "-", clip.rough.map { String(format: "%.3f", $0) } ?? "-", clip.clockFrom ?? "-"].joined(separator: " ")
        }.sorted()
    }

    /// The same cameras in another order: each one's clips and the cameras reversed (seed 0), else shuffled by `seed`.
    static func reordered(_ cameras: [SyncCamera], seed: UInt64) -> [SyncCamera] {
        guard seed != 0 else { return cameras.reversed().map { camera in var camera = camera; camera.clips.reverse(); return camera } }
        var state = seed
        func next(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(n, 1)))
        }
        func shuffled<T>(_ list: [T]) -> [T] {
            var list = list
            for k in stride(from: list.count - 1, to: 0, by: -1) { list.swapAt(k, next(k + 1)) }
            return list
        }
        return shuffled(cameras.map { camera in var camera = camera; camera.clips = shuffled(camera.clips); return camera })
    }

    /// Syncs `cameras` twice more (reversed, then shuffled) with `sync`, and checks each comes out as `first` did.
    static func checkSame(_ name: String, first: [SyncCamera], cameras: [SyncCamera], sync: ([SyncCamera]) async -> [SyncCamera]) async {
        let want = syncSignature(first)
        // (In full, to hold against another launch's: run it again and compare these lines.)
        for line in want { note("same: \(name): \(line)") }
        var differ: [String] = []
        for seed: UInt64 in [0, 7] {
            let got = syncSignature(await sync(reordered(cameras, seed: seed)))
            differ += zip(want, got).filter { $0 != $1 }.map { "\($0) ≠ \($1)" } + (want.count == got.count ? [] : ["\(got.count) clips, not \(want.count)"])
        }
        check("same: \(name): three runs, in any order, the same", differ.isEmpty, differ.prefix(4).joined(separator: "; "))
    }
}
