import Accelerate
import SwiftUI

// The fast review of Sync Cameras: the clips to check as a queue (Return confirms and goes on), the sound a clip was matched
// against shown over its own, one honest bar while syncing, and the clips already sure opened in Edit before the run ends.

extension CameraSyncModel {
    /// The bar only ever grows: a later matching round reports less than the one before.
    static func grown(_ old: Double, _ new: Double) -> Double { max(old, min(max(new, 0), 1)) }

    static func stageWord(_ stage: Stage?) -> String {
        switch stage {
        case .reading: String(localized: "Reading")
        case .matching: String(localized: "Matching")
        default: String(localized: "Listening")
        }
    }

    // MARK: Review queue

    /// The placed clips Pluck wasn't sure of, by place on the timeline: what is gone through, checked or not.
    var reviewSet: [SyncClip] {
        shown.flatMap(\.clips).filter { $0.start != nil && $0.confidence < 0.7 && $0.method != nil }.sorted { $0.start! < $1.start! }
    }
    /// Those not confirmed, locked or set by hand yet.
    var toCheck: [SyncClip] { reviewSet.filter { $0.quality != .good } }
    /// The clip the queue is at, counted from 1: the selected one's place in it, else after those done.
    var reviewPosition: Int {
        let all = reviewSet
        if let selected, let index = all.firstIndex(where: { $0.id == selected }) { return index + 1 }
        return all.count - toCheck.count + 1
    }
    var notSynced: Int { shown.flatMap(\.clips).filter { $0.start == nil }.count }
    var slateOff: Int { shown.flatMap(\.clips).filter { $0.slateOff != nil }.count }

    /// The next clip to check after a place (or the selected clip), wrapping round; nil when none are left.
    func next(after id: UUID?, forward: Bool = true) -> SyncClip? {
        let queue = toCheck
        guard !queue.isEmpty else { return nil }
        let from = id.flatMap { id in clips.first { $0.id == id }?.start } ?? (forward ? -Double.infinity : .infinity)
        if forward { return queue.first { $0.start! > from && $0.id != id } ?? queue.first { $0.id != id } ?? queue.first }
        return queue.last { $0.start! < from && $0.id != id } ?? queue.last { $0.id != id } ?? queue.last
    }

    /// A clip chosen (nil: none): the viewer goes to its camera and to a moment it can be checked at, with what is heard as set.
    func select(_ id: UUID?, cue: Bool = true) {
        selected = id
        guard let id, let clip = clips.first(where: { $0.id == id }) else { return }
        applyHear()
        guard cue else { return }
        if let camera = cameras.first(where: { $0.clips.contains { $0.id == id } }), camera.clips.contains(where: \.hasVideo) { angle = camera.id }
        if let moment = cuePoint(clip) { playhead = moment }
    }

    /// Where a clip is best checked: the middle of where it and its reference both have sound, else the middle of the clip.
    func cuePoint(_ clip: SyncClip) -> Double? {
        guard let start = clip.start ?? clip.rough else { return nil }
        let end = start + clip.duration
        if clip.start != nil, let reference = reference(for: clip), let other = reference.clip.start, let otherEnd = reference.clip.end {
            let a = max(start, other), b = min(end, otherEnd)
            if b > a { return (a + b) / 2 }
        }
        return (start + end) / 2
    }

    /// Confirmed: checked by eye and right. It counts as sure, keeps how it was placed, and holds where it is; on to the next.
    func confirmSelected() {
        guard let id = selected, let clip = clips.first(where: { $0.id == id }), clip.start != nil else { return }
        guard record() else { return }
        edit(id) { $0.confirmed = true; $0.locked = true }
        if let following = next(after: id) { select(following.id) }
    }

    /// The nudge keys act on the clip chosen, never on whichever one is under the playhead.
    func nudgeSelected(_ frames: Int) {
        guard let id = selected else { return }
        nudge(id, frames: frames)
    }

    func goToNext(forward: Bool = true) {
        if let clip = next(after: selected, forward: forward) { select(clip.id) }
    }

    // MARK: Evidence

