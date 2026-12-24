import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Slider

/// The Photo page's slider: what it does shows in its track (colours for temperature, tint and
/// saturation), it fills from its middle when it goes both ways, and its name lights up once it's
/// changed. Double-click to reset, click the number to type one, arrow keys to nudge (Shift: more,
/// Option: less), Option while dragging to see what clips. VoiceOver reads and moves it.
struct AdjustSlider: View {
    enum Track: Equatable {
        case plain, temperature, tint, saturation
        case hues
        case colour(Color)
    }

    let title: LocalizedStringKey
    let value: Double
    let range: ClosedRange<Double>
    var neutral = 0.0
    var format = "%+.0f"
    /// Shown instead of the number (the light in Kelvin).
    var label: String?
    var track = Track.plain
    /// Option while dragging shows the clipping (the tone sliders, as in Lightroom).
    var clipping = false
    /// How far a typed number may go past the track's ends.
    var limit: ClosedRange<Double>?
    /// Called when a change is finished (the drag let go, a reset, a typed number): for one undo step.
    var done: (() -> Void)?
    let set: (Double) -> Void

    @State private var typing = false
    @State private var typed = ""
    @State private var showedClipping: Bool?
    @State private var hovering = false
    @FocusState private var focused: Bool
    @State private var editing = PhotoEditing.shared

    private var changed: Bool { abs(value - neutral) > 0.0001 }
    private var shown: String { label ?? String(format: format, value) }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .foregroundStyle(changed ? .primary : .secondary)
                .fontWeight(changed ? .medium : .regular)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: Design.Sidebar.sliderLabel, alignment: .leading)
                .onTapGesture(count: 2) { set(neutral); done?() }
            bar
            Text(verbatim: shown)
                .font(Design.Studio.hint.monospacedDigit())
                .foregroundStyle(changed ? .primary : .secondary)
                // Only when it says something: changed, pointed at, dragged or focused.
                .opacity(changed || hovering || focused || showedClipping != nil ? 1 : 0)
                .frame(width: label == nil ? 44 : 58, alignment: .trailing)
                .contentShape(.rect)
                .onTapGesture(count: 2) { set(neutral); done?() }
                .onTapGesture { typed = String(format: format.replacingOccurrences(of: "+", with: ""), value); typing = true }
                .popover(isPresented: $typing, arrowEdge: .bottom) {
                    TextField("", text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .padding(8)
                        .onSubmit { commit() }
                }
                .help("Click to type, double-click to reset")
        }
        .font(Design.Studio.body)
        .controlSize(.small)
        .padding(.horizontal, Design.Sidebar.rowPadding)
        .frame(minHeight: Design.Sidebar.sliderHeight)
        .onHover { hovering = $0 }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: [.down, .repeat]) { press in
            let step = (range.upperBound - range.lowerBound) / 200
            let scale = press.modifiers.contains(.shift) ? 10.0 : press.modifiers.contains(.option) ? 0.2 : 1
            switch press.key {
            case .leftArrow, .downArrow: nudge(-step * scale)
            case .rightArrow, .upArrow: nudge(step * scale)
            default: return .ignored
            }
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: shown))
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 40
            nudge(direction == .increment ? step : -step)
        }
    }

    private var bar: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let span = range.upperBound - range.lowerBound
            let x = { (v: Double) in CGFloat((min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / span) * width }
            let middle = x(neutral), at = x(value)
            ZStack(alignment: .leading) {
                Capsule().fill(trackFill).frame(height: Design.Studio.sliderTrack).opacity(track == .plain ? 1 : 0.9)
                if track == .plain {
                    Capsule().fill(Design.Brand.gradient).frame(width: abs(at - middle), height: Design.Studio.sliderTrack).offset(x: min(at, middle))
                }
                if middle > 1, middle < width - 1 {
                    Rectangle().fill(.secondary.opacity(0.5)).frame(width: 1, height: 8).offset(x: middle - 0.5)
                }
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                    .overlay(Circle().stroke(focused ? Design.Brand.pink : .clear, lineWidth: 2))
                    .frame(width: Design.Studio.sliderDot, height: Design.Studio.sliderDot)
                    .offset(x: at - Design.Studio.sliderDot / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    if showedClipping == nil {
                        showedClipping = editing.showClipping
                        if clipping, NSEvent.modifierFlags.contains(.option) { editing.showClipping = true }
                        focused = true
                    }
                    let share = min(max(drag.location.x / width, 0), 1)
                    var new = range.lowerBound + Double(share) * span
                    // A little pull towards the middle, so it's easy to land on.
                    if abs(new - neutral) < span * 0.012 { new = neutral }
                    set(new)
                }
                .onEnded { _ in
                    if let before = showedClipping { editing.showClipping = before }
                    showedClipping = nil
                    done?()
                })
            .simultaneousGesture(TapGesture(count: 2).onEnded { set(neutral); done?() })
        }
        .frame(height: 18)
    }

    private var trackFill: AnyShapeStyle {
        switch track {
        case .plain: AnyShapeStyle(Design.Studio.line)
        // Full colour, as on the colour wheels (owner, 2026-11-12).
        case .temperature: AnyShapeStyle(LinearGradient(colors: [Color(hue: 0.6, saturation: 0.9, brightness: 1), Color(white: 0.85),
                                                                 Color(hue: 0.12, saturation: 0.95, brightness: 1)],
                                                        startPoint: .leading, endPoint: .trailing))
        case .tint: AnyShapeStyle(LinearGradient(colors: [Color(hue: 0.33, saturation: 0.9, brightness: 0.9), Color(white: 0.85),
                                                          Color(hue: 0.85, saturation: 0.9, brightness: 1)],
                                                 startPoint: .leading, endPoint: .trailing))
        case .saturation: AnyShapeStyle(LinearGradient(colors: [Color(white: 0.55)] + stride(from: 0.0, through: 0.66, by: 0.11).map {
                                                            Color(hue: $0, saturation: 0.95, brightness: 1) },
                                                       startPoint: .leading, endPoint: .trailing))
        case .hues: AnyShapeStyle(LinearGradient(colors: stride(from: 0.0, through: 1, by: 1 / 12).map { Color(hue: $0, saturation: 0.95, brightness: 1) },
                                                 startPoint: .leading, endPoint: .trailing))
        case .colour(let colour): AnyShapeStyle(LinearGradient(colors: [Color(white: 0.55), colour], startPoint: .leading, endPoint: .trailing))
        }
    }

    private func nudge(_ amount: Double) {
        let bounds = limit ?? range
        set(min(max(value + amount, bounds.lowerBound), bounds.upperBound))
    }

    private func commit() {
        typing = false
        let cleaned = typed.replacingOccurrences(of: ",", with: ".").filter { "0123456789.-+".contains($0) }
        guard let number = Double(cleaned) else { return }
        let bounds = limit ?? range
        set(min(max(number, bounds.lowerBound), bounds.upperBound))
        done?()
    }
}

