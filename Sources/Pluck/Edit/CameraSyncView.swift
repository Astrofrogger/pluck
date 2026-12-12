import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// What Sync Cameras is working on: the cameras and their clips, kept while other pages are open.
@MainActor @Observable
final class CameraSyncModel {
    static let shared = CameraSyncModel()

    var cameras: [SyncCamera] = [] { didSet { if cameras != oldValue { keep() } } }
    /// Clips added after others were placed (a card added later, a saved sync reopened): Sync places
    /// only them, against what's placed.
    var fresh: Set<UUID> = []
    var share = 0.0
    var status: String?
    var problem: String?
    var done: String? { didSet { if done == nil { resolveSent = false } } }
    /// What `done` says was sent to Resolve: the notice then offers to show it.
    var resolveSent = false
    var selected: UUID?
    /// What a sync said of its places in words (the same as `problem` right after it): drawn as chips in the review row, not as a notice.
    var summaryText: String?
    /// What is heard while playing a clip: its own sound, the recorder's (or master camera's), or both together.
    var hear: Hear = .this
    enum Hear: String, CaseIterable { case this, sound, both }
    /// A sync is running (not only reading): the one bar over the whole run, which only grows (see `grown`).
    var syncing = false
    var progress = 0.0
    var runStart: Date?
    /// The Edit project opened while syncing ("Edit Sure Clips"): its media panel offers the clips placed since.
    var editLink: EditLink?
    struct EditLink: Equatable { var project: UUID; var first: Double }
    /// The Send to DaVinci Resolve panel, its remembered choices, and what Resolve said when it opened.
    var sendOpen = false
    var resolveOptions = ResolveSendOptions.load()
    var resolveInfo: ResolveInfo?
    /// Sound before timecode, for a shoot whose timecode can't be trusted.
    var audioFirst = false
    /// Sent to Resolve with a sound recorder's sound as the main sound, the cameras' sound on tracks below, turned off.
    var recorderFirst = true
    var hasRecorder: Bool { cameras.contains { $0.isSoundRecorder && $0.clips.contains { $0.start != nil } } }
    /// Timecode shown on camera (a slate, a phone's timecode app, burned-in): looked for through each clip's first and last 10 s.
    var shownTimecode = false {
        didSet {
            guard shownTimecode != oldValue else { return }
            // (Undo and Redo too: a clip they bring back is read again.)
            func unread(_ cameras: inout [SyncCamera]) { for c in cameras.indices { for i in cameras[c].clips.indices { cameras[c].clips[i].slateChecked = false } } }
            unread(&cameras)
            for k in history.indices { unread(&history[k]) }
            for k in future.indices { unread(&future[k]) }
        }
    }
    /// Proxies of clips that are here as originals: not synced, not sent.
    var proxiesLeftOut: [CameraSync.Probe] = []
    /// While syncing: the places found so far (shown as they come), the clips being listened to, and what just happened.
    var live: [UUID: SyncClip] = [:]
    var listening: Set<UUID> = []
    var liveLine: String?
    var stage: Stage?
    enum Stage: Int, CaseIterable { case reading, listening, matching }
    /// The angle viewer: the moment on the timeline, the camera shown, and the camera heard (nil: the one shown).
    var playhead = 0.0
    var angle: UUID?
    var soundFrom: UUID?
    /// How the cameras were before each nudge or move, for Undo, and after each undone, for Redo (none recorded while syncing).
    private(set) var history: [[SyncCamera]] = []
    private(set) var future: [[SyncCamera]] = []
    var task: Task<Void, Never>?
    /// Dropped while clips were still being read: read right after (a second drop used to report ffmpeg missing).
    @ObservationIgnored private var pending: [(urls: [URL], items: [(file: URL, root: URL)]?, cards: [String: String])] = []
    @ObservationIgnored let cache = SyncCache()
    /// The running sync's events (a stopped run's late ones are dropped).
    @ObservationIgnored private var currentBuffer: LiveBuffer?
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// Proxies being made for the synced clips (see makeProxies): what's happening, and the offer closed.
    var proxyLine: String?
    var proxyOfferClosed = false
    @ObservationIgnored private var proxyTask: Task<Void, Never>?

    var running: Bool { task != nil }
    /// The cameras as drawn: while syncing, with the places found so far.
    var shown: [SyncCamera] {
        guard !live.isEmpty else { return cameras }
        return cameras.map { camera in
            var camera = camera
            for i in camera.clips.indices { if let found = live[camera.clips[i].id] { camera.clips[i] = found } }
            return camera
        }
    }
    var rate: Double { CameraSyncExport.rate(cameras) }
    var synced: Bool { cameras.contains { $0.clips.contains { $0.start != nil } } }
    var clips: [SyncClip] { cameras.flatMap(\.clips) }

    var ffmpeg: String? { AppDelegate.shared?.manager.tool("ffmpeg") }
    private var ffprobe: String? { AppDelegate.shared?.manager.tool("ffprobe") }

    /// Reads what was dropped and groups it into cameras (with what's here already: it's grouped again together).
    /// `items`: the files themselves, each with the folder its camera's folder is in (an offload's checked files); `cards`: a card folder → its camera's name.
    func add(_ urls: [URL], items: [(file: URL, root: URL)]? = nil, cards: [String: String] = [:]) {
        guard let ffprobe else { problem = Converting.Failure.noFFmpeg.localizedDescription; return }
        guard task == nil else { pending.append((urls, items, cards)); return }
        problem = nil
        done = nil
        // (Proxies set aside aren't read again either.)
        let known = clips + proxiesLeftOut.map(\.clip)
        task = Task {
            status = String(localized: "Reading the clips")
            stage = .reading
            let found = await Task.detached { items ?? CameraSync.files(in: urls) }.value
            // A sync saved beside this media, when nothing's here yet: reopened, the new clips added to it.
            var known = known, reopened = false
            if self.cameras.isEmpty, let saved = await Task.detached(operation: {
                CameraSync.savedSync(dropped: urls, found: found.map(\.file)).map { CameraSync.refreshed($0, ffprobe: ffprobe) }
            }).value {
                reopened = true
                audioFirst = saved.audioFirst ?? false
                shownTimecode = saved.shownTimecode ?? false
                self.cameras = saved.cameras
                known += saved.cameras.flatMap(\.clips)
                done = String(localized: "Reopened the saved sync")
            }
            let here = Set(known.map(\.path)), new = found.filter { !here.contains($0.file.path) }
            // Several read at once (fewer on a share: its disks seek for each), in the order found.
            let width = new.first.map { SoundCopy.isRemote($0.file) } == true ? min(4, CameraSync.width) : CameraSync.width
            let read = CameraSync.Counter()
            let reads = await CameraSync.each(new, width: width) { item -> CameraSync.Probe? in
                if Task.isCancelled { return nil }
                let probe = CameraSync.probe(item.file, root: item.root, ffprobe: ffprobe)
                let number = read.next() + 1
                await MainActor.run { self.share = Double(number) / Double(new.count) }
                return probe
            }
            guard !Task.isCancelled else { return }
            var probes = reads.compactMap { $0 }
            // A clip that can't be read (damaged, or a raw format this Mac's decoder doesn't open) is said, not skipped in silence;
            // its proxy then stays as the clip.
            let unreadable = zip(new, reads).filter { $0.1 == nil }.map(\.0.file)
            let before = self.cameras, wasSynced = synced
            probes = leaveOutProxies(probes, reopened: reopened, unreadable: Set(unreadable.map { CameraSync.baseName(SyncClip(path: $0.path)).name }))
            // New clips join the camera they belong to; the rest make new cameras.
            var cameras = self.cameras
            var grouped = CameraSync.group(probes)
            CameraSync.name(&grouped, cards: cards)
            for camera in grouped {
                if let index = cameras.firstIndex(where: { $0.key == camera.key }) { cameras[index].clips += camera.clips } else { cameras.append(camera) }
            }
            // Undo would take the new clips away again (or bring back one just set aside as a proxy).
            if cameras != before { history = []; future = [] }
            if wasSynced { fresh.formUnion(probes.map(\.clip.id)) }
            self.cameras = cameras
            if found.isEmpty { problem = String(localized: "No clips in what was dropped.") }
            else if !unreadable.isEmpty {
                let names = unreadable.prefix(5).map(\.lastPathComponent).joined(separator: ", ") + (unreadable.count > 5 ? "…" : "")
                problem = String(localized: "Couldn’t read: \(names)")
            }
            finish()
        }
    }

