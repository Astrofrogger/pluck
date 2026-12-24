import SwiftUI
import UniformTypeIdentifiers

/// The Photo page: albums and folders on the left, the photos in a grid to cull (rate, pick,
/// reject with the keyboard) or one at a time with a filmstrip, and the inspector with the
/// adjustments, the film (spektrafilm) and the export. Edits apply to every selected photo.
struct PhotoPage: View {
    @State private var catalog = PhotoCatalog.shared
    @State private var folders = FootageFolders.shared
    @AppStorage("photoInspectorWidth") private var inspectorWidth = 384.0
    @AppStorage("photoInspectorTab") private var tab = PhotoInspector.Tab.adjust
    @AppStorage("photoGridSize") private var gridSize = 180.0
    @AppStorage("photoAutoAdvance") private var autoAdvance = true
    @AppStorage("photoSource") private var sourceKey = "all"
    @State private var selection: Set<String> = []
    @State private var focus: String?
    /// Grid (many at once), Cull (one at a time, quick: the camera's own preview), or Edit.
    enum ViewMode: String { case grid, cull, edit, compare }
    @AppStorage("photoView") private var view = ViewMode.grid
    private var loupe: Bool { view != .grid }
    @State private var flagFilter: PhotoRecord.Flag?
    @State private var minRating = 0
    @State private var labelFilter: String?
    /// The checks' filter: only what looks fine, or only possible rejects.
    @State private var checkFilter: Bool?
    /// Moments: similar photos stacked, the strongest on top. Starts on for anyone who had "One per Burst" on.
    @AppStorage("photoMoments") private var momentsOn = false
    @AppStorage("photoSort") private var sort = PhotoSort.standard
    /// What Find looks for: what's typed, once the typing rests a moment.
    @State private var searched = ""
    /// The lists as last worked out: the body asks for them many times at each redraw.
    @State private var filterMemo = PhotoMemo<FilterKey, [String]>()
    @State private var sortMemo = PhotoMemo<FilterKey, [String]>()
    @State private var progressMemo = PhotoMemo<ProgressKey, (kept: Int, rejected: Int)>()
    @State private var deletingAlbum: PhotoAlbum?
    @State private var deletingSmart: SmartAlbum?
    @State private var styles = PhotoStyles.shared
    /// The moments opened in place: a photo of each (its first when opened), so it stays open when regrouped.
    @State private var openMoments: Set<String> = []
    @State private var momentsCache = MomentsCache()
    /// Cull: how many photos side by side, zoom together, zoomed in, and where.
    @AppStorage("cullCount") private var cullCount = 4
    @AppStorage("cullSync") private var cullSync = true
    @AppStorage(Design.Photo.surroundKey) private var surroundWhite = 0.16
    @State private var cullZoomed = false
    @AppStorage("cullPeaking") private var cullPeaking = false
    @State private var cullAnchor = UnitPoint.center
    @State private var cullCache = MomentsCache()
    @State private var checks = PhotoChecks.shared
    @State private var importing = false
    @State private var tethering = false
    @State private var importAlbum: UUID?
    @AppStorage("photoSidebarHidden") private var sidebarHidden = false
    @AppStorage("photoLeftWidth") private var sidebarWidth = Design.Sidebar.width
    @AppStorage("photoInspectorHidden") private var inspectorHidden = false
    @State private var pageWidth = 0.0
    @State private var renamingAlbum: UUID?
    @State private var albumName = ""
    @State private var dropTargeted = false
    @State private var renamingFolder: UUID?
    @State private var folderName = ""
    @State private var closedFolders: Set<UUID> = []
    /// The Map's chosen pin: only its photos in the grid (nil: every photo with a place).
    @State private var mapPick: Set<String>?
    @State private var editingSmart: SmartAlbum?
    /// Share with Client in progress (photos exported so far, of how many), and what went wrong.
    @State private var sharing: (done: Int, total: Int)?
    @State private var shareProblem: String?

