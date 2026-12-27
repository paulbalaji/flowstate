import SwiftUI
import Grain
import GrainZig
import UniformTypeIdentifiers

// A URL alone would drop a virtual copy into a collection as its master.
// Keep the catalogue identity local and retain file URL support for Finder.
struct CollectionItem: Codable, Transferable {
    let id: Photo.ID
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: Self.self, contentType: UTType(exportedAs: "com.paulbalaji.flowstate.item", conformingTo: .data))
            .visibility(.ownProcess)
        ProxyRepresentation(exporting: { (item: Self) in item.url }, importing: { (url: URL) in Self(id: PathKey(url.path), url: url) })
    }
}

enum Scope: Hashable {
    case all, picks, rejects, duplicates, unavailable, folder(String), album(String)

    var title: String {
        switch self {
        case .all: "All photos"
        case .picks: "Picks"
        case .rejects: "Rejected"
        case .duplicates: "Duplicates"
        case .unavailable: "Unavailable"
        case .folder(let path): FolderRow.label(path)
        case .album(let name): name
        }
    }
}

enum Ordering: String, CaseIterable {
    case added = "Import order", time = "Capture time", rating = "Highest rated"
}

enum Sheet: String, Identifiable {
    case ingest, export, album, credit, time, rename, statistics, findOriginals
    case copySettings, syncSettings, snapshot, removePhoto
    var id: String { rawValue }
}

@MainActor @Observable
final class Library {
    let catalogue: Catalogue
    let viewer: Imaging
    let worker: Imaging
    private let model = PhotoModel()
    private(set) var photos: [Photo]
    private(set) var visible = VisiblePhotos()
    var selected = Set<Photo.ID>()
    var current: Photo.ID? {
        didSet {
            if oldValue != current { pendingCrop = nil }
            if develop { recordDevelopPhoto() }
        }
    }
    private var lastDevelopID: Photo.ID?
    private var previousDevelopID: Photo.ID?
    var previousPhoto: Photo? {
        guard let previousDevelopID else { return nil }
        return model.find(previousDevelopID).map { photos[$0] }
    }

    private func recordDevelopPhoto() {
        guard let current, current != lastDevelopID else { return }
        previousDevelopID = lastDevelopID
        lastDevelopID = current
    }

    private(set) var workspace = sg_workspace_init()
    var develop: Bool { workspace.develop }
    var loupe: Bool { workspace.loupe }
    var cropTool: Bool { workspace.crop }
    var sampling: Bool { workspace.sampling }
    var clipping: Bool { workspace.clipping }
    var compare: Bool { workspace.compare }
    var autoSync: Bool {
        get { workspace.auto_sync }
        set { workspace.auto_sync = newValue }
    }
    var before: Bool {
        get { workspace.before }
        set { workspace.before = newValue }
    }
    var thumbnail: Double {
        get { workspace.thumbnail }
        set { workspace.thumbnail = newValue }
    }

    @discardableResult
    func send(_ action: WorkspaceShortcut) -> Bool {
        if cropTool {
            switch action {
            case .escape: cancelCrop(); return true
            case .crop, .acceptCrop: acceptCrop(); return true
            case .swapCropAspect: swapCropAspect(); return true
            case .rotate(let turns):
                cropEdits.turns = Int(sg_rotate(Int32(clamping: cropEdits.turns), Int32(turns)))
                return true
            default: break
            }
        }
        var next = workspace
        guard sg_workspace_send(&next, action.command) else { return false }
        if !next.crop { pendingCrop = nil }
        if next.develop && !develop { recordDevelopPhoto() }
        workspace = next
        return true
    }

    func endTools() {
        pendingCrop = nil
        sg_end_tools(&workspace)
    }

    // A tonal slider can be dragged while Crop is open. Keep its transient
    // preview separate and merge just the framing into the latest edits.
    private var pendingCrop: Edits?
    var cropEdits: Edits {
        get { pendingCrop ?? active?.edits ?? Edits() }
        set {
            guard cropTool, current != nil else { return }
            pendingCrop = newValue
            before = false
        }
    }

    var canSwapCropAspect: Bool {
        cropTool && cropEdits.framing == nil && cropEdits.crop.swapped != cropEdits.crop
    }

    func swapCropAspect() {
        if canSwapCropAspect { cropEdits.crop = cropEdits.crop.swapped }
    }

    func cancelCrop() {
        if cropTool { endTools() }
    }

    func acceptCrop() {
        guard cropTool, !presenting, WorkspaceKeys.finishEntry(), draft == nil else { return }
        if let pendingCrop, let photo = active {
            var updated = photo.edits
            updated.apply(pendingCrop, groups: [.crop])
            if updated != photo.edits { commit(photo, updated) }
            if error != nil { return }
        }
        endTools()
    }

    func cropPreview(_ photo: Photo, showFullFrame: Bool = false) -> Photo {
        var item = previewPhoto(photo)
        guard cropTool, photo.id == current else { return item }
        if let pendingCrop { item.edits.apply(pendingCrop, groups: [.crop]) }
        if showFullFrame, item.edits.framing == nil {
            item.edits.crop = .original
            item.edits.centerX = 0.5
            item.edits.centerY = 0.5
        }
        return item
    }

    var subsetAction: SettingsSubsets.Action?
    private(set) var copyGroups = EditGroup.standard
    private(set) var copied: (edits: Edits, groups: Set<EditGroup>)?
    private(set) var sheetSelection = [Photo]()
    private(set) var sheetSource: Photo?
    var sheetTargets: Set<Photo.ID> { Set(sheetSelection.map(\.id)) }
    func history(_ key: Photo.ID) -> [Edits]? {
        _ = photos
        return model.history(key)
    }
    var draft: Photo?

