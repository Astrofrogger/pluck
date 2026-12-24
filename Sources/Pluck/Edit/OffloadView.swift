import SwiftUI

/// Offload's page: a card (or folder) to one or more drives, and every offload so far with how
/// far it is. A drive that disconnects only pauses one; it carries on when it's back.
struct OffloadView: View {
    @AppStorage("offloadRoots") private var rootsText = ""
    @AppStorage("offloadEject") private var eject = false
    /// Into a new folder in each place (named below), or straight into the places chosen.
    @AppStorage("offloadNewFolder") private var newFolder = true
    /// Only the clips (and what the camera wrote beside them).
    @AppStorage("offloadOnlyVideo") private var onlyVideo = false
    /// Started by itself when a camera card goes in (see OffloadCenter).
    @AppStorage(OffloadCenter.autoKey) private var automatic = false
    /// What each ticked card would copy, and how much of it is already on every drive chosen.
    @State private var found: [URL: (count: Int, bytes: Int64)] = [:]
    @State private var already: [URL: (count: Int, bytes: Int64)] = [:]
    /// Each card into a folder named after its camera, inside the shoot folder (see OffloadCenter.add(card:)).
    @AppStorage(OffloadCenter.cameraFoldersOnKey) private var cameraFolders = true
    @AppStorage(OffloadCenter.shootKey) private var shoot = ""
    @State private var droppingFrom = false
    @State private var droppingTo = false
    @State private var center = OffloadCenter.shared
    @State private var projects = OffloadProjects.shared
    @State private var phone = OffloadPhone.shared
    @State private var showPhone = false
    /// The project being set up (a new one, or the one cards go into).
    @State private var editing: (project: OffloadProject, isNew: Bool)?
    @State private var cards: [URL] = []
    /// Folders chosen to copy (not cards plugged in).
    @State private var folders: [URL] = []
    /// The cards and folders ticked to copy, in the order they were ticked.
    @State private var picked: [URL] = []
    /// Each ticked card's camera folder (suggested from its clips, changeable) and the camera its clips are from.
    @State private var cameraNames: [URL: String] = [:]
    @State private var cameraCards: [URL: CameraCard] = [:]
    /// Each ticked card's files, read once: where they go (the drives, the names typed) is worked out from this, not by
    /// reading the card again. Read again when it's ticked again; an offload that starts reads the card itself.
    @State private var listings: [String: [(path: String, size: Int64, modified: Date)]] = [:]
    private func listingKey(_ url: URL) -> String { "\(onlyVideo)|" + url.path }
    private var scanKey: String { picked.map(listingKey).joined(separator: ",") }
    private var planKey: String {
        [picked.map(\.path).joined(separator: ","), "\(onlyVideo)", rootsText, "\(newFolder)", "\(cameraFolders)", shoot, name,
         "\(picked.filter { listings[listingKey($0)] != nil }.count)",
         picked.map { cameraNames[$0] ?? "" }.joined(separator: ","), project?.id.uuidString ?? ""].joined(separator: "|")
    }
    /// The one card's folder name, without camera folders.
    @State private var name = ""
    @State private var problem: String?
    /// For screenshots: these instead of the cards plugged in.
    @MainActor static var cardsShown: [URL]?
    /// A card to offload, chosen elsewhere (the Library's Locations).
    @MainActor static var startSource: URL?
    @State private var starting = false
    @State private var dropping = false

    /// Where copies go: the project's drives, or the drives chosen here.
    private var roots: [URL] {
        if let project { return project.drives.map { URL(fileURLWithPath: $0, isDirectory: true) } }
        return rootsText.split(separator: "\n").map { URL(fileURLWithPath: String($0), isDirectory: true) }
    }

    /// The project cards go into, if one is chosen.
    private var project: OffloadProject? { projects.current }