    /// The album or list open on the left (remembered, so a drop goes into the album you see).
    private var source: PhotoCatalog.Source {
        get {
            // An album or folder that's gone since: all photos instead of nothing.
            switch PhotoCatalog.Source(key: sourceKey) {
            case .album(let id) where !catalog.albums.contains(where: { $0.id == id }): .all
            case .folder(let id) where !FootageFolders.shared.folders.contains(where: { $0.id == id }): .all
            case .smart(let id) where !catalog.smartAlbums.contains(where: { $0.id == id }): .all
            case .person(let id) where PhotoPeople.shared.person(id) == nil: .all
            case let kept: kept
            }
        }
        nonmutating set { sourceKey = newValue.key }
    }
    @FocusState private var focused: Bool
    @State private var editing = PhotoEditing.shared


    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "photoMoments") == nil, defaults.bool(forKey: "photoStackBursts") { defaults.set(true, forKey: "photoMoments") }
        // The inspector's width was kept as "photoSidebarWidth" before: carried over once.
        if let old = defaults.object(forKey: "photoSidebarWidth") as? Double {
            if defaults.object(forKey: "photoInspectorWidth") == nil { defaults.set(min(max(old, 280), 520), forKey: "photoInspectorWidth") }
            defaults.removeObject(forKey: "photoSidebarWidth")
        }
    }

    /// What the filtered list comes from (nil: not looked at), so it's only worked out again when one of these changes.
    private struct FilterKey: Equatable {
        var photos: [String], flag: PhotoRecord.Flag? = nil, stars = 0, label: String? = nil, fine: Bool? = nil, pick: Set<String>? = nil, words = ""
        var sort = PhotoSort.standard
        var marks: Int?, checks: Int?, known: [Int] = []
    }
    private struct ProgressKey: Equatable { var photos: [String], marks: Int }

    /// What the filters and the search leave, before moments (which keep their order in time).
    private var filtered: [String] {
        var key = FilterKey(photos: catalog.photos(in: source), flag: flagFilter, stars: minRating, label: labelFilter, fine: checkFilter,
                            pick: source == .map ? mapPick : nil, words: searched)
        if flagFilter != nil || minRating > 0 || labelFilter != nil || !searched.isEmpty { key.marks = catalog.marks }
        if checkFilter != nil { key.checks = checks.checks.count }
        if !searched.isEmpty { key.known = [PhotoIndex.shared.count, PhotoPeople.shared.revision, catalog.tags.count] }
        return filterMemo(key) {
            var list = key.photos
            if key.marks != nil {
                list = list.filter { path in
                    let record = catalog.record(path)
                    return record.rating >= minRating && (flagFilter == nil || record.flag == flagFilter) && (labelFilter == nil || record.label == labelFilter)
                }
            }
            if let checkFilter { list = list.filter { checks.check($0).map { !$0.possibleReject } == checkFilter } }
            if let pick = key.pick { list = list.filter(pick.contains) }
            // Its name, keywords, what's in the picture or the text in it: every word typed.
            let words = PhotoSearch.words(searched)
            if !words.isEmpty {
                // Every word matched first, then what means the same ("coast" finding the beach), as Find did before tags.
                let exact = list.filter { PhotoSearch.matches(words, PhotoSearch.words(of: $0)) }
                let alike = PhotoIndex.shared.search(searched.split(separator: " ").map(String.init), within: Set(list)).map(\.path)
                // A person's name finds their photos.
                let named = PhotoPeople.shared.photos(named: searched.split(separator: " ").map(String.init))
                let byPerson = named.isEmpty ? [] : list.filter { named.contains(PhotoCatalog.file(of: $0)) }
                var seen: Set<String> = []
                list = (exact + alike + byPerson).filter { seen.insert($0).inserted }
            }
            return list
        }
    }

    /// The filtered photos in the order chosen.
    private var inOrder: [String] {
        let list = filtered
        guard sort != .standard else { return list }
        var key = FilterKey(photos: list, sort: sort)
        if sort == .rating { key.marks = catalog.marks }
        if sort == .date { _ = PhotoFacts.shared.facts; key.known = [PhotoFacts.shared.revision, checks.checks.count] }
        return sortMemo(key) { sort.sorted(list) }
    }

    /// What the page lists: the filtered photos, or with Moments on, their stacks.
    private var listing: PhotoMoments.Listing {
        guard momentsOn else { return PhotoMoments.Listing(paths: inOrder) }
        return momentsCache.listing(filtered, checks: checks.checks, style: styles.chosenStyle, expanded: openMoments)
    }

    private var photos: [String] { listing.paths }

    /// Opens or closes the moment this photo is in (nothing for a photo on its own).
    private func toggleMoment(of path: String) {
        let before = listing
        guard momentsOn, let key = before.moment[path] else { return }
        let members = before.members[key] ?? [key]
        if members.contains(where: openMoments.contains) { openMoments.subtract(members) } else { openMoments.insert(key) }
        keepToShown()
    }

    /// Photos that went back into a stack leave the selection, so a key or an edit never reaches a photo
    /// that can't be seen; a focus that went in moves to its moment's top photo.
    private func keepToShown() {
        guard momentsOn else { return }
        let now = listing
        let shown = Set(now.paths)
        selection.formIntersection(shown)
        if let focus, !shown.contains(focus) {
            let key = now.moment[focus]
            let top = key.flatMap { key in now.paths.first { now.moment[$0] == key } } ?? now.paths.first
            self.focus = top
            if let top, !selection.isEmpty { selection.insert(top) }
        }
    }

    /// The panels' widths as drawn: the inspector, then the sidebar, give way (down to their
    /// least) before the photos get less than `middle`.
    static func fitted(left: Double, right: Double, total: Double, middle: Double = 600) -> (left: Double, right: Double) {
        // (0: hidden.)
        var left = left > 0 ? min(max(left, 200), 300) : 0, right = right > 0 ? min(max(right, 280), 520) : 0
        var over = left + right + middle - total
        guard total > 0, over > 0 else { return (left, right) }
        let fromRight = min(over, max(right - 280, 0))
        right -= fromRight
        over -= fromRight
        left -= min(over, max(left - 200, 0))
        return (left, right)
    }

    static let titleBar: CGFloat = 32, trafficLights: CGFloat = 76

    var body: some View {
        let fit = Self.fitted(left: sidebarHidden || view != .grid ? 0 : sidebarWidth, right: inspectorHidden || !(view == .edit || view == .compare) ? 0 : inspectorWidth, total: pageWidth - 16)
        // Layout reference, page 4: a title row across the window, then floating panels: the photo
        // on its grey with the filmstrip under it, and the inspector; Browse adds the albums.
        let panel = RoundedRectangle(cornerRadius: Design.Studio.panelRadius, style: .continuous)
        let showsAlbums = !sidebarHidden && view == .grid
        let strip = !photos.isEmpty && focus != nil && view != .grid
        VStack(spacing: 0) {
            toolbar.padding(.leading, Self.trafficLights)
                .overlay { PhotoMergeStatus() }
                .sheet(isPresented: $tethering) {
                    // Each new photo shown at once, in its album.
                    PhotoTetherSheet { path in
                        if let album = PhotoTether.shared.album { source = .album(album) }
                        focus = path
                        selection = [path]
                        view = .edit
                    } close: { tethering = false }
                }
            if view == .cull, focus != nil, !photos.isEmpty {
                PhotoCullPage(moments: cullMoments, all: filtered, focus: $focus, selection: $selection, count: cullCount,
                              sync: cullSync, zoomed: cullZoomed, peaking: cullPeaking, anchor: $cullAnchor)
                    .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: dropPhotos)
            } else {
            HStack(spacing: 0) {
                if showsAlbums {
                    sidebar.frame(width: fit.left)
                        .background(Design.Studio.panel, in: panel)
                        .clipShape(panel)
                    ResizeHandle(width: $sidebarWidth, range: 200...300, edge: .leading)
                }
                VStack(spacing: Design.Studio.panelGap) {
                    // The Map above the grid of its chosen pin; a person's faces above their photos.
                    if source == .map, view == .grid {
                        PhotoMapView(places: PhotoFacts.shared.places(catalog.photos(in: .map)), picked: $mapPick)
                            .frame(minHeight: 220, maxHeight: .infinity)
                            .clipShape(panel)
                    } else if case .person(let id) = source, view == .grid {
                        PersonFacesStrip(person: id)
                            .background(Design.Studio.panel, in: panel)
                    }
                    Group {
                        if photos.isEmpty {
                            // (The Map says itself when there's nothing on it.)
                            if source != .map { empty }
                        } else if view == .cull, let focus {
                            PhotoCullView(path: focus, record: catalog.record(focus), neighbours: neighbours(of: focus))
                        } else if view == .compare, let focus {
                            HStack(spacing: 2) {
                                PhotoLoupe(path: focus, record: catalog.record(focus), linked: true)
                                if let other = compared(with: focus) {
                                    PhotoLoupe(path: other, record: catalog.record(other), linked: true, primary: false)
                                }
                            }
                        } else if view == .edit, let focus {
                            PhotoLoupe(path: focus, record: catalog.record(focus), neighbours: neighbours(of: focus).prefix(2).map { ($0, catalog.record($0)) })
                        } else {
                            grid
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(strip ? Color(white: surroundWhite) : Design.Studio.panel, in: panel)
                    .clipShape(panel)
                    .contextMenu { if strip { surroundPicker } }
                    .overlay(alignment: .bottom) { if strip, !editing.cropping { photoCounter.padding(.bottom, 14) } }
                    .overlay(alignment: .top) { notice.padding(.top, 10) }
                    if strip {
                        filmstrip
                            .background(Design.Studio.panel, in: panel)
                            .clipShape(panel)
                    }
                }
                .onDrop(of: [.fileURL], isTargeted: $dropTargeted, perform: dropPhotos)
                // Browse is for looking and choosing: no edit tools beside the photos (owner, 2026-11-12).
                if !inspectorHidden && (view == .edit || view == .compare) {
                    ResizeHandle(width: $inspectorWidth, range: 280...520, edge: .trailing)
                    PhotoInspector(tab: $tab, paths: Array(selection.isEmpty ? (focus.map { [$0] } ?? []) : selection).sorted(), focus: focus)
                        .frame(width: fit.right)
                        .background(Design.Studio.panel, in: panel)
                        .clipShape(panel)
                }
            }
            }
        }
        .onGeometryChange(for: Double.self) { $0.size.width } action: { pageWidth = $0 }
        // No band above the toolbar: the page fills the title bar, which keeps only the traffic lights.
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 1000, minHeight: 600)
        .navigationTitle("")
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down, action: key)
        // A held key: the arrows keep moving, any other key did its thing once (a repeat left unhandled beeps).
        .onKeyPress(phases: .repeat) { press in
            if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }
            return Self.repeats(press.key) ? key(press) : .handled
        }
        .onChange(of: focus) { old, new in PhotoPasteboard.focusMoved(from: old, to: new) }
        .onChange(of: selection) { old, new in if old != new { editing.syncAll = true } }
        .onChange(of: momentsOn) { keepToShown() }
        // A filter chosen in Edit or Cull (Picks after culling): the photo shown is one that passes.
        .onChange(of: flagFilter) { keepFocusInFilter() }
        .onChange(of: minRating) { keepFocusInFilter() }
        .onChange(of: labelFilter) { keepFocusInFilter() }
        .onChange(of: checkFilter) { keepFocusInFilter() }
        .onChange(of: selection, initial: true) { editing.levelCount = pasteTargets.count; editing.selected = pasteTargets }
        .onChange(of: focus) { editing.levelCount = pasteTargets.count; editing.selected = pasteTargets }
        .sheet(item: $copySheet) { mode in
            PasteChooser(count: pasteTargets.count, copying: mode == .copy) { _ in
                if mode == .copy { if let focus { PhotoPasteboard.copy(focus) } } else { PhotoPasteboard.paste(PasteGroup.chosen, to: pasteTargets) }
            }
        }
        // Before (as shot) while \ is held, as in Lightroom.
        .onKeyPress("\\", phases: [.down, .repeat, .up]) { press in
            // (Typed in a text field, it's a character.)
            if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }
            editing.asShot = press.phase != .up
            return .handled
        }
        // Clients' picks and approvals onto the photos while the page is open (cheap: a lookup per shared photo).
        .task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(20)); PhotoClientShare.pullDecisions() } }
        .onAppear {
            // The Scopes window follows what's on screen: back to the photo.
            ScopeHub.shared.showPhoto()
            PhotoPasteboard.perform = { perform($0) }
            SpeedEditor.shared.context = {
                guard view == .edit, let focus else { return nil }
                return ((selection.isEmpty ? [focus] : Array(selection)).sorted(), focus)
            }
            SpeedEditor.shared.start()
            focused = true
            // Back in Edit (or one at a time) from last time: with the first photo.
            if view != .grid, focus == nil { focus = photos.first }
            FootageFolders.shared.start()
            catalog.readSidecars(catalog.photos(in: source) + catalog.allPhotos)
            PhotoClientShare.pullDecisions()
            // The library's background work (what's in each photo, checks, facts, faces, tags) a few seconds later: started
            // at once, it shared the GPU with the first photo shown and made it wait.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(ScreenshotMode.scene == "phototest" ? 0 : 4))
                PhotoIndex.shared.enqueue(catalog.allPhotos)
                checks.enqueue(catalog.allPhotos)
                PhotoFacts.shared.enqueue(catalog.allPhotos)
                PhotoPeople.shared.enqueue(catalog.allPhotos)
                PhotoTagger.shared.enqueue(catalog.allPhotos)
                PhotoPreviewBuilder.shared.enqueue(photos, around: focus)
            }
            PhotoRender.trimCaches()
            // Screenshots: -PluckScreenshotLoupe YES shows the first photo large.
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotLoupe") {
                focus = photos.first
                view = .edit
            }
            // -PluckScreenshotBorder <solid|keyline|filmEdge|frame35>: that border on the first photo, its section open.
            if ScreenshotMode.scene == "photo", let kind = UserDefaults.standard.string(forKey: "PluckScreenshotBorder").flatMap(PhotoBorder.Kind.init),
               let first = photos.first {
                catalog.update([first]) { $0.adjust.border = PhotoBorder(kind: kind) }
                for fold in ["light", "colour"] { UserDefaults.standard.set(false, forKey: "fold-" + fold) }
                UserDefaults.standard.set(true, forKey: "fold-border")
            }
            // -PluckScreenshotStep <seconds>: then on to the next photo every that many seconds, as the arrow key does (timing).
            if ScreenshotMode.scene == "photo", let step = Double(UserDefaults.standard.string(forKey: "PluckScreenshotStep") ?? "") {
                Task { @MainActor in
                    for next in photos.dropFirst() {
                        try? await Task.sleep(for: .seconds(step))
                        focus = next
                    }
                }
            }
            // -PluckScreenshotCompare YES: the first two side by side (with -PluckScreenshotClipping YES: clipping shown).
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotCompare") {
                focus = photos.first
                view = .compare
                editing.showClipping = UserDefaults.standard.bool(forKey: "PluckScreenshotClipping")
            }
            // -PluckScreenshotMask YES: the first photo large, its first mask being shaped.
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotMask") {
                focus = photos.first
                view = .edit
                if let first = focus.flatMap({ catalog.record($0).adjust.masks.first }) {
                    editing.selectedMask = first.id
                    editing.selectedPart = first.shape.first?.id
                }
            }
            // -PluckScreenshotImport <folder>: the import sheet, from that folder.
            if ScreenshotMode.scene == "photo", Self.importTest.isEmpty == false { importing = true }
            // -PluckScreenshotFind <text>: the Adjust panel's search filled in. -PluckScreenshotKeys YES: the keys.
            if ScreenshotMode.scene == "photo", let text = UserDefaults.standard.string(forKey: "PluckScreenshotFind") { editing.toolQuery = text }
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotKeys") { editing.showingKeys = true }
            // -PluckScreenshotCrop YES: the first photo being cropped.
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotCrop") {
                focus = photos.first
                view = .edit
                editing.cropping = true
            }
            // -PluckScreenshotZoom YES: the first photo at 1:1.
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotZoom") {
                focus = photos.first
                view = .edit
                editing.zoomed = true
            }
            // Scene photosync: the first three photos selected in Edit, the "Editing 3" chip showing.
            if ScreenshotMode.scene == "photosync" {
                focus = photos.first
                selection = Set(photos.prefix(3))
                view = .edit
                if UserDefaults.standard.string(forKey: "PluckScreenshotPhotoTab") == nil { tab = .adjust }
            }
            // Scene photobeforeafter: the first photo large, edited, with the split line over it
            // (-PluckScreenshotBeforeAfter side: side by side).
            if ScreenshotMode.scene == "photobeforeafter" {
                focus = photos.first
                view = .edit
                if let first = photos.first {
                    catalog.update([first]) { $0.adjust.exposure = 1.2; $0.adjust.contrast = 25; $0.adjust.saturation = 30 }
                }
                editing.beforeAfter = UserDefaults.standard.string(forKey: "PluckScreenshotBeforeAfter") == "side" ? .sideBySide : .split
            }
            if ScreenshotMode.scene == "photo", UserDefaults.standard.bool(forKey: "PluckScreenshotPhotoExport") {
                selection = Set(photos)
            }
        }
        .task { await FilmEngine.shared.loadProfiles() }
        .onChange(of: editing.cropping) { _, cropping in
            guard cropping else { return }
            if focus == nil { focus = photos.first }
            if focus != nil { view = .edit }
            if focus == nil { editing.cropping = false }
        }
        .onChange(of: view) { _, mode in if mode != .edit { editing.cropping = false; editing.zoomed = false } }
        // People waits while a photo is edited here, not while another page is open.
        .onChange(of: view, initial: true) { _, mode in PhotoPeople.pageEditing = mode == .edit || mode == .compare }
        // (Find looks through every photo's words: not at each letter.)
        .task(id: editing.search) {
            if !editing.search.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            if !Task.isCancelled, searched != editing.search { searched = editing.search }
        }
        .onChange(of: searched) { keepFocusInFilter() }
        .onChange(of: focus) { if view != .grid { PhotoPreviewBuilder.shared.enqueue(photos, around: focus) } }
        // A photo chosen in ⌘F's search: shown on its own, nothing filtering it out.
        .onChange(of: editing.reveal, initial: true) {
            guard let key = editing.reveal else { return }
            editing.reveal = nil
            editing.search = ""
            searched = ""
            source = .all
            flagFilter = nil; minRating = 0; labelFilter = nil; checkFilter = nil
            focus = key
            selection = [key]
            view = .edit
        }
        .onDisappear {
            editing.cropping = false; PhotoPasteboard.perform = nil; SpeedEditor.shared.stop(); FilmHalation.purge()
            PhotoPeople.pageEditing = false
        }
        .sheet(isPresented: $editing.showingKeys) { PhotoKeysSheet() }
        .sheet(isPresented: $importing) {
            PhotoImportSheet(initial: Self.importTest, intoAlbum: importAlbum.flatMap { id in catalog.albums.first { $0.id == id }?.name }) { paths, name in imported(paths, named: name) }
        }
        .sheet(item: $editingSmart) { album in
            SmartAlbumSheet(album: album) { saved in
                catalog.save(smart: saved)
                source = .smart(saved.id)
            }
        }
        .onChange(of: sourceKey) { mapPick = nil; PhotoPreviewBuilder.shared.enqueue(photos, around: focus) }
        .alert(Text("Delete “\(deletingAlbum?.name ?? deletingSmart?.name ?? "")”?"),
               isPresented: Binding(get: { deletingAlbum != nil || deletingSmart != nil }, set: { if !$0 { deletingAlbum = nil; deletingSmart = nil } })) {
            Button("Delete", role: .destructive) {
                if let album = deletingAlbum {
                    if source == .album(album.id) { source = .all }
                    catalog.deleteAlbum(album.id)
                } else if let album = deletingSmart {
                    if source == .smart(album.id) { source = .all }
                    catalog.deleteSmartAlbum(album.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The photos and their edits stay.")
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                row(.all, symbol: "photo.on.rectangle", title: Text("All Photos"))
                row(.picks, symbol: "flag.fill", title: Text("Picks"))
                row(.fiveStars, symbol: "star.fill", title: Text("5 Stars"))
                row(.edited, symbol: "slider.horizontal.3", title: Text("Edited"))
                row(.rejects, symbol: "xmark.circle", title: Text("Rejected"))
                row(.map, symbol: "map", title: Text("Map"))
                SidebarGap()
                SidebarSection(title: Text("Albums"), fold: "photo-albums", count: catalog.albums.count + catalog.smartAlbums.count, pinned: true) {
                    ForEach(catalog.folders) { folder in
                        let open = !closedFolders.contains(folder.id)
                        SidebarRow(symbol: "folder", title: Text(folder.name), open: open) {
                            EmptyView()
                        }
                        .onTapGesture { if open { closedFolders.insert(folder.id) } else { closedFolders.remove(folder.id) } }
                        .contextMenu {
                            Button("Rename…") { folderName = folder.name; renamingFolder = folder.id }
                            Button("New Album") { newAlbum(in: folder.id) }
                            Divider()
                            Button("Delete Folder", role: .destructive) { catalog.deleteFolder(folder.id) }
                        }
                        .dropDestination(for: String.self) { ids, _ in
                            for id in ids.compactMap(UUID.init(uuidString:)) { catalog.move(album: id, to: folder.id) }
                            return true
                        }
                        if open {
                            ForEach(catalog.albums.filter { $0.folder == folder.id }) { album in
                                albumRow(album, indent: 1)
                            }
                        }
                    }
                    ForEach(catalog.albums.filter { album in album.folder == nil || !catalog.folders.contains { $0.id == album.folder } }) { album in
                        albumRow(album)
                    }
                    ForEach(catalog.smartAlbums) { album in
                        row(.smart(album.id), symbol: "gearshape.2", title: Text(album.name))
                            .contextMenu {
                                Button("Edit Smart Album…") { editingSmart = album }
                                Divider()
                                Button("Delete Smart Album", role: .destructive) { deletingSmart = album }
                            }
                    }
                } accessory: {
                    Menu {
                        // An empty album to fill later (Add Photos…, or drop photos on it).
                        Button("New Album") { newAlbum(in: nil) }
                        Button("Import Photos…") { importPhotos() }
                        Button("New Smart Album…") { editingSmart = SmartAlbum(name: String(localized: "Smart Album")) }
                        Button("New Folder") { renamingFolder = catalog.newFolder(named: String(localized: "New Folder")).id; folderName = String(localized: "New Folder") }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("New Album or Folder")
                    .accessibilityLabel(Text("New Album or Folder"))
                }
                let photoFolders = folders.folders.filter { !(folders.photos[$0.id] ?? []).isEmpty }
                PeopleSidebarSection(selected: { if case .person(let id) = source { id } else { nil } }()) { id in
                    source = .person(id)
                    selection = []
                    focus = photos.first
                }
                if !photoFolders.isEmpty {
                    SidebarGap()
                    SidebarSection(title: Text("Folders"), fold: "photo-folders", count: photoFolders.count, pinned: true) {
                        ForEach(photoFolders) { folder in
                            row(.folder(folder.id), symbol: "folder", title: Text(folder.name))
                        }
                    }
                }
            }
            .padding(.horizontal, Design.Sidebar.inset)
            .padding(.top, Design.Sidebar.inset)
            .padding(.bottom, 20)
        }
        .alert("Rename Album", isPresented: Binding(get: { renamingAlbum != nil }, set: { if !$0 { renamingAlbum = nil } })) {
            TextField("Name", text: $albumName)
            Button("Rename") { if let id = renamingAlbum { catalog.rename(id, to: albumName) }; renamingAlbum = nil }
            Button("Cancel", role: .cancel) { renamingAlbum = nil }
        }
        .alert("Rename Folder", isPresented: Binding(get: { renamingFolder != nil }, set: { if !$0 { renamingFolder = nil } })) {
            TextField("Name", text: $folderName)
            Button("Rename") { if let id = renamingFolder { catalog.renameFolder(id, to: folderName) }; renamingFolder = nil }
            Button("Cancel", role: .cancel) { renamingFolder = nil }
        }
    }

    private func albumRow(_ album: PhotoAlbum, indent: Int = 0) -> some View {
        row(.album(album.id), symbol: "rectangle.stack", title: Text(album.name), indent: indent)
            .contextMenu {
                Button("Rename…") { albumName = album.name; renamingAlbum = album.id }
                Button("Add Photos…") { importPhotos(into: album.id) }
                if !catalog.folders.isEmpty {
                    Menu("Move to Folder") {
                        ForEach(catalog.folders) { folder in Button(folder.name) { catalog.move(album: album.id, to: folder.id) } }
                        if album.folder != nil {
                            Divider()
                            Button("None") { catalog.move(album: album.id, to: nil) }
                        }
                    }
                }
                Divider()
                Button("Delete Album", role: .destructive) { deletingAlbum = album }
            }
            .draggable(album.id.uuidString)
            .dropDestination(for: URL.self) { urls, _ in
                Task { catalog.add(await PhotoCatalog.found(in: urls), to: album.id) }
                return true
            }
    }

    private func newAlbum(in folder: UUID?) {
        let album = catalog.newAlbum(named: String(localized: "Album \(catalog.albums.count + 1)"))
        catalog.move(album: album.id, to: folder)
        source = .album(album.id)
        albumName = album.name
        renamingAlbum = album.id
    }

    private func row(_ item: PhotoCatalog.Source, symbol: String, title: Text, indent: Int = 0) -> some View {
        let count = PhotoLists.shared.count(item)
        // A zero fainter, as LightCraft does.
        return SidebarRow(symbol: symbol, title: title, detail: Text(verbatim: "\(count)").foregroundStyle(count == 0 ? HierarchicalShapeStyle.tertiary : .secondary),
                          selected: source == item, indent: indent) {
            EmptyView()
        }
        .onTapGesture {
            source = item
            selection = []
            mapPick = nil
            // (The first one shown: a filter may hide the source's first.)
            focus = photos.first
        }
    }

    // MARK: - Toolbar

    /// Browse (the grid, or one at a time to cull) or Edit (one photo, or two to compare).
    private var editingMode: Bool { (view == .edit || view == .compare) && focus != nil }

    private var toolbar: some View {
        HStack(spacing: 10) {
            StudioSegmented(ground: Design.Studio.panel,
                            options: [(ViewMode.grid, LocalizedStringKey("Browse")), (ViewMode.cull, LocalizedStringKey("Cull")), (ViewMode.edit, LocalizedStringKey("Edit"))],
                            selection: Binding(get: { view == .compare ? .edit : view }, set: { mode in
                                if mode != .grid, focus == nil { focus = photos.first }
                                view = mode
                            }))
                .help("Browse (\(Shortcuts.shared.shortcut(.photoGrid).label)), one at a time (\(Shortcuts.shared.shortcut(.photoCull).label)) or edit (\(Shortcuts.shared.shortcut(.photoEdit).label))")
                // What follows lines up with Browse's photos panel (right of the albums), in every mode,
                // so Filter stays in one place. (Never narrower than its words.)
                .fixedSize()
                .frame(minWidth: !sidebarHidden ? max(albumsWidth + Design.Studio.panelGap - Self.trafficLights - 10, 0) : nil,
                       alignment: .leading)
            if view == .cull, focus != nil {
                filterMenu()
                Spacer(minLength: 12)
                cullProgress
                Spacer(minLength: 12)
                StudioSegmented(ground: Design.Studio.panel,
                                options: [(1, LocalizedStringKey("1")), (2, LocalizedStringKey("2")), (4, LocalizedStringKey("4")), (6, LocalizedStringKey("6"))],
                                selection: $cullCount)
                    .help("Photos side by side")
                titleButton("link", on: cullSync, help: "Zoom them all together") { cullSync.toggle() }
                titleButton("scope", on: cullPeaking, help: "Focus peaking: what's sharp shows green, the sharpest spot ringed") { cullPeaking.toggle() }
                surroundMenu
                Button { cullZoomed.toggle() } label: {
                    Text(cullZoomed ? "100 %" : "Fit").font(Design.Studio.body).foregroundStyle(Design.Studio.text)
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(Design.Studio.raised, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Fit or zoomed in (Z); click a photo to choose where")
            } else if view != .grid, let focus {
                filterMenu()
                Spacer(minLength: 12)
                PhotoTitle(path: focus, rating: catalog.record(focus).rating)
                Spacer(minLength: 12)
                titleButton("arrow.uturn.backward", help: "Undo (⌘Z)") { catalog.undo(); dropGoneCopies() }
                titleButton("crop", on: editing.cropping, help: "Crop and straighten (\(Shortcuts.shared.shortcut(.photoCrop).label))") { editing.cropping.toggle() }
                beforeAfterMenu
                proofControls
                surroundMenu
                titleButton("exclamationmark.triangle", on: editing.showClipping,
                            help: "Show clipping (\(Shortcuts.shared.shortcut(.photoClipping).label))") { editing.showClipping.toggle() }
                Button { editing.zoomed.toggle() } label: {
                    Text(editing.zoomed ? "100 %" : "Fit").font(Design.Studio.body).foregroundStyle(Design.Studio.text).frame(minWidth: 28, minHeight: 28)
                }
                .buttonStyle(.plain)
                .help("Fit or 100 % (Z)")
            } else {
                filterMenu()
                sortMenu
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Design.Studio.textQuiet)
                    TextField("Find", text: $editing.search).textFieldStyle(.plain).font(Design.Studio.body).frame(maxWidth: 150)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Design.Studio.panel, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
                .help("Find photos by what’s in them, the text in them or their name")
                Text("^[\(photos.count) photo](inflect: true)").font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet)
                moreMenu
                Button("Import…", systemImage: "square.and.arrow.down") { importPhotos(into: currentAlbum) }
                    .buttonStyle(StudioFlatButtonStyle(prominent: true))
            }
        }
        .controlSize(.small)
        .padding(.trailing, 14)
        .frame(height: 44)
    }

    private func keepFocusInFilter() {
        let shown = photos
        // Photos a filter or Find hides leave the selection, so an edit or a key never reaches one that can't be seen.
        let visible = Set(shown)
        if !selection.isSubset(of: visible) { selection.formIntersection(visible) }
        guard view != .grid, let focus, !visible.contains(focus) else { return }
        self.focus = shown.first
        selection = shown.first.map { [$0] } ?? []
    }

    /// Photos or folders dropped on the page: imported (Browse, Edit and Cull alike).
    private func dropPhotos(_ providers: [NSItemProvider]) -> Bool {
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers { if let url = await provider.load(URL.self) { urls.append(url) } }
            await importPhotos(urls)
        }
        return true
    }

    /// The albums' width as drawn in Browse.
    private var albumsWidth: Double {
        // Browse: as drawn. Cull and Edit: the albums' own width, so Filter doesn't drift while the window is resized.
        view == .grid ? Self.fitted(left: sidebarHidden ? 0 : sidebarWidth, right: 0, total: pageWidth - 16).left
                      : min(max(sidebarWidth, 200), 300)
    }

    /// The moments to cull: every photo shown, in moments, the ranking's top photo of each marked.
    private var cullMoments: [CullMoment] { cullCache.moments(filtered, checks: checks.checks, style: styles.chosenStyle) }

    /// "212 / 840", a thin bar, how many kept and rejected.
    private var cullProgress: some View {
        let all = filtered
        let (kept, rejected) = progressMemo(ProgressKey(photos: all, marks: catalog.marks)) {
            let flags = all.map { catalog.record($0).flag }
            return (flags.filter { $0 == .pick }.count, flags.filter { $0 == .reject }.count)
        }
        let decided = kept + rejected
        return HStack(spacing: 14) {
            (Text(verbatim: "\(decided) ").foregroundStyle(Design.Studio.text) + Text(verbatim: "/ \(all.count)").foregroundStyle(Design.Studio.textQuiet))
                .font(Design.Studio.body.monospacedDigit())
            Capsule().fill(Design.Studio.line).frame(width: 160, height: 3)
                .overlay(alignment: .leading) {
                    Capsule().fill(Design.Brand.gradient).frame(width: 160 * (all.isEmpty ? 0 : Double(decided) / Double(all.count)), height: 3)
                }
            Label { Text(verbatim: "\(kept)") } icon: { Image(systemName: "checkmark").font(.system(size: 10)) }
                .foregroundStyle(Design.Studio.text)
            Label { Text(verbatim: "\(rejected)") } icon: { Image(systemName: "xmark").font(.system(size: 10)) }
                .foregroundStyle(Design.Studio.textQuiet)
        }
        .font(Design.Studio.body.monospacedDigit())
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(Design.Studio.panel, in: .capsule)
    }

    /// To the next (or previous) moment's top photo.
    private func moveMoment(_ step: Int) {
        let list = cullMoments
        guard !list.isEmpty else { return }
        let index = list.firstIndex { $0.members.contains(focus ?? "") } ?? 0
        let next = list[min(max(index + step, 0), list.count - 1)].top
        focus = next
        selection = [next]
    }

    /// To the photo before or after, through every photo (moments' hidden photos too).
    private func stepInCull(_ step: Int) {
        let list = filtered
        guard !list.isEmpty else { return }
        let index = focus.flatMap { list.firstIndex(of: $0) } ?? -1
        let next = list[min(max(index + step, 0), list.count - 1)]
        focus = next
        selection = [next]
    }

    /// T: keep the photo in focus, reject the rest of its moment, on to the next moment.
    private func topPick() {
        let list = cullMoments
        guard let focus, let index = list.firstIndex(where: { $0.members.contains(focus) }) else { return }
        // The next moment as the list is now: a flag filter may take this one out of it.
        let next = list.indices.contains(index + 1) ? list[index + 1].top : nil
        let rest = list[index].members.filter { $0 != focus }
        // One step to undo.
        catalog.group {
            catalog.update([focus]) { $0.flag = .pick }
            if !rest.isEmpty { catalog.update(rest) { $0.flag = .reject } }
        }
        if let next { self.focus = next; selection = [next] } else { moveMoment(1) }
    }

    /// The background under the photo: black, the important greys, white.
    private var surroundPicker: some View {
        Picker("Background", selection: $surroundWhite) {
            ForEach(Design.Photo.surrounds, id: \.white) { Text($0.title).tag($0.white) }
        }
        .pickerStyle(.inline)
    }

    private var surroundMenu: some View {
        Menu { surroundPicker } label: {
            Image(systemName: "square.inset.filled")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Design.Studio.textQuiet)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Background under the photo")
        .accessibilityLabel(Text("Background under the photo"))
    }

    /// A small icon button in the title row; plum when it's on.
    private func titleButton(_ symbol: String, on: Bool = false, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(on ? Design.Brand.pink : Design.Studio.textQuiet)
                .frame(width: 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }

    /// "48 / 312" with arrows either side, over the photo.
    private var photoCounter: some View {
        let index = focus.flatMap { photos.firstIndex(of: $0) } ?? 0
        return HStack(spacing: 2) {
            titleButton("chevron.left", help: "Previous photo") { move(-1) }
            Text(verbatim: "\(index + 1) / \(photos.count)")
                .font(Design.Studio.hint.monospacedDigit())
                .foregroundStyle(Design.Studio.textQuiet)
                .padding(.horizontal, 6)
            titleButton("chevron.right", help: "Next photo") { move(1) }
        }
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(Design.rgb(0x0F0F11).opacity(0.78), in: .capsule)
    }

    private var filtering: Bool { flagFilter != nil || minRating > 0 || labelFilter != nil || checkFilter != nil }

    /// One menu for every filter: flag, rating, colour label.
    private func filterMenu(ground: Color = Design.Studio.panel) -> some View {
        Menu {
            Picker("Flag", selection: $flagFilter) {
                Text("All").tag(PhotoRecord.Flag?.none)
                Text("Picks").tag(PhotoRecord.Flag?.some(.pick))
                Text("Not Flagged").tag(PhotoRecord.Flag?.some(.none))
                Text("Rejected").tag(PhotoRecord.Flag?.some(.reject))
            }
            .pickerStyle(.inline)
            Picker("Rating", selection: $minRating) {
                Text("Any Rating").tag(0)
                ForEach(1...5, id: \.self) { stars in Text(String(repeating: "★", count: stars) + "+").tag(stars) }
            }
            .pickerStyle(.inline)
            Picker("Label", selection: $labelFilter) {
                Text("Any Label").tag(String?.none)
                ForEach(PhotoInspector.labels, id: \.self) { name in Text(PhotoInspector.labelTitle(name)).tag(String?.some(name)) }
            }
            .pickerStyle(.inline)
            Picker("Quick Look", selection: $checkFilter) {
                Text("Any Photo").tag(Bool?.none)
                Text("Looks Fine").tag(Bool?.some(true))
                Text("Possible Rejects").tag(Bool?.some(false))
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Moments", isOn: $momentsOn)
            if momentsOn, styles.styles.contains(where: { $0.trained != nil }) {
                Picker("Ranking", selection: $styles.chosen) {
                    Text("Built-in").tag(UUID?.none)
                    ForEach(styles.styles.filter { $0.trained != nil }) { style in Text(style.name).tag(UUID?.some(style.id)) }
                }
            }
            if filtering {
                Divider()
                Button("Show All") { flagFilter = nil; minRating = 0; labelFilter = nil; checkFilter = nil }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").font(.system(size: 11, weight: .medium))
                Text(verbatim: filterTitle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Design.Studio.textQuiet)
            }
            .font(Design.Studio.body)
            .foregroundStyle(filtering ? Design.Brand.pink : Design.Studio.text)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(ground, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Show only some photos")
    }

    /// The photos' order in Browse and the filmstrip (moments, and Cull, go by time).
    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $sort) {
                Text("Default").tag(PhotoSort.standard)
                Text("Date Taken").tag(PhotoSort.date)
                Text("Name").tag(PhotoSort.name)
                Text("Rating").tag(PhotoSort.rating)
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down").font(.system(size: 11, weight: .medium))
                Text("Sort")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Design.Studio.textQuiet)
            }
            .font(Design.Studio.body)
            .foregroundStyle(sort != .standard && !momentsOn ? Design.Brand.pink : Design.Studio.text)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Design.Studio.panel, in: .rect(cornerRadius: Design.Studio.controlRadius, style: .continuous))
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(momentsOn)
        .help(momentsOn ? "With Moments on, photos are in the order they were taken" : "The order of the photos")
    }

    private var filterTitle: String {
        var parts: [String] = []
        if let flagFilter { parts.append(flagFilter == .pick ? String(localized: "Picks") : flagFilter == .reject ? String(localized: "Rejected") : String(localized: "Not Flagged")) }
        if minRating > 0 { parts.append(String(repeating: "★", count: minRating) + "+") }
        if let labelFilter { parts.append(PhotoInspector.labelTitle(labelFilter)) }
        if let checkFilter { parts.append(checkFilter ? String(localized: "Looks Fine") : String(localized: "Possible Rejects")) }
        return parts.isEmpty ? String(localized: "Filter") : parts.joined(separator: " · ")
    }

    /// The rest, out of the way: culling and panels.
    private var moreMenu: some View {
        Menu {
            Toggle("Auto-Advance After Rating", isOn: $autoAdvance)
            Toggle("Show Clipping (\(Shortcuts.shared.shortcut(.photoClipping).label))", isOn: $editing.showClipping)
            Divider()
            Toggle("Show Albums (⇧Tab)", isOn: Binding(get: { !sidebarHidden }, set: { sidebarHidden = !$0 }))
            Toggle("Show Inspector (Tab)", isOn: Binding(get: { !inspectorHidden }, set: { inspectorHidden = !$0 }))
            Divider()
            Button("Tethered Shooting…") { tethering = true }
            Divider()
            Button("Keyboard Shortcuts (?)") { editing.showingKeys = true }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel(Text("More"))
    }

    // MARK: - Photos

    private var empty: some View {
        VStack(spacing: Design.Spacing.section) {
            DropZone(symbol: "photo.on.rectangle.angled", text: Text("Drop photos or a folder of photos"), targeted: dropTargeted)
            Button("Import Photos…", systemImage: "square.and.arrow.down") { importPhotos(into: currentAlbum) }
                .buttonStyle(BrandButtonStyle())
        }
        .padding(Design.Spacing.window)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        let listing = listing
        return ScrollViewReader { scroller in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: gridSize, maximum: gridSize * 1.4), spacing: 10)], spacing: 10) {
                    ForEach(photos, id: \.self) { path in
                        PhotoCell(path: path, record: catalog.record(path), selected: selection.contains(path) || (selection.isEmpty && focus == path),
                                  check: checks.check(path), stack: listing.stacked[path] ?? 0, opened: listing.opened[path] != nil,
                                  toggleStack: { toggleMoment(of: path) })
                            .id(path)
                            .onTapGesture(count: 2) { focus = path; selection = [path]; view = .edit }
                            .onTapGesture { click(path) }
                            .contextMenu { menu(for: path) }
                            .onDrag { NSItemProvider(object: URL(fileURLWithPath: PhotoCatalog.file(of: path)) as NSURL) }
                    }
                }
                .padding(14)
            }
            .onGeometryChange(for: Double.self) { $0.size.width } action: { gridWidth = $0 }
            .onChange(of: focus) { _, path in
                guard let path else { return }
                if reduceMotion { scroller.scrollTo(path, anchor: .center) } else { withAnimation { scroller.scrollTo(path, anchor: .center) } }
            }
            .simultaneousGesture(MagnifyGesture()
                .onChanged { value in
                    if pinchSize == nil { pinchSize = gridSize }
                    gridSize = min(max((pinchSize ?? gridSize) * value.magnification, 90), 420)
                }
                .onEnded { _ in pinchSize = nil })
        }
    }

    @State private var pinchSize: Double?
    @State private var gridWidth = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var filmstrip: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(photos, id: \.self) { path in
                        PhotoCell(path: path, record: catalog.record(path), selected: selection.contains(path) || focus == path, compact: true)
                            .frame(height: 56)
                            .opacity(selection.contains(path) || focus == path ? 1 : 0.85)
                            .id(path)
                            .onTapGesture { click(path) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .frame(height: 76)
            .onChange(of: focus) { _, path in
                guard let path else { return }
                if reduceMotion { scroller.scrollTo(path, anchor: .center) } else { withAnimation { scroller.scrollTo(path, anchor: .center) } }
            }
        }
    }

    private func click(_ path: String) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            if selection.contains(path) {
                selection.remove(path)
                // The photo shown leaves the selection: another one in it takes over.
                if path == focus, let other = photos.first(where: selection.contains) { focus = other; return }
            } else {
                selection.insert(path)
            }
        } else if flags.contains(.shift), let focus, let from = photos.firstIndex(of: focus), let to = photos.firstIndex(of: path) {
            selection = Set(photos[min(from, to)...max(from, to)])
        } else {
            selection = [path]
        }
        focus = path
        focused = true
    }

    @ViewBuilder private func menu(for path: String) -> some View {
        let targets = selection.contains(path) ? Array(selection) : [path]
        Menu("Add to Album") {
            ForEach(catalog.albums) { album in Button(album.name) { catalog.add(targets, to: album.id) } }
            Divider()
            Button("New Album…") {
                let album = catalog.newAlbum(named: String(localized: "Album \(catalog.albums.count + 1)"), with: targets)
                source = .album(album.id)
            }
        }
        if case .album(let id) = source {
            Button("Remove from Album") { catalog.remove(targets, from: id) }
        }
        if targets.count >= 2 {
            Menu("Merge") {
                // (In the order shown: a panorama's frames left to right, a bracket as shot.)
                let ordered = photos.filter(Set(targets).contains)
                ForEach(PhotoMerger.Kind.merges) { kind in Button(kind.title) { PhotoMerger.shared.merge(kind, keys: ordered) } }
            }
            .disabled(PhotoMerger.shared.working != nil)
        }
        if PhotoUpscale.isSupported {
            Button("Super Resolution") { PhotoMerger.shared.enlarge(photos.filter(Set(targets).contains)) }
                .disabled(PhotoMerger.shared.working != nil)
                .help("Twice the width and height, by Apple's on-device model: a new DNG beside the photo")
        }
        Divider()
        Button("Make Virtual Copy") { makeCopy(of: path) }
        if PhotoCatalog.isCopy(path) {
            Button("Remove Virtual Copy") { removeCopies(targets.filter(PhotoCatalog.isCopy)) }
        }
        Divider()
        Button("Share with Client…") { shareWithClient(photos.filter(Set(targets).contains)) }
            .disabled(sharing != nil)
            .help("Their exports in a Deliver gallery; the client’s picks come back as flags")
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(targets.map { URL(fileURLWithPath: PhotoCatalog.file(of: $0)) }) }
    }

    /// The photos' exports into a Deliver gallery, then Deliver on it: a new gallery opens the link's builder.
    private func shareWithClient(_ keys: [String]) {
        guard !keys.isEmpty, sharing == nil else { return }
        var title = Date.now.formatted(date: .abbreviated, time: .omitted)
        if case .album(let id) = source, let album = catalog.albums.first(where: { $0.id == id }) { title = album.name }
        sharing = (0, keys.count)
        shareProblem = nil
        Task {
            defer { sharing = nil }
            do {
                let gallery = try await PhotoClientShare.share(keys, title: title, progress: { done in sharing = (done, keys.count) })
                shareProblem = gallery.problem
                let nav = StudioNavigator.shared
                nav.deliver = .project(gallery.project, folder: gallery.folder)
                nav.page = .deliver
                let scope = Deliver.Scope.folder(gallery.folder, project: gallery.project)
                if !DeliverStore.shared.links.contains(where: { $0.isLive && $0.scope == scope }) { ShareBuilder.shared.new(scope) }
            } catch {
                shareProblem = error.localizedDescription
            }
        }
    }

    /// One calm line over the photos: sharing's progress or problem, or a folder sidecars can't be written in.
    @ViewBuilder private var notice: some View {
        if let sharing {
            HStack(spacing: 8) {
                ProgressView(value: Double(sharing.done), total: Double(max(sharing.total, 1))).frame(width: 80)
                Text("Preparing \(sharing.done) of \(sharing.total) for the client")
            }
            .modifier(NoticeCapsule())
        } else if let shareProblem {
            noticeLine(shareProblem) { self.shareProblem = nil }
        } else if let problem = catalog.saveProblem {
            noticeLine(String(localized: "Photo edits can’t be saved now. Pluck keeps trying. \(problem)"))
        } else if let folder = catalog.sidecarProblem {
            noticeLine(String(localized: "Can’t write sidecars in “\(URL(fileURLWithPath: folder).lastPathComponent)”. Edits stay in Pluck and go in once it can.")) {
                catalog.sidecarProblem = nil
            }
        }
    }

    private func noticeLine(_ text: String, close: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(text).lineLimit(2)
            if let close {
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Close")
                    .accessibilityLabel(Text("Close"))
            }
        }
        .modifier(NoticeCapsule())
    }

    /// A copy of the photo with its edit, shown next (to try another look on the same file).
    private func makeCopy(of path: String) {
        let copy = catalog.makeCopy(of: path)
        selection = [copy]
        focus = copy
    }

    /// After undo: a copy that's gone isn't shown or chosen any more (an edit would bring it back).
    private func dropGoneCopies() {
        if let focus, PhotoCatalog.isCopy(focus), catalog.records[focus] == nil { self.focus = PhotoCatalog.file(of: focus) }
        selection = selection.filter { !PhotoCatalog.isCopy($0) || catalog.records[$0] != nil }
    }

    private func removeCopies(_ keys: [String]) {
        catalog.removeCopies(keys)
        if let focus, keys.contains(focus) { self.focus = PhotoCatalog.file(of: focus) }
        selection.subtract(keys)
    }

    // MARK: - Importing

    /// Photos chosen (files or folders) go into a new album, or into the given one.
    /// Tests: the folder the import sheet starts from.
    static var importTest: [URL] {
        guard ScreenshotMode.scene == "photo", let folder = UserDefaults.standard.string(forKey: "PluckScreenshotImport") else { return [] }
        return folder.split(separator: "|").map { URL(fileURLWithPath: String($0)) }  // (several: "a|b")
    }

    /// The import sheet (a card or a folder; copied or used where they are).
    /// The album shown, so Import fills it instead of making another.
    private var currentAlbum: UUID? { if case .album(let id) = source { id } else { nil } }

    private func importPhotos(into album: UUID? = nil) {
        importAlbum = album
        importing = true
    }

    /// What the import sheet brought in: into the album asked for, else a new one.
    private func imported(_ paths: [String], named name: String) {
        if let album = importAlbum {
            catalog.add(paths, to: album)
        } else {
            let created = catalog.newAlbum(named: name, with: paths)
            source = .album(created.id)
            // (What the sheet still brings in after this, on a second try, goes there too.)
            importAlbum = created.id
        }
        checks.enqueue(paths)
        PhotoTagger.shared.enqueue(paths, first: true)
        focus = photos.first(where: Set(paths).contains) ?? photos.first
        selection = []
    }

    private func importPhotos(_ urls: [URL], into album: UUID? = nil) async {
        let found = await PhotoCatalog.found(in: urls)
        guard !found.isEmpty else { NSSound.beep(); return }
        if let album {
            catalog.add(found, to: album)
        } else if case .album(let current) = source {
            catalog.add(found, to: current)
        } else {
            let name = urls.count == 1 ? urls[0].deletingPathExtension().lastPathComponent : String(localized: "Imported \(Date.now.formatted(date: .abbreviated, time: .omitted))")
            let created = catalog.newAlbum(named: name, with: found)
            source = .album(created.id)
        }
        focus = photos.first(where: Set(found).contains) ?? photos.first
        selection = []
    }

    // MARK: - Keys (culling)

    private enum CopySheet: Identifiable { case copy, paste; var id: Int { self == .copy ? 0 : 1 } }
    @State private var copySheet: CopySheet?

    private var pasteTargets: [String] { targets.sorted() }

    private var targets: [String] { Self.targets(selection: selection, focus: focus, photos: photos, large: loupe) }

    /// The photos a key or a paste changes: only ones that can be seen (a rating, a flag, Find or another album may have just
    /// taken one out of the list), the chosen ones or else the one in focus, which shows whatever the list when it's `large`.
    static func targets(selection: Set<String>, focus: String?, photos: [String], large: Bool) -> [String] {
        let chosen = selection.isEmpty ? [] : photos.filter(selection.contains)
        if !chosen.isEmpty { return chosen }
        return focus.map { large || photos.contains($0) ? [$0] : [] } ?? []
    }

    /// Copy and paste of settings (keys and the Edit menu).
    private func perform(_ action: PhotoPasteboard.Action) {
        switch action {
        case .copy: if let focus { PhotoPasteboard.copy(focus) } else { NSSound.beep() }
        case .copyChoosing: if focus != nil { copySheet = .copy } else { NSSound.beep() }
        case .paste:
            if PhotoPasteboard.copied != nil { PhotoPasteboard.paste(PasteGroup.chosen, to: pasteTargets) } else { NSSound.beep() }
        case .pasteChoosing: if PhotoPasteboard.copied != nil { copySheet = .paste } else { NSSound.beep() }
        case .pastePrevious:
            if PhotoPasteboard.lastViewed != nil { PhotoPasteboard.pastePrevious(to: pasteTargets) } else { NSSound.beep() }
        case .level, .levelWithWhiteBalance:
            let targets = pasteTargets, reference = focus
            guard targets.count >= 2 else { NSSound.beep(); return }
            Task { await PhotoLevel.level(targets, reference: reference.flatMap { targets.contains($0) ? $0 : nil }, whiteBalance: action == .levelWithWhiteBalance) }
        }
    }

    /// Keys that act again while held (the rest act once).
    static func repeats(_ key: KeyEquivalent) -> Bool { [.leftArrow, .rightArrow, .upArrow, .downArrow].contains(key) }

    private func key(_ press: KeyPress) -> KeyPress.Result {
        if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }
        let targets = targets
        switch press.key {
        case .tab:
            // Tab: the inspector; Shift-Tab: both panels (as in Lightroom).
            if press.modifiers.contains(.shift) {
                let show = sidebarHidden || inspectorHidden
                sidebarHidden = !show
                inspectorHidden = !show
            } else {
                inspectorHidden.toggle()
            }
        case .leftArrow where view == .cull: stepInCull(-1)
        case .rightArrow where view == .cull: stepInCull(1)
        case .downArrow where view == .cull: moveMoment(1)
        case .upArrow where view == .cull: moveMoment(-1)
        case .leftArrow where !editing.cropping: move(-1, extending: press.modifiers.contains(.shift))
        case .rightArrow where !editing.cropping: move(1, extending: press.modifiers.contains(.shift))
        case .upArrow where !loupe: move(-columns, extending: press.modifiers.contains(.shift))
        case .downArrow where !loupe: move(columns, extending: press.modifiers.contains(.shift))
        case .space, .return: if editing.cropping { editing.cropping = false } else if focus != nil { view = view == .grid ? .edit : .grid }
        case .escape:
            if editing.cropping { editing.cropping = false } else if editing.zoomed { editing.zoomed = false } else { view = .grid }
        default:
            let character = press.characters.lowercased()
            if let stars = Int(character), (0...5).contains(stars), press.modifiers.isEmpty {
                mark(targets) { $0.rating = stars }
                return .handled
            }
            // 6–9: colour labels, as in Lightroom (again takes it off).
            if let number = Int(character), (6...9).contains(number), press.modifiers.isEmpty {
                let label = ["red", "yellow", "green", "blue"][number - 6]
                let all = targets.allSatisfy { catalog.record($0).label == label }
                catalog.update(targets) { $0.label = all ? nil : label }
                return .handled
            }
            if character == "?" { editing.showingKeys = true; return .handled }
            if editing.healing, view == .edit, let focus, press.modifiers.isEmpty {
                if character == "[" || character == "]" { PhotoHeal.resize(focus, by: character == "[" ? 1 / 1.15 : 1.15); return .handled }
                if press.key == .delete || press.key == .deleteForward, let spot = editing.selectedSpot { PhotoHeal.remove(focus, spot); return .handled }
            }
            if press.key == "c" || press.key == "v" {
                let copy = press.key == "c"
                switch press.modifiers {
                case .command: perform(copy ? .copy : .paste); return .handled
                case [.command, .shift]: perform(copy ? .copyChoosing : .pasteChoosing); return .handled
                case [.command, .option] where !copy: perform(.pastePrevious); return .handled
                default: break
                }
            }
            if character == "z", press.modifiers == .command { catalog.undo(); dropGoneCopies(); return .handled }
            if character == "z", press.modifiers == [.command, .shift] { catalog.redo(); dropGoneCopies(); return .handled }
            if character == "a", press.modifiers.contains(.command) {
                selection = Set(photos)
                return .handled
            }
            if view == .cull, character == "t", press.modifiers.isEmpty { topPick(); return .handled }
            let zoomable = view == .edit || view == .compare
            if view == .grid, press.modifiers.contains(.command), ["=", "+"].contains(character) { gridSize = min(gridSize * 1.25, 420); return .handled }
            if view == .grid, press.modifiers.contains(.command), character == "-" { gridSize = max(gridSize / 1.25, 90); return .handled }
            if zoomable, press.modifiers.contains(.command), ["=", "+"].contains(character) { editing.zoomIn(); return .handled }
            if zoomable, press.modifiers.contains(.command), character == "-" { editing.zoomOut(); return .handled }
            if zoomable, press.modifiers.contains(.command), character == "0" { editing.zoom = nil; return .handled }
            switch Shortcuts.shared.action(for: press, in: .photo) {
            case .photoGrid: view = .grid
            case .photoCull: if focus == nil { focus = photos.first }; view = .cull
            case .photoEdit: if focus == nil { focus = photos.first }; view = .edit
            case .photoCompare: if focus == nil { focus = photos.first }; view = view == .compare ? .edit : .compare
            case .photoClipping: editing.showClipping.toggle()
            case .photoMaskOverlay: if editing.selectedMask != nil { editing.maskOverlay.toggle() } else { return .ignored }
            case .photoCrop: editing.cropping.toggle()
            case .photoZoom:
                if zoomable { editing.zoom = editing.zoom == nil ? 1 : nil } else if view == .cull { cullZoomed.toggle() } else { return .ignored }
            case .photoTurnCrop:
                guard let focus else { return .ignored }
                catalog.update([focus]) { record in
                    let upright = record.adjust.cropPortrait ?? PhotoRender.isPortrait(focus)
                    record.adjust.cropPortrait = !upright
                    record.adjust.cropRect = nil
                }
            case .photoPick: mark(targets) { $0.flag = .pick }
            case .photoReject: mark(targets) { $0.flag = .reject }
            case .photoUnflag: catalog.update(targets) { $0.flag = .none }
            case .photoMoment:
                guard momentsOn, let focus, listing.moment[focus] != nil else { return .ignored }
                toggleMoment(of: focus)
            case .photoVirtualCopy:
                guard let focus else { return .ignored }
                makeCopy(of: focus)
            case .photoBeforeAfter:
                guard view == .edit, focus != nil, !editing.cropping else { return .ignored }
                editing.cycleBeforeAfter()
            // Speed Edit works by holding the key and scrolling (PhotoSpeedEdit); a tap does nothing.
            case .some(let speed) where SpeedEdit.targets[speed] != nil: break
            default: return .ignored
            }
        }
        return .handled
    }

    /// The grid's columns as drawn (as LazyVGrid's adaptive columns fit them), for ↑ and ↓.
    private var columns: Int { gridWidth > 0 ? max(1, Int((gridWidth - 28 + 10) / (gridSize + 10))) : 4 }

    /// Next to the half-circle (hold: as shot): before and after, and what "before" is.
    /// HDR: only on a screen that can show it (macOS 15 and later). Each photo remembers it.
    @ViewBuilder private var hdrToggle: some View {
        if PhotoEditing.canShowHDR(NSApp.keyWindow?.screen ?? NSScreen.main), let focus {
            let on = catalog.record(focus).hdr == true
            Toggle(isOn: Binding(get: { on }, set: { value in
                catalog.update(editing.targets(selection.isEmpty ? [focus] : Array(selection), shown: focus)) { $0.hdr = value ? true : nil }
            })) {
                Text("HDR").font(.caption.weight(.semibold))
            }
            .toggleStyle(.button)
            .help("Edit in HDR: highlights brighter than white, on this screen and in an HDR export")
        }
    }

    /// Soft proof: the switch, and the menu for what to proof to (a colour space or a printer or paper profile).
    private var proofControls: some View {
        HStack(spacing: 2) {
            Toggle(isOn: $editing.proof.on) { Image(systemName: "printer") }
                .toggleStyle(.button)
                .help("Soft proof: see the photo as it would look in another colour space or on paper")
                .accessibilityLabel(Text("Soft proof"))
            Menu {
                Picker("Proof to", selection: $editing.proof.target) {
                    Text("sRGB").tag(PhotoProof.Target.srgb)
                    Text("Display P3").tag(PhotoProof.Target.p3)
                    Text("Adobe RGB").tag(PhotoProof.Target.adobe)
                    Text("ProPhoto RGB").tag(PhotoProof.Target.prophoto)
                }
                .pickerStyle(.inline)
                if !PhotoProof.installed.isEmpty {
                    Picker("Printer and paper profiles", selection: $editing.proof.target) {
                        ForEach(PhotoProof.installed) { Text($0.name).tag(PhotoProof.Target.profile($0.path)) }
                    }
                    .pickerStyle(.inline)
                }
                Divider()
                Picker("Intent", selection: $editing.proof.intent) {
                    Text("Perceptual").tag(PhotoProof.Intent.perceptual)
                    Text("Relative Colorimetric").tag(PhotoProof.Intent.relative)
                }
                .pickerStyle(.inline)
                Toggle("Simulate Paper and Ink", isOn: $editing.proof.paper)
                Divider()
                Toggle("Gamut Warning", isOn: $editing.proof.gamutWarning)
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("What to proof to")
            .accessibilityLabel(Text("Soft proof settings"))
        }
        // The colour table for the chosen profile is made off the main thread; the loupe redraws when it's ready.
        .task(id: editing.proof) {
            let proof = editing.proof
            guard proof.on else { return }
            await Task.detached(priority: .userInitiated) { proof.makeTable() }.value
            if !Task.isCancelled { editing.proofBuilt += 1 }
        }
    }

    private var beforeAfterMenu: some View {
        let snapshots = focus.map { catalog.record($0).snapshots } ?? []
        let chosen = snapshots.first { $0.id == editing.beforeSnapshot }?.id
        return Menu {
            Picker("Before and After", selection: $editing.beforeAfter) {
                Text("Off").tag(BeforeAfter.off)
                Text("Split View").tag(BeforeAfter.split)
                Text("Side by Side").tag(BeforeAfter.sideBySide)
            }
            .pickerStyle(.inline)
            Divider()
            Picker("Before", selection: Binding(get: { chosen }, set: { id in
                editing.beforeSnapshot = id
                if editing.beforeAfter == .off, !editing.cropping { editing.beforeAfter = .split }
            })) {
                Text("Before: As Shot").tag(UUID?.none)
                ForEach(snapshots) { snapshot in Text("Before: \(snapshot.name)").tag(UUID?.some(snapshot.id)) }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Compare with the Next Photo (\(Shortcuts.shared.shortcut(.photoCompare).label))",
                   isOn: Binding(get: { view == .compare }, set: { view = $0 ? .compare : .edit }))
            if PhotoEditing.canShowHDR(NSApp.keyWindow?.screen ?? NSScreen.main), let focus {
                let on = catalog.record(focus).hdr == true
                Toggle("Edit in HDR", isOn: Binding(get: { on }, set: { value in
                    catalog.update(editing.targets(selection.isEmpty ? [focus] : Array(selection), shown: focus)) { $0.hdr = value ? true : nil }
                }))
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(editing.beforeAfter != .off || view == .compare ? Design.Brand.pink : Design.Studio.textQuiet)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Before and after (\(Shortcuts.shared.shortcut(.photoBeforeAfter).label))")
        .accessibilityLabel(Text("Before and after"))
    }

    /// The photo Compare puts next to the selected one: the other of two selected, else the next.
    private func compared(with focus: String) -> String? {
        if selection.count == 2, let other = selection.first(where: { $0 != focus }) { return other }
        guard let index = photos.firstIndex(of: focus) else { return nil }
        return photos.indices.contains(index + 1) ? photos[index + 1] : index > 0 ? photos[index - 1] : nil
    }

    /// The photos either side, to have ready.
    private func neighbours(of path: String) -> [String] {
        guard let index = photos.firstIndex(of: path) else { return [] }
        return [index + 1, index - 1, index + 2].compactMap { photos.indices.contains($0) ? photos[$0] : nil }
    }

    /// To the photo `step` away; with ⇧ the selection grows to take it in (the photos passed too).
    private func move(_ step: Int, extending: Bool = false) {
        guard !photos.isEmpty else { return }
        let index = focus.flatMap { photos.firstIndex(of: $0) } ?? -1
        let target = min(max(index + step, 0), photos.count - 1)
        let next = photos[target]
        if extending, index >= 0 {
            selection.formUnion(photos[min(index, target)...max(index, target)])
        } else {
            selection = [next]
        }
        focus = next
    }

    /// A rating or flag; then, with Auto Advance, on to the photo after it in the list as it was (a filter may have just
    /// taken this one out of the list: the next one still shown, not the first).
    private func mark(_ targets: [String], _ change: (inout PhotoRecord) -> Void) {
        let before = autoAdvance && targets.count == 1 ? photos : []
        catalog.update(targets, change)
        guard let focus, let index = before.firstIndex(of: focus) else { return }
        let shown = Set(photos)
        let next = before[(index + 1)...].first(where: shown.contains) ?? (shown.contains(focus) ? focus : before[..<index].last(where: shown.contains))
        if let next { self.focus = next; selection = [next] }
    }
}

// MARK: - A photo in the grid

private struct PhotoCell: View {
    /// What VoiceOver says about a photo: its rating, flag, label and whether it's edited.
    static func describe(_ record: PhotoRecord) -> String {
        var parts: [String] = []
        if record.rating > 0 { parts.append(String(localized: "^[\(record.rating) star](inflect: true)")) }
        if record.flag == .pick { parts.append(String(localized: "Pick")) }
        if record.flag == .reject { parts.append(String(localized: "Rejected")) }
        if let label = record.label { parts.append(PhotoInspector.labelTitle(label)) }
        if record.isEdited { parts.append(String(localized: "Edited")) }
        return parts.joined(separator: ", ")
    }

    let path: String
    let record: PhotoRecord
    let selected: Bool
    var compact = false
    var check: PhotoCheck?
    /// More photos in its moment, behind it; or the last photo of an open moment (to close it by).
    var stack = 0
    var opened = false
    var toggleStack: (() -> Void)?
    @State private var image: NSImage?
    @State private var hovering = false

    var body: some View {
        Color.black.opacity(0.35)
            .aspectRatio(compact ? image.map { $0.size.width / max($0.size.height, 1) } ?? 3 / 2 : 1, contentMode: .fit)
            .overlay {
                if let image {
                    if compact { Image(nsImage: image).resizable().scaledToFill() } else { Image(nsImage: image).resizable().scaledToFit() }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                // What the quick look found (only when something may be wrong), and bursts.
                if !compact {
                    HStack(spacing: 4) {
                        if let check, check.eyesClosed { Image(systemName: "eye.slash").help("Eyes may be closed") }
                        if let check, check.looksSoft { Image(systemName: "circle.dotted").help("May be out of focus") }
                        if stack > 0 {
                            Button { toggleStack?() } label: { Label("+\(stack)", systemImage: "square.stack") }
                                .buttonStyle(.plain)
                                .help("Moment: the strongest shown, ^[\(stack) more photo](inflect: true) behind it")
                        } else if opened {
                            Button { toggleStack?() } label: { Image(systemName: "chevron.up.square") }
                                .buttonStyle(.plain)
                                .help("Close this moment")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background((check?.possibleReject ?? false) || stack > 0 || opened ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(.clear), in: .capsule)
                    .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if !compact, record.rating > 0 {
                    Text(String(repeating: "★", count: record.rating))
                        .font(.caption2).foregroundStyle(.yellow)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: .capsule)
                        .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 4) {
                    if record.isEdited, !compact { Image(systemName: record.filmOn ? "film" : "slider.horizontal.3").font(.caption2) }
                    if record.isEdited, compact { Circle().fill(Design.Studio.text).frame(width: 5, height: 5).accessibilityHidden(true) }
                    if record.flag == .pick { Image(systemName: "flag.fill").foregroundStyle(.white) }
                    if record.flag == .reject { Image(systemName: "xmark").foregroundStyle(.red) }
                    if let label = record.label { Circle().fill(PhotoInspector.labelColor(label)).frame(width: 8, height: 8) }
                }
                .font(.caption)
                .padding(compact ? 0 : 5)
                .background(compact || (record.flag == .none && !record.isEdited && record.label == nil) ? AnyShapeStyle(.clear) : AnyShapeStyle(.black.opacity(0.55)),
                            in: .capsule)
                .padding(compact ? 4 : 6)
            }
            .overlay(alignment: .topLeading) {
                // A virtual copy: its number.
                if let number = PhotoCatalog.copyNumber(path) {
                    Text(verbatim: "\(number)")
                        .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.black.opacity(0.55), in: .capsule)
                        .padding(compact ? 3 : 6)
                        .help("Virtual copy: its own edit of the same file")
                }
            }
            .opacity(record.flag == .reject ? 0.45 : 1)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 5 : 8, style: .continuous))
            .overlay {
                // Filmstrip: a plum outline just outside the chosen photo, nothing else (layout reference).
                if compact {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Design.Brand.gradient, lineWidth: 2)
                        .padding(-3)
                        .opacity(selected ? 1 : 0)
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(selected ? AnyShapeStyle(Design.Brand.gradient) : AnyShapeStyle(Color.primary.opacity(hovering ? 0.3 : 0.08)),
                                      lineWidth: selected ? 3 : 1)
                }
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .help(PhotoCatalog.displayName(path))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: PhotoCatalog.displayName(path)))
            .accessibilityValue(Text(Self.describe(record)))
            .accessibilityAddTraits(selected ? [.isImage, .isSelected] : .isImage)
            .task(id: record) { await load() }
    }

    /// The developed preview when there is one; otherwise the photo as shot.
    private func load() async {
        let cached = PhotoRender.cachedPreview(path, record: record)
        if record.isEdited, let saved = NSImage(contentsOf: cached) { image = saved; PhotoRender.touchPreview(cached); return }
        // While a slider moves (often for many selected photos at once), wait for it to rest:
        // the large picture follows the slider, the small ones catch up after.
        if image != nil {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
        }
        let path = self.path
        // (Reset to as shot: the edited picture shown goes.)
        let thumbnail = image != nil && record.isEdited ? nil : await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: PhotoCatalog.file(of: path)) as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: true, kCGImageSourceThumbnailMaxPixelSize: 480,
                                            kCGImageSourceCreateThumbnailWithTransform: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        if let thumbnail { image = NSImage(cgImage: thumbnail, size: .zero) }
        // Edited without a saved preview yet (an instant film too; the helper's film previews are made on view).
        let film = record.film
        let instant = !record.filmOn ? true : await Task.detached(priority: .utility) { FilmRoute.resolved(film) == .instant }.value
        if record.isEdited, instant, let developed = await PhotoRender.thumbnail(path, record: record) {
            guard !Task.isCancelled else { return }
            image = NSImage(cgImage: developed, size: .zero)
            PhotoRender.savePreview(developed, to: cached)
        }
    }
}