    func previewPhoto(_ item: Photo) -> Photo {
        if let draft, draft.id == item.id { return draft }
        return item
    }
    var originalSearch: OriginalSearch?
    var presenting: Bool { originalSearch != nil || sheet != nil || error != nil || exportSummary != nil }

    func cancelPresentation() {
        if error != nil {
            error = nil
            // UndoManager has finished moving each failed group to the other stack.
            while undo?.redoActionName == "Retry Undo" { undo?.redo() }
            while undo?.undoActionName == "Retry Redo" { undo?.undo() }
        } else if exportSummary != nil { exportSummary = nil }
        else if originalSearch != nil { originalSearch = nil }
        else if subsetAction != nil { subsetAction = nil }
        else { sheet = nil }
    }

    private(set) var editingSnapshot: Photo.Snapshot?
    var sheet: Sheet? {
        didSet {
            subsetAction = nil
            // A background search can change the visible selection while a dialogue is open.
            switch sheet {
            case .snapshot, .removePhoto:
                sheetSource = active
                sheetSelection = active.map { [$0] } ?? []
            case .album, .credit, .time, .export, .findOriginals, .copySettings, .syncSettings:
                sheetSelection = selection
                sheetSource = active
            default:
                sheetSelection = []
                sheetSource = nil
            }
            if sheet != .ingest { reviewAdditions = [] }
            if sheet != .findOriginals { reviewingMoves = false; locatingFolder = nil }
        }
    }
    var trackedFolders: [URL]
    var offlineFolders = [URL]()
    var scanningFolders = false
    var newPhotos = [URL]()
    var possibleMoves = [Photo]()
    var reviewAdditions = [URL]()
    var locatingFolder: URL?
    var reviewingMoves = false
    var offeredCard: URL?
    var importCards = Set<URL>()
    var lastCardDestination: URL?
    var status = "Ready"
    var error: String?
    @ObservationIgnored var monitor: OriginalMonitor?
    private(set) var originalIssues = [URL: OriginalIssue]()
    private(set) var unavailableCount = 0
    var checkingOriginals = false
    private(set) var originalRevision = 0

    // Retry a preview when its original comes back, not on every check while
    // it is still unavailable.
    func revision(for photo: Photo) -> Int { issue(for: photo) == nil ? originalRevision : 0 }

    func issue(for photo: Photo) -> OriginalIssue? { originalIssues[photo.url] }

    func showOriginalIssues(_ issues: [URL: OriginalIssue]) {
        // A drive can go offline and return during one edit, while the
        // monitor is paused. Retry provisional RAW frames even then.
        originalRevision &+= 1
        guard issues != originalIssues else { return }
        originalIssues = issues
        indexAvailability()
        if scope == .unavailable { refresh() }
    }

    private func indexAvailability() {
        let issues = originalIssues
        let missing = photos.indices.filter { issues[photos[$0].url] != nil }
        model.offline(missing.filter { $0 < model.count })
        unavailableCount = missing.count
    }

    func profiles(for photo: Photo) -> [Profile] {
        Profile.allCases.filter {
            !$0.usesEngine || $0 == photo.edits.profile || viewer.offersEngine(photo)
        }
    }

    // Photos keep their own profile if a change asks for an Adobe one that they
    // cannot use. Its white balance goes with it. Undo restores photos as saved.
    private func skipProfile(_ item: inout Photo, was old: Photo, _ answers: [Photo.ID: Bool]) -> Skipped? {
        guard changesEngine(item, was: old) else { return nil }
        let supported = viewer.offersEngine(old) ? answers[old.id] : false
        guard supported != true else { return nil }
        let skipped = (profile: item.edits.profile, offline: supported == nil)
        var edits = item.edits
        (edits.profile, edits.white) = (old.edits.profile, old.edits.white)
        (edits.warmth, edits.tint) = (old.edits.warmth, old.edits.tint)
        item.edits = edits
        return skipped
    }
    private typealias Skipped = (profile: Profile, offline: Bool)

    private func changesEngine(_ item: Photo, was old: Photo) -> Bool {
        item.edits.profile.usesEngine && !old.edits.profile.usesEngine
    }

    // The catalogue only knows the camera and ISO. Before a change to an Adobe
    // profile the originals say whether they can use it, away from the main
    // thread. True means that `change` runs once they have.
    private func asksOriginals(_ indices: [Int], _ changed: [Photo], then change: @escaping @MainActor ([Photo.ID: Bool]) -> Void) -> Bool {
        let targets = indices.map { photos[$0] }
        let unknown = zip(targets, changed).filter { changesEngine($1, was: $0) && viewer.offersEngine($0) }.map(\.0)
        guard !unknown.isEmpty else { return false }
        let keys = targets.map(\.id)
        let identities = try? model.identities(keys)
        Task { [weak self, viewer] in
            let answers = await viewer.askOriginals(unknown)
            guard let self else { return }
            // An edit made in the meantime must not be overwritten, and a slider
            // still held down would overwrite this change when it is let go.
            let now = model.positions(Set(keys)).map { photos[$0] }
            guard let identities, (try? model.identities(keys)) == identities, now.map(\.edits) == targets.map(\.edits),
                  !now.contains(where: { $0.id == draft?.id }) else {
                status = "The photos changed. Try again."
                return
            }
            change(answers)
        }
        return true
    }