    var body: some View {
        // A new offload on the left, every offload so far on the right (layout board ToolOffload).
        HStack(spacing: Design.Studio.panelGap) {
            setup
                .frame(width: 400)
                .frame(maxHeight: .infinity)
                .studioPanel()
            list
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .studioPanel()
        }
        .foregroundStyle(Design.Studio.text)
        .frame(minWidth: 820, minHeight: 520)
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing { OffloadProjectSheet(project: editing.project, isNew: editing.isNew) }
        }
        .task {
            if let start = Self.startSource { Self.startSource = nil; choose(start) }
            refreshCards()
        }
        .task(id: scanKey) { await scan() }
        .task(id: planKey) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await plan()
        }
        // (A card that started by itself as it went in isn't left ticked.)
        .onChange(of: center.jobs.first?.id) { picked.removeAll(where: isCopying) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in refreshCards() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refreshCards() }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            Task {
                if let url = await providers.first?.load(URL.self), (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    choose(url)
                }
            }
            return true
        }
    }

    // MARK: - The offloads so far

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Offloads").font(Design.Studio.sectionTitle)
                Text(verbatim: "\(center.jobs.count)").font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
                Spacer()
                if let project { OffloadWrapMenu(project: project) }
            }
            .padding(.bottom, 6)
            if center.jobs.isEmpty && center.checks.isEmpty && center.questions.isEmpty && center.backupQuestions.isEmpty {
                emptyList
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(center.questions) { question in OffloadQuestionCard(question: question) }
                        ForEach(center.backupQuestions) { question in OffloadBackupQuestionCard(question: question) }
                        ForEach(center.checks) { check in CheckRow(check: check) }
                        ForEach(center.jobs) { job in OffloadRow(job: job) }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }

    /// No offloads yet: a dashed place to drop a card or folder.
    private var emptyList: some View {
        StudioEmptyState(symbol: "externaldrive.badge.checkmark", title: "Drop a card or folder",
                         line: "Copied to several drives at once, every file checked.", targeted: dropping)
            .studioDropZone(targeted: dropping)
            .onTapGesture(perform: pickSource)
    }

    // MARK: - A new offload

    private var setup: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Offload").font(Design.Studio.pageTitle)
                Spacer()
                projectMenu
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    StudioSwitchRow(title: "Start when a card goes in", isOn: $automatic)
                        .help("Offloads a camera card like this by itself as soon as it goes in, wherever you are in Pluck")
                    fromSide
                    toSide
                    VStack(alignment: .leading, spacing: 2) {
                        StudioSwitchRow(title: "Only video and sound files", isOn: $onlyVideo)
                            .help("Only the clips and sound recordings, with the files the camera wrote beside each one (XML, RED and BRAW sidecars); no photos or other files")
                        StudioSwitchRow(title: "Eject when done", isOn: $eject)
                            .help("Ejects the card when it’s no longer needed")
                        if project == nil {
                            StudioSwitchRow(title: "Camera folders", isOn: $cameraFolders)
                                .help("Each card goes into a folder named after its camera: suggested from its clips, yours to change on the card")
                            HStack(spacing: 10) {
                                if cameraFolders {
                                    Text("Shoot folder").font(Design.Studio.body)
                                } else {
                                    StudioSwitchRow(title: "In a new folder", isOn: $newFolder)
                                        .help("On: each drive gets a new folder with this name, the card’s files in it. Off: only the card’s contents go, straight into the places chosen.")
                                }
                                Spacer(minLength: 0)
                                if cameraFolders {
                                    field("Optional", text: $shoot, width: 150)
                                        .help("A folder the camera folders go in (“Wedding”). Empty: straight onto the drive.")
                                } else if newFolder, picked.count <= 1 {
                                    field("Folder", text: $name, width: 150)
                                }
                            }
                        }
                    }
                    if let project { OffloadWrapStrip(project: project) }
                }
            }
            .scrollIndicators(.never)
            if let problem { OffloadNote(symbol: "exclamationmark.triangle", text: Text(problem), colour: Design.Studio.warn) }
            HStack(spacing: 6) {
                OffloadIconButton(symbol: phone.on ? "iphone.radiowaves.left.and.right" : "iphone", label: "Show on My Phone",
                                  colour: phone.on ? Design.Brand.pink : Design.Studio.textQuiet) { showPhone.toggle() }
                    .popover(isPresented: $showPhone, arrowEdge: .bottom) { OffloadPhoneView() }
                Menu {
                    Button("Check a Copy…", systemImage: "checkmark.shield") { pickCheck() }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Design.Studio.textQuiet)
                        .frame(width: 28, height: 28).contentShape(.rect)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Check a copy against its MHL, before a card is formatted or months later")
                Button(action: start) {
                    Label(actionTitle, systemImage: "arrow.down").frame(maxWidth: .infinity)
                }
                .buttonStyle(StudioFlatButtonStyle(prominent: true, height: 32))
                .disabled(!canStart)
                .keyboardShortcut(.defaultAction)
                .padding(.leading, 6)
            }
            StudioFootnote(text: "Every copy is read back and checked", symbol: "checkmark.shield")
                .help("Every copy is read back and checked with xxHash64. A report (MHL) is saved with each copy, for DaVinci Resolve, Silverstack and OffShoot.")
        }
        .padding(24)
    }

    // MARK: From and to

    private var fromSide: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sideTitle("Copy from")
                Spacer()
                if sources.count > 1 {
                    let all = sources.allSatisfy(picked.contains)
                    Button(all ? "None" : "All") {
                        if all { picked = [] } else { for url in sources where !picked.contains(url) { pick(url) } }
                    }
                    .buttonStyle(.plain)
                    .font(Design.Studio.hint)
                    .foregroundStyle(Design.Studio.textQuiet)
                }
            }
            ForEach(sources, id: \.self) { url in sourceTile(url) }
            StudioDashedButton(title: sources.isEmpty ? "Choose a card or folder…" : "Folder…", symbol: "folder") { pickSource() }
        }
        .dropZone(targeted: $droppingFrom) { urls in
            let folders = urls.filter(Self.isFolder)
            guard !folders.isEmpty else { return false }
            folders.forEach(choose)
            return true
        }
    }

    private var toSide: some View {
        VStack(alignment: .leading, spacing: 8) {
            sideTitle("Copy to")
            ForEach(roots, id: \.self) { root in
                // (With what other cards still copy there: each may fit alone, not all of them.)
                DriveTile(root: root, needed: neededBytes.map { $0 + center.stillToWrite(on: root) }) { removeRoot(root) }
            }
            if roots.count < 4 {
                StudioDashedButton(title: roots.isEmpty ? "Choose a drive…" : "Add a drive…") { addRoot() }
            }
            if let project {
                Button { editing = (project, false) } label: {
                    Label(projectPath(project), systemImage: "folder.badge.person.crop")
                        .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Where cards go in this project. Click to change.")
                .padding(.top, 2)
            }
        }
        .dropZone(targeted: $droppingTo) { urls in
            let folders = urls.filter(Self.isFolder)
            guard !folders.isEmpty else { return false }
            for folder in folders { add(root: folder) }
            return true
        }
    }

    /// Choosing the project cards go into, or none (an offload to any folder).
    private var projectMenu: some View {
        Menu {
            Picker("Project", selection: Binding(get: { projects.active }, set: { projects.active = $0 })) {
                Text("No Project").tag(UUID?.none)
                ForEach(projects.projects) { Text($0.name).tag(UUID?.some($0.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("New Project…", systemImage: "plus") {
                var made = OffloadProject(name: String(localized: "New Project"))
                made.drives = rootsText.split(separator: "\n").map(String.init)
                made.operators = [.init(name: String(localized: "Operator A"), letter: "A")]
                editing = (made, true)
            }
            if let project {
                Button("Edit \(project.name)…", systemImage: "pencil") { editing = (project, false) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "person.2").font(.system(size: 11))
                Text(project?.name ?? String(localized: "No project")).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(Design.Studio.body)
            .foregroundStyle(project == nil ? Design.Studio.textQuiet : Design.Studio.text)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("A project knows who’s filming and files each card in their folder, under the next card number")
    }

    /// Where the next card of the last person goes ("Festival/2026-07-12/A_Operator A/A004/").
    private func projectPath(_ project: OffloadProject) -> String {
        guard let person = project.person(project.lastOperator) ?? project.operators.first else { return project.name }
        var shown = project
        shown.drives = []
        return OffloadProjectPlanner.plan(card: URL(fileURLWithPath: "/"), files: [], project: shown, operator: person, date: .now,
                                           firstOffload: project.firstOffload(in: center.jobs)).folder + "/"
    }

    private func sideTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
    }

    /// The cards plugged in, then the folders chosen.
    private var sources: [URL] { cards + folders.filter { !cards.contains($0) } }

    /// A card or folder to copy, ticked or not (plum when ticked), with the camera folder it goes into.
    private func sourceTile(_ url: URL) -> some View {
        let on = picked.contains(url), isCard = cards.contains(url)
        return HStack(spacing: 10) {
            Button { if on { picked.removeAll { $0 == url } } else { pick(url) } } label: {
                HStack(spacing: 12) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 14)).frame(width: 18)
                        .foregroundStyle(on ? Design.Brand.pink : Design.Studio.textQuiet)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(isCard ? OffloadCenter.volumeName(url) : url.lastPathComponent)
                            .font(Design.Studio.body.weight(.medium)).foregroundStyle(Design.Studio.text).lineLimit(1).truncationMode(.middle)
                        Text(on ? planText(url) : isCopying(url) ? String(localized: "Copying…") : isCard ? Self.usedText(url) : "")
                            .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if on, cameraFolders, project == nil {
                field("Camera", text: Binding(get: { cameraNames[url] ?? "" }, set: { cameraNames[url] = $0 }), width: 110)
                    .help("The camera folder this card goes into")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioBox(outline: on ? Design.rgb(0x8E4C64) : nil)
        .help(url.path)
    }

    private func field(_ prompt: LocalizedStringKey, text: Binding<String>, width: CGFloat) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain)
            .font(Design.Studio.body)
            .padding(.horizontal, 10)
            .frame(width: width, height: 26)
            .background(Design.Studio.backdrop, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
    }

    // MARK: What will happen

    /// What a ticked card holds for this offload, and how much of it is already there.
    private func planText(_ url: URL) -> String {
        guard let found = found[url] else { return String(localized: "Looking…") }
        let size = ByteCountFormatter.string(fromByteCount: found.bytes, countStyle: .file)
        var text = String(AttributedString(localized: "^[\(found.count) file](inflect: true), \(size)").characters)
        if let already = already[url], already.count > 0 { text += " · " + String(localized: "\(already.count) already there") }
        return text
    }

    /// Bytes still to copy onto each drive, for all the ticked cards (nil while one is still being looked at).
    private var neededBytes: Int64? {
        guard !picked.isEmpty, picked.allSatisfy({ found[$0] != nil }) else { return nil }
        return picked.reduce(0) { $0 + (found[$1]?.bytes ?? 0) - (already[$1]?.bytes ?? 0) }
    }

    private var remaining: Int? {
        guard !picked.isEmpty, picked.allSatisfy({ found[$0] != nil }) else { return nil }
        return picked.reduce(0) { $0 + (found[$1]?.count ?? 0) - (already[$1]?.count ?? 0) }
    }

    private var canStart: Bool {
        guard !picked.isEmpty, !roots.isEmpty, !starting, (remaining ?? 1) > 0 else { return false }
        if let project { return !project.operators.isEmpty }
        if cameraFolders { return picked.allSatisfy { !(cameraNames[$0] ?? "").trimmingCharacters(in: .whitespaces).isEmpty } }
        return !newFolder || picked.count > 1 || !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The button says what it'll do.
    private var actionTitle: String {
        if starting { return String(localized: "Starting…") }
        if picked.isEmpty { return String(localized: "Choose a Card") }
        if roots.isEmpty { return String(localized: "Choose a Drive") }
        if remaining == 0 { return String(localized: "Nothing New to Copy") }
        guard let bytes = neededBytes else { return String(localized: "Offload") }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        if picked.count > 1 { return String(localized: "Offload \(picked.count) Cards, \(size)") }
        return roots.count == 1 ? String(localized: "Offload \(size)") : String(localized: "Offload \(size) to \(roots.count) drives")
    }

    /// How full a card is, for one not chosen yet.
    private static func usedText(_ volume: URL) -> String {
        guard let values = try? volume.resourceValues(forKeys: [.volumeTotalCapacityKey]), let total = values.volumeTotalCapacity,
              let free = OffloadCenter.freeSpace(volume) else { return "" }
        return String(localized: "\(ByteCountFormatter.string(fromByteCount: Int64(total) - free, countStyle: .file)) used")
    }

    private func free(_ root: URL) -> String {
        guard let bytes = OffloadCenter.freeSpace(root) else { return "" }
        return String(localized: "\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) free")
    }

    private func refreshCards() {
        // Not the drives the copies go to.
        let targets = Set(roots.compactMap { (try? $0.resourceValues(forKeys: [.volumeURLKey]))?.volume?.standardizedFileURL.path })
        let before = Set(cards)
        cards = (Self.cardsShown ?? OffloadCenter.cards()).filter { !targets.contains($0.standardizedFileURL.path) }
        folders.removeAll { !FileManager.default.fileExists(atPath: $0.path) }
        picked.removeAll { !sources.contains($0) }
        // A card that goes in is ticked: Start copies every card in.
        for card in cards where !before.contains(card) && !picked.contains(card) && !isCopying(card) { pick(card) }
    }

    /// An offload of this card is under way (started by itself, or a moment ago): offered again it would go into a second folder.
    private func isCopying(_ url: URL) -> Bool {
        center.jobs.contains { job in
            guard job.finished == nil, job.backup == nil, job.source == url.path else { return false }
            // (Not one paused or stopped long ago: that card is offered as any other.)
            switch center.state(job) {
            case .copying, .queued, .waiting: return true
            default: return false
            }
        }
    }

    /// A folder chosen (a drop, the Folder… button, the Library): shown and ticked.
    private func choose(_ url: URL) {
        if !cards.contains(url), !folders.contains(url) { folders.append(url) }
        if !picked.contains(url) { pick(url) }
        problem = nil
    }

    /// Ticked: its camera worked out from its clips, and its folder suggested.
    private func pick(_ url: URL) {
        if picked.isEmpty { name = OffloadCenter.suggestedName(for: url) }
        picked.append(url)
        guard cameraCards[url] == nil else { return }
        Task {
            let camera = await Task.detached(priority: .userInitiated) { CameraCard.read(url) }.value
            cameraCards[url] = camera
            if (cameraNames[url] ?? "").isEmpty { cameraNames[url] = OffloadCenter.cameraFolder(for: camera) }
        }
    }

    /// Where a card's files would go on a drive (for "already there"; a card folder that turns out to be taken gets a number
    /// when it starts).
    private func plannedFolder(_ url: URL, in root: URL) -> String {
        if project != nil { return root.path }
        if cameraFolders {
            let parts = [shoot, cameraNames[url] ?? "", OffloadCenter.volumeName(url)]
                .map { FolderTemplate.safe($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")) }.filter { !$0.isEmpty }
            return parts.reduce(root) { $0.appendingPathComponent($1) }.path
        }
        guard newFolder else { return root.path }
        return root.appendingPathComponent(picked.count == 1 ? name : OffloadCenter.suggestedName(for: url)).path
    }

    /// The ticked cards not read yet: their files, and what that comes to.
    private func scan() async {
        let onlyVideo = onlyVideo, keys = Set(picked.map(listingKey))
        listings = listings.filter { keys.contains($0.key) }
        found = found.filter { picked.contains($0.key) && listings[listingKey($0.key)] != nil }
        let unread = picked.filter { listings[listingKey($0)] == nil }
        guard !unread.isEmpty else { return }
        let results = await Task.detached(priority: .userInitiated) { unread.map { ($0, OffloadCenter.files(in: $0, onlyVideo: onlyVideo)) } }.value
        guard !Task.isCancelled else { return }
        for (url, list) in results {
            listings["\(onlyVideo)|" + url.path] = list
            found[url] = (list.count, list.reduce(0) { $0 + $1.size })
        }
    }

    /// How much of the ticked cards is already where it would go, worked out again when the drives or a name change
    /// (from the files read before: only the drives are looked at).
    private func plan() async {
        // (In a project, what's already there is worked out once the card's operator is known.)
        let inProject = project != nil
        let work = picked.compactMap { url in listings[listingKey(url)].map { (url, $0, inProject ? [] : roots.map { plannedFolder(url, in: $0) }) } }
        let results = await Task.detached(priority: .userInitiated) {
            work.map { url, list, targets in
                let there = targets.isEmpty ? [] : OffloadCenter.alreadyThere(list, in: targets)
                let skipped = list.indices.filter { there.indices.contains($0) && !there[$0].contains(false) }
                return (url, (skipped.count, skipped.reduce(0) { $0 + list[$1].size }))
            }
        }.value
        guard !Task.isCancelled else { return }
        already = [:]
        for (url, there) in results { already[url] = there }
    }

    private func pickCheck() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Check")
        panel.message = String(localized: "Choose the folder of a copy, with its MHL file.")
        if panel.runModal() == .OK, let url = panel.url { center.check(url) }
    }

    private func pickSource() {
        let panel = NSOpenPanel()
        // (Its own memory of where it was: not where the copies go.)
        panel.identifier = NSUserInterfaceItemIdentifier("PluckOffloadSource")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url { choose(url) }
    }

    private func addRoot() {
        guard let url = center.chooseDestination(sources: picked) else { return }
        add(root: url)
    }

    private func add(root url: URL) {
        guard !roots.contains(url), roots.count < 4, !picked.contains(url) else { return }
        if let project {
            projects.change(project.id) { $0.drives.append(url.path) }
            refreshCards()
            return
        }
        rootsText = (roots + [url]).map(\.path).joined(separator: "\n")
        refreshCards()
    }

    private static func isFolder(_ url: URL) -> Bool {
        url.isFileURL && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func removeRoot(_ root: URL) {
        if let project {
            projects.change(project.id) { $0.drives.removeAll { $0 == root.path } }
            refreshCards()
            return
        }
        rootsText = roots.filter { $0 != root }.map(\.path).joined(separator: "\n")
        refreshCards()
    }

    /// Every ticked card, each its own offload (cards from different readers copy side by side).
    private func start() {
        let chosen = picked, targets = roots
        // Not into a card itself.
        if chosen.contains(where: { card in targets.contains { $0.path.hasPrefix(card.path + "/") || $0 == card } }) {
            problem = String(localized: "A copy can’t go onto the card it comes from.")
            return
        }
        starting = true
        problem = nil
        let project = project, cameraFolders = cameraFolders, shoot = shoot, newFolder = newFolder, single = chosen.count == 1, folderName = name
        Task {
            var problems: [String] = []
            for card in chosen {
                let trouble: String?
                if let project {
                    trouble = await center.offload(card: card, project: project.id, eject: eject, onlyVideo: onlyVideo)
                } else if cameraFolders {
                    let camera = (cameraNames[card] ?? "").trimmingCharacters(in: .whitespaces)
                    if let read = cameraCards[card] { OffloadCenter.remember(cameraFolder: camera, for: read) }
                    trouble = await center.add(card: card, roots: targets, shoot: shoot, camera: camera, eject: eject, onlyVideo: onlyVideo)
                } else {
                    let folder = newFolder ? (single ? folderName : OffloadCenter.suggestedName(for: card)).trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: "/", with: "-") : ""
                    trouble = await center.add(source: card, roots: targets, name: folder, eject: eject, onlyVideo: onlyVideo)
                }
                if let trouble {
                    problems.append(single ? trouble : OffloadCenter.volumeName(card) + ": " + trouble)
                } else {
                    picked.removeAll { $0 == card }
                }
            }
            problem = problems.isEmpty ? nil : problems.joined(separator: "\n")
            starting = false
        }
    }
}

/// One offload: where from and to, how far, and what's left to do.
private struct OffloadRow: View {
    let job: OffloadJob
    @State private var center = OffloadCenter.shared
    @State private var showProblems = false

    var body: some View {
        let state = center.state(job)
        // (Only the copying row follows the progress: the others would all be drawn again ten times a second.)
        let live = state == .copying ? center.live[job.id] : nil
        let share = Double(live?.bytes ?? job.workDone) / Double(max(job.work, 1))
        VStack(alignment: .leading, spacing: 12) {
            OffloadBoxHeader(symbol: job.quick == true ? "doc.on.doc" : job.backup != nil ? "externaldrive.badge.timemachine" : "externaldrive",
                             tint: tint(state), title: Text(job.displayName), subtitle: Text(subtitle)) {
                if state == .copying || state == .paused || state == .queued {
                    Text(min(share, 1), format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 13).monospacedDigit())
                        .padding(.trailing, 6)
                }
                buttons(state)
            }
            if state != .done {
                if case .waiting = state {} else { StudioProgress(share: share) }
                if job.cascades, job.cardDone != nil, job.cardIsFree {
                    OffloadNote(symbol: "sdcard", text: Text("The card is done and can go back in the camera."), colour: Design.Studio.good)
                }
                status(state, live: live)
                if state == .copying, let history = center.speedLive[job.id] { OffloadSpeedLine(job: job, history: history) }
            } else {
                HStack(spacing: 10) {
                    // (A skipped file that then had a problem counts once, as a problem; older jobs only have the number.)
                    let skipped = job.files.contains { $0.skipped != nil } ? job.files.filter { $0.skipped == true && $0.problem == nil }.count
                        : min(job.skipped ?? 0, job.files.count - job.problems.count)
                    let there = skipped + (job.alreadyThere ?? 0)
                    OffloadNote(symbol: "checkmark",
                                text: Text(there > 0
                                           ? String(localized: "\(job.files.count - job.problems.count - skipped) copied and checked, \(there) already there")
                                           : String(AttributedString(localized: "^[\(job.files.count - job.problems.count) file](inflect: true) checked on every drive").characters)),
                                colour: Design.Studio.good, font: Design.Studio.body)
                    Text(ByteCountFormatter.string(fromByteCount: job.totalBytes, countStyle: .file)).foregroundStyle(Design.Studio.textQuiet)
                    Spacer()
                    // Every file on every drive and checked: the card can be formatted.
                    // Every file on two drives or more and checked: the card can be formatted. On one drive only: not yet.
                    if job.grew == true {
                        StudioChip(text: Text("New files on the card"), symbol: "exclamationmark.triangle", colour: Design.Studio.warn, tinted: true)
                            .help("The card has new files that aren’t copied yet.")
                    } else if job.problems.isEmpty, job.quick != true, job.partial != true, job.backup == nil {
                        if job.drivesHolding >= 2 {
                            StudioChip(text: Text("Safe to format"), symbol: "checkmark.seal", colour: Design.Studio.good, tinted: true)
                                .help("Every file of the card is on \(job.drivesHolding) drives and checked against each")
                        } else {
                            StudioChip(text: Text("One copy only"), symbol: "exclamationmark.triangle", colour: Design.Studio.warn, tinted: true)
                                .help(job.onOneServer ? Text("These folders are on the same NAS, so they count as one copy. Copy it to another drive before formatting the card.")
                                      : Text("Every file is checked, but on one drive only. Copy it to a second drive before formatting the card."))
                        }
                    }
                    if let finished = job.finished {
                        Text(finished.formatted(.dateTime.day().month(.abbreviated))).foregroundStyle(Design.Studio.textQuiet)
                            .help(Text(finished, style: .date))
                    }
                }
                .font(Design.Studio.body)
                if job.quick != true, job.backup == nil { OffloadClipGrid(job: job) }
            }
            if !job.problems.isEmpty {
                OffloadFold(isOpen: $showProblems,
                            label: Text(AttributedString(localized: "^[\(job.problems.count) file](inflect: true) couldn’t be copied")),
                            symbol: "exclamationmark.triangle", colour: Design.Studio.warn) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(job.problems, id: \.path) { file in
                            HStack(alignment: .firstTextBaseline) {
                                Text(file.path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(file.problem ?? "").foregroundStyle(Design.Studio.textQuiet)
                            }
                            .font(Design.Studio.hint)
                        }
                    }
                }
            }
        }
        .padding(16)
        .studioBox()
    }

    private var subtitle: String {
        "\(job.sourceVolume) → \(job.rootVolumes.joined(separator: ", "))"
            + ((job.skipped ?? 0) > 0 ? " · " + String(localized: "\(job.skipped ?? 0) already there") : "")
            + ((job.alreadyThere ?? 0) > 0 ? " · " + String(localized: "\(job.files.filter { !($0.path as NSString).lastPathComponent.hasPrefix("._") }.count) new clips ·\(job.alreadyThere ?? 0) already there") : "")
    }

    @ViewBuilder private func status(_ state: OffloadCenter.State, live: OffloadCenter.Live?) -> some View {
        switch state {
        case .waiting(let drive):
            OffloadNote(symbol: "externaldrive.badge.exclamationmark", text: Text("Waiting for \(drive). Connect it again to carry on."),
                        colour: Design.Studio.warn)
        case .stopped(let problem):
            OffloadNote(symbol: "exclamationmark.triangle", text: Text(problem), colour: Design.Studio.warn)
        case .done:
            EmptyView()
        default:
            HStack(spacing: 6) {
                switch state {
                case .copying:
                    if let live, !live.file.isEmpty {
                        Text(live.checking ? "Checking \(live.file)" : "Copying \(live.file)").lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Starting…")
                    }
                case .queued: Text("Waiting for the offload before it")
                default: Text("Paused")
                }
                Spacer()
                if let live, live.speed > 0, state == .copying {
                    let left = Double(job.work - live.bytes) / live.speed
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(live.speed), countStyle: .file))/s · \(Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))) left")
                }
            }
            .font(Design.Studio.hint.monospacedDigit())
            .foregroundStyle(Design.Studio.textQuiet)
        }
    }

    @ViewBuilder private func buttons(_ state: OffloadCenter.State) -> some View {
        HStack(spacing: 2) {
            switch state {
            case .copying, .queued:
                OffloadIconButton(symbol: "pause.fill", label: "Pause") { center.pause(job.id) }
            case .paused, .stopped, .waiting:
                OffloadIconButton(symbol: "play.fill", label: "Resume") { center.resume(job.id) }
            case .done:
                if !job.problems.isEmpty {
                    OffloadIconButton(symbol: "arrow.clockwise", label: "Try Again", help: "Copies the files that couldn’t be copied once more") {
                        center.retryProblems(job.id)
                    }
                }
                if job.quick != true, job.backup == nil {
                    Button("Sync These Cameras", systemImage: "rectangle.stack.badge.play") {
                        CameraSyncModel.shared.add(offload: job)
                        StudioNavigator.shared.open(.syncCameras)
                    }
                    .buttonStyle(StudioFlatButtonStyle())
                    .help("Opens Sync Cameras with this offload’s checked clips")
                    .padding(.trailing, 4)
                }
                if let report = OffloadReport.url(job) {
                    OffloadIconButton(symbol: "doc.text", label: "Report", help: "The PDF report") { NSWorkspace.shared.open(report) }
                }
                OffloadIconButton(symbol: "folder", label: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(job.targets.map { URL(fileURLWithPath: $0) }
                        .filter { FileManager.default.fileExists(atPath: $0.path) })
                }
            }
            if state != .copying {
                OffloadIconButton(symbol: "xmark", label: "Remove from List", help: "Removes it from the list; the copies stay where they are") {
                    // (One that isn't done: its half-written files go too.)
                    if job.finished == nil { center.cancel(job.id) } else { center.remove(job.id) }
                }
            }
        }
    }

    private func tint(_ state: OffloadCenter.State) -> Color {
        switch state {
        case .done: job.problems.isEmpty ? Design.Studio.good : Design.Studio.warn
        case .waiting, .stopped: Design.Studio.warn
        case .paused, .queued: Design.Studio.textQuiet
        default: Design.Studio.text
        }
    }
}

/// A copy checked again against its MHL.
private struct CheckRow: View {
    let check: OffloadCheck
    @State private var center = OffloadCenter.shared
    @State private var showList = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            OffloadBoxHeader(symbol: "checkmark.shield", tint: tint, title: Text(check.folder.lastPathComponent),
                             subtitle: Text(OffloadCenter.driveName(check.folder))) {
                OffloadIconButton(symbol: "xmark", label: "Remove from List") { center.removeCheck(check.id) }
            }
            if let problem = check.problem {
                OffloadNote(symbol: "exclamationmark.triangle", text: Text(problem), colour: Design.Studio.warn)
            } else if !check.finished {
                StudioProgress(share: Double(check.done) / Double(max(check.total, 1)))
                Text("Checking…").font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
            } else if check.isGood {
                OffloadNote(symbol: "checkmark", text: Text("^[\(check.matched) file](inflect: true) match the MHL"),
                            colour: Design.Studio.good, font: Design.Studio.body)
            } else {
                OffloadNote(symbol: "exclamationmark.triangle",
                            text: Text([check.changed.isEmpty ? nil : String(localized: "\(check.changed.count) changed"),
                                        check.missing.isEmpty ? nil : String(localized: "\(check.missing.count) missing"),
                                        check.unreadable.isEmpty ? nil : String(localized: "\(check.unreadable.count) couldn’t be read"),
                                        String(localized: "\(check.matched) match")].compactMap { $0 }.joined(separator: ", ")),
                            colour: Design.Studio.warn, font: Design.Studio.body)
            }
            if check.finished, check.unchecked > 0 {
                Text("^[\(check.unchecked) file](inflect: true) with a checksum Pluck can’t read (xxh3, xxh128 or C4)")
                    .font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet)
            }
            let listed = check.changed.map { ($0, String(localized: "Changed")) } + check.missing.map { ($0, String(localized: "Missing")) }
                + check.unreadable.map { ($0, String(localized: "Couldn’t be read")) }
                + check.extra.map { ($0, String(localized: "Not in the MHL")) }
            if check.finished, !listed.isEmpty {
                OffloadFold(isOpen: $showList, label: Text("^[\(listed.count) file](inflect: true) to look at")) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(listed, id: \.0) { path, what in
                            HStack {
                                Text(path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(what).foregroundStyle(Design.Studio.textQuiet)
                            }
                            .font(Design.Studio.hint)
                        }
                    }
                }
            }
        }
        .padding(16)
        .studioBox()
    }

    private var tint: Color {
        guard check.finished else { return Design.Studio.text }
        return check.isGood ? Design.Studio.good : Design.Studio.warn
    }
}