    struct Reference { var camera: SyncCamera; var clip: SyncClip; var recorder: Bool }

    /// The sound a clip is held against: the recorder's, or with none the master camera's (never another camera's by choice),
    /// the clip of it that overlaps most; one that is sure first.
    func reference(for clip: SyncClip) -> Reference? {
        guard let start = clip.start, let end = clip.end else { return nil }
        let all = shown
        let own = all.first { $0.clips.contains { $0.id == clip.id } }?.id
        func overlap(_ other: SyncClip) -> Double {
            guard let s = other.start, let e = other.end else { return 0 }
            return min(end, e) - max(start, s)
        }
        func best(_ camera: SyncCamera) -> SyncClip? {
            let heard = camera.clips.filter { $0.hasAudio && $0.id != clip.id && overlap($0) > 0.5 }
            return heard.filter { $0.quality == .good }.max { overlap($0) < overlap($1) } ?? heard.max { overlap($0) < overlap($1) }
        }
        // With a recorder: its sound only (a gap in it says so). Without: the master camera's, else the next with most sound.
        let sound = all.filter(\.hasAudio)
        let order = sound.contains(where: \.isSoundRecorder) ? sound.filter(\.isSoundRecorder) : sound.sorted { $0.audioLength > $1.audioLength }
        for camera in order where camera.id != own {
            if let found = best(camera) { return Reference(camera: camera, clip: found, recorder: camera.isSoundRecorder) }
        }
        return nil
    }

    /// What is heard follows the choice: the clip's own sound, the reference's, or both.
    func applyHear() {
        guard hear != .this, let id = selected, let clip = clips.first(where: { $0.id == id }) else { soundFrom = nil; return }
        soundFrom = reference(for: clip)?.camera.id
    }

    func cycleHear() {
        let all = Hear.allCases
        hear = all[(all.firstIndex(of: hear)! + 1) % all.count]
        applyHear()
    }

    // MARK: Progress

    var placedCount: Int { shown.flatMap(\.clips).filter { $0.start != nil }.count }
    /// About how long is left, from how far the run is (after a tenth of it, and some seconds).
    var timeLeft: Double? {
        guard let runStart, progress >= 0.1 else { return nil }
        let elapsed = Date.now.timeIntervalSince(runStart)
        guard elapsed >= 8 else { return nil }
        return elapsed * (1 - progress) / progress
    }

    // MARK: Edit while syncing

    /// The clips already sure, opened in Edit while the sync goes on.
    func editSure() {
        let sure = shown.map { camera -> SyncCamera in var camera = camera; camera.clips = camera.clips.filter { $0.start != nil && $0.quality == .good }; return camera }
            .filter { !$0.clips.isEmpty }
        if let link = editLink, let project = ProjectStore.load(link.project) {
            StudioNavigator.shared.open(project)
            return
        }
        guard !sure.isEmpty else { return }
        let first = sure.flatMap(\.clips).compactMap(\.start).min() ?? 0
        let project = CameraSyncExport.project(sure, name: String(localized: "Synced Cameras"), first: first)
        ProjectStore.save(project)
        editLink = EditLink(project: project.id, first: first)
        StudioNavigator.shared.open(project)
    }

    /// Placed clips the Edit project made by `editSure` doesn't have yet (and those that start before it, which can't be added).
    func late(in project: Project) -> (add: [(camera: SyncCamera, clip: SyncClip)], before: Int) {
        guard let link = editLink, link.project == project.id else { return ([], 0) }
        let present = Set((project.tracks ?? []).flatMap { $0.items.map(\.path) })
        var add: [(SyncCamera, SyncClip)] = [], before = 0
        for camera in cameras {
            for clip in camera.clips where clip.start != nil && !present.contains(clip.path) {
                if clip.start! < link.first - 0.001 { before += 1 } else { add.append((camera, clip)) }
            }
        }
        return (add, before)
    }