    private func report(_ skipped: [Skipped]) {
        guard let title = skipped.first?.profile.title, error == nil else { return }
        func count(_ n: Int, _ kind: String) -> String { "\(n) \(kind)\(n == 1 ? "" : "s")" }
        let offline = skipped.filter(\.offline).count, unable = skipped.count - offline
        var parts = [String]()
        if unable > 0 { parts.append("\(title) isn’t available for \(count(unable, "photo"))") }
        if offline > 0 { parts.append("\(title) not applied to \(count(offline, "offline photo"))") }
        status = parts.joined(separator: " · ")
    }

    // Reading the revision updates the sliders when a photo finishes loading.
    func engineFrame(_ photo: Photo) -> EngineFrame? {
        _ = originalRevision
        return photo.edits.profile.usesEngine ? viewer.engine.frame(photo.digest) : nil
    }

    // The photo on the stage, if its profile needs the engine. A new original
    // status starts another attempt, such as after a drive returns.
    struct EngineRequest: Equatable {
        let photo: Photo.ID
        let digest: String
        let issue: OriginalIssue?
    }
    var engineRequest: EngineRequest? {
        guard develop || loupe, let photo = active, photo.edits.profile.usesEngine else { return nil }
        return EngineRequest(photo: photo.id, digest: photo.digest, issue: issue(for: photo))
    }
    // Nil while preparing.
    private(set) var engineState: (request: EngineRequest, state: EngineState?)?

    func prepareEngine() async {
        guard let request = engineRequest, let photo = active, !viewer.hasEngineFrame(photo) else {
            engineState = nil
            return
        }
        engineState = (request, nil)
        do {
            // Let quick steps through the filmstrip pass without starting work.
            try await Task.sleep(for: .milliseconds(200))
            let state = try await viewer.prepareEngine(photo)
            if engineState?.request == request { engineState = (request, state) }
            // Replace provisional frames, even if another photo is on the stage now.
            originalRevision &+= 1
        } catch { /* Another photo or profile replaced this one. */ }
    }

    var job: Task<Void, Never>?
    @ObservationIgnored private var folders = FolderIndex()
    private(set) var folderRows = [FolderRow]()
    var includeSubfolders = true {
        didSet {
            folderRows = folders.rows(recursive: includeSubfolders)
            if case .folder = scope { refresh() }
        }
    }
    var scope = Scope.all {
        didSet {
            if case .folder(let path) = scope {
                folders.reveal(path)
                folderRows = folders.rows(recursive: includeSubfolders)
            }
            refresh()
        }
    }

    var selectedFolder: String? {
        if case .folder(let path) = scope { return path }
        return nil
    }

    var hasNestedPhotos: Bool {
        guard let path = selectedFolder else { return false }
        return folders.range(path, recursive: true).count > 1
    }

    func toggleFolder(_ path: String) {
        folders.toggle(path)
        folderRows = folders.rows(recursive: includeSubfolders)
    }

    private(set) var savedFilters: [SavedFilter]
    @ObservationIgnored private var searchStarted = false
    private var searchPending: Bool { !filter.search.isEmpty && model.search == nil }
    var filter = SavedFilter(name: "") {
        didSet {
            refresh()
            guard searchPending, !searchStarted else { return }
            searchStarted = true
            model.beginSearch()
            let snapshot = photos
            Task { [weak self] in
                let search = await Task.detached(priority: .userInitiated) { PhotoSearch(snapshot) }.value
                guard let self, model.search == nil else { return }
                model.search = search
                if !filter.search.isEmpty { refresh() }
            }
        }
    }
    var metadata: MetadataFilter {
        get { filter.metadata }
        set { filter.metadata = newValue }
    }
    var presets = [Preset]()
    var presetFailures = [String]()
    var scanning = false
    weak var undo: UndoManager?
    var ordering = Ordering.added { didSet { refresh() } }
    var albums = [String]()
    var credits = [String]()
    var active: Photo? { model.find(current, visible: true).map { visible[$0] } }
    var selection: [Photo] {
        let items = visible
        return model.positions(selected, visible: true).map { items[$0] }
    }

    init(catalogue: Catalogue) throws {
        self.catalogue = catalogue
        let lightroom = Self.lightroomResources
        viewer = Imaging(previews: catalogue.previews, lightroom: lightroom)
        worker = Imaging(previews: catalogue.previews, lightroom: lightroom, sharing: viewer.engine)
        trackedFolders = try catalogue.trackedFolders()
        savedFilters = try catalogue.savedFilters()
        photos = try catalogue.loadUpdated()
        index()
    }

    func loadPresets(adding urls: [URL] = []) {
        guard !scanning else { return }
        scanning = true
        let key = "presetLocations"
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        let locations = Set((saved + urls.map(\.path)).map(PathKey.init)).map(\.value).sorted()
        if !urls.isEmpty { UserDefaults.standard.set(locations, forKey: key) }
        let roots = Preset.defaultLocations + locations.map { URL(fileURLWithPath: $0) }
        Task {
            let scan = await Task.detached(priority: .utility) { Preset.discover(in: roots) }.value
            presets = scan.presets
            presetFailures = scan.failures
            scanning = false
        }
    }

    func index(moved: Bool = false, changed: [Int] = [], restoring: [UInt64]? = nil) {
        let rebuild = moved || folders.indexedCount != photos.count
        if rebuild { folders.update(photos, moved: moved) }
        model.update(photos, at: changed, searchable: searchStarted, restoring: restoring, folder: folders.folder)
        model.update(photos, at: Array(model.count..<photos.count), searchable: searchStarted, folder: folders.folder)
        if rebuild {
            if changed.isEmpty || restoring != nil, !originalIssues.isEmpty { indexAvailability() }
            if let path = selectedFolder { folders.reveal(path) }
            folderRows = folders.rows(recursive: includeSubfolders)
            if moved, let path = selectedFolder {
                let range = folders.range(path, recursive: includeSubfolders)
                if let slot = model.find(current),
                   !folders.contains(slot: slot, in: range) {
                    scope = .folder(folders.folder(at: slot))
                } else if range.isEmpty {
                    scope = .all
                }
            }
        }
        albums = Set(photos.flatMap(\.albums)).sorted()
        credits = Set(photos.map(\.photographer)).subtracting([""]).sorted()
        refresh()
    }

