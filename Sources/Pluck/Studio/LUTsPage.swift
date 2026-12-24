import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

/// What the LUTs page draws: the frame shown, before and through the LUT, its scope and the strip's small frames, made
/// again a moment after the grade changes (a 33-point cube, baked the way an exported LUT is).
@MainActor
@Observable
final class LUTBench {
    static let shared = LUTBench()

    /// The frame shown: nil is the test chart.
    var frame: LUTFrame.ID?
    private(set) var after: CGImage?
    private(set) var before: CGImage?
    private(set) var scope: ScopeData?
    /// The strip's frames through the LUT ("chart" for the test chart).
    private(set) var thumbs: [String: CGImage] = [:]
    private(set) var problem: String?
    /// Grades before the last changes, for Undo.
    private(set) var history: [LUTGrade] = []

    private var task: Task<Void, Never>?
    private var cube: (key: LUTGrade, data: Data)?
    private var views: [LUTSpace: Data] = [:]
    private var codes: [String: CIImage] = [:]
    private var conversions: [[LUTSpace]: Data] = [:]
    private var lastRemembered = Date.distantPast

    /// Keeps the grade as it was before a change (a drag's many changes are one step).
    func remember(_ grade: LUTGrade) {
        if Date().timeIntervalSince(lastRemembered) > 0.6 { history.append(grade); if history.count > 100 { history.removeFirst() } }
        lastRemembered = Date()
    }

    func undo() -> LUTGrade? { lastRemembered = .distantPast; return history.popLast() }
    func forgetHistory() { history = []; lastRemembered = .distantPast }

    /// The newest grade waiting to be drawn.
    private var next: LUTProject?

    /// One picture at a time, always the newest grade next: the picture follows during a drag, however fast it changes.
    func update(_ project: LUTProject) {
        next = project
        guard task == nil else { return }
        task = Task {
            while let project = next {
                next = nil
                await draw(project)
                try? await Task.sleep(for: .milliseconds(15))
            }
            task = nil
        }
    }

    private func draw(_ project: LUTProject) async {
        var grade = project.grade
        grade.size = LUTPreview.size
        do {
            if cube?.key != grade {
                let baked = try await LUTBuilder.bake(grade, engine: .gpu)
                guard !Task.isCancelled else { return }
                cube = (grade, LUTPreview.data(baked))
            }
            // (A look LUT is seen through a plain conversion to Rec.709, and so is its before.)
            for space in grade.lookOnly ? [grade.to, grade.from] : [] where views[space] == nil {
                views[space] = LUTPreview.data(try await LUTBuilder.bake(LUTPreview.viewGrade(space).sized(LUTPreview.size), engine: .gpu))
            }
            problem = nil
        } catch {
            problem = error.localizedDescription
            return
        }
        guard let data = cube?.data else { return }
        let view = grade.lookOnly ? views[grade.to] : nil
        func through(_ image: CIImage) -> CIImage {
            let graded = LUTPreview.apply(data, size: LUTPreview.size, to: image)
            return view.map { LUTPreview.apply($0, size: LUTPreview.size, to: graded) } ?? graded
        }
        // A frame shot in another log, in the LUT's input.
        func input(_ key: String) -> CIImage? {
            guard let image = load(key, from: grade.from) else { return nil }
            guard let shotIn = project.frames.first(where: { $0.id.uuidString == key })?.shotIn, shotIn != grade.from else { return image }
            let pair = [shotIn, grade.from]
            if conversions[pair] == nil { conversions[pair] = LUTPreview.data(LUTPreview.conversion(from: shotIn, to: grade.from)) }
            return LUTPreview.apply(conversions[pair]!, size: LUTPreview.size, to: image)
        }
        let key = frame.map(\.uuidString) ?? "chart"
        if let shown = input(key) {
            let graded = through(shown)
            after = LUTPreview.shown(graded, width: 1600)
            // (The frame as the input has it: log straight to the screen, as an editor shows it without a LUT; for a
            // look LUT, plainly in Rec.709.)
            let plain = grade.lookOnly ? views[grade.from].map { LUTPreview.apply($0, size: LUTPreview.size, to: shown) } ?? shown : shown
            before = LUTPreview.shown(plain, width: 1600)
            scope = LUTPreview.scope(graded)
        }
        var made: [String: CGImage] = [:]
        for id in ["chart"] + project.frames.map(\.id.uuidString) {
            guard let image = input(id) else { continue }
            let scale = min(1, 192 / max(image.extent.width, 1))
            let small = image.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1])
            made[id] = LUTPreview.shown(through(small), width: 192)
        }
        thumbs = made
    }

    /// A frame's code values (the chart drawn for the input), kept while the page is open.
    private func load(_ key: String, from: LUTSpace) -> CIImage? {
        let cacheKey = key == "chart" ? "chart-\(from.id)" : key
        if let image = codes[cacheKey] { return image }
        let image = key == "chart" ? LUTFrames.chart(from) : UUID(uuidString: key).flatMap(LUTFrames.load)
        codes[cacheKey] = image
        return image
    }
}