// MARK: - Sections

/// The Adjust panel's sections, each with what it holds (to show it's edited, to peek at the photo
/// without it, and to reset it).
enum AdjustSection: String, CaseIterable {
    case light, colour, presence, mixer, curves, colourCurves, warper, wheels, detail, calibration, effects, perspective, lens, depth, negative, border

    /// The words it's found by: its name and its tools'.
    var words: [String] {
        switch self {
        case .light: [String(localized: "Light"), String(localized: "Exposure"), String(localized: "Contrast"), String(localized: "Highlights"),
                      String(localized: "Shadows"), String(localized: "Whites"), String(localized: "Blacks"), String(localized: "Brightness"),
                      String(localized: "Highlight Roll-off"),
                      String(localized: "Tone Engine"), "AgX"]
        case .colour: [String(localized: "Colour"), String(localized: "Temperature"), String(localized: "Tint"), String(localized: "Vibrance"),
                       String(localized: "Saturation"), String(localized: "White Balance")]
        case .presence: [String(localized: "Presence"), String(localized: "Texture"), String(localized: "Clarity"), String(localized: "Dehaze"),
                         String(localized: "Vignette"), String(localized: "Smooth Skin"), String(localized: "Retouch")]
        case .mixer: [String(localized: "Colour Mixer"), String(localized: "Hue"), String(localized: "Saturation"), String(localized: "Luminance"),
                      String(localized: "Point Colour"), String(localized: "Range")]
        case .curves: [String(localized: "Curves"), String(localized: "Tone Curve")]
        case .colourCurves: [String(localized: "Colour curves"), String(localized: "Hue vs Hue"), String(localized: "Hue vs Saturation"),
                             String(localized: "Hue vs Luminance"), String(localized: "Luminance vs Saturation"), String(localized: "Saturation vs Saturation")]
        case .warper: [String(localized: "Colour Warper")]
        case .wheels: [String(localized: "Colour Wheels"), String(localized: "Colour Grading"), String(localized: "Lift"), String(localized: "Gamma"),
                       String(localized: "Gain"), String(localized: "Blending"), String(localized: "Balance")]
        case .detail: [String(localized: "Detail"), String(localized: "Sharpen"), String(localized: "Noise"), String(localized: "Moiré"),
                       String(localized: "Denoise"), String(localized: "Masking")]
        case .calibration: [String(localized: "Calibration"), String(localized: "Shadows Tint"), String(localized: "Red Primary"),
                            String(localized: "Green Primary"), String(localized: "Blue Primary")]
        case .effects: [String(localized: "Effects"), String(localized: "Grain"), String(localized: "Glow")]
        case .perspective: [String(localized: "Perspective"), String(localized: "Keystone"), String(localized: "Vertical"),
                            String(localized: "Horizontal"), String(localized: "Upright")]
        case .lens: [String(localized: "Lens"), String(localized: "Distortion"), String(localized: "Vignetting"), String(localized: "Vignette"),
                     String(localized: "Chromatic Aberration"), String(localized: "Fringe"), String(localized: "Remove fringes"), String(localized: "Defringe")]
        case .depth: [String(localized: "Depth"), String(localized: "Lens Blur"), String(localized: "Focus"), String(localized: "Bokeh"),
                      String(localized: "Fog"), String(localized: "Haze")]
        case .negative: [String(localized: "Negative"), String(localized: "Film Base"), String(localized: "Density"), String(localized: "Scan"),
                         String(localized: "Invert")]
        case .border: [String(localized: "Border"), String(localized: "Keyline"), String(localized: "Film Edge"), String(localized: "35mm Frame"),
                       String(localized: "Frame")]
        }
    }