    func clearFilters() {
        filter = SavedFilter(name: "")
    }

    func recall(_ saved: SavedFilter) {
        if scope != .all { scope = .all }
        filter = saved
    }

    func saveFilter(named name: String) {
        let saved = SavedFilter(name: name, search: filter.search, credit: filter.credit,
                                stars: filter.stars, exact: filter.exact, metadata: filter.metadata)
        persist((savedFilters + [saved]).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    func deleteFilter(_ saved: SavedFilter) {
        persist(savedFilters.filter { $0.name != saved.name })
    }

    private func persist(_ updated: [SavedFilter]) {
        do {
            try catalogue.saveFilters(updated)
            savedFilters = updated
        } catch { self.error = error.localizedDescription }
    }

    func isDuplicate(_ item: Photo) -> Bool {
        _ = photos
        return item.virtualCopy == nil && model.duplicate(item.digest)
    }

    private func query(facet: MetadataField? = nil) -> (slots: [Int], counts: [Int]) {
        let (kind, term): (Int, String) = switch scope {
        case .all: (SG_ALL, "")
        case .picks: (SG_PICKS, "")
        case .rejects: (SG_REJECTS, "")
        case .duplicates: (SG_DUPLICATES, "")
        case .unavailable: (SG_UNAVAILABLE, "")
        case .album(let name): (SG_ALBUM, name)
        case .folder(let path): (SG_FOLDER, path)
        }
        let order = switch ordering {
        case .added: SG_ADDED
        case .time: SG_TIME
        case .rating: SG_RATING
        }
        guard !searchPending else { return ([], []) }
        return model.query(filter, scope: kind, term: term, recursive: includeSubfolders, ordering: order, facet: facet)
    }

    func counts(for field: MetadataField) -> [MetadataValue: Int] {
        _ = visible
        let result = query(facet: field)
        return Dictionary(uniqueKeysWithValues: zip(result.slots, result.counts).map { (field.value(of: photos[$0]), $1) })
    }

    func refresh() {
        // Never expose the previous grid to Select All while text is pending.
        if searchPending {
            visible = VisiblePhotos()
            selected.removeAll()
            current = nil
            return
        }
        visible = VisiblePhotos(photos, slots: query().slots)
        let retained = model.positions(selected, visible: true)
        if retained.count != selected.count { selected = Set(retained.map { visible[$0].id }) }
        reconcileAnchor()
    }

    private func reconcileAnchor() {
        let activeSelected = current.map { selected.contains($0) } ?? false
        switch sg_selection_anchor(visible.count, selected.count, activeSelected) {
        case SG_ANCHOR_KEEP: return
        case SG_ANCHOR_FIRST_SELECTED:
            current = visible.first { selected.contains($0.id) }?.id
        case SG_ANCHOR_FIRST_VISIBLE:
            current = visible.first?.id
            if let current { selected.insert(current) }
        case SG_ANCHOR_NONE:
            current = nil
            send(.grid)
        default: preconditionFailure("Unknown selection anchor")
        }
    }

    func select(_ photo: Photo, modifiers: NSEvent.ModifierFlags = [], extending: Bool = false) {
        guard !searchPending else { return }
        let id = photo.id
        let shift = modifiers.contains(.shift)
        // Resolve positions only for Shift-click. Ordinary clicks and keyboard
        // extension can update the ID set directly.
        let input = sg_selection_input(
            visible_count: visible.count, selected_count: selected.count,
            anchor: shift ? model.find(current, visible: true) ?? -1 : -1,
            target: shift ? model.find(id, visible: true) ?? -1 : -1,
            shift: shift, command: modifiers.contains(.command), extend: extending, selected: selected.contains(id)
        )
        let plan = sg_select(input)
        switch plan.action {
        case SG_SELECT_IGNORE: return
        case SG_SELECT_ONLY: selected = [id]
        case SG_SELECT_RANGE: selected = Set(visible[plan.lower..<plan.upper].lazy.map(\.id))
        case SG_SELECT_ADD: selected.insert(id)
        case SG_SELECT_REMOVE:
            selected.remove(id)
            reconcileAnchor()
            return
        default: preconditionFailure("Unknown selection action")
        }
        current = id
        before = false
    }

    func commit(_ photo: Photo, _ edits: Edits, reset: Bool = false) {
        draft = nil
        before = false
        let sync = sg_sync_selection(workspace, selected.contains(photo.id))
        if sync && !reset {
            apply(edits, to: selected, from: photo)
        } else {
            change(sync ? selected : [photo.id]) { $0.edits = edits }
        }
    }

    private func apply(_ edits: Edits, to targets: Set<Photo.ID>, groups: Set<EditGroup> = [], from source: Photo? = nil) {
        let slots = model.positions(targets)
        guard !slots.isEmpty else { return }
        do {
            let recipients = slots.filter { photos[$0].id != source?.id }
            let values = try edits.applying(to: recipients.map { photos[$0].edits }, groups: groups, previous: source?.edits)
            var replacements = Dictionary(uniqueKeysWithValues: zip(recipients, values).map { (photos[$0].id, $1) })
            if let source { replacements[source.id] = edits }
            updateEdits(targets) { photo in
                if let value = replacements[photo.id] { photo.edits = value }
            }
        } catch { self.error = error.localizedDescription }
    }

    func resetBasic(_ group: BasicGroup) {
        guard develop, draft == nil, let photo = active else { return }
        let sync = sg_sync_selection(workspace, selected.contains(photo.id))
        // A control can be neutral on the active photo and adjusted on a sibling.
        // Reset the group independently instead of copying the active photo's changes.
        updateEdits(sync ? selected : [photo.id]) { $0.edits.reset(group) }
    }

    private func updateEdits(_ targets: Set<Photo.ID>, _ update: @escaping (inout Photo) -> Void) {
        change(targets, editsOnly: true, update)
    }

    private func updated(_ indices: [Int], _ update: (inout Photo) -> Void) -> [Photo] {
        indices.map {
            var photo = photos[$0]
            update(&photo)
            return photo
        }
    }

    func monochrome() {
        // Switching treatment would remove the active mixer during a drag or preview.
        guard draft == nil, let active else { return }
        var edits = active.edits
        var basic = edits.basic ?? BasicEdits()
        basic.profile = basic.profile.treatment(monochrome: !basic.profile.isMonochrome)
        edits.basic = basic == BasicEdits() ? nil : basic
        commit(active, edits)
    }

    func setBalance(_ photo: Photo, warmth: Double, tint: Double) {
        var edits = photo.edits
        edits.warmth = warmth
        edits.tint = tint == 0 ? nil : tint
        commit(photo, edits)
    }

    func setBalance(_ photo: Photo, white: WhiteBalance?) {
        var edits = photo.edits
        edits.white = white
        commit(photo, edits)
    }

    func autoAdjust(_ photo: Photo, whiteBalance: Bool, point: CGPoint? = nil) {
        endTools()
        run { [self] in
            let reading = try await viewer.meter(photo, point: point, whiteBalance: whiteBalance)
            try Task.checkCancellation()
            guard let active, photo.id == active.id, active.edits == photo.edits else { return }
            switch reading {
            case .white(let white): setBalance(photo, white: white)
            case .shift(let warmth, let tint): setBalance(photo, warmth: warmth, tint: tint)
            case .exposure(let exposure):
                var edits = active.edits
                edits.exposure = (exposure * 100).rounded() / 100
                commit(photo, edits)
            }
        }
    }

    func mark(_ update: @escaping (inout Photo) -> Void) {
        guard let current else { return }
        change(sg_mark_selection(workspace) ? selected : [current], update)
    }

    var hasRecipients: Bool { selected.count > 1 && current.map(selected.contains) == true }
    var canSync: Bool { develop && hasRecipients }

    func matchTotalExposures() {
        guard hasRecipients, !presenting, job == nil, draft == nil else { return }
        // AppKit also tries a menu key equivalent after a text view declines
        // the chord. A deliberate menu click may finish a numeric entry.
        if NSApp?.keyWindow?.firstResponder is NSTextView {
            guard let event = NSApp.currentEvent, event.type != .keyDown,
                  WorkspaceKeys.finishEntry() else { return }
        }
        guard let source = active else { return }
        switch source.matchedExposure(to: source) {
        case .missingMetadata:
            status = "Active photo needs aperture, shutter speed and ISO"
            return
        case .outOfRange:
            status = "Active exposure is outside ±5 EV"
            return
        case .matched: break
        }
        var changed = 0, missing = 0, outside = 0
        updateEdits(selected.subtracting([source.id])) { photo in
            switch photo.matchedExposure(to: source) {
            case .matched(let exposure):
                if photo.edits.exposure != exposure {
                    photo.edits.exposure = exposure
                    changed += 1
                }
            case .missingMetadata: missing += 1
            case .outOfRange: outside += 1
            }
        }
        guard error == nil else { return }
        status = "Exposure · \(changed) changed"
        if missing > 0 { status += " · \(missing) missing EXIF" }
        if outside > 0 { status += " · \(outside) outside ±5 EV" }
    }

    func syncImmediately() {
        guard !presenting, canSync, WorkspaceKeys.finishEntry(), draft == nil, let active else { return }
        syncSettings(from: active, groups: copyGroups)
    }

    private func syncSettings(from source: Photo, groups: Set<EditGroup>) {
        apply(source.edits, to: selected.subtracting([source.id]), groups: groups)
    }

    func beginSettings(_ action: Sheet) {
        guard !presenting, WorkspaceKeys.finishEntry(), draft == nil, active != nil,
              action == .copySettings || (action == .syncSettings && canSync) else { return }
        sheet = action
    }

    func confirmSettings(_ groups: Set<EditGroup>) {
        guard sheet == .copySettings || sheet == .syncSettings, let sheetSource, !groups.isEmpty, error == nil else { return }
        guard draft == nil, let active, active.id == sheetSource.id,
              active.edits == sheetSource.edits, selected == sheetTargets else {
            sheet = nil
            error = "The selection or source settings changed. Review the selection and try again."
            return
        }
        if sheet == .copySettings {
            copied = (active.edits, groups)
        } else {
            syncSettings(from: active, groups: groups)
            guard error == nil else { return }
        }
        copyGroups = groups
        sheet = nil
    }

    func paste() {
        guard !presenting, WorkspaceKeys.finishEntry(), draft == nil, let copied, let current else { return }
        let batch = sg_mark_selection(workspace) || sg_sync_selection(workspace, selected.contains(current))
        apply(copied.edits, to: batch ? selected : [current], groups: copied.groups)
    }

    func applyPrevious() {
        guard develop, !presenting, WorkspaceKeys.finishEntry(), draft == nil, let current, selected == [current],
              let previousPhoto else { return }
        updateEdits([current]) { $0.edits = previousPhoto.edits }
    }

    func neighbor(_ amount: Int) -> Photo? {
        guard let index = model.find(current, visible: true) else { return nil }
        let next = sg_neighbor(index, visible.count, amount)
        return next < 0 ? nil : visible[next]
    }

    func step(_ amount: Int, extend: Bool = false) {
        guard let next = neighbor(amount) else { return }
        select(next, extending: extend)
    }

    func change(_ targets: Set<Photo.ID>? = nil, editsOnly: Bool = false, answers: [Photo.ID: Bool]? = nil, _ update: @escaping (inout Photo) -> Void) {
        guard !searchPending else { return }
        let ids = targets ?? selected
        let indices = model.positions(ids)
        var changed = updated(indices, update), skipped = [Skipped]()
        if answers == nil, asksOriginals(indices, changed, then: { [weak self] in self?.change(ids, editsOnly: editsOnly, answers: $0, update) }) { return }
        for (n, i) in indices.enumerated() {
            if let skip = skipProfile(&changed[n], was: photos[i], answers ?? [:]) { skipped.append(skip) }
        }
        if editsOnly {
            let edited = zip(indices, changed).filter { photos[$0].edits != $1.edits }
            if !edited.isEmpty {
                before = false
                saveChanges(at: edited.map(\.0), edited.map(\.1))
            }
        } else { saveChanges(at: indices, changed) }
        report(skipped)
    }

    private func saveChanges(at indices: [Int], _ changed: [Photo]) {
        guard !indices.isEmpty else { return }
        do {
            let inverse = try undo.map { _ in try model.inverse(photos, slots: indices) }
            try catalogue.save(changed)
            if let inverse {
                registerUndo { library in
                    let (slots, records) = try library.model.resolve(inverse, in: library.photos)
                    library.saveChanges(at: slots, records)
                }
            }
            for (i, p) in zip(indices, changed) {
                if photos[i].edits != p.edits, p.id == current {
                    // Undo, Reset or Paste may replace the underlying crop.
                    // Never reapply a stale guide over that change.
                    if pendingCrop != nil {
                        var priorCrop = p.edits
                        priorCrop.apply(photos[i].edits, groups: [.crop])
                        if priorCrop != p.edits { pendingCrop = nil }
                    }
                    model.remember(photos[i].edits, at: i)
                }
                photos[i] = p
            }
            if case .album(let title) = scope, !photos.contains(where: { $0.albums.contains(title) }) { scope = .all }
            index(changed: indices)
        } catch {
            status = "Ready"
            self.error = "Changes weren’t saved. " + error.localizedDescription
        }
    }

    private func registerUndo(_ action: @escaping @MainActor (Library) throws -> Void) {
        undo?.registerUndo(withTarget: self) { library in
            MainActor.assumeIsolated {
                do { try action(library) }
                catch { library.error = error.localizedDescription }
                guard library.error != nil, let undo = library.undo else { return }
                // Dismissing the error moves the failed group back without writing.
                undo.registerUndo(withTarget: library) { target in
                    MainActor.assumeIsolated {
                        target.registerUndo(action)
                        target.undo?.setActionName("")
                    }
                }
                undo.setActionName(undo.isUndoing ? "Retry Undo" : "Retry Redo")
            }
        }
    }

    func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        job = Task {
            defer { job = nil }
            do { try await operation() }
            catch is CancellationError { status = "Cancelled" }
            catch { self.error = error.localizedDescription; status = "Stopped" }
        }
    }

    func locateOriginal(_ photo: Photo) {
        guard job == nil, !presenting, draft == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate Original"
        panel.prompt = "Reconnect"
        panel.message = "Choose the original file for “\(photo.name)”. Reconnecting verifies the file and updates all virtual copies."
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let type = UTType(filenameExtension: photo.url.pathExtension) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        run { [self] in
            status = "Verifying \(file.lastPathComponent)…"
            let family = try await catalogue.relinkInWorkspace(photo, to: file)
            applyRelinks([photo.url: family])
            status = "Reconnected \(file.lastPathComponent)"
        }
    }

    func reconnect(_ matches: [FolderMatch]) {
        guard !matches.isEmpty else { return }
        run { [self] in
            status = "Verifying originals…"
            let families = try await catalogue.relinkInWorkspace(matches)
            applyRelinks(families)
            status = families.count == 1 ? "Reconnected 1 original" : "Reconnected \(families.count) originals"
        }
    }

    // A verified destination is always vacant, so the new identities cannot
    // shadow other selections or history entries during this pass.
    func applyRelinks(_ families: [URL: [Photo]]) {
        let replacements = families.mapValues { family in
            Dictionary(uniqueKeysWithValues: family.map { ($0.virtualCopy, $0) })
        }
        var moved = [Int]()
        for i in photos.indices {
            let old = photos[i]
            guard let updated = replacements[old.url]?[old.virtualCopy] else { continue }
            if selected.remove(old.id) != nil { selected.insert(updated.id) }
            if lastDevelopID == old.id { lastDevelopID = updated.id }
            if previousDevelopID == old.id { previousDevelopID = updated.id }
            if current == old.id { current = updated.id }
            if draft?.id == old.id { draft = nil }
            moved.append(i)
            photos[i] = updated
        }
        index(moved: true, changed: moved)
        let remaining = originalIssues.filter { families[$0.key] == nil }
        if remaining.isEmpty && scope == .unavailable { scope = .all }
        showOriginalIssues(remaining)
        if monitor != nil { startMonitoring() }
    }

    func ingest(_ files: [URL], destination: URL?, photographer: String, reviewing: Bool = false) {
        let discovery = reviewing ? monitor?.discovery : nil
        guard !reviewing || discovery != nil else { error = "Rescan tracked folders before importing."; return }
        run { [self] in
            status = "Preparing import…"
            guard !files.isEmpty else { throw Failure("No supported photographs found.") }
            let batch: ImportBatch
            do {
                batch = try await ImportBatch(engine: worker, destination: destination, photographer: photographer, library: photos)
            } catch is CancellationError {
                status = "Cancelled  ·  0 imported  ·  0 skipped  ·  0 failed"
                return
            }
            var queue = JobQueue(count: files.count)
            var failures = [String]()
            var first: Photo?
            defer {
                index()
                if let first {
                    if filter.search.isEmpty {
                        clearFilters()
                        scope = .all
                        select(first)
                    }
                    startMonitoring()
                }
            }
            while let slot = queue.next() {
                let file = files[slot]
                status = "Importing \(queue.progress.completed + 1) of \(queue.progress.total)  ·  \(file.lastPathComponent)"
                do {
                    try await discovery?.validateAddition(file)
                    let photo = try await batch.add(file, publish: { [self] item in
                        try await discovery?.validateAddition(file)
                        try Task.checkCancellation()
                        try catalogue.save([item])
                        photos.append(item)
                    })
                    queue.finish(written: photo == nil ? 0 : 1, skipped: photo == nil ? 1 : 0)
                    if first == nil { first = photo }
                    if queue.progress.refresh { index() }
                } catch is CancellationError { break }
                catch {
                    queue.finish(failed: 1)
                    failures.append("\(file.path) · \(error.localizedDescription)")
                }
            }
            let totals = queue.progress
            let counts = "\(totals.written) imported  ·  \(totals.skipped) skipped  ·  \(totals.failed) failed"
            status = Task.isCancelled ? "Cancelled  ·  " + counts : counts
            if !failures.isEmpty || error != nil {
                error = ([error, status].compactMap { $0 } + failures).joined(separator: "\n")
            }
        }
    }

    static var lightroomResources: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.LightroomClassicCC7")
            .flatMap { Bundle(url: $0)?.resourceURL }
    }