extension LUTGrade {
    func sized(_ size: Int) -> LUTGrade { var copy = self; copy.size = size; return copy }
}

/// The LUTs page: a grade made to become a LUT, judged on frames, with only the tools that go into a LUT.
struct LUTsPage: View {
    @State private var library = LUTLibrary.shared
    @State private var bench = LUTBench.shared
    @State private var engine = FilmEngine.shared
    @AppStorage("lutsCompare") private var compare = Compare.wipe
    @AppStorage("lutsScope") private var scopeKind = ScopeKind.parade
    @AppStorage("lutsLeft") private var left = LeftTool.wheels
    @AppStorage("lutsRight") private var right = RightTool.curves
    @State private var split = 0.55
    @State private var exporting = false
    @State private var adding = false
    @State private var clip: LUTFrames.Clip?
    /// Clips still to choose a frame of, and files that couldn't be read.
    @State private var clipsLeft: [URL] = []
    @State private var unread: [String] = []
    @State private var dropTargeted = false
    @State private var renaming = false
    @State private var newName = ""

    enum Compare: String { case wipe, sideBySide, lutOnly }
    enum LeftTool: String { case wheels, warper, mixer }
    enum RightTool: String { case curves, hue, film, mixer }

    private var grade: LUTGrade { library.current.grade }

    /// Changes the grade (kept for Undo) and draws again.
    private func change(_ edit: (inout LUTGrade) -> Void) {
        var project = library.current
        let old = project.grade
        edit(&project.grade)
        guard project.grade != old else { return }
        bench.remember(old)
        library.current = project
    }

    var body: some View {
        let panel = RoundedRectangle(cornerRadius: Design.Studio.panelRadius, style: .continuous)
        VStack(spacing: 0) {
            header.padding(.leading, PhotoPage.trafficLights)
            VStack(spacing: Design.Studio.panelGap) {
                HStack(spacing: Design.Studio.panelGap) {
                    viewer.background(Design.Studio.panel, in: panel).clipShape(panel)
                    VStack(spacing: Design.Studio.panelGap) {
                        steps.frame(height: 96).frame(maxWidth: .infinity).background(Design.Studio.panel, in: panel)
                        scopes.background(Design.Studio.panel, in: panel).clipShape(panel)
                    }
                    .frame(width: 368)
                }
                strip.frame(height: 70).background(Design.Studio.panel, in: panel).clipShape(panel)
                HStack(spacing: Design.Studio.panelGap) {
                    leftPalette.frame(maxWidth: .infinity, maxHeight: .infinity).background(Design.Studio.panel, in: panel)
                    rightPalette.frame(width: 500).frame(maxHeight: .infinity).background(Design.Studio.panel, in: panel)
                }
                .frame(height: 272)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .navigationTitle("")
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: drop)
        .onAppear { fixTools(); bench.update(library.current) }
        .onChange(of: library.current) { fixTools(); bench.update(library.current) }
        .onChange(of: bench.frame) { bench.update(library.current) }
        .onChange(of: library.currentID) { bench.forgetHistory(); bench.frame = nil }
        .sheet(isPresented: $exporting) { LUTExportSheet(project: library.current) { exporting = false } }
        .sheet(item: Binding(get: { clip.map(ClipChoice.init) }, set: { clip = $0?.clip })) { choice in
            LUTClipSheet(clip: choice.clip) { clip = nil }
        }
        .onChange(of: clip == nil) { _, closed in if closed { Task { await nextClip() } } }
        .alert(String(localized: "Couldn’t read \(unread.formatted(.list(type: .and)))"), isPresented: Binding(get: { clip == nil && !unread.isEmpty }, set: { if !$0 { unread = [] } })) {}
        .fileImporter(isPresented: $adding, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
        .alert("Rename LUT", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") { change { $0.name = newName } }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// A tool no longer offered (film turned on, a look chosen) gives way to one that is.
    private func fixTools() {
        if left == .warper, !LUTBuilder.offers(.warper, grade) { left = .wheels }
        if right == .hue, !LUTBuilder.offers(.hueCurves, grade) { right = .curves }
        if right == .curves, !LUTBuilder.offers(.curves, grade) { right = .film }
        if right == .film, !LUTBuilder.offers(.film, grade) { right = .curves }
        // (A look LUT keeps only the wheels and the mixer: the mixer takes the right.)
        if grade.lookOnly { right = .mixer; if left == .mixer { left = .wheels } } else if right == .mixer { right = .curves }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 16) {
            Menu {
                Picker("LUT", selection: Binding(get: { library.currentID }, set: { library.currentID = $0 })) {
                    ForEach(library.projects) { Text(verbatim: $0.grade.name).tag(Optional($0.id)) }
                }
                .pickerStyle(.inline)
                Divider()
                Button("New LUT") { library.add() }
                Button("Duplicate") { library.duplicate() }
                Button("Rename…") { newName = grade.name; renaming = true }
                Button("Delete", role: .destructive) { library.delete() }.disabled(library.projects.count < 2)
            } label: { StudioMenuLabel(title: grade.name) }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .accessibilityLabel(Text("LUT"))
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                spaceMenu(String(localized: "From"), grade.from, LUTSpace.inputs) { space in change { $0.from = space } }
                Image(systemName: "arrow.right").font(.system(size: 11)).foregroundStyle(Design.Studio.textFaint)
                spaceMenu(String(localized: "To"), grade.to, LUTSpace.outputs) { space in
                    change { $0.to = space; if space.sceneReferred { $0.filmOn = false } }
                }
            }
            Spacer(minLength: 0)
            Button { if let old = bench.undo() { var project = library.current; project.grade = old; library.current = project } } label: {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 13)).frame(width: 28, height: 28).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Design.Studio.textQuiet)
            .disabled(bench.history.isEmpty)
            .keyboardShortcut("z", modifiers: .command)
            .help("Undo")
            Button { exporting = true } label: { Label("Export LUT", systemImage: "cube") }
                .buttonStyle(StudioFlatButtonStyle(prominent: true))
        }
        .padding(.trailing, 14)
        .frame(height: PhotoPage.titleBar + 12)
    }

