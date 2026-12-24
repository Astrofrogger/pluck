import Foundation

/// The export's whole frames: each main-line clip starts on the first frame the viewer shows it on. (Rounded clip by clip, every
/// cut off the frame grid, as a blade cut or a beat is, made its clip longer: later cuts slid, and the sound waited in silence.)
struct ProjectFrames {
    struct Segment {
        /// Its first frame on the timeline (with a transition's extra frames), and how many it has.
        var first: Int
        var count: Int
        /// How many of them are shared with the clip before (a transition).
        var blend: Int
        /// Seconds from its first frame to the clip's own start (below zero: the clip starts between two frames), and past its end.
        var before: Double
        var after: Double
    }

    /// The rate ffmpeg is given, exact (30000/1001, not 29.97).
    let fps: Double
    /// Either side of each cut in seconds, as the viewer has it; none when the transition is shorter than a frame.
    private(set) var overlap: [Double]
    private(set) var segments: [Segment] = []

    init(_ clips: [ProjectClip], lengths: [String: Double], fps: Double) {
        self.fps = Self.exact(fps)
        overlap = ProjectModel.dissolveOverlaps(clips, lengths: lengths)
        var at = 0.0
        for (k, clip) in clips.enumerated() {
            let shared = overlap[k] > 0 ? frame(at + overlap[k]) - frame(at - overlap[k]) : 0
            if shared == 0 { overlap[k] = 0 }
            let end = at + clip.length, next = k + 1 < clips.count ? overlap[k + 1] : 0
            var segment = segment(from: at, to: end, before: overlap[k], after: next)
            segment.blend = shared
            segments.append(segment)
            at = end
        }
    }

    /// The first frame at or after a time (a hair before counts: times add up with rounding).
    func frame(_ seconds: Double) -> Int { Self.frame(seconds, fps) }
    static func frame(_ seconds: Double, _ fps: Double) -> Int { Int((seconds * fps - 0.001).rounded(.up)) }

    static func exact(_ fps: Double) -> Double {
        let parts = EditorRenderSettings.rate(fps).split(separator: "/").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] / parts[1] : parts.first ?? fps
    }

    /// A stretch of the timeline in whole frames (a picture on a track too).
    func segment(from start: Double, to end: Double, before: Double = 0, after: Double = 0) -> Segment {
        let first = frame(start - before), last = max(frame(end + after), first)
        return Segment(first: first, count: last - first, blend: 0, before: start - Double(first) / fps, after: Double(last) / fps - end)
    }
}
