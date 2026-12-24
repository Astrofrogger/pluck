import Foundation

extension PhotoSelfTest {
    /// A send from start to end, the very scripts Resolve gets run by the Mac's python3 against a stand-in for Resolve (a small
    /// media pool kept in a file between scripts): what lands where, a second send, midnight, other rates, one camera, a stop.
    @MainActor
    static func syncSendTest(_ base: URL) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { CameraSyncExport.bridge = { try await ResolveBridge.run($0, script: $1, stoppable: true) } }
        do { try standIn.write(to: base.appendingPathComponent("DaVinciResolveScript.py"), atomically: true, encoding: .utf8) } catch { return check("sync send: stand-in written", false) }

        /// Runs a script as ResolveBridge does, with the stand-in for Resolve's own module.
        @Sendable func python(_ script: String, _ instruction: [String: Any]) throws -> [String: Any] {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-B", "-c", script, base.path]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: instruction))
            try input.fileHandleForWriting.close()
            let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return try ResolveBridge.answer(said)
        }
        /// A new empty project: its rate, whether scripts can set 29.97, and what Resolve can't import or open.
        func fresh(rate: Double = 25, fractions: Bool = false, missing: [String] = [], locked: Bool = false) {
            try? fm.removeItem(at: base.appendingPathComponent("state"))
            let setup: [String: Any] = ["rate": rate, "fractions": fractions, "missing": missing, "locked": locked]
            try? JSONSerialization.data(withJSONObject: setup).write(to: base.appendingPathComponent("setup.json"))
        }
        CameraSyncExport.bridge = { try python($1, $0) }
        /// The stand-in's project: "clips" (bin, path, start timecode…), "timelines", "multicams".
        func project() -> [String: Any] {
            (try? python(ResolveBridge.preamble + "out(resolve.dump())\n", ["action": "dump"])) ?? [:]
        }
        func list(_ project: [String: Any], _ key: String) -> [[String: Any]] { project[key] as? [[String: Any]] ?? [] }
        func clip(_ name: String, _ start: Double, duration: Double = 60, fps: Double = 25, video: Bool = true, timecode: Bool = false, confidence: Double = 0.9) -> SyncClip {
            var clip = SyncClip(path: "/m/\(name)", duration: duration, fps: video ? fps : 0, hasAudio: true, hasVideo: video, timecode: timecode ? start : nil)
            clip.start = start
            clip.method = timecode ? .timecode : .audio
            clip.confidence = confidence
            return clip
        }
        func camera(_ name: String, _ clips: [SyncClip]) -> SyncCamera { SyncCamera(name: name, key: name + UUID().uuidString, clips: clips) }
        func options(_ make: ResolveSendOptions.Make, layout: ResolveSendOptions.Layout = .camera) -> ResolveSendOptions { ResolveSendOptions(make: make, layout: layout, rushesBin: "Rushes") }
        /// A multicam's angles as it shows them now: each copy's start timecode.
        func angles(_ multicam: [String: Any]?) -> [String] { (multicam?["sources"] as? [[String: Any]] ?? []).compactMap { $0["tc"] as? String } }

        // The multicam's copies stay in their own bin, and a second send leaves the first multicam as it was.
        fresh()
        var a = clip("a.mov", 10)
        a.ltcChannel = 2
        let b = clip("b.mov", 20, confidence: 0.5), recorder = camera("Sound", [clip("s1.wav", 10, duration: 300, video: false), clip("s2.wav", 610, video: false)])
        for layout in [ResolveSendOptions.Layout.camera, .flat] {
            fresh()
            let first = try? await CameraSyncExport.sendToResolve([camera("A", [a]), camera("B", [b])], name: "Show", options: options(.multicam, layout: layout))
            let before = angles(list(project(), "multicams").first)
            let earlier = clip("a0.mov", 0)
            let second = try? await CameraSyncExport.sendToResolve([camera("A", [earlier, a]), camera("B", [b])], name: "Show", options: options(.multicam, layout: layout))
            let now = project(), cams = list(now, "multicams")
            check("sync send: an earlier multicam keeps its angles after a second send (\(layout.rawValue))", before == ["01:00:00:00", "01:00:10:00"] && angles(cams.first) == before
                  && cams.count == 2 && angles(cams.last) == ["01:00:00:00", "01:00:10:00", "01:00:20:00"] && first?.multicams != second?.multicams,
                  "\(before) \(cams.map(angles)) \(second?.multicams ?? [])")
            _ = try? await CameraSyncExport.sendToResolve([camera("A", [a]), camera("B", [b])], name: "Cut", options: options(.timeline, layout: layout))
            let after = project(), copies = list(after, "clips").filter { ($0["bin"] as? String)?.contains("Multicam sources") == true }
            let items = list(after, "timelines").first?["items"] as? [[String: Any]] ?? []
            check("sync send: a multicam's copies stay in their bin and off a later timeline (\(layout.rawValue))", copies.count == 5 && items.count == 4
                  && items.allSatisfy { $0["tc"] as? String == "00:00:00:00" } && list(after, "clips").count == 8, "\(copies.count) \(items)")
        }
        let marked = list(project(), "multicams").first
        check("sync send: a multicam alone is marked where a clip is to check, its timecode channel not heard", (marked?["markers"] as? [Int]) == [250]
              && (marked?["sources"] as? [[String: Any]])?.first?["channels"] as? [Int] == [1, 1], "\(marked ?? [:])")