    struct ExportSummary {
        let cancelled: Bool
        let folder: URL
        let counts: String
        let groups: [(reason: String, items: [DeliveryReport.Missing])]
        let details: [String]
        let retry: DeliveryBatch?
        let openInJPEGmini: Bool
    }
    var exportSummary: ExportSummary?

    func retryExport() {
        guard job == nil, let summary = exportSummary, let retry = summary.retry else { return }
        exportSummary = nil
        export(retry, openInJPEGmini: summary.openInJPEGmini)
    }

    func showMissingExports() {
        guard let summary = exportSummary else { return }
        let ids = Set(summary.groups.flatMap { $0.items.map { $0.source.id } })
        exportSummary = nil
        var slots = model.positions(ids, visible: true)
        if slots.count != ids.count {
            recall(SavedFilter(name: ""))
            slots = model.positions(ids, visible: true)
        }
        guard let first = slots.first else { return }
        send(.grid)
        select(visible[first])
        selected = Set(slots.map { visible[$0].id })
    }

    func export(_ batch: DeliveryBatch, openInJPEGmini: Bool) {
        run { [self] in
            status = "Exporting 0 of \(batch.count)"
            let results = try await worker.export(batch, journal: Catalogue.Journal(catalogue)) { [self] finished in
                status = "Exporting \(finished) of \(batch.count)"
            }
            let written = results.reduce(0) { $0 + $1.written.count }
            let skipped = results.flatMap(\.skipped)
            let missing = results.flatMap(\.missing)
            let stopped = missing.count { $0.reason == nil }
            let groups = Dictionary(grouping: missing) { $0.reason ?? "Cancelled before export finished." }
            var details = skipped
            status = "\(written) exported  ·  \(skipped.count) skipped  ·  \(missing.count - stopped) failed"
            if stopped > 0 { status += "  ·  \(stopped) unfinished" }
            let rendered = results.compactMap(\.renderedJPEG)
            if openInJPEGmini && !rendered.isEmpty && !Task.isCancelled {
                do {
                    try await JPEGmini.open(rendered)
                    status += "  ·  Sent \(rendered.count) to JPEGmini"
                } catch is CancellationError { }
                catch { details.insert("JPEGmini handoff failed. \(error.localizedDescription)", at: 0) }
            }
            if Task.isCancelled { status = "Cancelled  ·  " + status }
            for report in results {
                for url in report.written {
                    if let previous = report.replaced[url] { details.append("Replaced · " + url.lastPathComponent + " · " + previous) }
                    else if Task.isCancelled { details.append("Exported · " + url.lastPathComponent) }
                }
            }
            exportSummary = ExportSummary(cancelled: Task.isCancelled, folder: batch.folder, counts: status,
                                          groups: groups.sorted { $0.key < $1.key }.map { ($0.key, $0.value) },
                                          details: details, retry: batch.retry(results), openInJPEGmini: openInJPEGmini)
        }
    }