    /// Adds them to their cameras' lanes, where they are placed; what is cut already isn't touched.
    @discardableResult
    func addLate(to model: ProjectModel) -> Int {
        let (add, _) = late(in: model.project)
        guard let link = editLink, !add.isEmpty else { return 0 }
        model.change { project in
            var tracks = project.tracks ?? []
            var media = project.media ?? []
            for (camera, clip) in add {
                var item = ProjectClip(path: clip.path, start: 0, end: clip.duration)
                item.at = clip.start! - link.first
                let kind: ProjectTrack.Kind = camera.isSoundRecorder ? .audio : .video
                if let index = tracks.firstIndex(where: { $0.name == camera.name && $0.kind == kind }) {
                    tracks[index].items.append(item)
                } else {
                    var track = ProjectTrack(kind: kind, name: camera.name)
                    track.items = [item]
                    tracks.append(track)
                }
                if !media.contains(clip.path) { media.append(clip.path) }
            }
            project.tracks = tracks
            project.media = media
        }
        return add.count
    }

    // MARK: Resolve

    /// A name for the timeline: the folder the footage is in and the day it was shot.
    var defaultTimelineName: String {
        let day = CameraSyncExport.setNames(CameraSyncExport.sets(cameras)).first
        let name = [CameraSync.saveFolder(cameras)?.lastPathComponent, day].compactMap { $0 }.joined(separator: " ")
        return name.isEmpty ? String(localized: "Synced Cameras") : name
    }

    /// Opens the Send panel and asks Resolve about its project, bins and version (once; a closed Resolve leaves the lists empty).
    func openSendPanel() {
        guard task == nil else { return }
        sendOpen.toggle()
        guard sendOpen, resolveInfo == nil else { return }
        Task { resolveInfo = try? await CameraSyncExport.resolveInfo() }
    }

    func sendToResolve(timeline name: String, newProject: String?) {
        guard task == nil else { return }
        problem = nil
        sendOpen = false
        let cameras = cameras, options = resolveOptions
        sending = true
        task = Task {
            status = String(localized: "Sending to DaVinci Resolve")
            do {
                let result = try await CameraSyncExport.sendToResolve(cameras, name: name, options: options, newProject: newProject)
                var lines: [String] = []
                if !result.timelines.isEmpty {
                    lines.append(String(localized: "In DaVinci Resolve: \(result.timelines.formatted(.list(type: .and))), \(result.placed) of \(result.asked) placed"))
                }
                if !result.multicams.isEmpty {
                    let names = result.multicams.formatted(.list(type: .and))
                    lines.append(result.timelines.isEmpty ? String(localized: "Multicam clip: \(names), \(result.placed) of \(result.asked) placed")
                        : String(localized: "Multicam clip: \(names)"))
                }
                if !result.failed.isEmpty { lines.append(String(localized: "DaVinci Resolve didn’t make a multicam clip.")) }
                if !result.oneCamera.isEmpty { lines.append(CameraSyncExport.oneCameraText(result.oneCamera)) }
                done = lines.joined(separator: "\n")
                resolveSent = true
                resolveInfo = nil
                if let folder = CameraSync.saveFolder(cameras) { writeReport(cameras, beside: folder.appendingPathComponent(name)) }
                else if cameras.flatMap(\.clips).contains(where: { CameraSync.onCard($0.file.deletingLastPathComponent()) }) {
                    done = [done, String(localized: "On a camera card: nothing is saved there. Offload it first to keep the sync and its report.")].compactMap { $0 }.joined(separator: "\n")
                }
            } catch is CancellationError {
                problem = String(localized: "Stopped. What was sent so far stays in DaVinci Resolve.")
                resolveInfo = nil
            } catch {
                problem = error.localizedDescription
            }
            finish()
        }
    }
}

// MARK: - Views

/// A key as the review row names it.
struct KeyCap: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(.system(size: 10, design: .monospaced)).foregroundStyle(Design.Studio.textQuiet)
            .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Design.Studio.line, lineWidth: 1) }
    }
}

/// The waveform of a clip over the sound it was matched against, a few seconds round the playhead, lined up as placed, and how
/// many frames apart the two sound (the nudge that would line them up).
struct SyncEvidence: View {
    let model: CameraSyncModel
    let clip: SyncClip
    let reference: CameraSyncModel.Reference?
    @Binding var shown: Curves?
    static let window = 6.0