// MARK: - One photo, large

/// The developed photo, drawn from the GPU as a setting changes (only the adjustments are redone:
/// the decode and the local-tone layers are kept). Zoomed in past the preview, the photo at full
/// size, of which only the part on screen is worked out. An instant film is part of that; the
/// helper's film render follows when the slider rests. Hold \ to see it as shot.
struct PhotoLoupe: View {
    let path: String
    let record: PhotoRecord
    /// The photos either side (and their settings), decoded ahead.
    var neighbours: [(String, PhotoRecord)] = []
    /// In Compare: zoomed and moved together with the other photo.
    var linked = false
    /// The one whose histogram shows (Compare shows two).
    var primary = true
    /// The developed preview (or the film's picture).
    @State private var picture: CIImage?
    @State private var liquify = PhotoLiquify.Live.shared
    /// The photo at full size, for the settings in `fullKey`.
    @State private var full: CIImage?
    @State private var fullKey: FullKey?
    @State private var fullLong = 0.0
    @State private var developing = false
    /// When the settings last changed (changes coming quickly: a slider is being dragged).
    @State private var lastChange = Date.distantPast
    /// When the full size was last asked for.
    @State private var lastFullAsk = Date.distantPast
    /// A slider was dragged since the full size was last made: the preview shows meanwhile, not the older full size.
    @State private var sliding = false
    /// The smaller picture shown while a slider is dragged (when it's the one showing).
    @State private var dragPicture: CIImage?
    /// This loupe's own requests for full-size pictures (Compare has two loupes), and its "before"'s.
    @State private var channel = UUID()
    @State private var beforeChannel = UUID()
    /// The film shown is the helper's (it takes a while): what the progress label says.
    @State private var filmHelper = false
    /// The tables for this photo's advanced film settings are being made: the last film picture stays meanwhile.
    @State private var preparingFilm = false
    /// Which photo `picture` is of.
    @State private var picturePath: String?
    @State private var advanced = FilmAdvanced.shared
    /// "Before" while the comparison is on (at full size once zoomed in past the preview).
    @State private var beforePicture: CIImage?
    @State private var problem: String?
    @State private var editing = PhotoEditing.shared
    @State private var catalog = PhotoCatalog.shared
    @State private var ownCenter = CGPoint(x: 0.5, y: 0.5)
    @State private var ownDrag: CGSize = .zero
    @State private var pinchStart: Double?
    @State private var frame = CGRect.zero
    @State private var scrollMonitor: Any?
    /// The window this photo is in: the scroll zoom only acts for it.
    @State private var host = HostWindow.Box()
    @AppStorage(Design.Photo.surroundKey) private var surroundWhite = 0.16
    @State private var viewSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            Color(white: surroundWhite)
            if let picture {
                GeometryReader { geo in
                    let sideBySide = comparing && editing.beforeAfter == .sideBySide
                    // Side by side, each photo has half the view (zoom and place are the same in both).
                    let area = sideBySide ? CGSize(width: geo.size.width / 2, height: geo.size.height) : geo.size
                    let own = pictureFrame(in: area)
                    let frame = sideBySide ? own.offsetBy(dx: area.width, dy: 0) : own
                    ZStack {
                        let border = sideBySide ? nil : shownBorder
                        PhotoCanvas(image: border.map { PhotoBorder.apply(shaped(liquified(shownImage ?? picture)), $0) } ?? shaped(liquified(shownImage ?? picture)),
                                    frame: border.map { PhotoBorder.outer(of: frame, picture: picture.extent.size, $0) } ?? frame,
                                    before: comparing ? beforePicture.map(shaped) : nil,
                                    mode: comparing ? editing.beforeAfter : .off, split: editing.split, surround: surroundWhite)
                        if let zoom = editing.zoom, !editing.cropping {
                            zoomGestures(zoom: zoom, area: area, frame: own)
                        } else {
                            fitGestures(frame: own, offset: sideBySide ? area.width : 0)
                        }
                        if healingSpots, !sideBySide {
                            if PhotoEditing.shared.liquifying { PhotoLiquifyHandles(path: path, frame: frame) }
                            else { PhotoHealHandles(path: path, record: record, frame: frame) }
                        } else if shapingMask, !editing.cropping, !original, !sideBySide {
                            PhotoMaskHandles(path: path, record: record, frame: frame)
                        } else if editing.mixerTargeting, primary, !editing.cropping, !original, !sideBySide {
                            MixerTarget(path: path, record: record, frame: frame)
                        } else if editing.pointPicking, primary, record.adjust.process >= 5, !record.filmOn, !editing.cropping, !original, !sideBySide {
                            PointPicker(path: path, record: record, frame: frame)
                        }
                        if showingDepth, editing.showDepth, !sideBySide { DepthOverlay(path: path, record: record, frame: frame) }
                        if showingDepth, editing.focusPicking, !healingSpots, !shapingMask, !sideBySide {
                            FocusPicker(path: path, record: record, frame: frame)
                        }
                        if pickingBase, !sideBySide { BasePicker(path: path, record: record, frame: frame) }
                        if comparing { beforeAfterMarks(frame: frame, area: geo.size) }
                        if editing.proof.on {
                            Text("Proof: \(editing.proof.title)").modifier(CornerLabel())
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                .padding(10)
                        }
                    }
                    .coordinateSpace(name: "loupe")
                    if editing.cropping, !original, record.adjust.perspective != nil || (record.adjust.lens?.distortion ?? 0) != 0 {
                        PerspectiveGrid().frame(width: frame.width, height: frame.height).position(x: frame.midX, y: frame.midY)
                    }
                    if editing.cropping, !original {
                        let size = picture.extent.size
                        let ratio = size.width / max(size.height, 1)
                        CropOverlay(frame: frame, pictureRatio: ratio,
                                    rect: record.adjust.cropRect ?? CropOverlay.centered(ratio: record.adjust.cropRatio(pictureRatio: ratio), pictureRatio: ratio),
                                    ratio: record.adjust.cropRatio(pictureRatio: ratio), angle: record.adjust.straighten,
                                    change: { rect in catalog.update([path]) { $0.adjust.cropRect = rect; $0.edited = .now } },
                                    rotate: { angle in catalog.update([path]) { $0.adjust.straighten = angle; $0.edited = .now } })
                    }
                }
            }
            VStack {
                HStack {
                    if original { Text("As Shot").font(.caption.weight(.semibold)).padding(6).background(.black.opacity(0.6), in: .capsule) }
                    Spacer()
                    if developing || preparingFilm {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(preparingFilm ? "Preparing the film…" : filmHelper ? "Developing the film…" : "Developing…")
                        }
                        .font(.caption)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: .capsule)
                    }
                }
                Spacer()
                if let problem { ProblemLabel(text: problem).padding(8).background(.ultraThinMaterial, in: .rect(cornerRadius: 8)) }
            }
            .padding(14)
        }
        .overlay(alignment: .bottom) { if editing.cropping, primary, !original { cropBar.padding(14) } }
        .overlay(alignment: .bottom) { if primary { SpeedEditHUD().padding(.bottom, 18) } }
        .onHover { if primary { SpeedEditor.shared.overLoupe = $0 } }
        .background(GeometryReader { geo in Color.clear.onAppear { viewSize = geo.size }.onChange(of: geo.size) { _, size in viewSize = size } })
        .task(id: TaskKey(path: path, record: shownRecord, original: original, overlay: overlay, peak: peak, revision: revision(shownRecord))) { await develop() }
        // The Scopes window reads the photo shown, however it got here (developed or from the saved preview).
        .onChange(of: picture.map(ObjectIdentifier.init), initial: true) {
            if primary { ScopeHub.shared.photoPicture(picture, name: (path as NSString).lastPathComponent) }
        }
        .task(id: BeforeKey(path: path, record: beforeRecord, on: comparing, full: wantedFull != nil, revision: revision(beforeRecord))) { await developBefore() }
        .task(id: wantedFull) {
            // The photo at full size once zoomed in past the preview (decoded once, then only the
            // adjustments are redone; with film, the film is worked out whole, so moving around is quick).
            guard let key = wantedFull else {
                // Zoomed out: let go of it (with film it's a few hundred megabytes), and of its kept scene.
                full = nil; fullKey = nil; sliding = false; developing = false
                SceneCache.shared.dropFull(path)
                FilmHalation.purge()
                return
            }
            if full == nil || fullKey?.path != key.path { developing = true }
            // On film, while a slider moves, wait for it to rest: the preview follows it meanwhile. (Without film the full
            // size is only worked out where it shows, as it's drawn: it follows the slider itself.)
            let quick = Date.now.timeIntervalSince(lastFullAsk) < 0.3
            lastFullAsk = .now
            if quick, key.record.filmOn {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
            }
            let path = key.path, record = key.record, marked = key.overlay, peak = key.peak, channel = self.channel
            let pressures = BaseCache.pressures.withLock { $0 }
            // Which film it is decides whether it waits for a film slot (only film worked out on the GPU does).
            let film = record.film
            let route = record.filmOn ? await Task.detached(priority: .userInitiated) { FilmRoute.resolved(film) }.value : .instant
            guard !Task.isCancelled else { return }
            // One at a time, this loupe's newest wins: a newer request (or this one going away) stops it between bands.
            let ticket = FullBuilds.shared.ticket(channel)
            let made = await withTaskCancellationHandler {
                await FullBuilds.shared.build(channel, ticket, film: record.filmOn && route == .instant) { cancelled in
                    var shown = record
                    if shown.filmOn {
                        switch route {
                        case .instant: break
                        // (Its advanced settings' tables are still being made: the last picture stays until they're there.)
                        case .tables: return nil
                        // (The helper's film isn't made at full size to look at: that would take long.)
                        case .helper: shown.filmOn = false
                        }
                    }
                    return PhotoRender.image(path, record: shown, maxSize: 0, overlay: marked, peak: peak, cancelled: cancelled)
                }
            } onCancel: {
                FullBuilds.shared.cancel(channel, ticket)
            }
            guard !Task.isCancelled, FullBuilds.shared.isCurrent(channel, ticket) else {
                // Given up: a newer request (which shows its own progress) or none any more.
                if wantedFull == nil || wantedFull == key { developing = false }
                return
            }
            // (Nothing made, say for want of memory: the last picture stays. One made while memory ran short isn't kept.)
            if let made, BaseCache.pressures.withLock({ $0 }) == pressures { full = made; fullKey = key }
            sliding = false
            developing = false
        }
        .onReceive(NotificationCenter.default.publisher(for: PhotoRender.memoryPressure)) { _ in
            // Short of memory: the enlarged preview shows until a setting changes (made again now, it would only add to it).
            full = nil; fullKey = nil; developing = false
        }
        .task(id: path) {
            let path = self.path
            fullLong = Double(await Task.detached { PhotoRender.fullLongEdge(path) }.value)
            // The photos either side, decoded ahead, once this one is showing.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let size = PhotoRender.previewSize, ahead = neighbours
            await Task.detached(priority: .utility) {
                for (next, record) in ahead { _ = PhotoRender.base(next, maxSize: size, record: record) }
            }.value
        }
        .onChange(of: path) { old, _ in
            if !linked { editing.zoom = nil }
            full = nil; fullKey = nil
            SceneCache.shared.dropFull(old)
            beforePicture = nil
            if primary { editing.selectedMask = nil; editing.beforeSnapshot = nil }
        }
        // (Cropping shows the whole picture with its frame: no comparison then.)
        .onChange(of: editing.cropping) { _, cropping in if cropping, primary { editing.beforeAfter = .off } }
        .onChange(of: editing.zoom) { _, zoom in if zoom == nil { center = CGPoint(x: 0.5, y: 0.5) } }
        // Scrolling over the photo zooms in and out (from fit up to 800 %); drag still moves it.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(StudioWindow.space)) } action: { frame = $0 }
        .background(HostWindow(box: host))
        .onAppear {
            guard primary, scrollMonitor == nil else { return }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                // Only over this photo. The page's coordinates start under the title bar, from the top;
                // the event's from the window's bottom.
                // Not for other windows (Settings, Scopes, popovers) or while a sheet is in front.
                guard let window = event.window, window === host.window, window.isKeyWindow, window.attachedSheet == nil else { return event }
                let point = CGPoint(x: event.locationInWindow.x - frame.minX, y: window.contentLayoutRect.maxY - event.locationInWindow.y - frame.minY)
                guard CGRect(origin: .zero, size: frame.size).contains(point), !editing.cropping, event.scrollingDeltaY != 0 else { return event }
                // The wheel's own direction (natural scrolling flips the delta): away from you zooms in.
                let delta = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
                let step = event.hasPreciseScrollingDeltas ? delta * 0.01 : delta * 0.12
                let fit = max(fitZoom(), 0.01)
                let next = min(max((editing.zoom ?? fit) * exp(step), fit), 8)
                // Keep the place under the pointer where it is (zoom towards the pointer, not the middle).
                if next > fit * 1.001, let picture {
                    let before = pictureFrame(in: viewSize)
                    let px = Double(point.x), py = Double(point.y)
                    let shareX: Double = (px - Double(before.minX)) / max(Double(before.width), 1)
                    let shareY: Double = (py - Double(before.minY)) / max(Double(before.height), 1)
                    let width: Double = Double(picture.extent.width) * scaleToFull * next / Double(displayScale)
                    let tall: Double = Double(picture.extent.height) * scaleToFull * next / Double(displayScale)
                    let midX: Double = px - shareX * width + width / 2
                    let midY: Double = py - shareY * tall + tall / 2
                    let cx: Double = 0.5 - (midX - Double(viewSize.width) / 2) / width
                    let cy: Double = 0.5 - (midY - Double(viewSize.height) / 2) / tall
                    center = clamped(CGPoint(x: cx, y: cy), width: width, height: tall, view: viewSize)
                }
                editing.zoom = next <= fit * 1.001 ? nil : next
                return nil
            }
        }
        .onDisappear {
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            scrollMonitor = nil
        }
    }

    /// The crop's controls, on the photo while cropping: the shape, upright or on its side,
    /// straighten, reset and done.
    private var cropBar: some View {
        let a = record.adjust
        let upright = a.cropPortrait ?? PhotoRender.isPortrait(path)
        return HStack(spacing: 10) {
            Picker("Aspect", selection: Binding(get: { a.crop }, set: { value in
                editing.editShown(path) { $0.adjust.crop = value; $0.adjust.cropRect = nil }
            })) {
                ForEach(PhotoAdjustments.Crop.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            Button {
                editing.editShown(path) { $0.adjust.cropPortrait = !upright; $0.adjust.cropRect = nil }
            } label: {
                Image(systemName: upright ? "rectangle.portrait" : "rectangle")
            }
            .disabled(a.crop.shortOverLong == nil || a.crop == .square)
            .help("Turn the crop upright or on its side (\(Shortcuts.shared.shortcut(.photoTurnCrop).label))")
            .accessibilityLabel(Text("Turn the crop"))
            AdjustSlider(title: "Straighten", value: a.straighten, range: -45...45, format: "%+.1f°") { new in
                editing.editShown(path) { $0.adjust.straighten = new }
            }
            .frame(width: 280)
            Button("Reset") {
                editing.editShown(path) {
                    $0.adjust.crop = .original; $0.adjust.cropRect = nil; $0.adjust.straighten = 0; $0.adjust.cropPortrait = nil
                    $0.adjust.perspective = nil; $0.adjust.fillEdges = nil
                }
            }
            Button("Done") { editing.cropping = false }
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.regularMaterial, in: .capsule)
    }

    /// Where the zoomed photo looks (shared with the other photo in Compare).
    private var center: CGPoint {
        get { linked ? editing.compareCenter : ownCenter }
        nonmutating set { if linked { editing.compareCenter = newValue } else { ownCenter = newValue } }
    }

    private var drag: CGSize {
        get { linked ? editing.compareDrag : ownDrag }
        nonmutating set { if linked { editing.compareDrag = newValue } else { ownDrag = newValue } }
    }

    private struct TaskKey: Hashable {
        let path: String
        let record: PhotoRecord
        let original: Bool
        let overlay: Int?
        var peak = 1.0
        /// Advanced film tables made (FilmAdvanced): a picture waiting for them is made again.
        var revision = 0
    }

    /// How bright the edit may go on this screen (1 unless the photo is edited in HDR).
    /// (Film makes its own SDR picture.)
    private var peak: Double {
        original || shownRecord.filmOn ? 1 : PhotoEditing.peak(hdr: shownRecord.hdr == true, headroom: editing.headroom)
    }

    private struct BeforeKey: Hashable {
        let path: String
        let record: PhotoRecord
        let on: Bool
        let full: Bool
        var revision = 0
    }

    private struct FullKey: Hashable {
        let path: String
        let record: PhotoRecord
        let overlay: Int?
        var peak = 1.0
        var revision = 0
    }

    private var original: Bool { editing.asShot }

    /// FilmAdvanced's count, for a photo whose film waits on it (tables still to be made, or the film data): its
    /// pictures are made again when that moves. 0 for any other, so tables made elsewhere don't redraw it.
    private func revision(_ shown: PhotoRecord) -> Int {
        guard shown.filmOn, FilmRoute.of(shown.film) != .instant else { return 0 }
        return advanced.revision
    }

    /// Before and after shows: on the photo being edited (not in Compare, not while cropping or
    /// when the photo is held as shot).
    private var comparing: Bool {
        primary && !linked && editing.beforeAfter != .off && !editing.cropping && !original
    }

    /// What "before" is: the photo as shot, or a snapshot's settings (both without film: that takes
    /// seconds), with the crop that shows now so the two line up.
    private var beforeRecord: PhotoRecord {
        var before = PhotoRecord()
        if let id = editing.beforeSnapshot, let snapshot = record.snapshots.first(where: { $0.id == id }) { before.adjust = snapshot.adjust }
        let now = shownRecord.adjust
        before.adjust.crop = now.crop
        before.adjust.cropRect = now.cropRect
        before.adjust.cropPortrait = now.cropPortrait
        before.adjust.straighten = now.straighten
        before.adjust.perspective = now.perspective
        // (The lens's distortion too: it moves the picture.)
        before.adjust.lens = now.lens.map { lens -> PhotoLens in var l = PhotoLens(); l.distortion = lens.distortion; return l }
        // Compared as bright as the edit, so HDR itself isn't what looks different.
        before.hdr = shownRecord.hdr
        return before
    }

    /// The picture as shown: with clipping marked when that's on.
    /// Liquify as it's drawn, over the picture until a picture with the stroke in it comes (PhotoLiquify.Live).
    private func liquified(_ image: CIImage) -> CIImage {
        // (The live picture read first, always: read only after the other checks, the view never learned it changes.)
        guard let live = liquify.picture, healingSpots, editing.liquifying, liquify.path == path else { return image }
        return PhotoLiquify.apply(live, to: image)
    }

    private func shaped(_ image: CIImage) -> CIImage {
        _ = editing.proofBuilt
        let seen = editing.proof.apply(image)
        return editing.showClipping ? PhotoEngine.clipping(seen, peak: peak) : seen
    }

    private func developBefore() async {
        guard comparing else { beforePicture = nil; return }
        let path = self.path, rec = beforeRecord, peak = self.peak
        guard wantedFull != nil else {
            let made = await Task.detached(priority: .userInitiated) { PhotoRender.image(path, record: rec, maxSize: PhotoRender.previewSize, peak: peak) }.value
            if !Task.isCancelled, let made { beforePicture = made }
            return
        }
        // At full size, through the same one-at-a-time builds, on its own channel.
        let channel = beforeChannel, ticket = FullBuilds.shared.ticket(channel)
        let made = await withTaskCancellationHandler {
            await FullBuilds.shared.build(channel, ticket, film: rec.filmOn) { cancelled in PhotoRender.image(path, record: rec, maxSize: 0, peak: peak, cancelled: cancelled) }
        } onCancel: {
            FullBuilds.shared.cancel(channel, ticket)
        }
        if !Task.isCancelled, let made { beforePicture = made }
    }

    /// The line to drag (the resize cursor over it), and "Before" and "After" in the corners.
    @ViewBuilder
    private func beforeAfterMarks(frame: CGRect, area: CGSize) -> some View {
        let sideBySide = editing.beforeAfter == .sideBySide
        let shown = PhotoComposite.visible(frame: frame, view: area)
        let x = sideBySide ? area.width / 2 : PhotoComposite.splitX(frame: frame, view: area, split: editing.split)
        let left = sideBySide ? 0 : shown.minX, right = sideBySide ? area.width : shown.maxX
        ZStack(alignment: .topLeading) {
            HStack {
                Text("Before").modifier(CornerLabel())
                Spacer(minLength: 0)
                Text("After").modifier(CornerLabel())
            }
            .padding(.leading, left + 10).padding(.trailing, max(area.width - right, 0) + 10).padding(.top, shown.minY + 10)
            Rectangle().fill(.white).frame(width: 1.5, height: shown.height).shadow(color: .black.opacity(0.5), radius: 1.5)
                .offset(x: x - 0.75, y: shown.minY)
                .allowsHitTesting(false)
            if !sideBySide {
                Circle().fill(.white).frame(width: 22, height: 22)
                    .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.black.opacity(0.7)))
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .offset(x: x - 11, y: shown.midY - 11)
                    .allowsHitTesting(false)
                Color.clear
                    .frame(width: 26, height: shown.height)
                    .contentShape(.rect)
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
                    .onDisappear { NSCursor.arrow.set() }
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("loupe")).onChanged { value in
                        editing.split = min(max((value.location.x - shown.minX) / max(shown.width, 1), 0.02), 0.98)
                    })
                    .offset(x: x - 13, y: shown.minY)
                    .help("Drag to move the line")
            }
        }
        .frame(width: area.width, height: area.height, alignment: .topLeading)
    }

    /// A mask of this photo is being shaped (version 2).
    private var shapingMask: Bool {
        primary && record.adjust.process >= 2 && record.adjust.masks.contains { $0.id == editing.selectedMask }
    }

    /// The Heal tab is open on this photo: its spots show, on the whole photo as decoded.
    private var healingSpots: Bool { primary && editing.healing && !editing.cropping && !original }

    /// Picking Lens Blur's focus or showing the depth: on the whole photo as decoded (where the depth map is).
    private var showingDepth: Bool { primary && (editing.focusPicking || editing.showDepth) && !editing.cropping && !original }

    /// Picking a negative's film base: on the whole photo as decoded (the rebate is usually cropped away).
    private var pickingBase: Bool {
        primary && editing.basePicking && record.adjust.negative != nil && !editing.cropping && !original && !healingSpots && !shapingMask
    }

    /// The mask shown in red while it's shaped.
    private var overlay: Int? {
        guard primary, record.adjust.process >= 2 else { return nil }
        // (Process 5: a colour point's area held to be seen, as −2 − its index; see PhotoEngine.colourTools.)
        if editing.pointOverlay, record.adjust.process >= 5, let point = editing.mixerPoint, point < (record.adjust.mixer.points?.count ?? 0) { return -2 - point }
        // The one the pointer is over in the list, else the one being shaped.
        if let hover = editing.hoverMask, let index = record.adjust.masks.firstIndex(where: { $0.id == hover }) { return index }
        guard shapingMask, editing.maskOverlay else { return nil }
        return record.adjust.masks.firstIndex { $0.id == editing.selectedMask }
    }

    /// While cropping or shaping a mask, the whole picture shows (the frame marks the crop;
    /// masks are placed on the whole photo).
    private var shownRecord: PhotoRecord {
        var shown = primary ? editing.previewRecord ?? record : record
        // (A look pointed at shows without its film when that takes a wait: the helper's, or tables still to be made. A view
        // property can't wait for the stock to load, so this is the route as known; a stock found unloadable counts from then on.)
        if primary, editing.previewRecord != nil, shown.filmOn, !FilmRoute.ready(shown.film) { shown.filmOn = false }
        if editing.cropping || shapingMask {
            shown.adjust.cropRect = nil
            shown.adjust.crop = .original
            shown.filmOn = false
        }
        // (Masks are placed on the photo before its straightening and perspective, so it shows without while one is shaped.)
        if shapingMask { shown.adjust.straighten = 0; shown.adjust.perspective = nil; shown.adjust.lens?.distortion = 0 }
        // (Spots are placed on the photo as decoded: no crop, no straightening.)
        if healingSpots || showingDepth || pickingBase {
            shown.adjust.cropRect = nil
            shown.adjust.crop = .original
            shown.adjust.straighten = 0
            shown.adjust.perspective = nil
            shown.adjust.lens?.distortion = 0
        }
        // An Adjust section's eye held: the photo without it.
        if primary, let peek = editing.peek { peek.reset(&shown.adjust) }
        // (The border is drawn around the picture, not developed into it: `shownBorder`.)
        shown.adjust.border = nil
        return shown
    }

    /// The border drawn around the photo: when it's fitted in the view and no tool works on the photo itself.
    private var shownBorder: PhotoBorder? {
        guard !original, !comparing, editing.zoom == nil, !editing.cropping, !shapingMask, !healingSpots, !showingDepth, !pickingBase,
              !(primary && editing.peek == .border) else { return nil }
        return (primary ? editing.previewRecord ?? record : record).adjust.border
    }

    /// The settings to show the full size for: zoomed in past the preview's own pixels. (Whether its film is the
    /// helper's, and so left off, is decided when it's made, from the stock as it loads.)
    private var wantedFull: FullKey? {
        guard let zoom = editing.zoom, !editing.cropping, zoom * scaleToFull > 1.05 else { return nil }
        let shown = original ? PhotoRecord() : shownRecord
        return FullKey(path: path, record: shown, overlay: original ? nil : overlay, peak: peak, revision: revision(shown))
    }

    /// The full size: made for what's showing now, or the last one made until the new one is there (a slider being
    /// dragged shows the preview, which follows it).
    private var shownImage: CIImage? {
        guard let wanted = wantedFull, let full, let made = fullKey, made.path == wanted.path else { return nil }
        return made == wanted || !sliding ? full : nil
    }

    /// Photo pixels per pixel of the preview.
    private var scaleToFull: Double {
        guard let picture else { return 1 }
        // (The smaller picture shown while a slider is dragged stands for the preview: the zoom mustn't change with it.)
        let long = Double(max(picture.extent.width, picture.extent.height))
        let shownLong = picture === dragPicture ? long / PhotoRender.dragScale : long
        return fullLong > 0 && shownLong > 0 ? max(fullLong / shownLong, 1) : 1
    }

    /// The zoom at which the photo just fits.
    private func fitZoom() -> Double {
        guard let picture else { return 1 }
        let area = comparing && editing.beforeAfter == .sideBySide ? CGSize(width: viewSize.width / 2, height: viewSize.height) : viewSize
        let fitted = Self.fitted(picture.extent.size, in: area, inset: 14)
        return Double(fitted.width) * displayScale / max(Double(picture.extent.width) * scaleToFull, 1)
    }

    /// Where the whole photo goes in the view (points, from the top left).
    private func pictureFrame(in area: CGSize) -> CGRect {
        guard let picture else { return .zero }
        let size = picture.extent.size
        if editing.cropping, primary {
            // Room under the photo for the crop's bar.
            let fitted = Self.fitted(size, in: CGSize(width: area.width, height: max(area.height - 52, 1)), inset: 14)
            return fitted
        }
        guard let zoom = editing.zoom else {
            // With a border, the bordered photo is what's fitted; the photo's own frame is inside it.
            guard let border = shownBorder else { return Self.fitted(size, in: area, inset: 14) }
            return PhotoBorder.inner(of: Self.fitted(PhotoBorder.outerSize(picture: size, border), in: area, inset: 14), picture: size, border)
        }
        let width = Double(size.width) * scaleToFull * zoom / displayScale, height = Double(size.height) * scaleToFull * zoom / displayScale
        let c = clamped(center, width: width, height: height, view: area)
        let x = area.width / 2 + (0.5 - c.x) * width + drag.width, y = area.height / 2 + (0.5 - c.y) * height + drag.height
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    /// Fitted: click to look at that place at 100%, pinch to zoom in.
    private func fitGestures(frame: CGRect, offset: Double = 0) -> some View {
        Color.clear
            .contentShape(.rect)
            .onTapGesture { location in
                guard !editing.cropping, frame.width > 0 else { return }
                // (Side by side, the right half is the same picture shifted over.)
                let x = location.x >= offset && offset > 0 ? location.x - offset : location.x
                center = CGPoint(x: min(max((x - frame.minX) / frame.width, 0), 1),
                                 y: min(max((location.y - frame.minY) / frame.height, 0), 1))
                editing.zoom = 1
            }
            .gesture(MagnifyGesture().onChanged { value in
                guard !editing.cropping, value.magnification > 1.05 else { return }
                editing.zoom = max(fitZoom(), 0.1) * value.magnification
            })
    }

    /// Zoomed: drag to look around, pinch (or ⌘ and scroll) to zoom, double-click to fit.
    private func zoomGestures(zoom: Double, area: CGSize, frame: CGRect) -> some View {
        Color.clear
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { value in drag = value.translation }
                .onEnded { value in
                    let c = clamped(center, width: frame.width, height: frame.height, view: area)
                    center = clamped(CGPoint(x: c.x - value.translation.width / frame.width, y: c.y - value.translation.height / frame.height),
                                     width: frame.width, height: frame.height, view: area)
                    drag = .zero
                })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { value in
                    if pinchStart == nil { pinchStart = zoom }
                    editing.zoom = min(max((pinchStart ?? zoom) * value.magnification, fitZoom() * 0.9), 8)
                }
                .onEnded { _ in
                    pinchStart = nil
                    if let z = editing.zoom, z <= fitZoom() { editing.zoom = nil }
                })
            .onTapGesture(count: 2) { editing.zoom = nil }
            .overlay(alignment: .bottomTrailing) { zoomBar.padding(14) }
    }

    /// Keeps the photo's edges at the view's edges (or the photo centred when it's smaller).
    private func clamped(_ point: CGPoint, width: Double, height: Double, view: CGSize) -> CGPoint {
        func axis(_ v: Double, _ size: Double, _ room: Double) -> Double {
            guard size > room else { return 0.5 }
            let half = room / 2 / size
            return min(max(v, half), 1 - half)
        }
        return CGPoint(x: axis(point.x, width, view.width), y: axis(point.y, height, view.height))
    }

    private var zoomBar: some View {
        HStack(spacing: 2) {
            Button("Fit") { editing.zoom = nil }
            ForEach(PhotoEditing.zoomSteps, id: \.self) { step in
                Button(String(format: "%.0f%%", step * 100)) { editing.zoom = step }
                    .fontWeight(abs((editing.zoom ?? 0) - step) < 0.001 ? .bold : .regular)
            }
            if let zoom = editing.zoom, !PhotoEditing.zoomSteps.contains(where: { abs($0 - zoom) < 0.001 }) {
                Text(String(format: "%.0f%%", zoom * 100)).monospacedDigit().foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        }
        .buttonStyle(.plain)
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.ultraThinMaterial, in: .capsule)
    }

    /// Where a picture of this size sits when fitted in the view.
    static func fitted(_ size: CGSize, in area: CGSize, inset: CGFloat) -> CGRect {
        let ratio = size.width / max(size.height, 1)
        let width = min(area.width - inset * 2, (area.height - inset * 2) * ratio), height = width / ratio
        return CGRect(x: (area.width - width) / 2, y: (area.height - height) / 2, width: width, height: height)
    }

    /// The adjustments (and an instant film) follow at once; the histogram and the grid's copy when the
    /// slider rests; the helper's film (a second or so) after that.
    private func develop() async {
        problem = nil
        LoupeTiming.start(path)
        defer { LoupeTiming.mark(path, "end") }
        let shown = original ? PhotoRecord() : shownRecord
        let path = self.path, size = PhotoRender.previewSize
        let cached = PhotoRender.cachedPreview(path, record: shown)
        // The film through the helper (settings the shipped tables can't do): a wait.
        // Another photo's picture showing: this one's saved preview at once (the screen-size one, PhotoPreviewBuilder, else the
        // grid's copy), the exact picture when it's made.
        PhotoPreviewBuilder.shared.lastAsked = .now
        let screen = PhotoPreviewBuilder.screenFile(cached)
        if picturePath != path, !original, let saved = CIImage(contentsOf: screen) ?? (FileManager.default.fileExists(atPath: cached.path) ? CIImage(contentsOf: cached) : nil) {
            picture = saved
            picturePath = path
            PhotoRender.touchPreview(FileManager.default.fileExists(atPath: screen.path) ? screen : cached)
            LoupeTiming.mark(path, "saved preview shown")
        }
        let film = shown.film
        let route = shown.filmOn ? await Task.detached(priority: .userInitiated) { FilmRoute.resolved(film) }.value : .instant
        guard !Task.isCancelled else { return }
        let helper = route != .instant
        LoupeTiming.mark(path, "route \(route) film \(shown.filmOn)")
        filmHelper = helper
        // Without the film data, the advanced settings can't be made (the Film panel offers it): the picture stays.
        let pack = FilmEngine.shared.state == .ready
        // Its advanced settings' tables are being made (a moment; then it's instant): the last film picture stays.
        if case .tables = route {
            developing = false
            if picturePath != path { await placeholder(shown, cached: cached) }
            // A slider moving: asked for once it rests a moment (only the tables it stops at are made).
            let now = Date.now
            let quick = now.timeIntervalSince(lastChange) < 0.3
            lastChange = now
            if quick {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            preparingFilm = pack && advanced.prepare(film)
            return
        }
        preparingFilm = false
        if helper, !pack {
            developing = false
            if picturePath != path { await placeholder(shown, cached: cached) }
            return
        }
        if helper, let known = FilmPictures.shared.picture(cached.path) {
            picture = known
            picturePath = path
            developing = false
            return
        }
        let marked = original ? nil : overlay, peak = self.peak
        // A slider dragged on film: a smaller picture follows it, the full one comes when it rests.
        let now = Date.now
        let dragging = shown.filmOn && !helper && now.timeIntervalSince(lastChange) < 0.3
        lastChange = now
        if dragging {
            sliding = true
            let moving = await Task.detached(priority: .userInitiated) { PhotoRender.image(path, record: shown, maxSize: size, overlay: marked, drag: true) }.value
            guard !Task.isCancelled else { return }
            if let moving { picture = moving; picturePath = path; dragPicture = moving; liquify.shown(path: path, strokes: shown.adjust.liquify?.count ?? 0) }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
        }
        // (While the helper's film is made, the adjustments alone show.)
        var plain = shown
        if helper { plain.filmOn = false }
        let quick = await Task.detached(priority: .userInitiated) { [plain] in PhotoRender.image(path, record: plain, maxSize: size, overlay: marked, peak: peak) }.value
        guard !Task.isCancelled else { return }
        if helper, FileManager.default.fileExists(atPath: cached.path), let saved = CIImage(contentsOf: cached) {
            // The film's look from last time while it's developed again at this size.
            picture = saved
            picturePath = path
        } else if let quick {
            picture = quick
            picturePath = path
            LoupeTiming.mark(path, "picture shown")
            liquify.shown(path: path, strokes: shown.adjust.liquify?.count ?? 0)
        } else if shown.filmOn, !helper {
            // The film's stock didn't load: damaged files go to the helper (asked again); else the last picture stays.
            developing = false
            if await Task.detached(priority: .userInitiated, operation: { FilmRoute.resolved(film) }).value != .instant, !Task.isCancelled { await develop() }
            return
        } else {
            // (Never another photo's picture under this one's name.)
            if picturePath != path { picture = nil; picturePath = nil }
            problem = String(localized: "The photo couldn’t be read.")
            return
        }
        if !helper {
            developing = false
            try? await Task.sleep(for: .milliseconds(150))
            // (Not while a mask shows in red.)
            guard !Task.isCancelled, var quick, marked == nil else { return }
            // The histogram and the grid's copy are the SDR picture (an HDR one would clip in them).
            if peak > 1, !shown.filmOn, let sdr = await Task.detached(priority: .utility, operation: { PhotoRender.image(path, record: shown, maxSize: size) }).value {
                guard !Task.isCancelled else { return }
                quick = sdr
            }
            let measured = quick
            if primary { editing.histogram = await Task.detached(priority: .utility) { PhotoEngine.histogram(measured) }.value }
            if primary {
                let counted = await Task.detached(priority: .utility) { PhotoScopes.data(measured) }.value
                if !Task.isCancelled { editing.scopes = counted }
            }
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled, !original else { return }
            let edited = shown.isEdited
            await Task.detached(priority: .utility) {
                // The screen-size one for the next time it's shown; the grid's copy when it's edited.
                if !FileManager.default.fileExists(atPath: screen.path), let full = PhotoRender.picture(measured, maxSize: size, space: PhotoRender.screenSpace) {
                    PhotoPreviewBuilder.save(full, to: screen)
                }
                if edited, let small = PhotoRender.picture(measured, maxSize: 1200, space: PhotoRender.screenSpace) { PhotoRender.savePreview(small, to: cached) }
            }.value
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        developing = true
        do {
            if let developed = try await PhotoRender.develop(path, record: shown, maxSize: size) {
                guard !Task.isCancelled else { return }
                let film = CIImage(cgImage: developed)
                picture = film
                picturePath = path
                LoupeTiming.mark(path, "film picture shown")
                liquify.shown(path: path, strokes: shown.adjust.liquify?.count ?? 0)
                FilmPictures.shared.keep(film, for: cached.path)
                if primary { editing.histogram = await Task.detached(priority: .utility) { PhotoEngine.histogram(film) }.value }
                if primary {
                    let counted = await Task.detached(priority: .utility) { PhotoScopes.data(film) }.value
                    if !Task.isCancelled { editing.scopes = counted }
                }
                PhotoRender.savePreview(developed, to: cached)
            }
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
        if !Task.isCancelled { developing = false }
    }

    /// Something of this photo to show while its film waits (another photo's picture was showing): its last film picture
    /// (the grid's copy) if there is one, else the photo without the film.
    private func placeholder(_ shown: PhotoRecord, cached: URL) async {
        if FileManager.default.fileExists(atPath: cached.path), let saved = CIImage(contentsOf: cached) {
            picture = saved
            picturePath = path
            return
        }
        var plain = shown
        plain.filmOn = false
        let path = self.path, size = PhotoRender.previewSize
        let made = await Task.detached(priority: .userInitiated) { PhotoRender.image(path, record: plain, maxSize: size) }.value
        guard !Task.isCancelled, let made else { return }
        picture = made
        picturePath = path
    }
}

/// The last few film pictures the helper made, to show again at once (it takes a second or so).
@MainActor
final class FilmPictures {
    static let shared = FilmPictures()
    private var pictures: [String: CIImage] = [:]
    private var order: [String] = []

    func picture(_ key: String) -> CIImage? { pictures[key] }

    func keep(_ picture: CIImage, for key: String) {
        if pictures[key] == nil { order.append(key) }
        pictures[key] = picture
        if order.count > 8 { pictures[order.removeFirst()] = nil }
    }
}

// MARK: - Culling

/// One photo at a time, as quick as it gets: the preview the camera made (in RAW files too),
/// with the photos either side made ready. Rate, pick and reject with the keys.
struct PhotoCullView: View {
    let path: String
    let record: PhotoRecord
    let neighbours: [String]
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Design.Photo.surround
            if let image { Image(nsImage: image).resizable().scaledToFit().padding(14) }
            VStack {
                Spacer()
                if let image, let faces = PhotoChecks.shared.check(path)?.faces, !faces.isEmpty {
                    FaceStrip(image: image, faces: faces)
                }
                HStack(spacing: 14) {
                    HStack(spacing: 3) {
                        ForEach(1...5, id: \.self) { star in
                            Image(systemName: star <= record.rating ? "star.fill" : "star")
                                .foregroundStyle(star <= record.rating ? Color.yellow : .white.opacity(0.4))
                        }
                    }
                    if record.flag != .none {
                        Image(systemName: record.flag == .pick ? "flag.fill" : "xmark.circle.fill")
                            .foregroundStyle(record.flag == .pick ? .white : .red)
                    }
                    Text(PhotoCatalog.displayName(path)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
                .font(.callout)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(.black.opacity(0.55), in: .capsule)
                .padding(.bottom, 18)
            }
        }
        .task(id: path) {
            if let ready = CullCache.shared.image(path) { image = ready } else {
                image = await CullCache.shared.load(path)
            }
            for next in neighbours { _ = await CullCache.shared.load(next) }
        }
    }
}

/// The faces in a photo, close up, to check eyes and focus at a glance.
private struct FaceStrip: View {
    let image: NSImage
    let faces: [CGRect]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(faces.prefix(8).enumerated()), id: \.offset) { _, face in
                if let crop = crop(face) {
                    Image(decorative: crop, scale: 1).resizable().scaledToFill()
                        .frame(width: 84, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small))
                        .overlay(RoundedRectangle(cornerRadius: Design.Radius.small).strokeBorder(.white.opacity(0.3)))
                }
            }
        }
        .padding(6)
        .background(.black.opacity(0.45), in: .rect(cornerRadius: Design.Radius.control))
        .padding(.bottom, 8)
        .accessibilityHidden(true)
    }

    /// A face with some room around it (Vision's box is from the bottom left).
    private func crop(_ box: CGRect) -> CGImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let side = max(box.width * w, box.height * h) * 1.5
        let centre = CGPoint(x: box.midX * w, y: (1 - box.midY) * h)
        let rect = CGRect(x: centre.x - side / 2, y: centre.y - side / 2, width: side, height: side).intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return cg.cropping(to: rect.integral)
    }
}

