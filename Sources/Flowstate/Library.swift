import SwiftUI
import Grain
import GrainZig
import UniformTypeIdentifiers

// A URL alone would drop a virtual copy into a collection as its master.
// Keep the catalogue identity local and retain file URL support for Finder.
struct CollectionItem: Codable, Transferable {
    let id: String
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: Self.self, contentType: UTType(exportedAs: "com.paulbalaji.flowstate.item", conformingTo: .data))
            .visibility(.ownProcess)
        ProxyRepresentation(exporting: { (item: Self) in item.url }, importing: { (url: URL) in Self(id: url.path, url: url) })
    }
}

enum Scope: Hashable {
    case all, picks, rejects, duplicates, unavailable, folder(String), album(String)

    var title: String {
        switch self {
        case .all: "All photos"
        case .picks: "Picked"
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
    case copySettings, syncSettings, smart
    var id: String { rawValue }
}

@MainActor @Observable
final class Library {
    let catalogue: Catalogue
    let viewer: Imaging
    let worker: Imaging
    // Undo keys are import slots within this Library. Append or replace in place.
    // Only the visible projection may be sorted or filtered.
    private(set) var photos: [Photo]
    private(set) var visible = [Photo]()
    var selected = Set<String>() { willSet { if newValue != selected { finishTyping() } } }
    @ObservationIgnored var appliedPreset: AppliedPreset?
    var current: String? {
        willSet { if newValue != current { finishTyping() } }
        didSet {
            if oldValue != current {
                keyboard.drag = nil
                draft = nil
                pendingCrop = nil
                heldPanel = nil
                opening = nil
                if let current, develop || loupe || workspace.full { opened.insert(current) }
            }
            if develop { recordDevelopPhoto() }
        }
    }
    // Only a deliberate first opening from the grid may change brightness.
    // Loupe, stepping, culling and switching tools count as having seen the photo.
    @ObservationIgnored private var opened = Set<String>()
    @ObservationIgnored var opening: String?
    private var lastDevelopID: String?
    private var previousDevelopID: String?
    var previousPhoto: Photo? {
        guard let previousDevelopID else { return nil }
        return photos.first { $0.id == previousDevelopID }
    }

    private func recordDevelopPhoto() {
        guard let current, current != lastDevelopID else { return }
        previousDevelopID = lastDevelopID
        lastDevelopID = current
    }

    private(set) var workspace = sg_workspace_init() { didSet { heldPanel = nil } }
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
        set { if workspace.before != newValue { workspace.before = newValue } }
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
        opening = nil
        if let current, next.develop || next.loupe || next.full {
            if opened.insert(current).inserted, action == .develop { opening = current }
        }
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
        if let heldPanel, photo.id == current {
            item.edits = withoutPanel(heldPanel, item.edits, correctable: item.correctable)
        }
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
    private var pendingSettings: (source: String, edits: Edits, selection: Set<String>)?
    var history = [String: [Edits]]()
    let keyboard = WorkspaceKeys.Focus()
    var draft: Photo?

    struct SliderDrag {
        let id = UUID()
        let before: Bool
        let crop: Edits?
        var cancelled = false
    }

    func beginSlider() -> UUID {
        let drag = SliderDrag(before: before, crop: pendingCrop)
        keyboard.drag = drag
        return drag.id
    }

    /// A number typed into a slider belongs to the photo, or with Auto Sync the photos, it was typed for.
    /// Saves it there before anything else is chosen.
    @discardableResult func finishTyping() -> Bool {
        guard let entry = keyboard.entry else { return false }
        keyboard.entry = nil
        guard entry.currentEditor() != nil, let window = entry.window else { return false }
        return window.makeFirstResponder(nil)
    }

    func ownsDrag(_ token: UUID?) -> Bool {
        guard let drag = keyboard.drag else { return false }
        return drag.id == token && !drag.cancelled
    }

    func cancelSlider(holdingKeys: Bool = false) {
        guard let drag = keyboard.drag else { return }
        // Escape discards the preview now, but the mouse is still down.
        if holdingKeys { keyboard.drag?.cancelled = true } else { keyboard.drag = nil }
        guard !drag.cancelled else { return }
        draft = nil
        if cropTool { pendingCrop = drag.crop }
        before = drag.before
    }

    /// The Develop panel whose eye is held down. Only the pictures leave it out. Sliders and saving
    /// never see it. The panel that started it can disappear before the button comes up, so it ends
    /// here: with the button, the photo, the workspace or the window, whichever goes first.
    var heldPanel: String? { didSet { watchRelease() } }
    /// VoiceOver presses the eye instead of holding it, so there is no button to wait for.
    @ObservationIgnored private var pressedEye = false
    func toggleEye(_ title: String) {
        let show = heldPanel != title
        heldPanel = nil
        pressedEye = show
        if show { heldPanel = title }
    }

    @ObservationIgnored private var releaseMonitor: Any?
    @ObservationIgnored private var releaseObservers = [any NSObjectProtocol]()

    private func watchRelease() {
        if heldPanel == nil {
            pressedEye = false
            if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
            releaseMonitor = nil
            releaseObservers.forEach { NotificationCenter.default.removeObserver($0) }
            releaseObservers = []
        } else if releaseMonitor == nil {
            releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
                // Any later event will do, should the release itself go missing.
                if let self, event.type == .leftMouseUp || !pressedEye && NSEvent.pressedMouseButtons & 1 == 0 { heldPanel = nil }
                return event
            }
            releaseObservers = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.heldPanel = nil }
                }
            }
        }
    }

    func previewPhoto(_ item: Photo) -> Photo {
        if let draft, draft.id == item.id { return draft }
        return item
    }
    var presenting: Bool { sheet != nil || error != nil }

    func cancelPresentation() {
        if error != nil {
            error = nil
            // UndoManager has finished moving each failed group to the other stack.
            while undo?.redoActionName == "Retry Undo" { undo?.redo() }
            while undo?.undoActionName == "Retry Redo" { undo?.undo() }
        } else if subsetAction != nil { subsetAction = nil }
        else { sheet = nil }
    }

    /// What a dialogue acts on: the photos and the current photo it was opened with.
    private(set) var sheetSelection = [Photo]()
    private(set) var sheetSource: Photo?
    var sheetTargets: Set<String> { Set(sheetSelection.map(\.id)) }

    var sheet: Sheet? {
        didSet {
            subsetAction = nil
            // An import or a menu command can change the selection behind a dialogue.
            switch sheet {
            case .album, .credit, .time, .export, .findOriginals, .copySettings, .syncSettings:
                sheetSelection = selection
                sheetSource = active
            default:
                sheetSelection = []
                sheetSource = nil
            }
            if sheet != .copySettings && sheet != .syncSettings { pendingSettings = nil }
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
    /// The photos of the last export that have no file yet.
    private(set) var exporting = [String: ExportMark]()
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
        unavailableCount = photos.lazy.filter { issues[$0.url] != nil }.count
        if scope == .unavailable { refresh() }
    }

    func profiles(for photo: Photo) -> [Profile] {
        Profile.allCases.filter {
            !$0.usesEngine || $0 == photo.edits.profile || viewer.offersEngine(photo)
        }
    }

    // Photos keep their own profile if a change asks for an Adobe one that they
    // cannot use. Its white balance goes with it. Undo restores photos as saved.
    private func skipProfile(_ item: inout Photo, was old: Photo, _ answers: [String: Bool]) -> Skipped? {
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
    private func asksOriginals(_ indices: [Int], _ changed: [Photo], then change: @escaping @MainActor ([String: Bool]) -> Void) -> Bool {
        let targets = indices.map { photos[$0] }
        let unknown = zip(targets, changed).filter { changesEngine($1, was: $0) && viewer.offersEngine($0) }.map(\.0)
        guard !unknown.isEmpty else { return false }
        Task { [weak self, viewer] in
            let answers = await viewer.askOriginals(unknown)
            guard let self else { return }
            // An edit made in the meantime must not be overwritten, and a slider
            // still held down would overwrite this change when it is let go.
            let ids = Set(targets.map(\.id)), now = photos.filter { ids.contains($0.id) }
            guard now.map(\.edits) == targets.map(\.edits), !now.contains(where: { $0.id == draft?.id }) else {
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
        let photo, digest: String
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
    /// The menu command. A dialogue keeps the photos on show as they were.
    func showSubfolders(_ shown: Bool) {
        if !presenting { includeSubfolders = shown }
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

    func photoCount(in folder: String) -> Int { folders.count(folder, recursive: includeSubfolders) }

    func toggleFolder(_ path: String) {
        folders.toggle(path)
        folderRows = folders.rows(recursive: includeSubfolders)
    }

    private(set) var savedFilters: [SavedFilter]
    var filter = SavedFilter(name: "") { didSet { refresh() } }
    var metadata: MetadataFilter {
        get { filter.metadata }
        set { filter.metadata = newValue }
    }
    var presets = [Preset]()
    var presetFailures = [String]()
    var scanning = false
    weak var undo: UndoManager?
    var ordering = Ordering.added { didSet { refresh() } }
    var duplicates = Set<String>()
    var albums = [String]()
    /// Photos in each place on the left, before any filter. Folders count themselves.
    private(set) var tally = [Scope: Int]()
    var credits = [String]()
    /// One name is worth a filter too once other photos have none.
    private(set) var creditsDiffer = false
    /// How the right panel was left. Crop and a closed panel both remove its views.
    var panels = PanelMemory()
    var active: Photo? { visible.first { $0.id == current } }
    var selection: [Photo] { visible.filter { selected.contains($0.id) } }

    init(catalogue: Catalogue) throws {
        self.catalogue = catalogue
        let lightroom = Self.lightroomResources
        viewer = Imaging(previews: catalogue.previews, lightroom: lightroom)
        worker = Imaging(previews: catalogue.previews, lightroom: lightroom)
        photos = try catalogue.loadUpdated()
        trackedFolders = try catalogue.trackedFolders()
        savedFilters = try catalogue.savedFilters()
        index()
    }

    func loadPresets(adding urls: [URL] = []) {
        guard !scanning else { return }
        scanning = true
        let key = "presetLocations"
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        let locations = Set(saved + urls.map(\.path)).sorted()
        if !urls.isEmpty { UserDefaults.standard.set(locations, forKey: key) }
        let roots = Preset.defaultLocations + locations.map { URL(fileURLWithPath: $0) }
        Task {
            let scan = await Task.detached(priority: .utility) { Preset.discover(in: roots) }.value
            presets = scan.presets
            presetFailures = scan.failures
            scanning = false
        }
    }

    func index(moved: Bool = false) {
        if moved || folders.indexedCount != photos.count {
            folders.update(photos, moved: moved)
            if let path = selectedFolder { folders.reveal(path) }
            folderRows = folders.rows(recursive: includeSubfolders)
            if moved, let path = selectedFolder {
                let range = folders.range(path, recursive: includeSubfolders)
                if let slot = photos.firstIndex(where: { $0.id == current }),
                   !folders.contains(slot: slot, in: range) {
                    scope = .folder((photos[slot].url.path as NSString).deletingLastPathComponent)
                } else if range.isEmpty {
                    scope = .all
                }
            }
        }
        var digests = [String: Int](), named = [String: Int](), people = Set<String>()
        var picks = 0, rejects = 0
        for photo in photos {
            if photo.virtualCopy == nil { digests[photo.digest, default: 0] += 1 }
            if photo.flag == .pick { picks += 1 } else if photo.flag == .reject { rejects += 1 }
            for album in photo.albums { named[album, default: 0] += 1 }
            people.insert(photo.photographer)
        }
        let repeated = digests.filter { $0.value > 1 }
        duplicates = Set(repeated.keys)
        albums = named.keys.sorted()
        credits = people.subtracting([""]).sorted()
        creditsDiffer = people.count > 1
        tally = [.all: photos.count, .picks: picks, .rejects: rejects, .duplicates: repeated.values.reduce(0, +)]
        for (name, count) in named { tally[.album(name)] = count }
        refresh()
    }

    func clearFilters() {
        filter = SavedFilter(name: "")
    }

    /// The smart collection on show, while its filters are untouched.
    var smartCollection: SavedFilter? {
        scope == .all && !filter.name.isEmpty && savedFilters.contains(filter) ? filter : nil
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
        item.virtualCopy == nil && duplicates.contains(item.digest)
    }

    private func scopedPhotos(matching matches: (Photo) -> Bool) -> [Photo] {
        let items = photos
        switch scope {
        case .all: return items.filter(matches)
        case .picks: return items.filter { $0.flag == .pick && matches($0) }
        case .rejects: return items.filter { $0.flag == .reject && matches($0) }
        case .duplicates: return items.filter { isDuplicate($0) && matches($0) }
        case .unavailable: return items.filter { issue(for: $0) != nil && matches($0) }
        case .album(let title): return items.filter { $0.albums.contains(title) && matches($0) }
        case .folder(let path):
            let range = folders.range(path, recursive: includeSubfolders)
            return items.indices.compactMap { i in
                folders.contains(slot: i, in: range) && matches(items[i]) ? items[i] : nil
            }
        }
    }

    func counts(for field: MetadataField) -> [MetadataValue: Int] {
        metadata.counts(for: field, in: scopedPhotos(matching: filter.matchesAttributes))
    }

    func refresh() {
        var shown = scopedPhotos(matching: filter.matches)
        switch ordering {
        case .added: break
        case .rating: shown.sort { $0.rating > $1.rating }
        case .time: shown.sort { $0.displayCapture < $1.displayCapture }
        }
        let kept = selected.intersection(shown.lazy.map(\.id))
        // Saving the number changes a photo, so look again.
        if kept != selected, finishTyping() { refresh(); return }
        visible = shown
        selected = kept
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
        let id = photo.id
        let shift = modifiers.contains(.shift)
        // Resolve positions only for Shift-click. Ordinary clicks and keyboard
        // extension can update the ID set directly.
        let input = sg_selection_input(
            visible_count: visible.count, selected_count: selected.count,
            anchor: shift ? visible.firstIndex { $0.id == current } ?? -1 : -1,
            target: shift ? visible.firstIndex { $0.id == id } ?? -1 : -1,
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
        change(sync ? selected : [photo.id]) { item in
            if item.id == photo.id || reset { item.edits = edits }
            else { item.edits.sync(from: photo.edits, to: edits) }
        }
    }

    func resetBasic(_ group: BasicGroup) {
        guard develop, draft == nil, let photo = active else { return }
        let sync = sg_sync_selection(workspace, selected.contains(photo.id))
        // A control can be neutral on the active photo and adjusted on a sibling.
        // Reset the group independently instead of copying the active photo's changes.
        updateEdits(sync ? selected : [photo.id]) { $0.edits.reset(group) }
    }

    private func updateEdits(_ targets: Set<String>, answers: [String: Bool]? = nil, _ update: @escaping (inout Photo) -> Void) {
        let found = photos.indices.filter { targets.contains(photos[$0].id) }
        var changed = updated(found, update), skipped = [Skipped]()
        if answers == nil, asksOriginals(found, changed, then: { [weak self] in self?.updateEdits(targets, answers: $0, update) }) { return }
        defer { report(skipped) }
        for (n, i) in found.enumerated() {
            if let skip = skipProfile(&changed[n], was: photos[i], answers ?? [:]) { skipped.append(skip) }
        }
        let edited = zip(found, changed).filter { photos[$0].edits != $1.edits }
        guard !edited.isEmpty else { return }
        before = false
        saveChanges(at: edited.map(\.0), edited.map(\.1))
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
            if let white = reading.white { setBalance(photo, white: white) }
            else if whiteBalance { setBalance(photo, warmth: reading.warmth, tint: reading.tint) }
            else {
                var edits = active.edits
                edits.exposure = (reading.exposure * 100).rounded() / 100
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
        updateEdits(selected.subtracting([source.id])) { $0.edits.apply(source.edits, groups: groups) }
    }

    func beginSettings(_ action: Sheet) {
        guard !presenting, WorkspaceKeys.finishEntry(), draft == nil, let active,
              action == .copySettings || (action == .syncSettings && canSync) else { return }
        pendingSettings = (active.id, active.edits, selected)
        sheet = action
    }

    func confirmSettings(_ groups: Set<EditGroup>) {
        guard let pendingSettings, !groups.isEmpty, error == nil else { return }
        guard draft == nil, let active, active.id == pendingSettings.source,
              active.edits == pendingSettings.edits, selected == pendingSettings.selection else {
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
        updateEdits(batch ? selected : [current]) { $0.edits.apply(copied.edits, groups: copied.groups) }
    }

    func applyPrevious() {
        guard develop, !presenting, WorkspaceKeys.finishEntry(), draft == nil, let current, selected == [current],
              let previousPhoto else { return }
        updateEdits([current]) { $0.edits = previousPhoto.edits }
    }

    func neighbor(_ amount: Int) -> Photo? {
        guard let index = visible.firstIndex(where: { $0.id == current }) else { return nil }
        let next = sg_neighbor(index, visible.count, amount)
        return next < 0 ? nil : visible[next]
    }

    func step(_ amount: Int, extend: Bool = false) {
        guard let next = neighbor(amount) else { return }
        select(next, extending: extend)
    }

    func change(_ targets: Set<String>? = nil, answers: [String: Bool]? = nil, _ update: @escaping (inout Photo) -> Void) {
        let ids = targets ?? selected
        let indices = photos.indices.filter { ids.contains(photos[$0].id) }
        var changed = updated(indices, update), skipped = [Skipped]()
        if answers == nil, asksOriginals(indices, changed, then: { [weak self] in self?.change(ids, answers: $0, update) }) { return }
        for (n, i) in indices.enumerated() {
            if let skip = skipProfile(&changed[n], was: photos[i], answers ?? [:]) { skipped.append(skip) }
        }
        saveChanges(at: indices, changed)
        report(skipped)
    }

    private func saveChanges(at indices: [Int], _ changed: [Photo]) {
        guard !indices.isEmpty else { return }
        do {
            let prior = indices.map { photos[$0] }
            try catalogue.save(changed)
            registerUndo(at: indices, prior)
            for (i, p) in zip(indices, changed) {
                if photos[i].edits != p.edits, p.id == current {
                    // Undo, Reset or Paste may replace the underlying crop.
                    // Never reapply a stale guide over that change.
                    if pendingCrop != nil {
                        var priorCrop = p.edits
                        priorCrop.apply(photos[i].edits, groups: [.crop])
                        if priorCrop != p.edits { pendingCrop = nil }
                    }
                    history[p.id] = Array(([photos[i].edits] + (history[p.id] ?? [])).prefix(20))
                }
                if appliedPreset?.photo == p.id { appliedPreset?.follow(p.edits) }
                photos[i] = p
            }
            if case .album(let title) = scope, !photos.contains(where: { $0.albums.contains(title) }) { scope = .all }
            index()
        } catch {
            self.error = error.localizedDescription
            guard let undo, undo.isUndoing || undo.isRedoing else { return }
            // Moving this group back only restores the retry, without writing any photos.
            undo.registerUndo(withTarget: self) { library in
                MainActor.assumeIsolated {
                    library.registerUndo(at: indices, changed)
                    library.undo?.setActionName("")
                }
            }
            undo.setActionName(undo.isUndoing ? "Retry Undo" : "Retry Redo")
        }
    }

    private func registerUndo(at indices: [Int], _ prior: [Photo]) {
        undo?.registerUndo(withTarget: self) { library in
            MainActor.assumeIsolated {
                let restored = zip(indices, prior).map { i, old in
                    library.photos[i].restoringChanges(from: old)
                }
                library.saveChanges(at: indices, restored)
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
        for i in photos.indices {
            let old = photos[i]
            guard let updated = replacements[old.url]?[old.virtualCopy] else { continue }
            if selected.remove(old.id) != nil { selected.insert(updated.id) }
            if lastDevelopID == old.id { lastDevelopID = updated.id }
            if previousDevelopID == old.id { previousDevelopID = updated.id }
            if current == old.id { current = updated.id }
            if draft?.id == old.id { draft = nil }
            history[updated.id] = history.removeValue(forKey: old.id)
            photos[i] = updated
        }
        let remaining = originalIssues.filter { families[$0.key] == nil }
        if remaining.isEmpty && scope == .unavailable { scope = .all }
        showOriginalIssues(remaining)
        index(moved: true)
        if monitor != nil { startMonitoring() }
    }

    /// What the import under way has finished so far.
    @ObservationIgnored private(set) var incoming: (added: [URL], copied: Bool)?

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
                status = ImportReceipt(folder: destination, cancelled: true).text
                return
            }
            incoming = ([], destination != nil)
            var added = 0, skipped = 0
            var failures = [String]()
            var first: Photo?
            defer {
                incoming = nil
                index()
                if let first {
                    clearFilters()
                    scope = .all
                    select(first)
                    startMonitoring()
                }
            }
            for (i, file) in files.enumerated() {
                if Task.isCancelled { break }
                status = "Importing \(i+1) of \(files.count)  ·  \(file.lastPathComponent)"
                do {
                    try await discovery?.validateAddition(file)
                    guard let photo = try await batch.add(file) else { skipped += 1; continue }
                    try await discovery?.validateAddition(file)
                    try Task.checkCancellation()
                    try catalogue.save([photo])
                    photos.append(photo)
                    if first == nil { first = photo }
                    added += 1
                    incoming?.added.append(file)
                    if added == 1 || added % 25 == 0 { index() }
                } catch is CancellationError { break }
                catch { failures.append("\(file.path) · \(error.localizedDescription)") }
            }
            status = ImportReceipt(added: added, skipped: skipped, failed: failures.count, folder: destination, cancelled: Task.isCancelled).text
            if !failures.isEmpty || error != nil {
                error = ([error, status].compactMap { $0 } + failures).joined(separator: "\n")
            }
        }
    }

    private var selectedOriginal: Photo? {
        guard selected.count == 1, let photo = active, selected.contains(photo.id) else { return nil }
        return photo
    }

    var proRAWSelection: Photo? { selectedOriginal.flatMap { $0.proRAWCandidate ? $0 : nil } }
    var profileSelection: Photo? { selectedOriginal.flatMap { $0.profileCamera == nil ? nil : $0 } }

    static var lightroomResources: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.LightroomClassicCC7")
            .flatMap { Bundle(url: $0)?.resourceURL }
    }

    func exportProfileTIFF(_ profile: ExportProfile) {
        guard job == nil, !presenting, draft == nil, let photo = profileSelection,
              photo.exportProfiles.contains(profile) else { return }
        guard let resources = Self.lightroomResources else {
            error = "This export needs Lightroom Classic installed on this Mac."
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Unedited TIFF"
        let detail = switch (profile, photo.profileCamera) {
        case (.importColor, .a7iv): "Applies lens corrections and approximates Lightroom Classic’s default sharpening and colour noise reduction. "
        case (.importColor, _): "Approximates Lightroom Classic’s default sharpening and colour noise reduction. "
        case (.monochrome, .q3): "Approximates the profile’s +8 Clarity at ISO 100–500 and omits it otherwise. "
        case (.monochrome, .gr3): "Approximates the profile’s +8 Clarity at ISO 320–500 and omits it otherwise. "
        case (.monochrome, .canon5d4) where !photo.exportProfiles.contains(.importColor): ""
        case (.monochrome, _): "Approximates the profile’s +8 Clarity. "
        case (.color, _): ""
        }
        let accuracy = switch photo.profileCamera {
        case .canon5d4, .r6, .a7iv:
            (photo.cameraSettings.iso ?? 0) > 1600 ? "Above ISO 1600, results match Lightroom Classic less closely. " : ""
        default: ""
        }
        panel.message = "Uses the \(profile.profileName) profile from Lightroom Classic with As Shot white balance and no exposure change. " +
            "Saves a full-size 16-bit ProPhoto RGB TIFF without your edits or crop. " + detail + accuracy + "Choose a new filename."
        panel.allowedContentTypes = [.tiff]
        panel.nameFieldStringValue = photo.url.deletingPathExtension().lastPathComponent + " \(profile.fileSuffix).tif"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { [self] in
            status = "Exporting \(profile.profileName) TIFF…"
            try await worker.exportProfileTIFF(photo, profile: profile, resources: resources, to: url)
            status = "Exported " + url.lastPathComponent
        }
    }

    func exportUneditedProRAW() {
        guard job == nil, !presenting, draft == nil, let photo = proRAWSelection else { return }
        let panel = NSSavePanel()
        panel.title = "Export Unedited ProRAW TIFF"
        panel.message = "Saves the original iPhone 18 Pro DNG as a 16-bit ProPhoto RGB TIFF " +
            "without your edits or crop. Choose a new filename."
        panel.allowedContentTypes = [.tiff]
        panel.nameFieldStringValue = photo.url.deletingPathExtension().lastPathComponent + "-ProRAW.tif"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { [self] in
            status = "Exporting ProRAW TIFF…"
            try await worker.exportUneditedProRAW(photo, to: url)
            status = "Exported " + url.lastPathComponent
        }
    }

    func export(to folder: URL, options: ExportOptions, openInJPEGmini: Bool = false) {
        let items = selection
        run { [self] in
            let plans = try await worker.planDelivery(items, options: options)
            exporting = Dictionary(plans.flatMap(\.photoIDs).map { ($0, .waiting) }) { first, _ in first }
            // Cancelled or stopped before its turn.
            defer { exporting = exporting.mapValues { _ in .unfinished } }
            var written = 0, skipped = [String](), failures = [String]()
            var rendered = [RenderedJPEG]()
            for (i, plan) in plans.enumerated() {
                try Task.checkCancellation()
                status = "Exporting \(i+1) of \(plans.count)"
                let report = try await worker.deliver(plan, folder: folder, options: options)
                for id in plan.photoIDs { exporting[id] = report.failedIDs.contains(id) ? .unfinished : nil }
                if openInJPEGmini, let jpeg = report.renderedJPEG { rendered.append(jpeg) }
                written += report.written.count
                skipped += report.skipped
                failures += report.failed
            }
            status = "\(written) exported  ·  \(skipped.count) skipped  ·  \(failures.count) failed"
            if !rendered.isEmpty {
                try Task.checkCancellation()
                do {
                    try await JPEGmini.open(rendered)
                    status += "  ·  Sent \(rendered.count) to JPEGmini"
                } catch is CancellationError { throw CancellationError() }
                catch { failures.insert("JPEGmini handoff failed. \(error.localizedDescription)", at: 0) }
            }
            if !failures.isEmpty || !skipped.isEmpty { error = (failures + skipped).prefix(8).joined(separator: "\n") }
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

/// What an import did, in words that say where the photos are now.
struct ImportReceipt {
    var added = 0, skipped = 0, failed = 0
    /// Nothing when the files stay where they are.
    let folder: URL?
    let cancelled: Bool

    var text: String {
        var parts = cancelled ? ["Cancelled."] : []
        if added == 0 { parts.append(folder == nil ? "No photos added." : "No photos copied.") }
        else if let folder { parts.append("\(photoCountLabel(added)) copied to \(folder.lastPathComponent).") }
        else { parts.append("\(photoCountLabel(added)) added. The \(added == 1 ? "file stays where it is" : "files stay where they are").") }
        if skipped > 0 { parts.append("\(photoCountLabel(skipped)) already in the catalogue.") }
        if failed > 0 { parts.append("\(photoCountLabel(failed)) failed.") }
        return parts.joined(separator: " ")
    }

    /// A card pulled out part of the way.
    static func disconnected(_ card: URL, _ progress: (added: [URL], copied: Bool)?) -> String {
        let label = "Card disconnected.", root = card.standardizedFileURL.pathComponents
        // Photos added from a disk in the same import still open.
        let count = progress.map { progress in
            progress.copied ? progress.added.count : progress.added.filter { $0.standardizedFileURL.pathComponents.starts(with: root) }.count
        } ?? 0
        guard let progress, count > 0 else { return label + " Reconnect the card to import from it." }
        let photos = photoCountLabel(count)
        return label + (progress.copied ? " \(photos) copied so far. Reconnect the card to copy the rest."
            : " \(photos) added so far. The files are still on the card, so flowstate can’t open them until you reconnect it.")
    }
}