    struct Curves: Equatable {
        var clip: [Float]
        var reference: [Float]
        /// The reference's sound later than the clip's by this many seconds at best (nil: nothing to compare).
        var lag: Double?
        var from: Double
    }

    private var second: Int { Int(model.playhead.rounded(.down)) }
    private var key: String { "\(clip.id)|\(reference?.clip.id.uuidString ?? "-")|\(second)|\(clip.start ?? 0)" }

    /// The offset in frames of `rate`, signed ("+0 f").
    static func offsetText(_ lag: Double?, rate: Double) -> String {
        guard let lag else { return "–" }
        let frames = Int((lag * rate).rounded())
        return (frames >= 0 ? "+" : "−") + "\(abs(frames)) f"
    }

    var body: some View {
        Canvas { context, size in
            let from = shown?.from ?? Double(second) - Self.window / 2
            let rows: [(curve: [Float]?, colour: Color)] = [(shown?.clip, Design.Studio.warn), (shown?.reference, Design.Studio.good)]
            let rowHeight = size.height / 2
            for (number, row) in rows.enumerated() {
                guard let curve = row.curve, !curve.isEmpty else { continue }
                let pitch = size.width / CGFloat(curve.count), middle = rowHeight * (CGFloat(number) + 0.5)
                for (i, value) in curve.enumerated() where value > 0.01 {
                    let h = max(CGFloat(value) * rowHeight * 0.62, 1)
                    context.fill(Path(roundedRect: CGRect(x: CGFloat(i) * pitch, y: middle - h, width: max(pitch * 0.6, 1.2), height: 2 * h), cornerRadius: 1),
                                 with: .color(row.colour.opacity(0.75)))
                }
            }
            let x = size.width * CGFloat((model.playhead - from) / Self.window)
            if x >= 0, x <= size.width {
                context.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(Design.Studio.bad))
            }
        }
        .overlay(alignment: .topLeading) {
            Text(verbatim: model.shown.first { $0.clips.contains { $0.id == clip.id } }.map { $0.name + " · " + clip.file.deletingPathExtension().lastPathComponent } ?? clip.name)
                .font(.system(size: 10)).foregroundStyle(Design.Studio.textQuiet)
        }
        .overlay(alignment: .leading) {
            if let reference {
                Text(verbatim: reference.camera.name + " · " + reference.clip.file.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 10)).foregroundStyle(Design.Studio.textQuiet).offset(y: 16)
            } else if clip.hasAudio {
                Text("No sound to compare with").font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let reference, !reference.recorder {
                Text("No recorder: compared with the master camera’s sound").font(.system(size: 10)).foregroundStyle(Design.Studio.textFaint)
            }
        }
        .task(id: key) {
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled { return }
            shown = await Self.read(model: model, clip: clip, reference: reference, second: second)
        }
    }

    /// The window's loudness curves (150 steps over `window` seconds, each scaled to its own loudest) and the lag between them.
    static func read(model: CameraSyncModel, clip: SyncClip, reference: CameraSyncModel.Reference?, second: Int) async -> Curves? {
        guard let reference, let ffmpeg = AppDelegate.shared?.manager.tool("ffmpeg") else { return nil }
        let from = Double(second) - window / 2, to = from + window
        func samples(_ clip: SyncClip) async -> [Float] {
            let rate = Int(AudioFeatures.sampleRate)
            var out = [Float](repeating: 0, count: Int(window) * rate)
            // (A camera moved for its sound delay hears late: its sound is drawn where it was heard, so the curves still line up.)
            guard clip.hasAudio, let placed = clip.start, let placedEnd = clip.end else { return out }
            let start = placed - (clip.soundShift ?? 0), end = placedEnd - (clip.soundShift ?? 0)
            let a = max(from, start), b = min(to, end)
            guard b - a > 0.05 else { return out }
            let file = RawFormats.isRawVideo(clip.file) ? (model.cache.sound(clip) ?? clip.file) : clip.file
            // shortcut: the sound counted from the picture's first frame (its small start offset ignored), enough to see a place by.
            let local = (a - start) / (1 + clip.drift)
            var map = clip.soundMap
            if map == nil { map = await Task.detached { AudioFeatures.everyTrack(of: file, ffmpeg: ffmpeg) }.value }
            guard let read = try? await AudioFeatures.samples(of: file, ffmpeg: ffmpeg, from: local, duration: (b - a) / (1 + clip.drift), map: map) else { return out }
            let offset = Int(((a - from) * Double(rate)).rounded())
            for (i, v) in read.enumerated() where offset + i < out.count && offset + i >= 0 { out[offset + i] = v }
            return out
        }
        async let mine = samples(clip), other = samples(reference.clip)
        let a = await mine, b = await other
        guard !Task.isCancelled else { return nil }
        return Curves(clip: envelope(a, steps: 150), reference: envelope(b, steps: 150), lag: lag(a, b), from: from)
    }

    /// Loudness in `steps` equal parts, the loudest 1.
    static func envelope(_ samples: [Float], steps: Int) -> [Float] {
        guard samples.count >= steps else { return [] }
        let size = samples.count / steps
        var curve = (0..<steps).map { vDSP.rootMeanSquare(samples[($0 * size)..<(($0 + 1) * size)]) }
        let loudest = curve.max() ?? 0
        if loudest > 1e-5 { curve = curve.map { $0 / loudest } } else { curve = [Float](repeating: 0, count: steps) }
        return curve
    }

    /// How much later (seconds) the second's loudness curve repeats the first's, within ±0.2 s (4 ms steps); nil when either is silent.
    static func lag(_ a: [Float], _ b: [Float]) -> Double? {
        let rate = AudioFeatures.sampleRate, step = Int(rate * 0.004)
        func curve(_ x: [Float]) -> [Float] {
            let n = x.count / step
            var c = (0..<n).map { vDSP.rootMeanSquare(x[($0 * step)..<(($0 + 1) * step)]) }
            let mean = vDSP.mean(c)
            c = c.map { $0 - mean }
            return c
        }
        let p = curve(a), q = curve(b)
        guard p.count == q.count, p.count > 120, (vDSP.maximumMagnitude(p) > 1e-5), (vDSP.maximumMagnitude(q) > 1e-5) else { return nil }
        var best = (lag: 0, score: -Float.infinity)
        for lag in -50...50 {
            var sum: Float = 0
            let lo = max(0, -lag), hi = min(p.count, q.count - lag)
            guard hi - lo > 60 else { continue }
            for i in lo..<hi { sum += p[i] * q[i + lag] }
            if sum > best.score { best = (lag, sum) }
        }
        return Double(best.lag) * 0.004
    }
}