private extension View {
    /// A part of the page that takes dropped folders, lit while they're over it.
    func dropZone(targeted: Binding<Bool>, perform: @escaping ([URL]) -> Bool) -> some View {
        self
            .padding(6)
            .background(RoundedRectangle(cornerRadius: Design.Studio.panelRadius, style: .continuous)
                .strokeBorder(Design.Brand.gradient, lineWidth: 1)
                .opacity(targeted.wrappedValue ? 1 : 0))
            .contentShape(.rect)
            .dropDestination(for: URL.self) { urls, _ in perform(urls) } isTargeted: { targeted.wrappedValue = $0 }
            .padding(-6)
    }
}

/// A drive the offload goes to: its name, the folder on it, its free space and how full it is
/// (in the warning colour when this offload won't fit).
private struct DriveTile: View {
    let root: URL
    let needed: Int64?
    let remove: () -> Void
    @State private var hovering = false
    /// The room on the drive, read off the main thread (asking macOS takes ~10 ms a drive, and the page is drawn again at
    /// every key typed and every file copied) and again every few seconds.
    @State private var space: (free: Int64?, total: Int64?, there: Bool) = (nil, nil, true)

    var body: some View {
        let free = space.free, total = space.total
        let tight = (needed ?? 0) > 0 && free.map { $0 < needed! } == true
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: root.path.hasPrefix("/Volumes/") ? "externaldrive" : "internaldrive")
                    .font(.system(size: 14)).frame(width: 18)
                    .foregroundStyle(tight ? Design.Studio.warn : Design.Studio.textQuiet)
                HStack(spacing: 4) {
                    Text(OffloadCenter.volumeName(root)).font(Design.Studio.body.weight(.medium)).lineLimit(1)
                    if root.lastPathComponent != OffloadCenter.volumeName(root) {
                        Text(root.lastPathComponent).font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
                if hovering {
                    Button("Remove", systemImage: "xmark", action: remove)
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Design.Studio.textQuiet)
                } else {
                    Text(!space.there ? String(localized: "Not connected") : tight ? String(localized: "Not enough room") : free.map { String(localized: "\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) free") } ?? "")
                        .font(Design.Studio.hint).foregroundStyle(tight ? Design.Studio.warn : Design.Studio.textQuiet)
                }
            }
            if let free, let total, total > 0 {
                Capsule().fill(Design.Studio.line).frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { geometry in
                            Capsule().fill(tight ? Design.Studio.warn : Design.Studio.textFaint)
                                .frame(width: geometry.size.width * CGFloat(total - free) / CGFloat(total), height: 3)
                        }
                    }
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .studioBox(outline: tight ? Design.Studio.warn : nil)
        .onHover { hovering = $0 }
        .help(root.path)
        .task(id: root) {
            while !Task.isCancelled {
                let root = root
                space = await Task.detached {
                    (OffloadCenter.freeSpace(root), (try? root.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity).flatMap { $0 }.map(Int64.init),
                     FileManager.default.fileExists(atPath: root.path))
                }.value
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

// MARK: - Pieces the offload boxes share (here and in the other Offload view files)

/// A 28 pt quiet icon button, as in the boxes' corners.
struct OffloadIconButton: View {
    let symbol: String
    let label: LocalizedStringKey
    var help: LocalizedStringKey?
    var colour = Design.Studio.textQuiet
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(colour)
                .frame(width: 28, height: 28).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(help ?? label))
        .accessibilityLabel(Text(label))
    }
}

/// A box's first line: a 40 pt tile with the symbol in the state's colour, a name and a line, then its buttons.
struct OffloadBoxHeader<Accessory: View>: View {
    let symbol: String
    var tint = Design.Studio.text
    let title: Text
    let subtitle: Text
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 12) {
            StudioTile(symbol: symbol, colour: tint)
            VStack(alignment: .leading, spacing: 3) {
                title.font(.system(size: 13)).foregroundStyle(Design.Studio.text).lineLimit(1).truncationMode(.middle)
                subtitle.font(Design.Studio.hint).foregroundStyle(Design.Studio.textQuiet).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
    }
}

/// A coloured line with its symbol: a warning, a check.
struct OffloadNote: View {
    let symbol: String
    let text: Text
    let colour: Color
    var font = Design.Studio.hint

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            text.fixedSize(horizontal: false, vertical: true)
        }
        .font(font)
        .foregroundStyle(colour)
    }
}

/// "42 clips ⌄": a quiet line that opens what's under it.
struct OffloadFold<Content: View>: View {
    @Binding var isOpen: Bool
    let label: Text
    var symbol: String?
    var colour = Design.Studio.textQuiet
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.smooth(duration: 0.2)) { isOpen.toggle() } } label: {
                HStack(spacing: 6) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 11)) }
                    label
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .font(Design.Studio.body)
                .foregroundStyle(colour)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if isOpen { content }
        }
    }
}