        // Both, in a project whose rate a script can't change: the recorder's sound at the timeline's own frames.
        fresh(rate: 25)
        let phones = [camera("A", [clip("p1.mov", 10, fps: 30000.0 / 1001)]), camera("B", [clip("p2.mov", 20, fps: 30000.0 / 1001, confidence: 0.5)]), recorder]
        let both = try? await CameraSyncExport.sendToResolve(phones, name: "Show", options: options(.both))
        let holder = list(project(), "timelines").first, items = holder?["items"] as? [[String: Any]] ?? []
        check("sync send: Both in a 25 project: the recorder's second file ten minutes on, a clip to check marked",
              items.filter { $0["path"] as? String == "/m/s2.wav" }.map { $0["at"] as? Int } == [600 * 25] && (holder?["markers"] as? [Int]) == [250], "\(holder ?? [:])")
        check("sync send: every clip counted", both?.placed == 6 && both?.asked == 6 && both?.multicams.count == 1, "\(String(describing: both))")

        // Past midnight, in timecode: the angles stay in one day of it; the timeline still starts at the clock's time.
        fresh()
        let night = [camera("A", [clip("n1.mov", 84600, timecode: true)]), camera("B", [clip("n2.mov", 88200, timecode: true)])]
        _ = try? await CameraSyncExport.sendToResolve(night, name: "Night", options: options(.both))
        let late = project()
        check("sync send: a show past midnight keeps its order in the multicam", angles(list(late, "multicams").first) == ["01:00:00:00", "02:00:00:00"]
              && list(late, "timelines").first?["start"] as? String == "23:30:00:00", "\(late)")
        let day = [camera("A", [clip("d1.mov", 36000, timecode: true)]), camera("B", [clip("d2.mov", 36010, timecode: true)])]
        let start = CameraSyncExport.multicamStart(day, used: CameraSyncExport.placements(day, rate: 25), rate: 25)
        check("sync send: within a day the multicam is in the clips' timecode", start.first == 36000 * 25)

        // What isn't made or placed is said.
        fresh(missing: ["/m/b2.mov"])
        let short = try? await CameraSyncExport.sendToResolve([camera("A", [a]), camera("B", [b, clip("b2.mov", 100)])], name: "Show", options: options(.multicam))
        check("sync send: a clip Resolve couldn't import is counted", short?.placed == 2 && short?.asked == 3, "\(String(describing: short))")
        fresh()
        let two = [camera("A", [a, clip("solo.mov", 50000)]), camera("B", [b])]
        let mixed = try? await CameraSyncExport.sendToResolve(two, name: "Show", options: options(.both))
        check("sync send: Both: a set one camera filmed gets its timeline, and is said", mixed?.timelines.count == 2 && mixed?.multicams.count == 1 && mixed?.oneCamera.count == 1, "\(String(describing: mixed))")
        var said = ""
        do { _ = try await CameraSyncExport.sendToResolve([camera("A", [a])], name: "Show", options: options(.multicam)) } catch { said = error.localizedDescription }
        check("sync send: a multicam of one camera is an error, not a success", said == CameraSyncExport.oneCameraText(["Show"]), said)
        fresh()
        let same = try? await CameraSyncExport.sendToResolve([camera("Cam", [a]), camera("Cam", [b])], name: "Show", options: options(.multicam))
        check("sync send: two cameras of one name are two angles", same?.multicams.count == 1 && CameraSyncExport.distinctNames([camera("Cam", []), camera("Cam", []), camera("Cam 2", [])]).map(\.name) == ["Cam", "Cam 2", "Cam 2 2"])