    /// An offload's cards (see CameraSync.offloadItems): only its files whose checksum passed.
    func add(offload job: OffloadJob) {
        let (items, cards) = CameraSync.offloadItems(job)
        guard !items.isEmpty else { problem = String(localized: "No checked clips in this offload."); return }
        add([], items: items, cards: cards)
    }

    /// Proxies whose original is here too are left out (kept aside, played instead of the original), and with
    /// originals here so is a new clip that is surely a proxy (in a proxy folder, or two signs of one) though its
    /// original isn't; proxies alone stay, marked. Clips already here that turn out to be proxies of new ones move aside too
    /// (`reopened`: and those of a saved sync that are surely proxies).
    private func leaveOutProxies(_ probes: [CameraSync.Probe], reopened: Bool = false, unreadable: Set<String> = []) -> [CameraSync.Probe] {
        let all = clips + probes.map(\.clip)
        let (pairs, out) = CameraSync.setAside(here: clips, new: probes.map(\.clip), reopened: reopened, unreadable: unreadable)
        let paths = Dictionary(all.map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
        var proxyOf: [UUID: String] = [:]
        for (proxy, original) in pairs where proxyOf[original] == nil { proxyOf[original] = paths[proxy] }
        for c in cameras.indices {
            for clip in cameras[c].clips where out.contains(clip.id) {
                proxiesLeftOut.append(CameraSync.Probe(clip: clip, root: clip.file.deletingLastPathComponent()))
            }
            cameras[c].clips.removeAll { out.contains($0.id) }
            for i in cameras[c].clips.indices { if let proxy = proxyOf[cameras[c].clips[i].id] { cameras[c].clips[i].proxy = proxy } }
        }
        cameras.removeAll { $0.clips.isEmpty }
        proxiesLeftOut += probes.filter { out.contains($0.clip.id) }
        return probes.filter { !out.contains($0.clip.id) }.map { probe in
            var probe = probe
            probe.clip.proxy = proxyOf[probe.clip.id]
            probe.clip.isProxy = CameraSync.proxyLook(probe.clip) > 0
            return probe
        }
    }

    /// The proxies left out, back in as cameras of their own.
    func includeProxies() {
        guard task == nil else { return }
        history = []
        future = []
        cameras += CameraSync.group(proxiesLeftOut)
        proxiesLeftOut = []
    }

    /// Syncs everything not locked, or only `only` (everything else stays where it is).
    func sync(only: UUID? = nil) {
        guard task == nil, proxyTask == nil, let ffmpeg else { if ffmpeg == nil { problem = Converting.Failure.noFFmpeg.localizedDescription }; return }
        problem = nil
        summaryText = nil
        done = nil
        live = [:]
        listening = []
        stage = .listening
        syncing = true
        progress = 0
        runStart = .now
        var input = cameras
        // One clip, or the clips added since: the others held where they are for this run.
        let held = Self.held(clips, only: only, fresh: fresh)
        for c in input.indices { for i in input[c].clips.indices where held.contains(input[c].clips[i].id) { input[c].clips[i].locked = true } }
        if let only { for c in input.indices { for i in input[c].clips.indices where input[c].clips[i].id == only { input[c].clips[i].locked = false } } }
        let cache = cache, audioFirst = audioFirst, shownTimecode = shownTimecode
        let buffer = LiveBuffer()
        currentBuffer = buffer
        // What's found is shown about ten times a second, not on every event.
        let flusher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                self?.apply(buffer.take(), from: buffer)
            }
        }
        let slates = String(localized: "Looking for timecode slates")
        task = Task {
            status = String(localized: "Listening")
            var result = await CameraSync.sync(input, options: .init(ffmpeg: ffmpeg, sound: { cache.sound($0) }, piece: { cache.piece($0) }, cache: cache, audioFirst: audioFirst,
                                                                     shownTimecode: shownTimecode, live: { buffer.add(.event($0)) }, ffprobe: ffprobe, inParts: { cache.worthParts($0) })) { share, text in
                buffer.add(.progress(share, text == slates ? .reading : share < 0.4 ? .listening : .matching, text))
            }
            flusher.cancel()
            apply(buffer.take(), from: buffer)
            for c in result.indices { for i in result[c].clips.indices where held.contains(result[c].clips[i].id) { result[c].clips[i].locked = false } }
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.5)) { cameras = result }
            if only == nil { fresh = [] }
            history = []
            future = []
            let missed = result.flatMap(\.clips).filter { $0.start == nil }.count
            var problems: [String] = []
            if missed > 0 { problems.append(String(localized: "Not synced: \(missed). Nudge them into place, or check they’re from this event.")) }
            // (Why, for the first few.)
            for (clip, why) in result.flatMap(\.clips).compactMap({ clip in (clip.missed.map(CameraSyncView.reason) ?? CameraSyncView.silentReason(clip)).map { (clip, $0) } }).prefix(6) {
                problems.append("\(clip.name): " + why)
            }
            let unsure = result.flatMap(\.clips).filter { $0.start != nil && $0.quality != .good }.count
            if unsure > 0 { problems.append(String(localized: "To check: \(unsure). Pluck isn’t sure of their place.")) }
            for clip in result.flatMap(\.clips) { if let off = clip.slateOff { problems.append("\(clip.name): " + String(localized: "Slate doesn't match: \(off) frames")) } }
            problem = problems.isEmpty ? nil : problems.joined(separator: "\n")
            summaryText = problem
            // Cameras whose timecode the sound moved.
            let moved = result.compactMap { camera -> String? in
                guard let clip = camera.clips.first(where: { $0.method == .timecodeOffset }), let start = clip.start, let tc = clip.timecode else { return nil }
                return "\(camera.name): " + String(localized: "timecode \(start - tc, format: .number.precision(.fractionLength(2)).sign(strategy: .always())) s from sound")
            }
            if !moved.isEmpty { done = moved.joined(separator: "\n") }
            finish()
        }
    }

    /// The placed clips a sync leaves where they are: all but `only`, or all but the fresh ones (none: a full sync).
    static func held(_ clips: [SyncClip], only: UUID?, fresh: Set<UUID>) -> Set<UUID> {
        // (A clip without sound held by hand, a drone's: nothing but the places the others have ties a new sync to it. They stay.)
        let tied = clips.contains { $0.locked && $0.start != nil && !$0.hasAudio }
        let keep: (SyncClip) -> Bool = only != nil ? { $0.id != only } : { tied || (!fresh.isEmpty && !fresh.contains($0.id)) }
        // (Only sure places are held: an unsure one isn't something to match the new cards against.)
        return Set(clips.filter { $0.start != nil && !$0.locked && $0.quality == .good && keep($0) }.map(\.id))
    }

    /// Saved beside the media a moment after a change, once something is placed (see SyncSave).
    private func keep() {
        guard synced else { return }
        saving?.cancel()
        let save = SyncSave(cameras: cameras, audioFirst: audioFirst, shownTimecode: shownTimecode)
        saving = Task.detached {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            try? CameraSync.save(save)
        }
    }

    func stop() {
        pending = []
        task?.cancel()
        finish()
    }

    func finish() {
        task = nil
        currentBuffer = nil
        status = nil
        share = 0
        syncing = false
        progress = 0
        runStart = nil
        live = [:]
        listening = []
        liveLine = nil
        stage = nil
        // What was dropped while busy (reading or syncing) is read now.
        if !pending.isEmpty {
            let next = pending.removeFirst()
            add(next.urls, items: next.items, cards: next.cards)
        }
    }

    /// What a sync reported since the last look.
    private func apply(_ events: [LiveBuffer.Item], from buffer: LiveBuffer) {
        guard task != nil, buffer === currentBuffer, !events.isEmpty else { return }
        for item in events {
            switch item {
            case .progress(let value, let stage, let text):
                share = value
                progress = Self.grown(progress, value)
                self.stage = stage
                if !text.isEmpty { status = text }
            case .event(.listening(let id)):
                listening.insert(id)
                if let camera = cameras.first(where: { $0.clips.contains { $0.id == id } }), let clip = camera.clips.first(where: { $0.id == id }) {
                    liveLine = Self.stageWord(stage) + " \(camera.name) · " + clip.file.deletingPathExtension().lastPathComponent
                }
            case .event(.heard(let id)): listening.remove(id)
            case .event(.placed(let clip)):
                live[clip.id] = clip
                if let camera = cameras.first(where: { $0.clips.contains { $0.id == clip.id } }) {
                    liveLine = Self.stageWord(stage) + " \(camera.name) · " + clip.file.deletingPathExtension().lastPathComponent
                }
            }
        }
    }

    func clear() {
        guard task == nil, proxyTask == nil else { return }
        history = []
        future = []
        angle = nil
        soundFrom = nil
        playhead = 0
        cameras = []
        fresh = []
        selected = nil
        proxiesLeftOut = []
        proxyOfferClosed = false
        audioFirst = false
        shownTimecode = false
        done = nil
        problem = nil
        cache.clear()
    }

    func edit(_ id: UUID, _ change: (inout SyncClip) -> Void) {
        for c in cameras.indices { for i in cameras[c].clips.indices where cameras[c].clips[i].id == id { change(&cameras[c].clips[i]) } }
    }

    /// Keeps how things are for Undo. Nothing can be changed while syncing: false then.
    func record() -> Bool {
        guard task == nil else { return false }
        history.append(cameras)
        if history.count > 100 { history.removeFirst() }
        future = []
        return true
    }

    var canUndo: Bool { task == nil && !history.isEmpty }
    var canRedo: Bool { task == nil && !future.isEmpty }

    func undo() {
        guard task == nil, let last = history.popLast() else { return }
        future.append(cameras)
        cameras = last
    }

    func redo() {
        guard task == nil, let next = future.popLast() else { return }
        history.append(cameras)
        cameras = next
    }

    /// Moves a clip by whole timeline frames, and holds it there.
    func nudge(_ id: UUID, frames: Int) {
        guard record() else { return }
        let rate = rate
        // Not synced yet: from where it's drawn, after its camera's synced clips.
        let camera = cameras.first { $0.clips.contains { $0.id == id } }
        var from = camera?.clips.compactMap(\.end).max().map { $0 + 2 } ?? clips.compactMap(\.start).min() ?? 0
        for clip in camera?.clips ?? [] where clip.start == nil { if clip.id == id { break }; from += clip.duration + 2 }
        // (A clip drawn at its clock's rough place starts from there, not from after the others.)
        if let rough = camera?.clips.first(where: { $0.id == id })?.rough { from = rough }
        edit(id) { clip in
            clip.start = (clip.start ?? from) + Double(frames) / rate
            clip.method = .manual
            clip.locked = true
        }
        followClock(id)
    }

    /// A clip placed by hand places its camera's others by their fine clock now (a drone's: every lens, as CameraSync.placeByClock
    /// does at the end of a sync), not on the next sync: those its clock placed before move with it, those not placed yet are
    /// placed (to check); one that then can't be is shown at its rough place.
    private func followClock(_ id: UUID) {
        guard let c = cameras.firstIndex(where: { $0.clips.contains { $0.id == id && $0.clockFine } }) else { return }
        var lane = [cameras[c]]
        for i in lane[0].clips.indices where lane[0].clips[i].method == .clock && !lane[0].clips[i].locked {
            (lane[0].clips[i].start, lane[0].clips[i].method, lane[0].clips[i].confidence, lane[0].clips[i].clockFrom) = (nil, nil, 0, nil)
        }
        CameraSync.placeByClock(&lane)
        cameras[c] = lane[0]
        for i in cameras[c].clips.indices { cameras[c].clips[i].rough = cameras[c].clips[i].start == nil ? CameraSync.clockHint(cameras, c, i, shared: true) : nil }
    }

    /// Moves a placed clip along the timeline (dragged), to a whole frame, and holds it there.
    func shift(_ id: UUID, by seconds: Double) {
        let frames = Int((seconds * rate).rounded())
        guard frames != 0, clips.contains(where: { $0.id == id && ($0.start != nil || $0.rough != nil) }) else { return }
        nudge(id, frames: frames)
    }

    func toggleLock(_ id: UUID) {
        guard record() else { return }
        edit(id) { $0.locked.toggle() }
    }

    /// Into another camera (nil: a camera of its own).
    func move(_ id: UUID, to camera: UUID?) {
        guard let from = cameras.firstIndex(where: { $0.clips.contains { $0.id == id } }),
              let clip = cameras[from].clips.first(where: { $0.id == id }), record() else { return }
        cameras[from].clips.removeAll { $0.id == id }
        if let camera, let to = cameras.firstIndex(where: { $0.id == camera }) {
            cameras[to].clips.append(clip)
            cameras[to].clips.sort { ($0.start ?? .infinity) < ($1.start ?? .infinity) }
        } else {
            cameras.append(SyncCamera(name: String(localized: "Camera \(cameras.count + 1)"), key: "own:" + UUID().uuidString, clips: [clip]))
        }
        cameras.removeAll { $0.clips.isEmpty }
    }

    func rename(_ camera: UUID, _ name: String) {
        guard task == nil, let index = cameras.firstIndex(where: { $0.id == camera }), !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        cameras[index].name = name
    }

    // MARK: Out

    private var name: String { String(localized: "Synced Cameras") }

    func saveFCPXML() {
        guard task == nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
        panel.nameFieldStringValue = name + ".fcpxml"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CameraSyncExport.fcpxml(cameras, name: name).write(to: url, atomically: true, encoding: .utf8)
            done = String(localized: "Saved \(url.lastPathComponent)")
            writeReport(cameras, beside: url.deletingPathExtension())
        } catch {
            problem = error.localizedDescription
        }
    }

    /// "<name> – Sync Report.html" next to `base` (an export's path without its extension).
    func writeReport(_ cameras: [SyncCamera], beside base: URL) {
        let url = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + " – " + String(localized: "Sync Report") + ".html")
        if (try? CameraSyncExport.report(cameras, name: base.lastPathComponent).write(to: url, atomically: true, encoding: .utf8)) != nil {
            done = [done, String(localized: "Report: \(url.lastPathComponent)")].compactMap { $0 }.joined(separator: "\n")
        }
    }

    // MARK: Proxies

    /// Synced picture clips with no proxy here.
    var needProxies: [SyncClip] { clips.filter { $0.start != nil && $0.hasVideo && !$0.isProxy && $0.proxy == nil && !CameraSync.onCard($0.file.deletingLastPathComponent()) } }

    /// Where a clip's proxy goes: a "Proxy" folder beside it, the original's name (where Resolve looks for proxies by itself).
    static func proxyFile(_ clip: SyncClip) -> URL {
        clip.file.deletingLastPathComponent().appendingPathComponent("Proxy", isDirectory: true)
            .appendingPathComponent(clip.file.deletingPathExtension().lastPathComponent + ".mov")
    }

    /// Proxies for the synced clips with Pluck's proxy maker (one at a time, a proxy already there kept); played instead of the originals once made.
    func makeProxies(_ format: OfficeProxies.Format) {
        guard proxyTask == nil, task == nil, let ffmpeg else { return }
        let wanted = needProxies, ffprobe = ffprobe
        guard !wanted.isEmpty else { return }
        problem = nil
        proxyTask = Task {
            var made = 0
            for (n, clip) in wanted.enumerated() where !Task.isCancelled {
                proxyLine = String(localized: "Making proxies: \(n + 1) of \(wanted.count)")
                let target = Self.proxyFile(clip)
                if await OfficeProxies.shared.makeOne(clip.file, to: target, format: format, ffmpeg: ffmpeg, ffprobe: ffprobe, progress: { _ in }) {
                    made += 1
                    edit(clip.id) { $0.proxy = target.path }
                }
            }
            proxyLine = nil
            proxyTask = nil
            done = String(localized: "Proxies made: \(made) of \(wanted.count)")
        }
    }

    func stopProxies() { proxyTask?.cancel() }

    func openInEdit() {
        guard task == nil else { return }
        let project = CameraSyncExport.project(cameras, name: name)
        ProjectStore.save(project)
        StudioNavigator.shared.open(project)
    }
}