    func matches(_ query: String) -> Bool {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        return wanted.isEmpty || words.contains { $0.localizedCaseInsensitiveContains(wanted) }
    }

    func isEdited(_ a: PhotoAdjustments) -> Bool {
        var plain = a
        reset(&plain)
        return plain != a
    }

    func reset(_ a: inout PhotoAdjustments) {
        let fresh = PhotoAdjustments()
        switch self {
        case .light:
            a.exposure = 0; a.contrast = 0; a.highlights = 0; a.shadows = 0; a.whites = 0; a.blacks = 0; a.rolloff = nil; a.toneEngine = nil
        case .colour:
            a.temperature = 0; a.tint = 0; a.vibrance = 0; a.saturation = 0
        case .presence:
            a.texture = 0; a.clarity = 0; a.dehaze = 0; a.vignette = 0; a.skin = nil
            a.vignetteMidpoint = fresh.vignetteMidpoint; a.vignetteFeather = fresh.vignetteFeather
            a.vignetteRoundness = fresh.vignetteRoundness; a.vignetteHighlights = fresh.vignetteHighlights; a.vignetteStyle = fresh.vignetteStyle
        case .mixer:
            a.mixer = fresh.mixer
        case .curves:
            a.curves.master = PhotoCurves.straight; a.curves.red = PhotoCurves.straight
            a.curves.green = PhotoCurves.straight; a.curves.blue = PhotoCurves.straight
        case .colourCurves:
            a.curves.hue = fresh.curves.hue
        case .warper:
            a.curves.warp = fresh.curves.warp
        case .wheels:
            a.wheels = fresh.wheels
        case .detail:
            a.sharpen = 0; a.sharpenMask = 0; a.noise = 0; a.noiseSet = false; a.colorNoise = fresh.colorNoise; a.moire = 0
        case .calibration:
            a.calibration = fresh.calibration
        case .effects:
            a.grain = fresh.grain; a.grainSize = fresh.grainSize; a.grainRoughness = fresh.grainRoughness
            a.glow = fresh.glow; a.glowSize = fresh.glowSize; a.glowMode = fresh.glowMode
        case .perspective:
            a.perspective = nil
        case .lens:
            a.lens = nil
        case .depth:
            a.depth = nil
        case .negative:
            a.negative = nil
        case .border:
            a.border = nil
        }
    }
}