        // A timeline Resolve doesn't open is never filled; drop frame stays drop frame, in a new project too.
        fresh(locked: true)
        said = ""
        do { _ = try await CameraSyncExport.sendToResolve([camera("A", [a]), camera("B", [b])], name: "Show", options: options(.timeline)) } catch { said = error.localizedDescription }
        let untouched = list(project(), "timelines").allSatisfy { ($0["items"] as? [Any])?.isEmpty == true }
        check("sync send: nothing is put in another timeline than the one asked for", said.contains("didn't open") && untouched, said)
        fresh(fractions: true)
        var drop = clip("df.mov", 36000, fps: 30000.0 / 1001, timecode: true)
        drop.dropFrame = true
        _ = try? await CameraSyncExport.sendToResolve([camera("A", [drop])], name: "Show", options: options(.timeline), newProject: "New")
        let dropped = project()
        check("sync send: drop frame stays drop frame", dropped["rate"] as? String == "29.97 DF" && list(dropped, "timelines").first?["rate"] as? String == "29.97 DF", "\(dropped)")

        // Stop: the script under way ends first, none follows it, and nothing else can start before that.
        let model = CameraSyncModel()
        model.cameras = [camera("A", [a]), camera("B", [b])]
        model.resolveOptions = options(.both)
        let gate = Gate()
        CameraSyncExport.bridge = { instruction, _ in
            await gate.wait(instruction["action"] as? String ?? "")
            return ["clips": [["path": "/m/a.mov", "fps": 25]]]
        }
        model.sendToResolve(timeline: "Show", newProject: nil)
        for _ in 0..<200 where await gate.asked.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        model.stop()
        model.sendToResolve(timeline: "Again", newProject: nil)
        let held = model.running
        await gate.open()
        for _ in 0..<200 where model.running { try? await Task.sleep(for: .milliseconds(10)) }
        let asked = await gate.asked
        check("sync send: Stop waits for the script under way, starts no other", held && asked == ["import"] && !model.running && !model.sending && model.done == nil && model.problem != nil,
              "\(held) \(asked) \(model.done ?? "-") \(model.problem ?? "-")")
        let sleeping = ResolveBridge.Running(), never = ResolveBridge.Running()
        for running in [sleeping, never] { running.process.executableURL = URL(fileURLWithPath: "/bin/sleep"); running.process.arguments = ["30"] }
        let began = Date.now, started = sleeping.start()
        sleeping.stop()
        sleeping.process.waitUntilExit()
        never.stop()
        check("sync send: a stopped script ends at once, or never starts", started && Date.now.timeIntervalSince(began) < 5 && !never.start())
    }

    /// Holds the stand-in's script until opened, and remembers what was asked.
    private actor Gate {
        var asked: [String] = []
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait(_ action: String) async {
            asked.append(action)
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }
        func open() { isOpen = true; waiting.forEach { $0.resume() }; waiting = [] }
    }

    /// The parts of Resolve's scripting the send uses, kept in "state" between scripts.
    /// shortcut: a stand-in only knows what Resolve's docs and the notes on 21.2 say; a send in real Resolve checks the rest.
    private static let standIn = #"""
import atexit, json, os, pickle
here = os.path.dirname(os.path.abspath(__file__))
setup = json.load(open(os.path.join(here, "setup.json")))

class Clip:
    def __init__(self, path):
        self.path, self.meta, self.markers, self.sources = path, {}, [], []
        self.tc = "00:00:00:00"
        self.mapping = json.dumps({"track_mapping": {"1": {"channel_idx": [1, 2], "mute": False, "type": "Stereo"}}})
    def GetName(self): return os.path.basename(self.path)
    def GetClipProperty(self, key):
        fps = "29.97" if self.GetName()[0] in "pd" and self.path.endswith("mov") else "25"
        return {"File Path": self.path if not self.sources else "", "Start TC": self.tc, "FPS": fps}.get(key, "")
    def SetClipProperty(self, key, value):
        if key == "Start TC": self.tc = value
        return True
    def GetMetadata(self, key=None): return self.meta.get(key, "") if key else self.meta
    def SetMetadata(self, values): self.meta.update(values); return True
    def GetAudioMapping(self): return self.mapping
    def SetAudioMapping(self, text): self.mapping = text; return True
    def AddMarker(self, frame, *rest): self.markers.append(frame); return True
    def look(self): return {"path": self.path, "tc": self.tc, "channels": json.loads(self.mapping)["track_mapping"]["1"]["channel_idx"]}

class Folder:
    def __init__(self, name): self.name, self.clips, self.subs = name, [], []
    def GetName(self): return self.name
    def GetClipList(self): return self.clips
    def GetSubFolderList(self): return self.subs