/// Sync Cameras: every camera's clips on lanes, coloured by how sure the sync is; a clip chosen
/// shows beside another angle at the same moment, to nudge or lock.
struct CameraSyncView: View {
    @State private var model = CameraSyncModel.shared
    @State private var dropping = false
    @State private var zoom = 1.0
    @State private var showingProxies = false
    @State private var dragging: (id: UUID, dx: CGFloat)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Footage to add when the view appears (screenshot mode).
    @MainActor static var openFiles: [URL] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if model.cameras.isEmpty {
                    StudioEmptyState(symbol: "rectangle.stack.badge.play", title: "Drop camera cards or clips here",
                                     line: "Every camera and a sound recorder. Synced by timecode, sound and light flashes.",
                                     targeted: dropping, button: "Add Footage…", action: choose)
                        .padding(.vertical, 56)
                        .studioDropZone(targeted: dropping)
                }
                if model.status != nil { runRow }
                if let problem = model.problem, problem != model.summaryText { notice(problem, symbol: "exclamationmark.triangle", colour: Design.Studio.warn) }
                if let done = model.done { notice(done, symbol: "checkmark", colour: Design.Studio.good, showInResolve: model.resolveSent) }
                if !model.proxiesLeftOut.isEmpty { proxiesLine }
                if model.proxyLine != nil || (model.synced && !model.running && !model.proxyOfferClosed && !model.needProxies.isEmpty) { makeProxiesLine }
                // (While syncing the lanes, where the progress is, stay in view: no picture box over them.)
                if model.synced && !model.running { reviewRow }
                if !model.running, model.cameras.contains(where: { $0.clips.contains { $0.hasVideo && $0.start != nil } }) {
                    HStack(alignment: .top, spacing: 14) {
                        SyncAngleViewer(model: model).frame(width: 480)
                        if let id = model.selected, let clip = model.clips.first(where: { $0.id == id }) {
                            SyncClipInspector(model: model, clip: clip).id(clip.id)
                        } else {
                            Text("Pick a clip, or press N for the next one to check")
                                .font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint)
                                .frame(maxWidth: .infinity, minHeight: 376)
                                .studioBox()
                        }
                    }
                }
                if !model.cameras.isEmpty { lanes }
                StudioFootnote(text: "Runs on this Mac")
            }
            .frame(maxWidth: 1200)
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .studioPanel()
        .overlay { sendLayer }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            Task {
                var urls: [URL] = []
                for provider in providers { if let url = try? await provider.load(URL.self) { urls.append(url) } }
                if !urls.isEmpty { model.add(urls) }
            }
            return true
        }
        .onAppear {
            if !Self.openFiles.isEmpty { model.add(Self.openFiles); Self.openFiles = [] }
        }
    }

    /// The Send panel over the page: the rest dims, a click outside closes it. (Not a system popover: it is the page's own.)
    @ViewBuilder private var sendLayer: some View {
        if model.sendOpen {
            GeometryReader { geometry in
                ZStack(alignment: .topTrailing) {
                    // (Below the header: the Send button stays as it is.)
                    Color.black.opacity(0.42).padding(.top, 74).onTapGesture { model.sendOpen = false }
                    ResolveSendPanel(model: model, timelineName: Self.sendName ?? model.defaultTimelineName)
                        .background(alignment: .topTrailing) {
                            // The arrow towards the Send button.
                            RoundedRectangle(cornerRadius: 2).fill(Design.Studio.raised).frame(width: 12, height: 12)
                                .overlay(alignment: .topLeading) { Rectangle().fill(Design.Studio.line).frame(width: 12, height: 1) }
                                .rotationEffect(.degrees(45)).offset(x: -72, y: -6)
                        }
                        .padding(.top, 74)
                        .padding(.trailing, max(32, (geometry.size.width - 1200) / 2))
                }
            }
            .transition(.opacity)
        }
    }

    /// Reading the clips (before a sync): the stage, what is under way, the bar of that stage.
    private var readingRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PlumSpinner()
                if let stage = model.stage, stage != .reading || model.cameras.isEmpty == false {
                    stages(stage)
                }
                Text(model.liveLine ?? model.status ?? "").font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet).lineLimit(1)
                    .contentTransition(.opacity)
                Spacer()
                Button("Stop") { model.stop() }.buttonStyle(StudioFlatButtonStyle())
            }
            StudioProgress(share: stageShare)
        }
    }

    /// Syncing: how many are placed (and to check), about how long is left, one bar that only grows; Edit Sure Clips opens what is sure now.
    @ViewBuilder private var runRow: some View {
        if model.syncing {
            let placed = model.placedCount, total = model.clips.count
            let unsure = model.shown.flatMap(\.clips).filter { $0.start != nil && $0.method != nil && $0.confidence < 0.7 && $0.quality != .good }.count
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    PlumSpinner()
                    (Text("Placed \(placed)").foregroundStyle(Design.Studio.text).fontWeight(.medium) + Text(" of \(total) · ")
                        + Text("\(unsure) to check").foregroundStyle(Design.Studio.warn) + Self.left(model.timeLeft))
                        .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                    if let line = model.liveLine { Text(verbatim: line).font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint).lineLimit(1) }
                    Spacer()
                    Button("Stop") { model.stop() }.buttonStyle(StudioFlatButtonStyle())
                    Button("Edit Sure Clips") { model.editSure() }
                        .buttonStyle(StudioFlatButtonStyle(prominent: true, height: 32))
                        .disabled(!model.shown.flatMap(\.clips).contains { $0.start != nil && $0.quality == .good })
                        .help("Open the clips that are sure so far in Edit: the sync goes on")
                }
                StudioProgress(share: model.progress)
            }
        } else {
            readingRow
        }
    }

    /// " · about 3 min left" (nothing until it can be told).
    static func left(_ seconds: Double?) -> Text {
        guard let seconds else { return Text(verbatim: "") }
        let minutes = Int((seconds / 60).rounded(.up))
        return seconds < 50 ? Text(" · less than a minute left") : Text(" · about \(minutes) min left")
    }

    /// The review row: the queue of clips to check, what is not synced, and the keys.
    private var reviewRow: some View {
        let queue = model.toCheck, total = model.reviewSet.count
        return HStack(spacing: 8) {
            if !queue.isEmpty {
                HStack(spacing: 2) {
                    Text("To check \(model.reviewPosition) of \(total)").font(Design.Studio.hint)
                    arrow("chevron.left", help: "Previous clip to check") { model.goToNext(forward: false) }
                    arrow("chevron.right", help: "Next clip to check (N)") { model.goToNext() }
                }
                .foregroundStyle(Design.Studio.warn)
                .padding(.leading, 10).padding(.trailing, 4).frame(height: 24)
                .background(Design.Studio.warn.opacity(0.12), in: .capsule)
            } else if total > 0 {
                StudioChip(text: Text("All checked"), symbol: "checkmark", colour: Design.Studio.good, tinted: true)
            }
            if model.notSynced > 0 {
                Button { if let clip = model.clips.first(where: { $0.start == nil }) { model.select(clip.id) } } label: { StudioChip(text: Text("\(model.notSynced) not synced")) }
                    .buttonStyle(.plain).help("Show the first clip that isn’t synced")
            }
            if model.slateOff > 0 { StudioChip(text: Text("\(model.slateOff) slate off"), colour: Design.Studio.bad, tinted: true) }
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                keyHint("N", "next")
                keyHint("↩", "confirm")
                HStack(spacing: 4) { KeyCap(text: ","); KeyCap(text: "."); Text("frame") }
                keyHint("S", "hear")
            }
            .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
        }
        .frame(minHeight: 24)
    }

    private func keyHint(_ key: String, _ word: LocalizedStringKey) -> some View {
        HStack(spacing: 4) { KeyCap(text: key); Text(word) }
    }

    private func arrow(_ symbol: String, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).frame(width: 20, height: 20).contentShape(.circle)
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(Text(help))
    }

    /// The timeline name the panel opens with (screenshot mode sets a neutral one).
    @MainActor static var sendName: String?

    private var header: some View {
        HStack(spacing: 10) {
            Text("Sync Cameras").font(Design.Studio.pageTitle).foregroundStyle(Design.Studio.text)
            Spacer()
            if !model.cameras.isEmpty {
                Button("Add…", systemImage: "plus", action: choose).buttonStyle(StudioFlatButtonStyle())
                // The rest of the options in one ⋯ menu: the header keeps Add, Sync and Resolve.
                Menu {
                    Toggle("Sound first", isOn: $model.audioFirst)
                        .help("For a shoot whose timecode can't be trusted")
                        .disabled(model.running)
                    Toggle("Timecode on camera", isOn: $model.shownTimecode)
                        .help("A slate, a timecode app held in frame, or burned-in timecode: read off the picture")
                        .disabled(model.running)
                    Divider()
                    Group {
                        Button("FCPXML File…", systemImage: "doc", action: model.saveFCPXML)
                        Button("Pluck Edit", systemImage: "rectangle.stack", action: model.openInEdit)
                        if model.hasRecorder {
                            Toggle("Recorder as Main Sound", isOn: $model.recorderFirst)
                                .help("DaVinci Resolve: the recorder’s sound on top, the cameras’ sound on tracks below, turned off")
                        }
                    }
                    .disabled(!model.synced || model.running)
                    Divider()
                    Button("Clear", systemImage: "xmark", action: model.clear).disabled(model.running)
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(Design.Studio.text)
                        .frame(width: 28, height: 28)
                        .background(Design.Studio.raised, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
                        .contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More")
                Button(!model.fresh.isEmpty ? "Sync New Clips" : model.synced ? "Sync Again" : "Sync") { model.sync() }
                    .buttonStyle(StudioFlatButtonStyle(prominent: !model.synced || !Resolve.isInstalled, height: 32))
                    .disabled(model.running || model.proxyLine != nil)
                // Synced: the timeline to DaVinci Resolve is what comes next (its panel opens from here; Return never sends).
                if model.synced && Resolve.isInstalled && !model.running {
                    Button("Send to DaVinci Resolve…", action: model.openSendPanel)
                        .buttonStyle(StudioFlatButtonStyle(prominent: true, height: 32))
                        .overlay { if model.sendOpen { RoundedRectangle(cornerRadius: Design.Studio.controlRadius + 2).strokeBorder(Design.Brand.pink.opacity(0.45), lineWidth: 2).padding(-2) } }
                }
            }
        }
    }

    /// Reading · Listening · Matching, the one under way brighter.
    private func stages(_ stage: CameraSyncModel.Stage) -> some View {
        HStack(spacing: 6) {
            ForEach(CameraSyncModel.Stage.allCases, id: \.self) { each in
                if each != .reading { Text(verbatim: "·").foregroundStyle(Design.Studio.textFaint) }
                Group {
                    switch each {
                    case .reading: Text("Reading")
                    case .listening: Text("Listening")
                    case .matching: Text("Matching")
                    }
                }
                .foregroundStyle(each == stage ? Design.Studio.text : each.rawValue < stage.rawValue ? Design.Studio.textQuiet : Design.Studio.textFaint)
            }
        }
        .font(Design.Studio.hint)
    }

    /// How far the stage under way is.
    private var stageShare: Double {
        switch model.stage {
        case .listening: model.share / 0.4
        case .matching: (model.share - 0.4) / 0.6
        default: model.share
        }
    }

    /// One quiet line for the proxies left out, to see or put back.
    private var proxiesLine: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.3d.down.right").foregroundStyle(Design.Studio.textQuiet)
            Text("Left out \(model.proxiesLeftOut.count) proxies")
                .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
            Button("Show") { showingProxies.toggle() }
                .buttonStyle(.link).font(Design.Studio.hint)
                .popover(isPresented: $showingProxies) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(model.proxiesLeftOut, id: \.clip.id) { probe in
                                Text(verbatim: probe.clip.file.deletingLastPathComponent().lastPathComponent + "/" + probe.clip.name)
                                    .font(Design.Studio.hint).foregroundStyle(Design.Studio.text).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .padding(12)
                    }
                    .frame(width: 320, height: min(CGFloat(model.proxiesLeftOut.count) * 20 + 24, 300))
                }
            Button("Include", action: model.includeProxies)
                .buttonStyle(.link).font(Design.Studio.hint).disabled(model.running)
                .help("Sync the proxies as cameras of their own")
            Spacer(minLength: 0)
        }
    }

    /// After a sync: proxies for the synced clips that have none (next to them, the originals' names), or how far that is.
    private var makeProxiesLine: some View {
        HStack(spacing: 8) {
            if let line = model.proxyLine {
                PlumSpinner()
                Text(line).font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                Button("Stop", action: model.stopProxies).buttonStyle(.link).font(Design.Studio.hint)
            } else {
                Image(systemName: "film.stack").foregroundStyle(Design.Studio.textQuiet)
                Text("Proxies for \(model.needProxies.count) synced clips:").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                ForEach([OfficeProxies.Format.prores, .light]) { format in
                    Button(format.label) { model.makeProxies(format) }.buttonStyle(.link).font(Design.Studio.hint)
                }
                .help("Made in a Proxy folder beside each clip, with its name")
                Button { model.proxyOfferClosed = true } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                    .buttonStyle(.plain).foregroundStyle(Design.Studio.textFaint).help("Not now")
            }
            Spacer(minLength: 0)
        }
    }

    private func notice(_ text: String, symbol: String, colour: Color, showInResolve: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(colour)
            Text(text).font(Design.Studio.body).foregroundStyle(Design.Studio.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if showInResolve { Button("Show in DaVinci Resolve") { Resolve.show() }.buttonStyle(.link).font(Design.Studio.hint) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .studioBox()
    }

    // MARK: Lanes

    /// Where each clip is drawn: its synced place, else after the camera's synced clips in order.
    private var layout: (places: [UUID: Double], from: Double, length: Double) {
        var places: [UUID: Double] = [:]
        let cameras = model.shown, clips = cameras.flatMap(\.clips)
        let synced = clips.compactMap(\.start)
        let from = synced.min() ?? 0
        for camera in cameras {
            var next = camera.clips.compactMap(\.end).max().map { $0 + 2 } ?? from
            for clip in camera.clips {
                if let start = clip.start ?? clip.rough { places[clip.id] = start } else { places[clip.id] = next; next += clip.duration + 2 }
            }
        }
        let end = clips.map { (places[$0.id] ?? 0) + $0.duration }.max() ?? 1
        return (places, from, max(end - from, 1))
    }

    /// The row each clip of a camera is drawn on: one, or two thin ones where clips overlap (none hides another).
    static func rows(_ camera: SyncCamera, places: [UUID: Double]) -> [UUID: Int] {
        var ends: [Double] = [], rows: [UUID: Int] = [:]
        for clip in camera.clips.sorted(by: { (places[$0.id] ?? 0) < (places[$1.id] ?? 0) }) {
            let start = places[clip.id] ?? 0
            // (A file that follows on a frame or two over, a GoPro's next chapter, stays on the row: see `CameraSyncExport.joins`.)
            if let row = ends.firstIndex(where: { $0 <= start }) ?? ends.firstIndex(where: { $0 - CameraSyncExport.joins <= start }) {
                rows[clip.id] = row; ends[row] = start + clip.duration
            }
            else if ends.count < 2 { rows[clip.id] = ends.count; ends.append(start + clip.duration) }
            else { rows[clip.id] = 1; ends[1] = max(ends[1], start + clip.duration) }
        }
        return rows
    }

    private var lanes: some View {
        let layout = layout
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("\(model.cameras.count) cameras · \(model.clips.count) clips").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                Spacer()
                legend("Sure", Design.Studio.good)
                legend("Check", Design.Studio.warn)
                if model.clips.contains(where: { $0.start != nil && $0.quality == .poor }) { legend("Unsure", Design.Studio.bad) }
                roughLegend
                legend(model.running ? "Not yet" : "Not synced", Design.Studio.textFaint)
                Image(systemName: "minus.magnifyingglass").font(.system(size: 11)).foregroundStyle(Design.Studio.textQuiet)
                Slider(value: $zoom, in: 1...30).frame(width: 90).controlSize(.mini).help("Zoom")
            }
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.shown) { camera in CameraLabel(model: model, camera: camera).frame(height: 30) }
                }
                .frame(width: 150)
                GeometryReader { geometry in
                    let width = geometry.size.width * zoom
                    let x = { (time: Double) in width * (time - layout.from) / layout.length }
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.shown) { camera in
                                let rows = Self.rows(camera, places: layout.places), two = rows.values.contains(1)
                                ZStack(alignment: .topLeading) {
                                    RoundedRectangle(cornerRadius: 6).fill(Design.Studio.panel)
                                        .contentShape(.rect)
                                        // (A drag along a lane moves the playhead: the angle viewer follows.)
                                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                            model.playhead = layout.from + max(0, min(Double(value.location.x / width), 1)) * layout.length
                                        })
                                    ForEach(camera.clips) { clip in
                                        let place = layout.places[clip.id] ?? 0, row = rows[clip.id] ?? 0
                                        clipBox(clip, camera: camera, secondsPerPoint: layout.length / width, small: two)
                                            .frame(width: max(width * clip.duration / layout.length, 3), height: two ? (row == 0 ? 13 : 12) : 24)
                                            .offset(x: x(place) + (dragging?.id == clip.id ? dragging!.dx : 0), y: two ? (row == 0 ? 2 : 16) : 3)
                                            .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: place)
                                    }
                                }
                                .frame(width: width, height: 30)
                            }
                        }
                        .overlay(alignment: .topLeading) {
                            // The playhead: the moment the viewer shows.
                            Rectangle().fill(Design.Studio.bad).frame(width: 1.5).offset(x: x(model.playhead)).allowsHitTesting(false)
                        }
                    }
                    .scrollIndicators(zoom > 1 ? .visible : .never)
                }
                .frame(height: CGFloat(model.cameras.count) * 36 - 6 + (zoom > 1 ? 12 : 0))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .studioBox()
    }

    private func legend(_ title: LocalizedStringKey, _ colour: Color) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(colour).frame(width: 9, height: 9)
            Text(title)
        }
        .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
    }

    /// A rough clip (only its clock puts it somewhere) is an outline, not a fill: it isn't one to check.
    private var roughLegend: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).strokeBorder(Design.Studio.warn, style: StrokeStyle(lineWidth: 1.5, dash: [2.5, 2])).frame(width: 9, height: 9)
            Text("Rough")
        }
        .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
    }

    static func colour(_ quality: SyncClip.Quality) -> Color {
        switch quality {
        case .good: Design.Studio.good
        case .fair: Design.Studio.warn
        case .poor: Design.Studio.bad
        case .rough: Design.Studio.warn
        case .none: Design.Studio.textFaint
        }
    }

    /// How a clip was placed, in words.
    static func method(_ clip: SyncClip) -> Text {
        switch clip.method {
        case .audio: Text("By sound")
        case .timecode: Text("By timecode")
        case .timecodeOffset: Text("Timecode + sound offset")
        case .slate: Text("By timecode slate")
        case .flashes: Text("By light flashes")
        case .light: Text("By light changes")
        case .manual: Text("Set by hand")
        case .clock: clip.clockFrom.map { Text("By its clock, from \($0)") } ?? Text("By its clock")
        case nil: clip.rough != nil ? Text("Rough: from clock time") : Text("Not synced")
        }
    }

    /// Why a clip with sound wasn't placed, in words.
    static func reason(_ missed: SyncClip.Missed) -> String {
        switch missed {
        case .silent: String(localized: "No sound in it to match")
        case .unread: String(localized: "Couldn’t read its sound")
        case .unmatched: String(localized: "Its sound matches nothing here")
        }
    }

    /// Why a clip without sound or timecode isn't placed (nothing in it to hear or read), and what to do.
    static func silentReason(_ clip: SyncClip) -> String? {
        guard clip.start == nil, clip.hasVideo, !clip.hasAudio, clip.timecode == nil, clip.missed == nil else { return nil }
        return clip.clockFine ? String(localized: "No sound or timecode: place one clip of this camera by hand and the others follow")
            : String(localized: "No sound or timecode: place it by hand")
    }

    static func symbol(_ clip: SyncClip) -> String? {
        switch clip.method {
        case .audio: "waveform"
        case .timecode, .timecodeOffset: "clock"
        case .slate: "textformat.123"
        case .flashes: "bolt"
        case .light: "lightbulb"
        case .manual: "hand.point.up"
        case .clock: "stopwatch"
        case nil: clip.rough != nil ? "clock.badge.questionmark" : nil
        }
    }

    private func clipBox(_ clip: SyncClip, camera: SyncCamera, secondsPerPoint: Double, small: Bool = false) -> some View {
        let chosen = model.selected == clip.id
        let rough = clip.start == nil && clip.rough != nil
        return RoundedRectangle(cornerRadius: 4)
            .fill(rough ? Color.clear : Self.colour(clip.quality).opacity(clip.start == nil ? 0.25 : 0.55))
            .overlay {
                if rough {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(Design.Studio.warn.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 4).strokeBorder(chosen ? AnyShapeStyle(Design.Brand.pink) : AnyShapeStyle(Color.clear), lineWidth: 2)
            }
            .overlay(alignment: .leading) {
                HStack(spacing: 3) {
                    if model.listening.contains(clip.id) {
                        Image(systemName: "waveform").font(.system(size: 8)).foregroundStyle(Design.Brand.pink).symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                    }
                    if clip.locked { Image(systemName: "lock.fill").font(.system(size: 8)) }
                    if let symbol = Self.symbol(clip) { Image(systemName: symbol).font(.system(size: 8)) }
                    if clip.isProxy {
                        Text("Proxy").font(.system(size: 8, weight: .medium)).padding(.horizontal, 4).frame(height: 13)
                            .background(Design.Studio.raised, in: .capsule).help("Only a proxy of this clip is here")
                    }
                    Text(clip.file.deletingPathExtension().lastPathComponent).lineLimit(1)
                }
                .font(.system(size: small ? 9 : 10)).foregroundStyle(rough || (clip.start == nil && model.running) ? Design.Studio.textQuiet : Design.Studio.text).padding(.horizontal, 5)
            }
            .clipShape(.rect(cornerRadius: 4))
            .contentShape(.rect)
            .onTapGesture { model.select(chosen ? nil : clip.id) }
            // Dragged along its lane: moved there (to a frame) and held; not while syncing. A clip only drawn at its clock's rough place too.
            .gesture(DragGesture(minimumDistance: 4)
                .onChanged { value in if !model.running, clip.start != nil || clip.rough != nil { dragging = (clip.id, value.translation.width) } }
                .onEnded { value in
                    if dragging?.id == clip.id { model.shift(clip.id, by: Double(value.translation.width) * secondsPerPoint) }
                    dragging = nil
                })
            .help(Text(verbatim: clip.name + " · ") + Self.method(clip) + (clip.start != nil ? Text(verbatim: " · ") + Text(clip.confidence, format: .percent.precision(.fractionLength(0))) : Text(verbatim: "")))
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: camera.name + " · " + clip.name + " · " + CameraSyncExport.methodName(clip)))
            .accessibilityAddTraits(.isButton)
            .contextMenu {
                Button(clip.locked ? "Unlock" : "Lock") { model.toggleLock(clip.id) }.disabled(model.running)
                Button("Sync This Clip Again") { model.sync(only: clip.id) }.disabled(model.running || !model.synced)
                Menu("Move to Camera") {
                    ForEach(model.cameras.filter { $0.id != camera.id }) { other in
                        Button(other.name) { model.move(clip.id, to: other.id) }
                    }
                    Divider()
                    Button("New Camera") { model.move(clip.id, to: nil) }
                }
                .disabled(model.running)
            }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        model.add(panel.urls)
    }
}