    func addToCollection(_ name: String, dropped: [CollectionItem]) -> Bool {
        let known = Set(photos.map(\.id))
        let items = Set(dropped.map(\.id)).intersection(known)
        guard !items.isEmpty else { return false }
        let ids = items.isSubset(of: selected) ? selected : items
        change(ids) { $0.albums.insert(name) }
        guard error == nil else { return false }
        status = "Added \(ids.count) to \(name)"
        return true
    }

    func replaceCollection(_ title: String, with newTitle: String?) {
        let ids = Set(photos.filter { $0.albums.contains(title) }.map(\.id))
        change(ids) { photo in
            photo.albums.remove(title)
            if let newTitle { photo.albums.insert(newTitle) }
        }
        if let newTitle, albums.contains(newTitle) { scope = .album(newTitle) }
    }
}

extension Library {
    var canVersion: Bool { active != nil && !presenting && draft == nil && !cropTool && job == nil }

    func createCopy(edits: Edits? = nil) {
        guard canVersion, WorkspaceKeys.finishEntry(), let photo = active else { return }
        var copy = photo.copyVersion()
        if let edits { copy.edits = edits }
        do {
            try catalogue.save([copy])
            photos.append(copy)
            index()
            if scope == .duplicates { scope = .all }
            if model.find(copy.id, visible: true) != nil { select(copy) }
            let ids = try model.identities([copy.id])
            registerUndo { try $0.removeVersions(ids) }
        } catch { self.error = error.localizedDescription }
    }