/// A section of the Adjust panel: its name, a dot when something in it is changed, an eye to
/// hold for the photo without it, and a reset (while the pointer is over it). Opens and closes.
struct AdjustFold<Content: View>: View {
    let title: LocalizedStringKey
    let section: AdjustSection
    let adjust: PhotoAdjustments
    let reset: () -> Void
    @ViewBuilder var content: Content
    @AppStorage private var isOpen: Bool
    @State private var hovering = false
    @State private var editing = PhotoEditing.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(title: LocalizedStringKey, section: AdjustSection, adjust: PhotoAdjustments, open: Bool = false, reset: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.section = section
        self.adjust = adjust
        self.reset = reset
        self.content = content()
        _isOpen = AppStorage(wrappedValue: open, "fold-" + section.rawValue)
    }

    var body: some View {
        let searching = !editing.toolQuery.trimmingCharacters(in: .whitespaces).isEmpty
        if !searching || section.matches(editing.toolQuery) { fold(open: isOpen || searching) }
    }

    @ViewBuilder private func fold(open: Bool) -> some View {
        let edited = section.isEdited(adjust)
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Button {
                    if reduceMotion { isOpen.toggle() } else { withAnimation(.snappy(duration: 0.2)) { isOpen.toggle() } }
                } label: {
                    HStack(spacing: 8) {
                        Text(title).font(Design.Studio.sectionTitle)
                            .foregroundStyle(edited ? Design.Studio.text : Design.Studio.textQuiet)
                        if edited { Circle().fill(Design.Brand.pink).frame(width: 5, height: 5).accessibilityHidden(true) }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .foregroundStyle(Design.Studio.textFaint)
                    }
                    .padding(.leading, Design.Sidebar.rowPadding)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(edited ? "Changed" : "Not changed"))
                .accessibilityHint(Text(open ? "Closes the section" : "Opens the section"))
                if edited, hovering || editing.peek == section {
                    Image(systemName: editing.peek == section ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                        .contentShape(.rect)
                        .onLongPressGesture(minimumDuration: 0, perform: {}, onPressingChanged: { pressing in
                            editing.peek = pressing ? section : nil
                        })
                        .help("Hold to see the photo without this")
                        .accessibilityLabel(Text("Hold to see the photo without this"))
                    Button(action: reset) { Image(systemName: "arrow.counterclockwise") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Reset this section")
                        .accessibilityLabel(Text("Reset this section"))
                }
            }
            .font(Design.Studio.body)
            .padding(.trailing, Design.Sidebar.rowPadding)
            .frame(height: Design.Sidebar.foldHeight)
            .onHover { hovering = $0 }
            if open { content.padding(.bottom, Design.Studio.sectionGap - Design.Sidebar.sectionGap) }
        }
    }
}

// MARK: - Looks

extension PhotoRecord {
    /// On this film, with the paper it's made for (slides and black-and-white reversal are
    /// looked at, not printed).
    @MainActor mutating func useFilm(_ id: String, engine: FilmEngine) {
        film.film = id
        if let paper = engine.films.first(where: { $0.id == id })?.print, engine.papers.contains(where: { $0.id == paper }) {
            film.paper = paper
        }
        film.changed["scan_film"] = .number(engine.films.first { $0.id == id }?.type == "positive" ? 1 : 0)
        filmOn = true
    }

    /// Film on or off. Turned on for a photo without film settings yet, it starts on the favourite stock (if there is one).
    @MainActor mutating func turnFilm(_ on: Bool, engine: FilmEngine, defaults: UserDefaults = .standard) {
        if on, film == FilmSettings(), let favourite = defaults.string(forKey: Prefs.favouriteFilm),
           engine.films.contains(where: { $0.id == favourite }) {
            useFilm(favourite, engine: engine)
        }
        filmOn = on
    }
}

