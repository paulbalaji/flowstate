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
    case copySettings, syncSettings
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
    private var pendingSettings: (source: Photo.ID, edits: Edits, selection: Set<Photo.ID>)?
    func history(_ key: Photo.ID) -> [Edits]? {
        _ = photos
        return model.history(key)
    }
    var draft: Photo?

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

    var sheet: Sheet? {
        didSet {
            subsetAction = nil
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
        let missing = photos.indices.filter { issues[photos[$0].url] != nil }
        model.offline(missing.filter { $0 < model.count })
        unavailableCount = missing.count
        if scope == .unavailable { refresh() }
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
            let snapshot = photos
            Task { [weak self] in
                let search = await Task.detached(priority: .userInitiated) { PhotoSearch(snapshot) }.value
                guard let self else { return }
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
        worker = Imaging(previews: catalogue.previews, lightroom: lightroom)
        trackedFolders = try catalogue.trackedFolders()
        savedFilters = try catalogue.savedFilters()
        photos = try catalogue.loadUpdated()
        index()
        // Only edited, unfinished references survive an interrupted Add.
        // Resume their checked read before the original audit starts.
        let unfinished = photos.filter(\.needsDetails).map(\.url)
        if !unfinished.isEmpty { ingest(unfinished, destination: nil, photographer: "") }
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

    func index(moved: Bool = false, changed: [Int] = []) {
        let rebuild = moved || folders.indexedCount != photos.count
        if rebuild { folders.update(photos, moved: moved) }
        model.update(photos, at: changed, searchable: searchStarted, folder: folders.folder)
        model.update(photos, at: Array(model.count..<photos.count), searchable: searchStarted, folder: folders.folder)
        if rebuild {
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

    private func saveChanges(at indices: [Int], _ changed: [Photo], retry: PhotoModel.Inverse? = nil) {
        guard !indices.isEmpty else { return }
        do {
            let inverse = try undo.map { _ in try model.inverse(photos, slots: indices) }
            try catalogue.save(changed)
            if let inverse { registerUndo(inverse) }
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
            self.error = error.localizedDescription
            guard let undo, undo.isUndoing || undo.isRedoing,
                  let retry else { return }
            undo.registerUndo(withTarget: self) { library in
                MainActor.assumeIsolated {
                    library.registerUndo(retry)
                    library.undo?.setActionName("")
                }
            }
            undo.setActionName(undo.isUndoing ? "Retry Undo" : "Retry Redo")
        }
    }

    private func registerUndo(_ inverse: PhotoModel.Inverse) {
        undo?.registerUndo(withTarget: self) { library in
            MainActor.assumeIsolated {
                do {
                    let (slots, records) = try library.model.resolve(inverse, in: library.photos)
                    library.saveChanges(at: slots, records, retry: inverse)
                } catch { library.error = error.localizedDescription }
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
        panel.message = photo.needsDetails
            ? "Confirm the file for “\(photo.name)”. Import stopped early, so check the name, size and capture time."
            : "Choose the original file for “\(photo.name)”. Reconnecting verifies the file and updates all virtual copies."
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

    private func addReferences(_ files: [URL], batch: ImportBatch, queue: JobQueue, discovery: FolderDiscovery?) async throws {
        let start = photos.count
        let listed = try await batch.list(files)
        photos.append(contentsOf: listed)
        if let first = listed.first {
            if filter.search.isEmpty {
                clearFilters()
                scope = .all
            }
            index()
            if filter.search.isEmpty { select(first) }
        }
        var changed = [Int]()
        var receipts = OriginalAudit.Receipts()
        var failures = [String]()
        while let key = queue.next(), let file = URL(string: key) {
            status = "Adding \(queue.progress.completed+1) of \(files.count)  ·  \(file.lastPathComponent)"
            do {
                try await discovery?.validateAddition(file)
                guard let i = model.find(PathKey(file.path)), let stamp = photos[i].pendingStamp else {
                    guard try await batch.transfer(file) == nil else { throw Failure("The file became available after scanning. Add it again.") }
                    queue.finish(skipped: 1)
                    continue
                }
                let details = try await viewer.reference(photos[i])
                try await discovery?.validateAddition(file)
                try Task.checkCancellation()
                let photo = details.restoringChanges(from: photos[i])
                try catalogue.save([photo])
                photos[i] = photo
                if draft?.id == photo.id, let pending = draft { draft = details.restoringChanges(from: pending) }
                receipts[file] = (stamp, photo.digest)
                changed.append(i)
                queue.finish(written: 1)
                if queue.progress.refresh { index(changed: changed); changed.removeAll() }
            } catch is CancellationError { break }
            catch { queue.finish(failed: 1); failures.append("\(file.path) · \(error.localizedDescription)") }
        }
        await viewer.finishAdding()
        model.update(photos, at: changed, searchable: searchStarted, folder: folders.folder)
        let discard = (start..<photos.count).filter { i in
            photos[i].needsDetails && (Task.isCancelled || (!photos[i].hasPendingEdits && draft?.id != photos[i].id))
        }
        if !discard.isEmpty {
            let saved = discard.filter { photos[$0].hasPendingEdits }
            if !saved.isEmpty { try catalogue.save(saved.map { photos[$0] }, discardingPending: true) }
            if discard.contains(where: { photos[$0].id == draft?.id }) { draft = nil }
            model.discard(discard)
            let dropped = Set(discard)
            photos = photos.indices.compactMap { dropped.contains($0) ? nil : photos[$0] }
        }
        index(moved: !discard.isEmpty)
        if !receipts.isEmpty { startMonitoring(receipts: receipts) }
        let counts = "\(queue.progress.written) imported  ·  \(queue.progress.skipped) skipped  ·  \(failures.count) failed"
        status = Task.isCancelled ? "Cancelled  ·  " + counts : counts
        if !failures.isEmpty || error != nil {
            error = ([error, status].compactMap { $0 } + failures).joined(separator: "\n")
        }
    }

    func ingest(_ files: [URL], destination: URL?, second: URL? = nil, omitted: Int = 0,
                photographer: String, reviewing: Bool = false) {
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
            guard let destination else {
                let queue = try JobQueue(files.map(\.absoluteString))
                try await addReferences(files, batch: batch, queue: queue, discovery: discovery)
                return
            }
            let backup: ImportBatch?
            var volumes = Set<URL>()
            if let second {
                let sources = Set(files.map { $0.deletingLastPathComponent() })
                volumes = Set(sources.map { (try? $0.resourceValues(forKeys: [.volumeURLKey]).volume) ?? $0 })
                backup = try await ImportBatch(engine: worker, destination: second, photographer: photographer, library: photos)
            } else { backup = nil }
            let separate = try CardImport.checkDrives(destination, second, cards: importCards, sources: volumes)
            let plan = try await batch.plan(files, second: backup)
            var completed = 0
            var added = Set<URL>()
            var failures = plan.failures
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
            // Finish the entire transfer before opening even the first photo.
            // From this point on only the checked copies need to be available.
            var ready = [ImportBatch.Original]()
            for planned in plan.items {
                let file = planned.url
                status = "Copying \(completed + 1) of \(plan.items.count)  ·  \(file.lastPathComponent)"
                do {
                    try Task.checkCancellation()
                    try await discovery?.validateAddition(file)
                    let result = try await batch.copy(planned, second: backup)
                    if let item = result.item, !planned.sidecar { ready.append(item) }
                    failures.append(contentsOf: result.failures)
                } catch is CancellationError { break }
                catch { failures.append("\(file.path) · \(error.localizedDescription)") }
                completed += 1
            }
            let transferFailures = failures.count
            for (i, item) in ready.enumerated() {
                if Task.isCancelled { break }
                let file = item.source
                status = "Opening \(i+1) of \(ready.count)  ·  \(file.lastPathComponent)"
                do {
                    let photo = try await batch.open(item) { [self] photo in
                        try await discovery?.validateAddition(file)
                        try Task.checkCancellation()
                        try catalogue.save([photo])
                        photos.append(photo)
                    }
                    if first == nil { first = photo }
                    added.insert(photo.url)
                    if added.count == 1 || added.count % 25 == 0 { index() }
                } catch is CancellationError { break }
                catch { failures.append("\(file.path) · \(error.localizedDescription)") }
            }
            let notAdded = failures.count - transferFailures
            var changed = await batch.recheck()
            added.subtract(changed)
            if let backup { changed += await backup.recheck() }
            failures += changed.map { "\($0.path) · The checked copy changed or disappeared." }
            let failed = transferFailures + changed.count
            let unchecked = plan.items.count - completed
            let total = await batch.copiedPhotos
            let qualifier = omitted == 0 ? "" : "selected "
            let drives = backup == nil ? "" : (separate ? " on both drives" : " in both folders")
            if Task.isCancelled || unchecked > 0 {
                status = "Cancelled with \(unchecked) files unchecked and \(failed) failed checks."
                for file in plan.items.dropFirst(completed) {
                    failures.append("\(file.url.path) · Cancelled before verification.")
                }
            } else if failed > 0 {
                let reason = failures.first?.components(separatedBy: " · ").last ?? "Check the import report."
                status = "Copy incomplete (\(failed) failed checks, \(added.count) imported) · \(reason)"
            } else {
                let subject = total == 1 ? "1 \(qualifier)photo is" : "All \(total) \(qualifier)photos are"
                var details = [String]()
                if omitted > 0 { details.append("\(omitted) left unselected") }
                if notAdded > 0 { details.append("\(notAdded) could not be added") }
                let note = details.isEmpty ? "" : ", \(details.joined(separator: ", "))"
                status = "\(subject) copied and checked\(drives)\(note)."
            }
            if !separate { status += " flowstate can’t tell whether the drives are separate." }
            if !failures.isEmpty || error != nil {
                error = ([error, status].compactMap { $0 } + failures).joined(separator: "\n")
            }
        }
    }

    static var lightroomResources: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.LightroomClassicCC7")
            .flatMap { Bundle(url: $0)?.resourceURL }
    }

    func export(to folder: URL, options: ExportOptions, openInJPEGmini: Bool = false) {
        let items = selection
        run { [self] in
            let plans = try options.plan(items)
            var written = 0, skippedCount = 0, failed = 0
            var skipped = [String](), failures = [String]()
            var rendered = [RenderedJPEG]()
            for (index, plan) in plans.enumerated() {
                try Task.checkCancellation()
                status = "Exporting \(index + 1) of \(plans.count)"
                let report = try await worker.deliver(plan, folder: folder, options: options)
                if openInJPEGmini, let jpeg = report.renderedJPEG { rendered.append(jpeg) }
                written += report.written.count
                skippedCount += report.skipped.count
                failed += report.failed.count
                skipped += report.skipped.prefix(8 - skipped.count)
                failures += report.failed.prefix(8 - failures.count)
            }
            status = "\(written) exported  ·  \(skippedCount) skipped  ·  \(failed) failed"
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