/// A lane's name (editable), its clip count, and what kind of camera it is.
private struct CameraLabel: View {
    let model: CameraSyncModel
    let camera: SyncCamera
    @State private var name = ""

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: camera.isSoundRecorder ? "waveform" : camera.hasAudio ? "video" : "video.slash")
                .font(.system(size: 11)).foregroundStyle(Design.Studio.textQuiet).frame(width: 16)
                .help(camera.isSoundRecorder ? "Sound recorder" : camera.hasAudio ? "Camera with sound" : "No sound: synced by light flashes")
            TextField("Camera", text: $name)
                .textFieldStyle(.plain).font(Design.Studio.body).foregroundStyle(Design.Studio.text)
                .onSubmit { model.rename(camera.id, name) }.disabled(model.running)
            // (What needs a look, else how many clips.)
            let check = camera.clips.filter { $0.start != nil && $0.method != nil && $0.confidence < 0.7 && $0.quality != .good }.count
            let rough = camera.clips.filter { $0.start == nil && $0.rough != nil }.count
            if model.running { Text(verbatim: "\(camera.clips.count)").font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint) }
            else if check > 0 { Text("\(check) to check").font(.system(size: 10)).foregroundStyle(Design.Studio.warn) }
            else if rough > 0 { Text("\(rough) rough").font(.system(size: 10)).foregroundStyle(Design.Studio.warn) }
            else { Text(verbatim: "\(camera.clips.count)").font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint) }
        }
        .onAppear { name = camera.name }
        .onChange(of: camera.name) { name = camera.name }
    }
}

