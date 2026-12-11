import SwiftUI

/// What Sync Cameras sends to DaVinci Resolve, as chosen in the Send panel and remembered between sends
/// (the timeline's name and a new project's aren't: those are made for each send).
struct ResolveSendOptions: Codable, Equatable {
    enum Layout: String, Codable, CaseIterable { case dayCamera, camera, flat }
    enum Make: String, Codable, CaseIterable { case timeline, multicam, both }

    var make = Make.timeline
    var layout = Layout.dayCamera
    /// The top-level bin the clips are imported into (and sorted in, by `layout`).
    var rushesBin = String(localized: "Sync Cameras")
    /// Where the timeline goes ("A / B"; empty: with the rushes, where Resolve makes it).
    var timelineBin = ""
    /// Clips already in the project (wherever they are) stay where they are; the rest are imported and sorted.
    var leaveKnown = true
    var recorderFirst = true
    var markToCheck = true

    static let key = "syncResolveOptions"

    static func load(_ defaults: UserDefaults = .standard) -> ResolveSendOptions {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ResolveSendOptions.self, from: $0) } ?? ResolveSendOptions()
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

/// What Resolve said of itself when the panel opened.
struct ResolveInfo: Equatable {
    var project: String?
    /// Every bin of the project, "A / B".
    var bins: [String] = []
    var projects: [String] = []
    var version: [Int] = []

    /// Multicam clips by scripting came with Resolve 21.1.
    var supportsMulticam: Bool {
        guard version.count >= 2 else { return false }
        return version[0] > 21 || (version[0] == 21 && version[1] >= 1)
    }
}

/// The panel from the Send button: where the timeline and the rushes go in Resolve, and what is made.
struct ResolveSendPanel: View {
    let model: CameraSyncModel
    @State private var asNew = false
    @State private var projectName = ""
    @State private var timelineName: String
    @State private var typingTimelineBin = false
    @State private var typingRushesBin = false

    init(model: CameraSyncModel, timelineName: String) {
        self.model = model
        _timelineName = State(initialValue: timelineName)
    }

    private var options: Binding<ResolveSendOptions> {
        Binding(get: { model.resolveOptions }, set: { model.resolveOptions = $0; $0.save() })
    }
    private var info: ResolveInfo { model.resolveInfo ?? ResolveInfo() }
    private var multicam: Bool { info.supportsMulticam }

