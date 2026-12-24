import Foundation

/// The edit engine's hands in DaVinci Resolve (Studio): opens a project, imports footage (Resolve
/// reads RED, BRAW and every camera format), and builds the finished timeline. Each call runs a
/// small script in Resolve's own Python, with its instructions as JSON.
enum ResolveBridge {
    private static let app = URL(fileURLWithPath: "/Applications/DaVinci Resolve/DaVinci Resolve.app")
    private static let python = app.appendingPathComponent("Contents/Applications/ResolvePython")
    private static let library = app.appendingPathComponent("Contents/Libraries/Fusion/fusionscript.so")
    private static let scripting = "/Library/Application Support/Blackmagic Design/DaVinci Resolve/Developer/Scripting"

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Runs one instruction and returns Resolve's answer.
    /// Makes the empty timeline an edit goes into and returns its real frame rate (Resolve keeps
    /// the project's rate when the asked one can't be set), which the edit is then placed in.
    /// Makes an empty timeline: its frame rate, and its name as Resolve has it (build the edit in
    /// that one; a name in use gets a number).
    /// `drop`: in drop frame (29.97 and 59.94 only).
    static func createTimeline(_ name: String, frameRate: Double, drop: Bool = false,
                               run: ([String: Any]) async throws -> [String: Any] = { try await run($0) }) async throws -> (rate: Double, name: String) {
        let made = try await createTimeline(name, frameRate: frameRate, drop: drop, shape: nil, run: run)
        return (made.rate, made.name)
    }

    /// The same, in the shape of `shape` (a 9:16 edit isn't put on a 16:9 timeline); a timeline of that shape already keeps
    /// its own size. Its size, as Resolve has it (nil: not said).
    static func createTimeline(_ name: String, frameRate: Double, drop: Bool = false, shape: CGSize?,
                               run: ([String: Any]) async throws -> [String: Any] = { try await run($0) }) async throws -> (rate: Double, name: String, size: CGSize?) {
        var instruction: [String: Any] = ["action": "createTimeline", "name": name, "frameRate": frameRate, "drop": drop]
        if let shape { instruction["size"] = [Int(shape.width), Int(shape.height)] }
        let answer = try await run(instruction)
        let rate = (answer["rate"] as? Double) ?? frameRate
        let size = (answer["size"] as? [NSNumber]).flatMap { $0.count == 2 && $0[0].intValue > 0 && $0[1].intValue > 0 ? CGSize(width: $0[0].intValue, height: $0[1].intValue) : nil }
        return (rate > 0 ? rate : frameRate, (answer["timeline"] as? String) ?? name, size)
    }

    static func run(_ instruction: [String: Any]) async throws -> [String: Any] {
        try await run(instruction, script: script)
    }

    /// A script's process, ended by `stop` whenever that comes: before it starts (it then never does) or while it runs.
    final class Running: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var stopped = false
        func start() -> Bool { lock.withLock { !stopped && (try? process.run()) != nil } }
        func stop() {
            lock.withLock {
                stopped = true
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    /// Runs one instruction with another script (one that starts with `preamble`).
    /// `stoppable`: a cancelled task ends the script too (what Resolve did already stays), and throws CancellationError.
    static func run(_ instruction: [String: Any], script: String, stoppable: Bool = false) async throws -> [String: Any] {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: instruction), as: UTF8.self)
        let running = Running()
        let work = Task.detached { () -> String in
            let process = running.process
            process.executableURL = python
            // The instruction (comment text, paths) on stdin, never in the process list or ARG_MAX's way; a minimal
            // environment, so nothing from the session (PYTHONPATH, PYTHONSTARTUP) runs in Resolve's Python.
            process.arguments = ["-c", script, scripting + "/Modules"]
            let inherited = ProcessInfo.processInfo.environment
            var environment = ["RESOLVE_SCRIPT_API": scripting, "RESOLVE_SCRIPT_LIB": library.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            for key in ["HOME", "USER", "TMPDIR", "LANG"] { environment[key] = inherited[key] }
            process.environment = environment
            let pipe = Pipe(), input = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = input
            // (A script that ended early must not take Pluck with it: EPIPE, not SIGPIPE.)
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            guard running.start() else { return "" }
            try? input.fileHandleForWriting.write(contentsOf: Data(json.utf8))
            try? input.fileHandleForWriting.close()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        let output = await withTaskCancellationHandler { await work.value } onCancel: { if stoppable { running.stop() } }
        if stoppable { try Task.checkCancellation() }
        return try answer(output)
    }

    /// What a script said (its PLUCKJSON line), or the error in it.
    static func answer(_ output: String) throws -> [String: Any] {
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("PLUCKJSON:") }),
              let answer = try JSONSerialization.jsonObject(with: Data(line.dropFirst("PLUCKJSON:".count).utf8)) as? [String: Any] else {
            throw Failure(message: output.isEmpty ? Resolve.Failure.notReachable.localizedDescription : String(output.suffix(400)))
        }
        if let error = answer["error"] as? String {
            throw error == "notReachable" ? Failure(message: Resolve.Failure.notReachable.localizedDescription) : Failure(message: error)
        }
        return answer
    }