/// Looks: the profiles and your presets as small pictures of this photo. Point at one to see it
/// on the big photo, click to use it.
struct PhotoLooks: View {
    let path: String
    let record: PhotoRecord
    /// The look chosen: what it sets, on each photo's own edit (and whether that photo is a RAW).
    let apply: (@escaping (inout PhotoRecord, Bool) -> Void) -> Void
    let save: () -> Void
    @State private var catalog = PhotoCatalog.shared
    @State private var editing = PhotoEditing.shared
    @State private var pictures: [String: NSImage] = [:]
    /// The look each picture was made for: one made before this photo's edit changed is made again.
    @State private var madeFor: [String: PhotoRecord] = [:]
    @State private var engine = FilmEngine.shared

    private struct Look: Identifiable {
        let id: String
        let title: String
        let record: PhotoRecord
        var preset: UUID?
        var film = false
        let set: (inout PhotoRecord, Bool) -> Void
    }

    /// A look, shown as what it makes of this photo.
    private func look(_ id: String, _ title: String, preset: UUID? = nil, film: Bool = false, set: @escaping (inout PhotoRecord, Bool) -> Void) -> Look {
        var r = record
        set(&r, PhotoRender.isRaw(path))
        return Look(id: id, title: title, record: r, preset: preset, film: film, set: set)
    }

    private var profiles: [Look] {
        let raw = PhotoRender.isRaw(path)
        return PhotoEngine.Profile.choices(raw: raw, process: record.adjust.process, chosen: record.adjust.profile).map { profile in
            look("profile-" + profile.rawValue, profile.name(process: record.adjust.process)) { r, _ in r.adjust.profile = profile }
        }
    }

    private var presets: [Look] {
        let known = Set(catalog.presets.flatMap(\.adjust.masks))
        return catalog.presets.map { preset in
            if let crs = preset.lightroom {
                // Only what the Lightroom preset sets, on each photo's own edit.
                return look(preset.id.uuidString, preset.name, preset: preset.id) { r, raw in
                    r.adjust = LightroomPresets.adjustments(crs, base: r.adjust.current(isRaw: raw)).0
                }
            }
            return look(preset.id.uuidString, preset.name, preset: preset.id, film: preset.filmOn) { r, _ in
                r.adjust = preset.adjust.keepingOwn(of: r.adjust, known: known)
                r.filmOn = preset.filmOn
                r.film = preset.film
            }
        }
    }