/// The Edit media panel after "Edit Sure Clips": when the sync has ended, the clips placed since, to add or review.
struct SyncLateBanner: View {
    let model: ProjectModel
    @State private var sync = CameraSyncModel.shared

    var body: some View {
        if let link = sync.editLink, link.project == model.project.id, !sync.running {
            let (add, before) = sync.late(in: model.project)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    StudioChip(text: Text("Sync done"), symbol: "checkmark", colour: Design.Studio.good, tinted: true)
                    Spacer(minLength: 0)
                }
                if add.isEmpty && before == 0 {
                    Text("Every placed clip is in this edit").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                } else {
                    Text("\(add.count) more clips · \(add.filter { $0.clip.quality != .good }.count) to check").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                    if before > 0 { Text("\(before) start before this edit and can’t be added").font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint) }
                }
                HStack(spacing: 8) {
                    Button("Review") { StudioNavigator.shared.open(windowID: "syncCameras") }.buttonStyle(StudioFlatButtonStyle())
                    Button("Add") { sync.addLate(to: model) }.buttonStyle(StudioFlatButtonStyle(prominent: true)).disabled(add.isEmpty)
                }
            }
            .padding(12)
            .studioBox()
            .padding(.horizontal, Design.Sidebar.inset)
            .padding(.top, Design.Spacing.controls)
        }
    }
}