    // MARK: - The script

    /// The common start of every script: Resolve, the instruction, and how to answer. Ends with a line break (the blank
    /// last line): scripts are joined straight after it.
    static let preamble = #"""
import sys, json, unicodedata
sys.path.append(sys.argv[1])
import DaVinciResolveScript as dvr

class Paths(dict):
    # Clips by file path, matched however the accents are written: Resolve gives them composed (NFC), the file
    # system often decomposed, so a plain lookup misses every clip in a folder with an accent.
    def __init__(self, clips):
        super().__init__((unicodedata.normalize("NFC", c.GetClipProperty("File Path") or ""), c) for c in clips)
    def __contains__(self, path):
        return dict.__contains__(self, unicodedata.normalize("NFC", path or ""))
    def __getitem__(self, path):
        return dict.__getitem__(self, unicodedata.normalize("NFC", path or ""))
    def get(self, path, default=None):
        return dict.get(self, unicodedata.normalize("NFC", path or ""), default)

def out(value):
    print("PLUCKJSON:" + json.dumps(value))
    sys.exit(0)

resolve = dvr.scriptapp("Resolve")
if resolve is None:
    out({"error": "notReachable"})
cmd = json.loads(sys.stdin.read())
pm = resolve.GetProjectManager()
action = cmd["action"]

"""#

    /// The timeline's size, and a look's settings as Resolve counts them (measured in Resolve 21.2).
    static let placing = #"""
def size_of(timeline):
    try:
        return [int(float(timeline.GetSetting("timelineResolution" + side))) for side in ("Width", "Height")]
    except Exception:
        return [0, 0]

def placed_as(timeline, clip, properties):
    # Pluck's places (pixels of the timeline) and crops (parts of the picture) as Resolve counts them: places in the picture as it's
    # shown, crops in the picture as the project's own scaling makes it. Only another shape than the timeline's makes a difference.
    # shortcut: a clip turned by a tag in its file is taken as its Resolution says; read its rotation if Resolve ever gives it.
    w, h = size_of(timeline)
    try:
        cw, ch = [float(n) for n in str(clip.GetClipProperty("Resolution")).lower().split("x")]
        fit, fill = min(w / cw, h / ch), max(w / cw, h / ch)
    except Exception:
        cw, ch, fit, fill = w, h, 1, 1
    shown = {2: (cw * fit, ch * fit), 3: (cw * fill, ch * fill)}.get(properties.get("Scaling"), (w, h))
    own = {"scaleToFit": (cw * fit, ch * fit), "scaleToCrop": (cw * fill, ch * fill), "centerCrop": (cw, ch)}.get(
        timeline.GetSetting("timelineInputResMismatchBehavior"), (w, h))
    factors = {"Pan": w / shown[0], "Tilt": h / shown[1], "CropLeft": own[0], "CropRight": own[0], "CropTop": own[1], "CropBottom": own[1]}
    return {key: value * factors[key] if key in factors else value for key, value in properties.items()}
"""#

    /// Whether a timeline is empty, from the number of items on each of its tracks by kind (a pure
    /// function, tested on its own): only when every video, audio and subtitle track is.
    static let emptyCheck = #"""
def is_empty(tracks):
    return all(count == 0 for kind in ("video", "audio", "subtitle") for count in tracks.get(kind, []))
"""#

    static let script = #"""
import sys, json, unicodedata
sys.path.append(sys.argv[1])
import DaVinciResolveScript as dvr

class Paths(dict):
    # Clips by file path, matched however the accents are written: Resolve gives them composed (NFC), the file
    # system often decomposed, so a plain lookup misses every clip in a folder with an accent.
    def __init__(self, clips):
        super().__init__((unicodedata.normalize("NFC", c.GetClipProperty("File Path") or ""), c) for c in clips)
    def __contains__(self, path):
        return dict.__contains__(self, unicodedata.normalize("NFC", path or ""))
    def __getitem__(self, path):
        return dict.__getitem__(self, unicodedata.normalize("NFC", path or ""))
    def get(self, path, default=None):
        return dict.get(self, unicodedata.normalize("NFC", path or ""), default)

def out(value):
    print("PLUCKJSON:" + json.dumps(value))
    sys.exit(0)

resolve = dvr.scriptapp("Resolve")
if resolve is None:
    out({"error": "notReachable"})
cmd = json.loads(sys.stdin.read())
pm = resolve.GetProjectManager()
action = cmd["action"]

def clips_in(folder):
    # (Not the copies Sync Cameras made for a multicam clip: their start timecode is their place in it.)
    found = list(folder.GetClipList() or [])
    for sub in folder.GetSubFolderList() or []:
        if sub.GetName() != "Multicam sources":
            found += clips_in(sub)
    return found

if action == "open":
    # Save whatever is open, then switch to (or create) the project. Says what was open before.
    # Only a real, named project is saved: asking Resolve to save the empty placeholder it shows
    # in the Project Manager opens its "Create New Project" dialog and waits there.
    current = pm.GetCurrentProject()
    original = current.GetName() if current else None
    if original not in (pm.GetProjectListInCurrentFolder() or []):
        original = None
    if original:
        pm.SaveProject()
    if original == cmd["name"]:
        out({"original": original, "project": original})
    project = pm.LoadProject(cmd["name"]) or pm.CreateProject(cmd["name"])
    if project is None:
        out({"error": "Couldn't open or create the project " + cmd["name"]})
    for key, value in (cmd.get("settings") or {}).items():
        project.SetSetting(key, str(value))
    out({"original": original, "project": project.GetName()})

if action == "restore":
    # Save the test project (it has a name, so this is safe), then go back to what was open.
    current = pm.GetCurrentProject()
    if current and current.GetName() in (pm.GetProjectListInCurrentFolder() or []):
        pm.SaveProject()
    project = pm.LoadProject(cmd["name"]) if cmd.get("name") else None
    out({"project": project.GetName() if project else None})

project = pm.GetCurrentProject()
if project is None:
    out({"error": "No project is open in DaVinci Resolve."})
pool = project.GetMediaPool()

if action == "import":
    root = pool.GetRootFolder()
    name = cmd.get("bin") or "Pluck"
    folder = next((f for f in root.GetSubFolderList() if f.GetName() == name), None) or pool.AddSubFolder(root, name)
    pool.SetCurrentFolder(folder)
    known = Paths(clips_in(root))
    wanted = [p for p in cmd["paths"] if p not in known]
    if wanted:
        pool.ImportMedia(wanted)
    known = Paths(clips_in(root))
    clips = []
    for path in cmd["paths"]:
        clip = known.get(path)
        if clip:
            clips.append({"path": path, "name": clip.GetName(), "fps": clip.GetClipProperty("FPS"),
                          "frames": clip.GetClipProperty("Frames"), "startTimecode": clip.GetClipProperty("Start TC"),
                          "resolution": clip.GetClipProperty("Resolution"), "channels": clip.GetClipProperty("Audio Ch")})
    out({"clips": clips})

def timeline_named(name):
    for index in range(1, project.GetTimelineCount() + 1):
        found = project.GetTimelineByIndex(index)
        if found and found.GetName() == name:
            return found
    return None

\#(emptyCheck)
def contents(timeline):
    return {kind: [len(timeline.GetItemListInTrack(kind, index) or []) for index in range(1, (timeline.GetTrackCount(kind) or 0) + 1)]
            for kind in ("video", "audio", "subtitle")}

def empty_timeline(base):
    # A timeline of that name with nothing on it at all (left by an earlier try) is used again;
    # one with anything on it is never touched: then "Name 2", "Name 3"… instead.
    name, number = base, 2
    while timeline_named(name) is not None and not is_empty(contents(timeline_named(name))):
        name = "%s %d" % (base, number)
        number += 1
    return timeline_named(name) or pool.CreateEmptyTimeline(name), name

def timeline_name(name):
    # Resolve turns a colon in a timeline name into a full stop: ask for that name straight away,
    # so the timeline can be found by it afterwards.
    return name.replace(":", ".")

\#(placing)

def rate_of(timeline):
    # "29.97 DF" and the like: the number before any words.
    try:
        return float(str(timeline.GetSetting("timelineFrameRate") or "0").split()[0])
    except Exception:
        return 0.0

if action == "createTimeline":
    # An empty timeline at the asked frame rate if Resolve allows it (whole rates only, through
    # scripting); the rate it really has is what the edit is placed in.
    timeline, name = empty_timeline(timeline_name(cmd["name"]))
    if timeline is None:
        out({"error": "Couldn't create the timeline " + name})
    rate = cmd.get("frameRate")
    if rate:
        timeline.SetSetting("useCustomSettings", "1")
        text = ("%.3f" % rate).rstrip("0").rstrip(".")
        if not any(timeline.SetSetting("timelineFrameRate", t) for t in ([text + " DF", text] if cmd.get("drop") else [text])):
            timeline.SetSetting("useCustomSettings", "0")
    # Another shape than asked: the asked size (the same shape keeps the project's own).
    asked, now = cmd.get("size"), size_of(timeline)
    if asked and now[0] and now[1] and abs(asked[0] / asked[1] - now[0] / now[1]) > 0.01:
        timeline.SetSetting("useCustomSettings", "1")
        timeline.SetSetting("timelineResolutionWidth", str(asked[0]))
        timeline.SetSetting("timelineResolutionHeight", str(asked[1]))
    out({"timeline": timeline.GetName(), "rate": rate_of(timeline), "size": size_of(timeline)})

if action == "buildTimeline":
    root = pool.GetRootFolder()
    known = Paths(clips_in(root))
    timeline, name = empty_timeline(timeline_name(cmd["name"]))
    if timeline is None:
        out({"error": "Couldn't create the timeline " + name})
    project.SetCurrentTimeline(timeline)
    # (Only ever an empty timeline, so the hidden lanes are switched off even on its own tracks.)
    while timeline.GetTrackCount("video") < cmd.get("videoTracks", 1):
        if not timeline.AddTrack("video"):
            out({"error": "DaVinci Resolve didn't add a track to the timeline " + name + ". Is it locked?"})
    for track in cmd.get("disabledTracks", []):
        timeline.SetTrackEnable("video", track, False)
    # The clips' own sound is on audio track 1, the rest below it. (Mono files too go on stereo tracks, at their own level: a mono
    # track is 3 dB quieter. Before Resolve 21 a stereo one would play them on the left only.)
    stereo = resolve.GetVersion()[0] >= 21
    for index, track in enumerate(cmd.get("soundTracks", []), 2):
        while timeline.GetTrackCount("audio") < index:
            if not timeline.AddTrack("audio", "stereo" if stereo else track["kind"]):
                out({"error": "DaVinci Resolve didn't add a track to the timeline " + name + ". Is it locked?"})
        timeline.SetTrackName("audio", index, track["name"])
        timeline.SetTrackEnable("audio", index, track["on"])
    start = timeline.GetStartFrame()
    infos, wanted = [], []
    for item in cmd.get("items", []):
        clip = known.get(item["path"])
        if clip is None:
            continue
        infos.append({"mediaPoolItem": clip, "startFrame": item["sourceIn"], "endFrame": item["sourceOut"],
                      "trackIndex": item.get("track", 1), "recordFrame": start + item["recordIn"],
                      "mediaType": item.get("mediaType", 1)})
        wanted.append(item)
    placed = pool.AppendToTimeline(infos) or []
    eases = {"in": resolve.DYNAMIC_ZOOM_EASE_IN, "out": resolve.DYNAMIC_ZOOM_EASE_OUT,
             "inOut": resolve.DYNAMIC_ZOOM_EASE_IN_AND_OUT, "linear": resolve.DYNAMIC_ZOOM_EASE_LINEAR}
    groups = {g.GetName(): g for g in (project.GetColorGroupsList() or [])}
    zoomed = graded = grouped = transitions = 0
    # Where each picture really went (as Resolve counts), to read changes against later.
    sent, sounds, levels = [], [], True
    frozen = set()
    for timelineItem, item in zip(placed, wanted):
        if timelineItem is None:
            continue
        # A held frame: 0% speed, its length kept (SetSpeed is new in Resolve 21.2; else the marker stays).
        if item.get("freeze"):
            try:
                if timelineItem.SetSpeed({"Percentage": 0.0, "RippleTimeline": False}):
                    frozen.add(item.get("key"))
            except Exception:
                pass
        if item.get("key"):
            sent.append({"key": item["key"], "track": item.get("track", 1), "start": timelineItem.GetStart() - start,
                         "end": timelineItem.GetEnd() - start, "sourceStart": timelineItem.GetSourceStartFrame(),
                         "sourceEnd": timelineItem.GetSourceEndFrame()})
        if item.get("mediaType") == 2:
            sounds.append({"track": item.get("track", 1), "start": timelineItem.GetStart() - start, "end": timelineItem.GetEnd() - start})
            # Its volume and fades (Resolve 21.2; else said).
            try:
                if "volume" in item:
                    levels = bool(timelineItem.SetProperties({"AudioVolumeEnabled": True, "AudioVolume": item["volume"]})) and levels
                if "fades" in item:
                    levels = bool(timelineItem.SetFades({"FadeIn": item["fades"][0], "FadeOut": item["fades"][1]})) and levels
            except Exception:
                levels = False
        # The transition into it, centred on the cut (AddTransition is new in Resolve 21.2); else Cross Dissolve and a marker.
        wanted_transition = item.get("transition")
        if wanted_transition:
            made, exact = None, False
            tries = [(wanted_transition["type"], wanted_transition["category"])]
            if wanted_transition["type"] != "Cross Dissolve":
                tries.append(("Cross Dissolve", "simple"))
            for number, (kind, category) in enumerate(tries):
                try:
                    made = timelineItem.AddTransition({"type": kind, "category": category, "position": "start", "alignment": "center",
                                                       "duration": wanted_transition["frames"]})
                except Exception:
                    made = None
                if made:
                    exact = number == 0
                    break
            if made:
                transitions += 1
            if not exact and not wanted_transition.get("marked"):
                timeline.AddMarker(item["recordIn"], "Sky", wanted_transition["name"], "", 1, "pluck")
        zoom = item.get("zoom")
        if zoom and timelineItem.SetProperties({"DynamicZoomEnabled": True, "DynamicZoomEase": eases.get(zoom, resolve.DYNAMIC_ZOOM_EASE_IN_AND_OUT)}):
            zoomed += 1
        if item.get("group"):
            group = groups.get(item["group"]) or project.AddColorGroup(item["group"])
            if group:
                groups[item["group"]] = group
                if timelineItem.AssignToColorGroup(group):
                    grouped += 1
        if item.get("cdl") and timelineItem.SetCDL(item["cdl"]):
            graded += 1
        if item.get("clipColor"):
            timelineItem.SetClipColor(item["clipColor"])
        # The Inspector's settings (zoom, position, rotation, flips, cropping, opacity).
        for key, value in placed_as(timeline, known.get(item["path"]), item.get("properties") or {}).items():
            timelineItem.SetProperty(key, value)
    missed = 0
    for marker in cmd.get("markers", []):
        if marker.get("freezeOf") and marker["freezeOf"] in frozen:
            continue
        if not timeline.AddMarker(marker["frame"], marker.get("color", "Blue"), marker["name"], marker.get("note", ""), marker.get("duration", 1),
                                  marker.get("customData", "")):
            missed += 1
    # Subtitles: the .srt into the media pool, then onto a subtitle track from the start.
    subtitles = "none"
    if cmd.get("subtitles"):
        subtitles = "failed"
        try:
            imported = pool.ImportMedia([cmd["subtitles"]]) or []
            if imported:
                if timeline.GetTrackCount("subtitle") < 1:
                    timeline.AddTrack("subtitle")
                added = pool.AppendToTimeline([{"mediaPoolItem": imported[0], "recordFrame": start, "trackIndex": 1}])
                subtitles = "added" if added else "imported"
        except Exception:
            pass
    out({"timeline": timeline.GetName(), "project": project.GetName(), "sent": sent, "sounds": sounds, "levels": levels, "missedMarkers": missed, "placed": len(placed), "asked": len(infos), "frozen": len(frozen), "zoomed": zoomed, "transitions": transitions, "graded": graded, "grouped": grouped, "start": start, "subtitles": subtitles})

if action == "renderAnalysis":
    # Small H.264 copies with sound of clips Pluck can't read itself (RED, BRAW), rendered from a
    # temporary timeline as individual clips. The timeline and job are always removed again.
    import os, time
    target = cmd["folder"]
    if os.path.exists(target) and not os.path.isdir(target):
        out({"error": "The folder for analysis copies is a file: " + target})
    os.makedirs(target, exist_ok=True)
    root = pool.GetRootFolder()
    name = cmd.get("bin") or "Pluck"
    folder = next((f for f in root.GetSubFolderList() if f.GetName() == name), None) or pool.AddSubFolder(root, name)
    pool.SetCurrentFolder(folder)
    known = Paths(clips_in(root))
    wanted = [p for p in cmd["paths"] if p not in known]
    if wanted:
        pool.ImportMedia(wanted)
    known = Paths(clips_in(root))
    paths = [p for p in cmd["paths"] if p in known]
    clips = [known[p] for p in paths]
    if not clips:
        out({"error": "DaVinci Resolve couldn't import the footage."})
    previous = project.GetCurrentTimeline()
    timeline = pool.CreateTimelineFromClips("Pluck analysis " + str(int(time.time())), clips)
    if timeline is None:
        out({"error": "Couldn't make a timeline for the analysis copies."})
    job = None
    status = {}
    try:
        project.SetCurrentTimeline(timeline)
        codecs = project.GetRenderCodecs("mp4") or {}
        codec = next((v for k, v in codecs.items() if "264" in k or "264" in v), "H264")
        project.SetCurrentRenderFormatAndCodec("mp4", codec)
        project.SetCurrentRenderMode(0)
        project.SetRenderSettings({"SelectAllFrames": True, "TargetDir": target, "ExportVideo": True, "ExportAudio": True,
                                   "FormatWidth": 640, "FormatHeight": 360})
        job = project.AddRenderJob()
        if job:
            project.StartRendering([job])
            while project.IsRenderingInProgress():
                time.sleep(0.5)
            status = project.GetRenderJobStatus(job) or {}
    finally:
        if job:
            project.DeleteRenderJob(job)
        pool.DeleteTimelines([timeline])
        if previous:
            project.SetCurrentTimeline(previous)
    # Which file belongs to which clip: Resolve names each one after its clip.
    files = sorted(os.listdir(target))
    result = {}
    for path, clip in zip(paths, clips):
        stem = os.path.splitext(clip.GetName())[0]
        match = next((f for f in files if f.startswith(stem)), None)
        if match:
            result[path] = os.path.join(target, match)
    out({"copies": result, "status": status.get("JobStatus", "")})

if action == "cleanUp":
    # Temporary analysis timelines left behind by an interrupted run.
    leftovers = []
    for index in range(1, project.GetTimelineCount() + 1):
        timeline = project.GetTimelineByIndex(index)
        if timeline and timeline.GetName().startswith("Pluck analysis "):
            leftovers.append(timeline)
    if leftovers:
        pool.DeleteTimelines(leftovers)
    out({"removed": len(leftovers)})

if action == "poolClips":
    # The project's video clips: where their files are, their frame rate and length.
    found = []
    for clip in clips_in(pool.GetRootFolder()):
        kind = clip.GetClipProperty("Type") or ""
        path = clip.GetClipProperty("File Path") or ""
        if path and "Video" in kind:
            found.append({"path": path, "name": clip.GetName(), "fps": clip.GetClipProperty("FPS"),
                          "frames": clip.GetClipProperty("Frames")})
    out({"project": project.GetName(), "clips": found})

if action == "logClips":
    # Pluck's log on each clip: description and keywords (never over someone's own description),
    # and a marker per shot. Markers from an earlier log are replaced, other markers stay.
    by_path = Paths(clips_in(pool.GetRootFolder()))
    logged = 0
    markers = 0
    for entry in cmd["clips"]:
        clip = by_path.get(entry["path"])
        if clip is None:
            continue
        meta = clip.GetMetadata() or {}
        third = clip.GetThirdPartyMetadata() or {}
        # A field is Pluck's to replace while it still says exactly what Pluck wrote in it.
        def write(field, value):
            if value and (not meta.get(field) or meta.get(field) == third.get("Pluck " + field)):
                clip.SetMetadata({field: value})
                clip.SetThirdPartyMetadata({"Pluck " + field: value})
        write("Description", entry.get("description"))
        if entry.get("keywords"):
            have = [k.strip() for k in (meta.get("Keywords") or "").split(",") if k.strip()]
            merged = have + [k for k in entry["keywords"] if k not in have]
            clip.SetMetadata({"Keywords": ", ".join(merged)})
        write("Shot Type", entry.get("shotType"))
        # (Each call removes one.)
        for _ in range(5000):
            if not clip.DeleteMarkerByCustomData("pluck"):
                break
        for m in entry.get("markers", []):
            if clip.AddMarker(m["frame"], m["color"], m["name"], m["note"], m["duration"], "pluck"):
                markers += 1
        logged += 1
    out({"logged": logged, "markers": markers})

if action == "readTimeline":
    # The timeline asked for (by name), else the one open: its markers and its picture items.
    timeline = None
    if cmd.get("timeline"):
        if cmd.get("project") and project.GetName() != cmd["project"]:
            out({"error": "wrongProject"})
        for index in range(1, project.GetTimelineCount() + 1):
            found = project.GetTimelineByIndex(index)
            if found and found.GetName() == cmd["timeline"]:
                timeline = found
                break
        if timeline is None:
            out({"error": "noTimeline"})
    else:
        timeline = project.GetCurrentTimeline()
    if timeline is None:
        out({"error": "No timeline"})
    items, transitions = [], []
    for track in range(1, timeline.GetTrackCount("video") + 1):
        for i in timeline.GetItemListInTrack("video", track) or []:
            props = i.GetProperties() or {}
            try:
                kind = i.GetType()
            except Exception:
                kind = None
            if kind == "transition":
                transitions.append({"track": track, "start": i.GetStart(), "end": i.GetEnd(), "type": props.get("TransitionType") or i.GetName() or ""})
                continue
            group = i.GetColorGroup()
            clip = i.GetMediaPoolItem()
            path = clip.GetClipProperty("File Path") if clip else None
            fps = None
            try:
                fps = float(str(clip.GetClipProperty("FPS")).split()[0]) if clip else None
            except Exception:
                fps = None
            items.append({"track": track, "name": i.GetName(), "start": i.GetStart(), "end": i.GetEnd(),
                          "sourceStart": i.GetSourceStartFrame(), "sourceEnd": i.GetSourceEndFrame(),
                          "path": path or None, "fps": fps,
                          "dynamicZoom": bool(props.get("DynamicZoomEnabled")),
                          "colorGroup": group.GetName() if group else None})
    sounds = []
    for track in range(1, timeline.GetTrackCount("audio") + 1):
        for i in timeline.GetItemListInTrack("audio", track) or []:
            sounds.append({"track": track, "start": i.GetStart(), "end": i.GetEnd()})
    markers = []
    for frame, m in (timeline.GetMarkers() or {}).items():
        markers.append({"frame": int(frame), "color": m.get("color", "Blue"), "name": m.get("name", ""), "note": m.get("note", ""),
                        "duration": int(m.get("duration", 1) or 1), "customData": m.get("customData", "")})
    out({"timeline": timeline.GetName(), "project": project.GetName(), "start": timeline.GetStartFrame(),
         "rate": rate_of(timeline), "items": items, "transitions": transitions, "sounds": sounds, "markers": markers,
         "audio": [{"track": t, "count": len(timeline.GetItemListInTrack("audio", t) or [])} for t in range(1, timeline.GetTrackCount("audio") + 1)]})

if action == "timelineInfo":
    # The open timeline (Deliver's comments become markers on it): its name, rate, range and markers.
    timeline = project.GetCurrentTimeline() if project else None
    if timeline is None:
        out({"error": "noTimeline"})
    markers = [{"frame": int(f), "data": m.get("customData", ""), "color": m.get("color", ""), "name": m.get("name", ""),
                "note": m.get("note", ""), "duration": int(m.get("duration", 1) or 1)} for f, m in (timeline.GetMarkers() or {}).items()]
    out({"timeline": timeline.GetName(), "rate": rate_of(timeline), "start": timeline.GetStartFrame(), "end": timeline.GetEndFrame(), "markers": markers})

if action == "tagMarkers":
    # "Update from Resolve": an editor's own markers imported as comments get "pluck:<new id>", so a second pull skips them.
    timeline = project.GetCurrentTimeline() if project else None
    if timeline is None:
        out({"error": "noTimeline"})
    tagged = 0
    for m in cmd["tags"]:
        if timeline.UpdateMarkerCustomData(m["frame"], m["data"]):
            tagged += 1
    out({"tagged": tagged})

if action == "addMarkers":
    # Pluck's markers by their data ("pluck:<comment id>"): the old ones go, then each is added, a frame on
    # (up to 5) when one is there already.
    timeline = project.GetCurrentTimeline() if project else None
    if timeline is None:
        out({"error": "noTimeline"})
    for data in set([m["data"] for m in cmd["markers"]] + cmd.get("remove", [])):
        for _ in range(50):
            if not timeline.DeleteMarkerByCustomData(data):
                break
    added, moved, skipped = 0, [], []
    for m in cmd["markers"]:
        done = False
        for shift in range(0, 6):
            if timeline.AddMarker(m["frame"] + shift, m["color"], m["name"], m["note"], m["duration"], m["data"]):
                done = True
                if shift:
                    moved.append(m["data"])
                break
        if done:
            added += 1
        else:
            skipped.append(m["data"])
    out({"added": added, "moved": moved, "skipped": skipped})

out({"error": "Unknown action " + action})
"""#
}