    func askToRemove() {
        guard canVersion, WorkspaceKeys.finishEntry(), let photo = active else { return }
        sheet = .removePhoto
        sheetSelection = photo.virtualCopy == nil ? photos.filter { PathKey($0.url.path) == photo.id } : [photo]
    }

    func confirmRemoval() {
        guard sheet == .removePhoto else { return }
        let items = sheetSelection
        sheet = nil
        do { try removeVersions(model.identities(items.map(\.id))) }
        catch { self.error = error.localizedDescription }
    }

    private func removeVersions(_ ids: [UInt64]) throws {
        let slots = ids.compactMap(model.slot)
        guard slots.count == ids.count, !slots.isEmpty else { throw Failure("The selection changed. Try again.") }
        let removed = slots.map { photos[$0] }
        let first = removed[0]
        let parentKey = PathKey(first.url.path)
        let copyOnly = removed.count == 1 && first.virtualCopy != nil
        let parent = copyOnly ? try model.identities([parentKey]).first : nil
        let saved = try catalogue.remove(removed)
        let survivors = photos.count - removed.count
        model.remove(slots)
        for slot in slots.reversed() { photos.remove(at: slot) }
        if copyOnly, selected.contains(first.id) {
            current = parentKey
            selected.insert(parentKey)
        }
        index(moved: true)
        monitor?.request()
        registerUndo { library in
            var records = removed
            var existing = library.model.find(parentKey)
            if let parent {
                guard let slot = library.model.slot(parent) ?? existing,
                      library.photos[slot].digest == first.digest else {
                    throw Failure("The original for this virtual copy is missing or has changed.")
                }
                records[0] = first.rejoining(library.photos[slot])
            } else {
                // A renamed reimport is a match only among newly added originals.
                // Never take over a duplicate that was already in the project.
                if existing.map({ library.photos[$0].digest }) != first.digest {
                    let matches = library.photos.indices.dropFirst(survivors).filter {
                        library.photos[$0].virtualCopy == nil && library.photos[$0].digest == first.digest
                    }
                    if matches.count == 1 { existing = matches.first }
                }
                if let existing {
                    guard existing >= survivors, library.photos[existing].digest == first.digest else {
                        throw Failure("A different photo now uses this filename. Move it before trying Undo again.")
                    }
                    records = removed.map { $0.rejoining(library.photos[existing]) }
                }
            }
            guard records.allSatisfy({ $0.virtualCopy == nil || library.model.find($0.id) == nil }) else {
                throw Failure("This virtual copy is already in the catalogue.")
            }
            try library.catalogue.restore(saved, as: records)
            if !copyOnly, let existing {
                library.model.remove([existing])
                library.photos.remove(at: existing)
            }
            for (slot, photo) in zip(slots, records) { library.photos.insert(photo, at: slot) }
            library.index(moved: true, changed: slots, restoring: ids)
            if library.model.find(records[0].id, visible: true) != nil { library.select(records[0]) }
            library.monitor?.request()
            library.registerUndo { try $0.removeVersions(ids) }
        }
    }