    private func spaceMenu(_ label: String, _ space: LUTSpace, _ options: [LUTSpace], set: @escaping (LUTSpace) -> Void) -> some View {
        Menu {
            ForEach(options) { option in Button(option.title) { set(option) } }
        } label: {
            HStack(spacing: 8) {
                Text(verbatim: label).foregroundStyle(Design.Studio.textQuiet)
                Text(verbatim: space.title)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Design.Studio.textFaint)
            }
            .font(Design.Studio.body)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Design.Studio.panel, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
            .contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).fixedSize()
        .accessibilityLabel(Text(verbatim: label))
    }

    // MARK: - Viewer

    private var shownFrame: LUTFrame? { library.current.frames.first { $0.id == bench.frame } }

    private var viewer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: shownFrame?.name ?? String(localized: "Test chart"))
                if let timecode = shownFrame?.timecode { Text(verbatim: timecode).monospacedDigit().foregroundStyle(Design.Studio.textQuiet) }
                if let frame = shownFrame { shotInMenu(frame) }
                Spacer()
                StudioSegmented(options: [(Compare.wipe, "Wipe"), (.sideBySide, "Side by side"), (.lutOnly, "LUT only")], selection: $compare)
            }
            .font(Design.Studio.body)
            .padding(.leading, 14).padding(.trailing, 10)
            .frame(height: 36)
            GeometryReader { geo in
                picture(in: geo.size)
            }
            .background(Design.Studio.backdrop, in: .rect(cornerRadius: 8, style: .continuous))
            .clipShape(.rect(cornerRadius: 8, style: .continuous))
            .padding([.horizontal, .bottom], 8)
        }
    }

    /// The log the frame was shot in: converted to the LUT's input, so a C-Log2 clip can judge a DWG LUT.
    private func shotInMenu(_ frame: LUTFrame) -> some View {
        let space = frame.shotIn ?? grade.from
        return Menu {
            ForEach(LUTSpace.inputs) { option in Button(option.title) { library.setShotIn(frame.id, option) } }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: space.short)
                if space != grade.from {
                    Image(systemName: "arrow.right").font(.system(size: 9))
                    Text(verbatim: grade.from.short)
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Design.Studio.textFaint)
            }
            .font(Design.Studio.hint)
            .foregroundStyle(Design.Studio.textQuiet)
            .padding(.horizontal, 8).frame(height: 22)
            .background(Design.Studio.raised, in: .capsule)
            .contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).fixedSize()
        .help("Shot in")
        .accessibilityLabel(Text("Shot in"))
        .accessibilityValue(Text(verbatim: space.title))
    }

    @ViewBuilder private func picture(in size: CGSize) -> some View {
        if let after = bench.after {
            let aspect = CGFloat(after.width) / CGFloat(max(after.height, 1))
            let fit = compare == .sideBySide
                ? fitted(aspect, in: CGSize(width: size.width / 2 - 4, height: size.height))
                : fitted(aspect, in: size)
            let before = bench.before.map { Image(decorative: $0, scale: 1).resizable() }
            let shownAfter = Image(decorative: after, scale: 1).resizable()
            let label = grade.from.sceneReferred && !grade.lookOnly ? String(localized: "Log") : String(localized: "Before")
            ZStack {
                switch compare {
                case .lutOnly:
                    shownAfter.frame(width: fit.width, height: fit.height)
                case .sideBySide:
                    HStack(spacing: 8) {
                        before?.frame(width: fit.width, height: fit.height).overlay(alignment: .bottomLeading) { corner(label) }
                        shownAfter.frame(width: fit.width, height: fit.height).overlay(alignment: .bottomTrailing) { corner("LUT") }
                    }
                case .wipe:
                    ZStack(alignment: .leading) {
                        shownAfter
                        before?.mask(alignment: .leading) { Rectangle().frame(width: fit.width * split) }
                        Rectangle().fill(Design.Studio.text.opacity(0.85)).frame(width: 1).offset(x: fit.width * split)
                        Circle().fill(Design.Studio.text).frame(width: 18, height: 18).shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                            .offset(x: fit.width * split - 9)
                    }
                    .frame(width: fit.width, height: fit.height)
                    .overlay(alignment: .bottomLeading) { corner(label) }
                    .overlay(alignment: .bottomTrailing) { corner("LUT") }
                    .contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 0).onChanged { split = min(max($0.location.x / fit.width, 0), 1) })
                    .accessibilityElement()
                    .accessibilityLabel(Text("Before and through the LUT"))
                    .accessibilityValue(Text(split, format: .percent.precision(.fractionLength(0))))
                }
            }
            .frame(width: size.width, height: size.height)
        } else if let problem = bench.problem {
            Text(verbatim: problem).font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
                .frame(width: size.width, height: size.height)
        } else {
            ProgressView().controlSize(.small).frame(width: size.width, height: size.height)
        }
    }

    private func fitted(_ aspect: CGFloat, in size: CGSize) -> CGSize {
        let width = min(size.width, size.height * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    private func corner(_ text: String) -> some View {
        Text(verbatim: text).font(Design.Studio.hint).foregroundStyle(Design.Studio.text.opacity(0.8)).padding(8)
    }

    // MARK: - Steps and scopes

    /// The grade's steps in the order they're worked: the input, balance, film, curves, the output.
    private var steps: some View {
        HStack(spacing: 6) {
            pill(grade.from.short, help: grade.from.title)
            arrow
            step("Balance", symbol: "circle.circle", on: right != .film || !LUTBuilder.offers(.film, grade)) { left = .wheels; if right == .film { right = .curves } }
            if LUTBuilder.offers(.film, grade) {
                arrow
                step("Film", symbol: "film", on: right == .film, dim: !grade.filmOn) { right = .film }
            }
            if LUTBuilder.offers(.curves, grade) {
                arrow
                step("Curves", symbol: "point.topleft.down.to.point.bottomright.curvepath", on: false) { right = .curves }
            }
            arrow
            pill(grade.to.short, help: grade.to.title)
        }
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(Design.Studio.textFaint).accessibilityHidden(true)
    }

    private func pill(_ text: String, help: String) -> some View {
        Text(verbatim: text).font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
            .padding(.horizontal, 10).frame(minWidth: 46).frame(height: 30)
            .background(Design.Studio.raised, in: .capsule)
            .help(Text(verbatim: help))
    }

    private func step(_ title: LocalizedStringKey, symbol: String, on: Bool, dim: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 13))
                Text(title).font(Design.Studio.hint)
            }
            .foregroundStyle(on ? Design.Studio.text : Design.Studio.textQuiet)
            .opacity(dim ? 0.55 : 1)
            .frame(width: 58, height: 46)
            .background {
                let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                shape.fill(Design.Studio.raised)
                if on { shape.strokeBorder(Design.Brand.pink, lineWidth: 1.5) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var scopes: some View {
        VStack(spacing: 6) {
            HStack {
                StudioSegmented(options: [(ScopeKind.parade, "Parade"), (.waveform, "Waveform"), (.vectorscope, "Vector")], selection: $scopeKind)
                Spacer()
            }
            ScopesView(data: bench.scope, kind: scopeKind, fit: scopeKind == .vectorscope)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    // MARK: - Frames

    private var strip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                tile(nil, name: String(localized: "Test chart"), timecode: nil)
                ForEach(library.current.frames) { frame in
                    tile(frame.id, name: frame.name, timecode: frame.timecode)
                        .contextMenu { Button("Remove Frame", role: .destructive) { if bench.frame == frame.id { bench.frame = nil }; library.removeFrame(frame) } }
                }
                Button { adding = true } label: {
                    Image(systemName: "plus").font(.system(size: 13)).foregroundStyle(Design.Studio.textQuiet)
                        .frame(width: 54, height: 54)
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(dropTargeted ? Design.Brand.pink : Design.Studio.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3])) }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Add frames: stills, or a moment of a clip")
                .accessibilityLabel(Text("Add frames"))
            }
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
        }
        .scrollIndicators(.never)
    }

    private func tile(_ id: LUTFrame.ID?, name: String, timecode: String?) -> some View {
        let on = bench.frame == id
        return Button { bench.frame = id } label: {
            ZStack(alignment: .bottomLeading) {
                Design.Studio.raised
                if let thumb = bench.thumbs[id?.uuidString ?? "chart"] {
                    Image(decorative: thumb, scale: 1).resizable().aspectRatio(contentMode: id == nil ? .fit : .fill)
                }
                if let timecode {
                    Text(verbatim: timecode).font(.system(size: 10)).monospacedDigit().foregroundStyle(Design.Studio.text)
                        .padding(.horizontal, 5).padding(.top, 10).padding(.bottom, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
                }
            }
            .frame(width: 96, height: 54)
            .clipShape(.rect(cornerRadius: 5))
            .opacity(on ? 1 : 0.75)
            .overlay { if on { RoundedRectangle(cornerRadius: 7).strokeBorder(Design.Brand.pink, lineWidth: 2).padding(-3) } }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: [name, timecode].compactMap { $0 }.joined(separator: " · ")))
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        Task {
            var urls: [URL] = []
            for provider in providers {
                if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                   let file = URL(dataRepresentation: url, relativeTo: nil) { urls.append(file) }
            }
            add(urls)
        }
        return true
    }

    /// Stills straight in; a clip opens its frame chooser.
    private func add(_ urls: [URL]) {
        let clips = urls.filter { LUTFrames.videoTypes.contains($0.pathExtension.lowercased()) }
        unread += library.addStills(urls.filter { !clips.contains($0) }).map(\.lastPathComponent)
        clipsLeft += clips
        if clip == nil { Task { await nextClip() } }
    }

    /// The frame chooser for the next clip that can be read.
    private func nextClip() async {
        while clip == nil, !clipsLeft.isEmpty {
            let file = clipsLeft.removeFirst()
            clip = await LUTFrames.Clip(file)
            if clip == nil { unread.append(file.lastPathComponent) }
        }
    }

    // MARK: - Palettes

    private var leftPalette: some View {
        VStack(spacing: 10) {
            HStack {
                StudioSegmented(options: leftOptions, selection: $left)
                Spacer()
                resetButton { change { $0.adjust.wheels = ColorWheels(); $0.adjust.mixer = ColorMixer(); $0.adjust.curves.warp = nil } }
            }
            Group {
                switch left {
                case .wheels: wheels
                case .warper:
                    CurvesEditor(curves: grade.adjust.curves, colour: true, warper: true, part: .warper) { curves in change { $0.adjust.curves = curves } }
                        .frame(maxWidth: 420)
                case .mixer:
                    ColorMixerEditor(mixer: grade.adjust.mixer, points: false, targeting: false) { mixer in change { $0.adjust.mixer = mixer } }
                        .frame(maxWidth: 420)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider().overlay(Design.Studio.raised)
            fields
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12)
    }

    private var leftOptions: [(value: LeftTool, title: LocalizedStringKey)] {
        [(.wheels, "Wheels")] + (LUTBuilder.offers(.warper, grade) ? [(.warper, "Warper")] : []) + (grade.lookOnly ? [] : [(.mixer, "Mixer")])
    }

    private func resetButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "arrow.counterclockwise").font(.system(size: 12)).frame(width: 24, height: 24).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Design.Studio.textQuiet)
        .help("Reset")
        .accessibilityLabel(Text("Reset"))
    }

    private var wheels: some View {
        HStack(alignment: .top) {
            Spacer(minLength: 0)
            wheel("Lift", \.lift)
            Spacer(minLength: 0)
            wheel("Gamma", \.gamma)
            Spacer(minLength: 0)
            wheel("Gain", \.gain)
            Spacer(minLength: 0)
            wheel("Offset", \.offset)
            Spacer(minLength: 0)
        }
    }

    private func wheel(_ title: LocalizedStringKey, _ path: WritableKeyPath<ColorWheels.Primaries, ColorWheels.Wheel>) -> some View {
        let value = grade.adjust.wheels.primaries[keyPath: path]
        let rgb = value.rgb
        return VStack(spacing: 7) {
            HStack {
                Text(title)
                Spacer()
                if !value.isDefault {
                    Button { change { $0.adjust.wheels.primaries[keyPath: path] = .init() } } label: { Image(systemName: "arrow.counterclockwise").font(.system(size: 10)) }
                        .buttonStyle(.plain).foregroundStyle(Design.Studio.textQuiet).help("Reset").accessibilityLabel(Text("Reset"))
                }
            }
            .font(Design.Studio.body)
            .frame(width: 150, height: 18)
            ColorWheelsEditor.Wheel(x: value.x, y: value.y, ring: true) { x, y in
                change { $0.adjust.wheels.primaries[keyPath: path].x = x; $0.adjust.wheels.primaries[keyPath: path].y = y }
            }
            .frame(width: 112, height: 112)
            .accessibilityLabel(Text(title))
            StudioSlider(value: Binding(get: { value.master }, set: { m in change { $0.adjust.wheels.primaries[keyPath: path].master = m } }),
                         range: -0.5...0.5, label: title)
                .frame(width: 112)
            HStack(spacing: 0) {
                ForEach(Array([rgb.0, rgb.1, rgb.2].enumerated()), id: \.offset) { index, push in
                    Text(verbatim: String(format: "%.2f", value.master + push).replacingOccurrences(of: "-", with: "−"))
                        .foregroundStyle([Design.rgb(0xE08A8A), Design.rgb(0x8CCB98), Design.rgb(0x8FA9E6)][index])
                        .frame(width: 38)
                }
            }
            .font(Design.Studio.hint.monospacedDigit())
        }
    }

    /// The primaries beside the wheels, as numbers to drag.
    private var fields: some View {
        HStack {
            field("Exposure", \.exposure, range: -4...4, step: 0.01, format: "%+.2f")
            Spacer(minLength: 0)
            field("Contrast", \.contrast, range: -100...100, step: 0.5, format: "%+.0f")
            Spacer(minLength: 0)
            field("Temperature", \.temperature, range: -100...100, step: 0.5, format: "%+.0f")
            Spacer(minLength: 0)
            field("Tint", \.tint, range: -100...100, step: 0.5, format: "%+.0f")
            Spacer(minLength: 0)
            field("Saturation", \.saturation, range: -100...100, step: 0.5, format: "%+.0f")
            Spacer(minLength: 0)
            field("Vibrance", \.vibrance, range: -100...100, step: 0.5, format: "%+.0f")
            Spacer(minLength: 0)
            field("Whites", \.whites, range: -100...100, step: 0.5, format: "%+.0f")
            if LUTBuilder.offers(.blacks, grade) {
                Spacer(minLength: 0)
                field("Blacks", \.blacks, range: -100...100, step: 0.5, format: "%+.0f")
            }
        }
    }

    private func field(_ title: LocalizedStringKey, _ path: WritableKeyPath<PhotoAdjustments, Double>, range: ClosedRange<Double>,
                       step: Double, format: String) -> some View {
        LUTNumberField(title: title, value: grade.adjust[keyPath: path], range: range, step: step, format: format) { v in
            change { $0.adjust[keyPath: path] = v }
        }
    }

    private var rightPalette: some View {
        VStack(spacing: 10) {
            HStack {
                StudioSegmented(options: rightOptions, selection: $right)
                Spacer()
                if right == .film, LUTBuilder.offers(.film, grade) {
                    Toggle("Film", isOn: Binding(get: { grade.filmOn }, set: { on in change { $0.filmOn = on } }))
                        .toggleStyle(StudioSwitchStyle())
                        .disabled(engine.state != .ready && !grade.filmOn)
                }
            }
            Group {
                switch right {
                case .curves: CurvesEditor(curves: grade.adjust.curves, part: .tone, square: false) { curves in change { $0.adjust.curves = curves } }
                case .hue: CurvesEditor(curves: grade.adjust.curves, colour: true, start: .hueHue, part: .colour, square: false) { curves in change { $0.adjust.curves = curves } }
                case .film: LUTFilmPanel(grade: grade, engine: engine) { edit in change(edit) }
                case .mixer:
                    ColorMixerEditor(mixer: grade.adjust.mixer, points: false, targeting: false) { mixer in change { $0.adjust.mixer = mixer } }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12)
    }

    private var rightOptions: [(value: RightTool, title: LocalizedStringKey)] {
        (LUTBuilder.offers(.curves, grade) ? [(.curves, "Curves")] : [])
            + (LUTBuilder.offers(.hueCurves, grade) ? [(.hue, "Hue")] : [])
            + (LUTBuilder.offers(.film, grade) ? [(.film, "Film")] : [])
            + (grade.lookOnly ? [(.mixer, "Mixer")] : [])
    }
}

private struct ClipChoice: Identifiable {
    let clip: LUTFrames.Clip
    var id: URL { clip.url }
}

/// A number to drag sideways (a primary's control, as in a grading app): its name, the value on a raised field.
/// Double-click puts it back.
struct LUTNumberField: View {
    let title: LocalizedStringKey
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String
    let change: (Double) -> Void
    @State private var start: Double?

    var body: some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(Design.Studio.textQuiet)
            Text(verbatim: value == 0 ? "0" : String(format: format, value).replacingOccurrences(of: "-", with: "−"))
                .monospacedDigit()
                .foregroundStyle(value == 0 ? Design.Studio.textQuiet : Design.Studio.text)
                .padding(.horizontal, 6).frame(height: 20)
                .background(Design.Studio.raised, in: .rect(cornerRadius: 5, style: .continuous))
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                    let from = start ?? value
                    start = from
                    change(min(max(from + Double(drag.translation.width) * step, range.lowerBound), range.upperBound))
                }.onEnded { _ in start = nil })
                .onTapGesture(count: 2) { change(0) }
                .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
        }
        .font(Design.Studio.body)
        .accessibilityElement()
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: String(format: format, value)))
        .accessibilityAdjustableAction { direction in
            change(min(max(value + (direction == .increment ? 10 : -10) * step, range.lowerBound), range.upperBound))
        }
    }
}