/// The cameras' own previews, kept for the last few photos.
@MainActor
final class CullCache {
    static let shared = CullCache()
    private var images: [String: NSImage] = [:]
    private var order: [String] = []

    func image(_ path: String) -> NSImage? { images[path] }

    func load(_ path: String) async -> NSImage? {
        if let known = images[path] { return known }
        let size = PhotoRender.previewSize
        let made = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: PhotoCatalog.file(of: path)) as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: true, kCGImageSourceThumbnailMaxPixelSize: size,
                                            kCGImageSourceCreateThumbnailWithTransform: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        guard let made else { return nil }
        let image = NSImage(cgImage: made, size: .zero)
        images[path] = image
        order.append(path)
        if order.count > 12 { images[order.removeFirst()] = nil }
        return image
    }

    // MARK: Full size, for 100 %

    private var fulls: [String: CGImage] = [:]
    private var fullOrder: [String] = []

    /// The photo at its full size (Apple's own rendering of a RAW: for judging focus, not the edit), for true 100 %;
    /// the last six kept.
    func full(_ path: String) async -> CGImage? {
        if let known = fulls[path] { return known }
        let made = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            let url = URL(fileURLWithPath: PhotoCatalog.file(of: path))
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let side = Self.pixelSize(source).map { max($0.width, $0.height) } ?? 8000
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Int(side),
                                            kCGImageSourceCreateThumbnailWithTransform: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        guard let made else { return nil }
        fulls[path] = made
        fullOrder.append(path)
        if fullOrder.count > 6 { fulls[fullOrder.removeFirst()] = nil }
        return made
    }

    /// A photo's size in pixels as it shows (turned by its orientation).
    nonisolated static func pixelSize(_ source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int, let h = props[kCGImagePropertyPixelHeight as String] as? Int else { return nil }
        let turned = [5, 6, 7, 8].contains(props[kCGImagePropertyOrientation as String] as? Int ?? 1)
        return turned ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    nonisolated(unsafe) private static var sizes: [String: CGSize] = [:]
    nonisolated private static let sizeLock = NSLock()

    nonisolated static func pixelSize(of path: String) -> CGSize? {
        if let known = sizeLock.withLock({ sizes[path] }) { return known }
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: PhotoCatalog.file(of: path)) as CFURL, nil), let size = pixelSize(source) else { return nil }
        sizeLock.withLock { sizes[path] = size }
        return size
    }
}