    func beginSnapshot(_ snapshot: Photo.Snapshot? = nil) {
        guard develop, canVersion, WorkspaceKeys.finishEntry() else { return }
        editingSnapshot = snapshot
        sheet = .snapshot
    }

    var snapshotName: String {
        if let editingSnapshot { return editingSnapshot.name }
        let taken = Set(sheetSource?.snapshots?.map(\.name) ?? [])
        var n = taken.count + 1
        while taken.contains("Snapshot \(n)") { n += 1 }
        return "Snapshot \(n)"
    }

    func saveSnapshot(_ name: String) {
        guard sheet == .snapshot, let source = sheetSource else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? snapshotName : trimmed
        let editing = editingSnapshot
        sheet = nil
        change([source.id]) { photo in
            if let editing {
                guard let i = photo.snapshots?.firstIndex(where: { $0.id == editing.id }) else { return }
                photo.snapshots?[i].name = title
            } else {
                var saved = photo.snapshots ?? []
                saved.append(.init(name: title, edits: source.edits))
                photo.snapshots = saved
            }
        }
    }

    func deleteSnapshot(_ snapshot: Photo.Snapshot) {
        guard canVersion, let current else { return }
        change([current]) { photo in
            photo.snapshots?.removeAll { $0.id == snapshot.id }
            if photo.snapshots?.isEmpty == true { photo.snapshots = nil }
        }
    }

    func applySnapshot(_ snapshot: Photo.Snapshot) {
        guard canVersion, WorkspaceKeys.finishEntry(), var photo = active,
              let i = model.find(photo.id), photo.snapshots?.contains(where: { $0.id == snapshot.id }) == true,
              photo.edits != snapshot.edits else { return }
        // A saved state belongs to one version, even with Auto Sync on or the original offline.
        before = false
        photo.edits = snapshot.edits
        saveChanges(at: [i], [photo])
    }
}