/// The film's settings that go into a LUT: the stock and paper, the camera's exposure and push, the print.
struct LUTFilmPanel: View {
    let grade: LUTGrade
    let engine: FilmEngine
    let change: ((inout LUTGrade) -> Void) -> Void

    var body: some View {
        switch engine.state {
        case .ready: controls
        case .installing:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Downloading the films…") }
                .font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
        case .notInstalled, .failed:
            VStack(alignment: .leading, spacing: 10) {
                Text("Film needs the film data.").font(Design.Studio.body)
                HStack(spacing: 14) {
                    Label("\(FilmEngine.downloadMB) MB download", systemImage: "arrow.down.circle")
                    Label("\(FilmEngine.diskMB) MB on disk", systemImage: "internaldrive")
                }
                .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                Button("Download the Films", systemImage: "arrow.down") { engine.install() }
                    .buttonStyle(StudioFlatButtonStyle(prominent: true))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func value(_ key: String) -> Double {
        switch grade.film.changed[key] {
        case .number(let v)?: v
        case .flag(let on)?: on ? 1 : 0
        default: engine.schema[key]?.value ?? FilmRoute.standard(key) ?? 0
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                pick("Stock", selection: grade.film.film, set: { id in change { g in
                    g.film.film = id
                    if let paper = engine.films.first(where: { $0.id == id })?.print, engine.papers.contains(where: { $0.id == paper }) { g.film.paper = paper }
                    g.film.changed["scan_film"] = .number(engine.films.first { $0.id == id }?.type == "positive" ? 1 : 0)
                    g.filmOn = true
                } }) {
                    Section("Cinema") { ForEach(engine.films.filter { $0.use == "cine" && $0.type != "positive" && $0.bw != true }) { Text($0.name).tag($0.id) } }
                    Section("Colour Negative") { ForEach(engine.films.filter { $0.type == "negative" && $0.use != "cine" && $0.bw != true }) { Text($0.name).tag($0.id) } }
                    Section("Slide") { ForEach(engine.films.filter { $0.type == "positive" && $0.bw != true }) { Text($0.name).tag($0.id) } }
                    Section("Black & White") { ForEach(engine.films.filter { $0.bw == true }) { Text($0.name).tag($0.id) } }
                }
                if value("scan_film") < 0.5 {
                    pick("Print", selection: grade.film.paper, set: { id in change { $0.film.paper = id; $0.filmOn = true } }) {
                        ForEach(engine.papers) { Text($0.name).tag($0.id) }
                    }
                }
            }
            VStack(spacing: 0) {
                slider("Exposure", key: "exposure_ev", range: -4...4, format: "%+.1f")
                slider("Push / Pull", key: "push_pull_stops", range: -3...3, format: "%+.1f")
                if value("scan_film") < 0.5 {
                    slider("Print exposure", key: "print_exposure_ev", range: -3...3, format: "%+.2f")
                    slider("Print contrast", key: "print_contrast", range: 0.5...2, format: "%.2f")
                    slider("Warm / Cool", key: "filter_y", range: -60...60, format: "%+.0f")
                    slider("Magenta / Green", key: "filter_m", range: -60...60, format: "%+.0f")
                    slider("Pre-flash", key: "preflash_exposure", range: 0...2, format: "%.2f")
                }
            }
        }
        .tint(Design.Studio.text)
    }

    private func pick<Content: View>(_ title: LocalizedStringKey, selection: String, set: @escaping (String) -> Void,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(Design.Studio.textQuiet)
            Picker(title, selection: Binding(get: { selection }, set: set), content: content)
                .labelsHidden()
                .frame(maxWidth: .infinity)
        }
        .font(Design.Studio.body)
        .frame(maxWidth: .infinity)
    }

    private func slider(_ title: LocalizedStringKey, key: String, range: ClosedRange<Double>, format: String) -> some View {
        let neutral = engine.schema[key]?.value ?? FilmRoute.standard(key) ?? 0
        return AdjustSlider(title: title, value: value(key), range: range, neutral: neutral, format: format) { v in
            change { $0.film.changed[key] = .number(v); $0.filmOn = true }
        }
    }
}

/// A clip's moment to keep as a frame: a slider through the clip, the picture at that moment, and Add.
struct LUTClipSheet: View {
    let clip: LUTFrames.Clip
    let close: () -> Void
    @State private var at = 0.0
    @State private var picture: CGImage?
    @State private var codes: CIImage?
    @State private var added = 0
    @State private var task: Task<Void, Never>?
    @State private var shotIn = LUTLibrary.shared.current.grade.from

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: clip.url.deletingPathExtension().lastPathComponent).font(Design.Studio.sectionTitle)
                Spacer()
                Picker("Shot in", selection: $shotIn) { ForEach(LUTSpace.inputs) { Text($0.title).tag($0) } }
                    .fixedSize()
            }
            ZStack {
                Design.Studio.backdrop
                if let picture { Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fit) } else { ProgressView().controlSize(.small) }
            }
            .frame(width: 560, height: 315)
            .clipShape(.rect(cornerRadius: 8))
            HStack(spacing: 10) {
                StudioSlider(value: $at, range: 0...max(clip.duration - 1 / clip.fps, 0.01), label: "Moment")
                Text(verbatim: clip.timecode(at: at) ?? String(format: "%.1f s", at)).font(Design.Studio.body.monospacedDigit())
                    .foregroundStyle(Design.Studio.textQuiet).frame(width: 90, alignment: .trailing)
            }
            HStack {
                if added > 0 { Text("\(added) added").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet) }
                Spacer()
                Button("Done", action: close).buttonStyle(StudioFlatButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Add Frame") {
                    guard let codes else { return }
                    try? LUTLibrary.shared.addFrame(codes, name: clip.url.deletingPathExtension().lastPathComponent, timecode: clip.timecode(at: at), shotIn: shotIn)
                    added += 1
                }
                .buttonStyle(StudioFlatButtonStyle(prominent: true))
                .disabled(codes == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Design.Spacing.sheet)
        .background(Design.Studio.panel)
        .onAppear { at = clip.duration / 2; load() }
        .onChange(of: at) { load() }
    }

    private func load() {
        task?.cancel()
        let moment = at
        task = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let frame = await clip.frame(at: moment), !Task.isCancelled else { return }
            codes = frame
            picture = LUTFrames.thumbnail(frame, width: 1120)
        }
    }
}