/// A chosen clip next to the picture: how it was placed, its sound over the sound it was matched against, what is heard, the nudge
/// (a frame, ten frames), Lock, Sync This Clip, and Confirm (none of it while syncing).
private struct SyncClipInspector: View {
    let model: CameraSyncModel
    let clip: SyncClip
    @State private var curves: SyncEvidence.Curves?

    var body: some View {
        let reference = model.reference(for: clip)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(clip.name).font(.system(size: 13)).foregroundStyle(Design.Studio.text).lineLimit(1).truncationMode(.middle)
                if clip.method != nil || clip.rough != nil { StudioChip(text: CameraSyncView.method(clip)) }
                if let why = clip.missed.map(CameraSyncView.reason) ?? CameraSyncView.silentReason(clip) {
                    StudioChip(text: Text(verbatim: why), symbol: "exclamationmark.triangle", colour: Design.Studio.warn, tinted: true)
                }
                if clip.method == .timecodeOffset, let start = clip.start, let tc = clip.timecode {
                    StudioChip(text: Text("Timecode \(start - tc, format: .number.precision(.fractionLength(2)).sign(strategy: .always())) s"), symbol: "clock",
                               colour: Design.Studio.warn, tinted: true)
                }
                if let shift = clip.soundShift, clip.method != .manual {
                    StudioChip(text: Text("Sound delay corrected: \(Int((shift * 1000).rounded())) ms (\(Int((shift * 343).rounded())) m)"), symbol: "speaker.wave.2")
                        .help("This camera heard the sound late (far from the stage): its picture is moved to line up with the other cameras")
                }
                if let off = clip.slateOff {
                    StudioChip(text: Text("Slate doesn't match: \(off) frames"), symbol: "exclamationmark.triangle", colour: Design.Studio.bad, tinted: true)
                }
                if clip.start != nil {
                    let percent = clip.confidence.formatted(.percent.precision(.fractionLength(0)))
                    if clip.confirmed {
                        StudioChip(text: Text("Confirmed"), symbol: "checkmark", colour: Design.Studio.good, tinted: true)
                    } else if clip.quality == .fair || clip.quality == .poor {
                        // (A place Pluck isn't sure of says so in words, as the lanes' legend does: not only a colour and a number.)
                        StudioChip(text: Text("Check · \(percent)"), symbol: "exclamationmark.triangle", colour: CameraSyncView.colour(clip.quality), tinted: true)
                            .help("Pluck isn’t sure of this place: check it against the sound, nudge if needed")
                    } else {
                        StudioChip(text: Text(verbatim: percent), colour: CameraSyncView.colour(clip.quality), tinted: true).help("How sure the sync is")
                    }
                }
                if let reference {
                    StudioChip(text: Text("vs \(reference.camera.name) · \(reference.clip.file.deletingPathExtension().lastPathComponent)"))
                }
                if clip.drift != 0 {
                    let perHour = clip.drift * 3600 * model.rate
                    StudioChip(text: Text("Drifts \(perHour, format: .number.precision(.fractionLength(1))) frames an hour"), symbol: "clock.arrow.2.circlepath",
                               colour: Design.Studio.warn, tinted: true)
                }
                Spacer(minLength: 0)
                if clip.start != nil, reference != nil {
                    Text("offset").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                    Text(verbatim: SyncEvidence.offsetText(curves?.lag, rate: model.rate))
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Design.Studio.text)
                }
            }
            Group {
                if clip.start != nil && clip.hasAudio {
                    SyncEvidence(model: model, clip: clip, reference: reference, shown: $curves)
                } else {
                    Text(clip.start == nil ? "Place it by hand: drag it in the lane, or nudge it" : "No sound in this clip to compare")
                        .font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
            .background(Design.Studio.panel, in: .rect(cornerRadius: 8))
            HStack(spacing: 8) {
                Text("Hear").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                StudioSegmented(options: [(value: CameraSyncModel.Hear.this, title: LocalizedStringKey("This")), (.sound, "Sound"), (.both, "Both")],
                                selection: Binding(get: { model.hear }, set: { model.hear = $0; model.applyHear() }))
                    .help("What is heard while playing: this clip’s sound, the recorder’s, or both (S)")
                Spacer()
                Group {
                    icon("chevron.backward.2", "Ten frames earlier (<)") { model.nudge(clip.id, frames: -10) }
                    icon("chevron.left", "A frame earlier (,)") { model.nudge(clip.id, frames: -1) }
                    icon("chevron.right", "A frame later (.)") { model.nudge(clip.id, frames: 1) }
                    icon("chevron.forward.2", "Ten frames later (>)") { model.nudge(clip.id, frames: 10) }
                    icon(clip.locked ? "lock.fill" : "lock.open", clip.locked ? "Unlock: Sync Again may move it" : "Lock: stays where it is on Sync Again") { model.toggleLock(clip.id) }
                }
                .disabled(model.running)
            }
            HStack(spacing: 8) {
                Button("Sync This Clip") { model.sync(only: clip.id) }.buttonStyle(StudioFlatButtonStyle()).disabled(!model.synced || model.running)
                Spacer()
                Button { model.goToNext() } label: { HStack(spacing: 6) { Text("Next"); KeyCap(text: "N") } }
                    .buttonStyle(StudioFlatButtonStyle(height: 32)).disabled(model.toCheck.isEmpty)
                Button { model.confirmSelected() } label: { HStack(spacing: 6) { Image(systemName: "checkmark"); Text("Confirm"); KeyCap(text: "↩").foregroundStyle(.white.opacity(0.8)) } }
                    .buttonStyle(StudioFlatButtonStyle(prominent: true, height: 32)).disabled(clip.start == nil || model.running)
                    .help("Checked, and right: it counts as sure and stays where it is (Return)")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 376, alignment: .top)
        .studioBox(outline: Design.rgb(0x8E4C64))
    }

    /// An icon button that says what it does to VoiceOver as well as in its help.
    private func icon(_ symbol: String, _ help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        // (A 28 pt square: the button style's padding makes it, the symbol overflows its narrow frame.)
        Button(action: action) { Image(systemName: symbol).frame(width: 4) }
            .buttonStyle(StudioFlatButtonStyle()).help(model.running ? Text("Syncing…") : Text(help)).accessibilityLabel(Text(help))
    }
}

/// Sync's reports gathered from any thread, taken by the page about ten times a second.
final class LiveBuffer: @unchecked Sendable {
    enum Item: Sendable {
        case progress(Double, CameraSyncModel.Stage, String)
        case event(CameraSync.Live)
    }

    private let lock = NSLock()
    private var items: [Item] = []

    func add(_ item: Item) { lock.withLock { items.append(item) } }
    func take() -> [Item] { lock.withLock { defer { items = [] }; return items } }
}