    /// The film stocks (from the tables in Pluck), each with the photo's own settings.
    private var films: [Look] {
        engine.films.map { film in
            look("film-" + film.id, film.name, film: true) { r, _ in r.useFilm(film.id, engine: engine) }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                section("Profiles", profiles)
                section("Presets", presets)
                section("Film", films)
                if catalog.presets.isEmpty {
                    Text("Save a look you like to use it on other photos.").font(Design.Studio.hint).foregroundStyle(.secondary)
                }
                Button("Save This Look as a Preset…", systemImage: "plus", action: save).buttonStyle(.link).font(Design.Studio.body)
                Button("Import Lightroom Presets…", systemImage: "square.and.arrow.down", action: importLightroom)
                    .buttonStyle(.link).font(Design.Studio.body)
                    .help("Lightroom and Camera Raw presets (.xmp, .lrtemplate) as looks here: close to Lightroom’s, not the same")
            }
            .padding(12)
        }
        .frame(width: 340, height: 420)
        .onDisappear { editing.previewRecord = nil }
        .task(id: record) { await render() }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ looks: [Look]) -> some View {
        if !looks.isEmpty {
            Text(title).font(Design.Studio.hint.weight(.semibold)).textCase(.uppercase).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                ForEach(looks) { look in tile(look) }
            }
        }
    }

    private func tile(_ look: Look) -> some View {
        let current = look.record.adjust == record.adjust && look.record.filmOn == record.filmOn && look.record.film == record.film
        return Button { apply(look.set) } label: {
            VStack(spacing: 4) {
                ZStack {
                    Design.Photo.surround
                    if let picture = pictures[look.id] {
                        Image(nsImage: picture).resizable().scaledToFit()
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(height: 70)
                .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small))
                .overlay(RoundedRectangle(cornerRadius: Design.Radius.small).strokeBorder(current ? Color.accentColor : .clear, lineWidth: 2))
                .overlay(alignment: .topTrailing) {
                    if look.film { Image(systemName: "film").font(Design.Studio.hint).padding(3).background(.black.opacity(0.5), in: .circle).padding(3) }
                }
                Text(look.title).font(Design.Studio.hint).lineLimit(1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { inside in if !look.film || look.preset != nil { editing.previewRecord = inside ? look.record : nil } }
        .contextMenu {
            if let id = look.preset { Button("Delete Preset", role: .destructive) { catalog.deletePreset(id) } }
        }
        .accessibilityLabel(Text(look.title))
    }

    /// Lightroom presets, files or folders (Lightroom's own folder offered first), as presets here.
    private func importLightroom() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ["xmp", "lrtemplate"].compactMap { UTType(filenameExtension: $0) }
        if FileManager.default.fileExists(atPath: LightroomPresets.folder.path) { panel.directoryURL = LightroomPresets.folder }
        panel.prompt = String(localized: "Import")
        guard panel.runModal() == .OK else { return }
        let result = LightroomPresets.importPresets(from: panel.urls)
        let alert = NSAlert()
        alert.messageText = String(localized: "^[\(result.imported) preset](inflect: true) imported")
        var lines = [String(localized: "They come close to Lightroom’s look; the two engines differ.")]
        if !result.skipped.isEmpty {
            lines.append(String(localized: "Not brought over: \(result.skipped.prefix(12).joined(separator: ", "))\(result.skipped.count > 12 ? "…" : "")."))
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.runModal()
    }

    /// The small pictures, one after the other: the profiles and presets first (presets without
    /// their film when it needs the helper, which is slow), then each film stock.
    private func render() async {
        for look in profiles + presets where madeFor[look.id] != look.record {
            let shown = look.record
            let path = self.path
            let made = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                var shown = shown
                if shown.filmOn, FilmRoute.resolved(shown.film) != .instant { shown.filmOn = false }
                guard let image = PhotoRender.image(path, record: shown, maxSize: 240) else { return nil }
                return PhotoRender.picture(image, maxSize: 200, space: PhotoRender.screenSpace)
            }.value
            if Task.isCancelled { return }
            if let made { pictures[look.id] = NSImage(cgImage: made, size: .zero); madeFor[look.id] = look.record }
        }
        await engine.loadProfiles()
        for look in films where madeFor[look.id] != look.record {
            // A small picture never waits for tables made for advanced settings: the stock's own tables show instead
            // (without those settings).
            var record = look.record
            let film = record.film
            if case .tables = await Task.detached(priority: .utility, operation: { FilmRoute.resolved(film) }).value {
                let tableKeys = Set(FilmRoute.filmKeys + FilmRoute.printKeys)
                record.film.changed = record.film.changed.filter { !tableKeys.contains($0.key) }
                if FilmRoute.of(record.film) != .instant { record.filmOn = false }
            }
            // A worker of its own, so the big photo's film isn't kept waiting.
            guard let made = try? await PhotoRender.develop(path, record: record, maxSize: 200, worker: 4) else { continue }
            if Task.isCancelled { return }
            pictures[look.id] = NSImage(cgImage: made, size: .zero)
            madeFor[look.id] = look.record
        }
    }
}

// MARK: - Finding a tool

/// What else the Adjust panel's search finds: tools that live somewhere else, and where.
enum ToolJump: CaseIterable {
    case crop, detail, masks, film, looks, export, auto

    var title: String {
        switch self {
        case .crop: String(localized: "Crop and Straighten")
        case .detail: String(localized: "Detail and Lens")
        case .masks: String(localized: "Masks")
        case .film: String(localized: "Film")
        case .looks: String(localized: "Looks")
        case .export: String(localized: "Export")
        case .auto: String(localized: "Auto")
        }
    }

    var symbol: String {
        switch self {
        case .crop: "crop"
        case .detail: "camera.aperture"
        case .masks: "circle.dashed.inset.filled"
        case .film: "film"
        case .looks: "square.grid.2x2"
        case .export: "square.and.arrow.up"
        case .auto: "wand.and.stars"
        }
    }

    private var words: [String] {
        switch self {
        case .crop: [title, String(localized: "Crop"), String(localized: "Straighten"), String(localized: "Rotate"), String(localized: "Aspect"),
                     String(localized: "Perspective"), String(localized: "Keystone"), String(localized: "Level")]
        case .detail: [title, String(localized: "Sharpen"), String(localized: "Noise"), String(localized: "Denoise"), String(localized: "Moiré"),
                       String(localized: "Lens"), String(localized: "Distortion"), String(localized: "Vignetting"), String(localized: "Lens Profile"),
                       String(localized: "Chromatic Aberration")]
        case .masks: [title, String(localized: "Subject"), String(localized: "People"), String(localized: "Brush"), String(localized: "Linear Gradient"),
                      String(localized: "Radial Gradient"), String(localized: "Sky"), String(localized: "Local")]
        case .film: [title, String(localized: "Grain"), String(localized: "Halation"), String(localized: "Stock"), String(localized: "Paper")]
        case .looks: [title, String(localized: "Presets"), String(localized: "Profile")]
        case .export: [title, String(localized: "Save"), String(localized: "JPEG")]
        case .auto: [title, String(localized: "Enhance")]
        }
    }

    func matches(_ query: String) -> Bool {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        return !wanted.isEmpty && words.contains { $0.localizedCaseInsensitiveContains(wanted) }
    }
}

/// The Adjust panel's search field: type a tool's name to see only that.
struct ToolSearchField: View {
    @State private var editing = PhotoEditing.shared
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find a tool", text: $editing.toolQuery).textFieldStyle(.plain).focused($focused)
            if !editing.toolQuery.isEmpty {
                Button { editing.toolQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Clear"))
            }
        }
        .font(Design.Studio.body)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 8)
        .onExitCommand { editing.toolQuery = ""; editing.findingTool = false }
        .onAppear { if editing.findingTool { focused = true } }
        .onChange(of: focused) { _, now in if !now, editing.toolQuery.isEmpty { editing.findingTool = false } }
    }
}