/// Export: the LUT's name, encodings and size, how close it is to Pluck's own picture, and where to keep it.
struct LUTExportSheet: View {
    let project: LUTProject
    let close: () -> Void
    @State private var grade: LUTGrade
    @State private var cube: LUTCube?
    @State private var error: Double?
    @State private var problem: String?
    @State private var task: Task<Void, Never>?

    init(project: LUTProject, close: @escaping () -> Void) {
        self.project = project
        self.close = close
        _grade = State(initialValue: project.grade)
    }

    /// The exact film when its engine is here; the shipped tables otherwise (and for everything without film).
    private var engine: LUTBuilder.Engine { grade.filmOn && FilmEngine.shared.state == .ready && FilmEngine.helper != nil ? .spektra : .gpu }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export LUT").font(Design.Studio.sectionTitle)
            VStack(spacing: 6) {
                row("Name") {
                    TextField("Name", text: $grade.name).textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 28)
                        .background(Design.Studio.raised, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
                }
                row("From") { Text(verbatim: grade.from.title).frame(maxWidth: .infinity, alignment: .leading) }
                row("To") { Text(verbatim: grade.to.title).frame(maxWidth: .infinity, alignment: .leading) }
                row("Size") {
                    StudioSegmented(options: [(33, "33"), (65, "65")], selection: $grade.size)
                    Spacer()
                    if grade.from.sceneReferred {
                        Text(verbatim: String(format: String(localized: "Up to %+.1f stops over grey"), grade.from.stopsOverGrey))
                            .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
                    }
                }
            }
            Divider().overlay(Design.Studio.raised)
            HStack(spacing: 8) {
                if let error {
                    Image(systemName: error < 1 ? "checkmark.circle" : "exclamationmark.triangle").foregroundStyle(error < 1 ? Design.Studio.good : Design.Studio.warn)
                    Text(error < 1 ? "Matches Pluck’s picture" : "Differs from Pluck’s picture")
                    Spacer()
                    Text(verbatim: String(format: "ΔE %.2f", error)).monospacedDigit().foregroundStyle(Design.Studio.textQuiet)
                } else if let problem {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Design.Studio.warn)
                    Text(verbatim: problem)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Checking the LUT…").foregroundStyle(Design.Studio.textQuiet)
                }
            }
            .font(Design.Studio.body)
            .frame(height: 22)
            if grade.filmOn {
                Text("Film by spektrafilm (Andrea Volpato) · CC BY-SA 4.0").font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: close).buttonStyle(StudioFlatButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Export…", action: save).buttonStyle(StudioFlatButtonStyle(prominent: true))
                    .disabled(cube == nil).keyboardShortcut(.defaultAction)
            }
        }
        .font(Design.Studio.body)
        .padding(20)
        .frame(width: 440)
        .background(Design.Studio.panel)
        .onAppear(perform: bake)
        .onChange(of: grade.size) { bake() }
        .onDisappear { task?.cancel() }
    }

    private func row<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).foregroundStyle(Design.Studio.textQuiet).frame(width: 52, alignment: .leading)
            content()
        }
        .frame(height: 28)
    }

    private func bake() {
        task?.cancel()
        cube = nil; error = nil; problem = nil
        let grade = grade, engine = engine
        task = Task {
            do {
                let made = try await LUTBuilder.bake(grade, engine: engine)
                let checked = try await LUTBuilder.check(made, grade: grade, engine: engine)
                guard !Task.isCancelled else { return }
                cube = made
                error = checked
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func save() {
        guard let cube else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.nameFieldStringValue = grade.name.replacingOccurrences(of: "/", with: "-") + ".cube"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try LUTBuilder.cubeText(cube, grade: grade).write(to: url, atomically: true, encoding: .utf8)
            var kept = LUTLibrary.shared.current
            kept.grade.name = grade.name
            kept.grade.size = grade.size
            LUTLibrary.shared.current = kept
            close()
        } catch {
            problem = error.localizedDescription
        }
    }
}