class Timeline:
    def __init__(self, name): self.name, self.items, self.markers, self.start, self.rate, self.tracks = name, [], [], "01:00:00:00", None, {"video": 1, "audio": 1, "subtitle": 0}
    def GetName(self): return self.name
    def GetTrackCount(self, kind): return self.tracks[kind]
    def AddTrack(self, kind, *rest): self.tracks[kind] += 1; return True
    def SetTrackName(self, *rest): return True
    def SetTrackEnable(self, *rest): return True
    def GetItemListInTrack(self, kind, index): return [i for i in self.items if (i["kind"], i["track"]) == (kind, index)]
    def GetSetting(self, key): return self.rate or state.rate
    def SetSetting(self, key, value):
        if key == "useCustomSettings":
            if value == "0": self.rate = None
            return True
        if "." in value and not setup["fractions"]: return False
        self.rate = value
        return True
    def SetStartTimecode(self, text): self.start = text; return True
    def GetStartFrame(self): return 1000
    def GetMediaPoolItem(self): return None
    def AddMarker(self, frame, *rest): self.markers.append(frame); return True

class Pool:
    def GetRootFolder(self): return state.root
    def SetCurrentFolder(self, folder): state.folder = folder; return True
    def AddSubFolder(self, parent, name): parent.subs.append(Folder(name)); return parent.subs[-1]
    def ImportMedia(self, paths):
        state.folder.clips += [Clip(p) for p in paths if p not in setup["missing"]]
        return True
    def MoveClips(self, clips, target):
        def walk(folder):
            folder.clips = [c for c in folder.clips if c not in clips]
            for sub in folder.subs: walk(sub)
        walk(state.root)
        target.clips += clips
        return True
    def CreateEmptyTimeline(self, name):
        state.timelines.append(Timeline(name))
        if not setup["locked"]: state.current = state.timelines[-1]
        return state.timelines[-1]
    def DeleteTimelines(self, gone): state.timelines = [t for t in state.timelines if t not in gone]; return True
    def AppendToTimeline(self, infos):
        for i in infos:
            state.current.items.append({"path": i["mediaPoolItem"].path, "tc": i["mediaPoolItem"].tc, "at": i["recordFrame"] - 1000,
                                        "track": i.get("trackIndex", 1), "kind": "audio" if i.get("mediaType") == 2 else "video"})
        return [True] * len(infos)
    def CreateMulticamClip(self, clips, options):
        made = Clip(options["name"])
        made.sources = list(clips)
        state.multicams.append(made)
        return [made]

class Project:
    def GetName(self): return state.name
    def GetMediaPool(self): return Pool()
    def GetTimelineCount(self): return len(state.timelines)
    def GetTimelineByIndex(self, index): return state.timelines[index - 1]
    def GetCurrentTimeline(self): return state.current
    def SetCurrentTimeline(self, timeline):
        if setup["locked"]: return False
        state.current = timeline
        return True
    def SetSetting(self, key, value): state.rate = value; return True

class Manager:
    def GetCurrentProject(self): return Project()
    def GetProjectListInCurrentFolder(self): return ["Open"]
    def SaveProject(self): return True
    def CreateProject(self, name): state.__init__(); state.name = name; return Project()

class State:
    def __init__(self):
        self.name, self.rate, self.root, self.timelines, self.multicams = "Open", str(setup["rate"]), Folder("Master"), [Timeline("Someone's edit")], []
        self.folder, self.current = self.root, self.timelines[0]

class Resolve:
    MULTICAM_ANGLE_SYNC_TIMECODE = MULTICAM_ANGLE_NAME_CAMERA = MULTICAM_DETECT_BY_CAMERA_NUMBER = MULTICAM_AUDIO_ADAPTIVE = 1
    def GetProjectManager(self): return Manager()
    def dump(self):
        clips = []
        def walk(folder, path):
            clips.extend(dict(c.look(), bin=path) for c in folder.clips)
            for sub in folder.subs: walk(sub, path + "/" + sub.name)
        walk(state.root, "")
        return {"rate": state.rate, "clips": clips,
                "timelines": [{"name": t.name, "rate": t.rate, "start": t.start, "items": t.items, "markers": t.markers} for t in state.timelines if t.name != "Someone's edit" or t.items],
                "multicams": [{"name": m.path, "markers": m.markers, "sources": [c.look() for c in m.sources]} for m in state.multicams]}

store = os.path.join(here, "state")
state = pickle.load(open(store, "rb")) if os.path.exists(store) else State()
atexit.register(lambda: pickle.dump(state, open(store, "wb")))
def scriptapp(name): return Resolve()
"""#
}