// MARK: - Keys

/// Every key on the Photo page, at a glance (? shows it). The ones that can be changed are
/// changed in Settings › Keys.
struct PhotoKeysSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var shortcuts = Shortcuts.shared

    private var fixed: [(String, String)] {
        [("1–5", String(localized: "Rate")), ("0", String(localized: "Clear the rating")), ("6–9", String(localized: "Red, yellow, green or blue label")),
         ("← →", String(localized: "Previous and next photo")), ("Space", String(localized: "Browse or edit")),
         ("\\", String(localized: "Hold to see it as shot")), ("⌘+  ⌘−  ⌘0", String(localized: "Zoom (in Browse: the grid's size)")),
         ("⌘Z  ⇧⌘Z", String(localized: "Undo and redo")),
         ("⌘C  ⇧⌘C", String(localized: "Copy the settings (choose what)")), ("⌘V  ⇧⌘V", String(localized: "Paste the settings (choose what)")),
         ("⌥⌘V", String(localized: "Paste the previous photo's settings")), ("Tab", String(localized: "Show or hide the inspector")),
         ("⇧Tab", String(localized: "Show or hide both panels")), ("Esc", String(localized: "Back")), ("?", String(localized: "These keys"))]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keys").font(Design.Typography.sheetTitle)
            HStack(alignment: .top, spacing: 28) {
                column(fixed)
                column(ShortcutAction.allCases.filter { $0.group == .photo }.map { (shortcuts.shortcut($0).label, $0.title) })
            }
            HStack {
                Text("Change them in Settings › Keys.").font(Design.Studio.hint).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Design.Spacing.sheet)
        .frame(width: 620)
    }

    private func column(_ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows, id: \.1) { key, what in
                HStack(spacing: 10) {
                    Text(key).font(.callout.monospaced().weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
                        .frame(width: 96, alignment: .leading)
                    Text(what).font(Design.Studio.body)
                }
            }
        }
    }
}