/// "Before" and "After", small, in a photo's corners.
/// A short line over the photos, on glass.
private struct NoticeCapsule: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Design.Studio.body)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.regularMaterial, in: .capsule)
            .frame(maxWidth: 560)
    }
}

private struct CornerLabel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.ultraThinMaterial, in: .capsule)
            .allowsHitTesting(false)
    }
}

/// The title row's middle: the photo's name, its stars, and camera, lens and exposure.
private struct PhotoTitle: View {
    let path: String
    let rating: Int
    @State private var summary = ""

    var body: some View {
        HStack(spacing: 14) {
            Text(verbatim: PhotoCatalog.displayName(path)).font(Design.Studio.body).foregroundStyle(Design.Studio.text).lineLimit(1)
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { star in
                    Image(systemName: star <= rating ? "star.fill" : "star")
                        .font(.system(size: 9))
                        .foregroundStyle(star <= rating ? Design.Studio.text : Design.Studio.textFaint)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(rating) stars"))
            Text(verbatim: summary).font(Design.Studio.body).foregroundStyle(Design.Studio.textQuiet).lineLimit(1)
        }
        .task(id: path) {
            let path = path
            let found = await Task.detached { PhotoDetails.summary(path) }.value
            guard !Task.isCancelled else { return }
            summary = found
        }
    }
}

/// Finds the window a view is in (kept weakly).
struct HostWindow: NSViewRepresentable {
    final class Box { weak var window: NSWindow? }
    let box: Box
    func makeNSView(context: Context) -> Reader { let view = Reader(); view.box = box; return view }
    func updateNSView(_ view: Reader, context: Context) { view.box = box; box.window = view.window }
    final class Reader: NSView {
        var box: Box?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); box?.window = window }
    }
}

/// Timing of the loupe's steps, for tests: with PLUCK_LOUPE_TIMING=<file>, each step's time since the photo was asked for.
enum LoupeTiming {
    nonisolated(unsafe) private static var starts: [String: Date] = [:]
    private static let file = ProcessInfo.processInfo.environment["PLUCK_LOUPE_TIMING"]

    static func start(_ path: String) { if file != nil { starts[path] = .now; mark(path, "start") } }

    static func mark(_ path: String, _ what: String) {
        guard let file, let start = starts[path] else { return }
        let line = "\(URL(fileURLWithPath: path).lastPathComponent) \(Int(Date().timeIntervalSince(start) * 1000)) ms \(what)\n"
        if let handle = FileHandle(forWritingAtPath: file) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
        else { try? line.write(toFile: file, atomically: false, encoding: .utf8) }
    }
}