    /// "02 Rushes / 2026-05-01 / CamA · CamB": where the rushes will be.
    private var tree: String {
        let sets = CameraSyncExport.sets(model.cameras)
        let day = CameraSyncExport.setNames(sets).first ?? ""
        let cameras = sets.flatMap { $0 }.map(\.name)
        var seen = Set<String>()
        let names = cameras.filter { seen.insert($0).inserted }.joined(separator: " · ")
        switch model.resolveOptions.layout {
        case .dayCamera: return [model.resolveOptions.rushesBin, day, names].joined(separator: " / ")
        case .camera: return [model.resolveOptions.rushesBin, names].joined(separator: " / ")
        case .flat: return model.resolveOptions.rushesBin
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            StudioField(label: "Project") {
                StudioSegmented(ground: Design.Studio.panel, options: [(value: false, title: LocalizedStringKey("Current")), (true, "New…")], selection: $asNew)
                if asNew {
                    field("Project name", text: $projectName).frame(width: 190)
                } else {
                    label(info.project ?? String(localized: "DaVinci Resolve"))
                }
            }
            sep
            StudioField(label: "Timeline") {
                HStack(spacing: 6) {
                    TextField("", text: $timelineName).textFieldStyle(.plain).font(Design.Studio.body).foregroundStyle(Design.Studio.text)
                    if !timelineName.isEmpty {
                        Button { timelineName = "" } label: { Image(systemName: "delete.left").font(.system(size: 11)) }
                            .buttonStyle(.plain).foregroundStyle(Design.Studio.textFaint).help("Clear")
                    }
                }
                .padding(.horizontal, 10).frame(height: 28)
                .background(Design.Studio.backdrop, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: Design.Studio.controlRadius, style: .continuous).strokeBorder(Design.Studio.line, lineWidth: 1) }
            }
            StudioField(label: "In bin") {
                binMenu(options.timelineBin, bins: info.bins, none: String(localized: "With the rushes"), typing: $typingTimelineBin)
            }
            if multicam {
                StudioField(label: "Make") {
                    StudioSegmented(ground: Design.Studio.panel,
                                    options: [(value: ResolveSendOptions.Make.timeline, title: LocalizedStringKey("Timeline")), (.multicam, "Multicam"), (.both, "Both")], selection: options.make)
                }
            } else {
                StudioField(label: "Make") {
                    Text("Needs DaVinci Resolve 21.1 or newer for a multicam clip").font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint)
                }
            }
            sep
            StudioField(label: "Rushes") {
                Menu {
                    ForEach(ResolveSendOptions.Layout.allCases, id: \.self) { layout in
                        Button { model.resolveOptions.layout = layout; model.resolveOptions.save() } label: { Self.title(layout) }
                    }
                } label: { label(Self.name(model.resolveOptions.layout)) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                binMenu(options.rushesBin, bins: info.bins.filter { !$0.contains("/") }, none: nil, typing: $typingRushesBin, prefix: true)
            }
            Text(verbatim: tree)
                .font(Design.Studio.hint).foregroundStyle(Design.Studio.textFaint).lineLimit(2)
                .padding(.leading, 94).padding(.bottom, 4)
            switchRow("Leave clips already in the project where they are", options.leaveKnown)
            sep
            if model.hasRecorder { switchRow("Recorder sound on top, cameras off", options.recorderFirst) }
            switchRow("Mark clips to check", options.markToCheck)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { model.sendOpen = false }.buttonStyle(StudioFlatButtonStyle(height: 32)).keyboardShortcut(.cancelAction)
                Button("Send") { send() }
                    .buttonStyle(StudioFlatButtonStyle(prominent: true, height: 32))
                    .disabled(timelineName.trimmingCharacters(in: .whitespaces).isEmpty || (asNew && projectName.trimmingCharacters(in: .whitespaces).isEmpty))
            }
            .padding(.top, 10)
        }
        .padding(.init(top: 16, leading: 16, bottom: 14, trailing: 16))
        .frame(width: 420)
        .background(Design.Studio.raised, in: .rect(cornerRadius: Design.Studio.panelRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Design.Studio.panelRadius, style: .continuous).strokeBorder(Design.Studio.line, lineWidth: 1) }
        .shadow(color: .black.opacity(0.55), radius: 25, y: 18)
        .onAppear { if projectName.isEmpty { projectName = timelineName } }
    }

    private func send() {
        model.sendToResolve(timeline: timelineName.trimmingCharacters(in: .whitespaces),
                            newProject: asNew ? projectName.trimmingCharacters(in: .whitespaces) : nil)
    }

    private var sep: some View { Rectangle().fill(Design.Studio.line).frame(height: 1).padding(.vertical, 8) }

    private static func name(_ layout: ResolveSendOptions.Layout) -> String {
        switch layout {
        case .dayCamera: String(localized: "By day / camera")
        case .camera: String(localized: "By camera")
        case .flat: String(localized: "Flat")
        }
    }

    private static func title(_ layout: ResolveSendOptions.Layout) -> Text {
        switch layout {
        case .dayCamera: Text("By day / camera")
        case .camera: Text("By camera")
        case .flat: Text("Flat")
        }
    }

    /// A menu label on the panel's own raised grey (the system one is raised on raised).
    private func label(_ title: String) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Design.Studio.textQuiet)
        }
        .font(Design.Studio.body).foregroundStyle(Design.Studio.text)
        .padding(.horizontal, 10).frame(height: 28)
        .background(Design.Studio.panel, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
        .contentShape(.rect)
    }

    private func field(_ prompt: LocalizedStringKey, text: Binding<String>) -> some View {
        TextField(prompt, text: text).textFieldStyle(.plain).font(Design.Studio.body).foregroundStyle(Design.Studio.text)
            .padding(.horizontal, 10).frame(height: 28)
            .background(Design.Studio.backdrop, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: Design.Studio.controlRadius, style: .continuous).strokeBorder(Design.Studio.line, lineWidth: 1) }
    }

    /// A bin from the project's, or a new one typed (the rushes bin is a top-level one: its menu lists only those).
    private func binMenu(_ value: Binding<String>, bins: [String], none: String?, typing: Binding<Bool>, prefix: Bool = false) -> some View {
        Group {
            if typing.wrappedValue {
                field("New bin", text: value).frame(width: 170).onSubmit { typing.wrappedValue = false }
            } else {
                Menu {
                    if let none { Button(none) { value.wrappedValue = "" } }
                    ForEach(bins, id: \.self) { bin in Button(bin) { value.wrappedValue = bin } }
                    Divider()
                    Button("New bin…") { typing.wrappedValue = true }
                } label: {
                    label(value.wrappedValue.isEmpty ? (none ?? "") : prefix ? String(localized: "in \(value.wrappedValue)") : value.wrappedValue)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
        }
    }

    private func switchRow(_ title: LocalizedStringKey, _ isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Text(title).font(Design.Studio.body).foregroundStyle(Design.Studio.text)
            Spacer()
            Toggle(title, isOn: isOn).toggleStyle(StudioSwitchStyle())
        }
        .frame(minHeight: 30)
        .contentShape(.rect)
        .onTapGesture { isOn.wrappedValue.toggle() }
    }
}
