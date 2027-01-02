import SwiftUI
import Grain
import GrainZig
import UniformTypeIdentifiers

// A URL alone would drop a virtual copy into a collection as its master.
// Keep the project identity local and retain file URL support for Finder.
struct CollectionItem: Codable, Transferable {
    let id: Photo.ID
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(for: Self.self, contentType: UTType(exportedAs: "com.paulbalaji.flowstate.item", conformingTo: .data))
            .visibility(.ownProcess)
        ProxyRepresentation(exporting: { (item: Self) in item.url }, importing: { (url: URL) in Self(id: PathKey(url.path), url: url) })
    }
}

enum Scope: Hashable, Codable {
    case all, picks, rejects, duplicates, unavailable, updated, rawReview, folder(String), album(String)

    var title: String {
        switch self {
        case .all: "All photos"
        case .picks: "Picked"
        case .rejects: "Rejected"
        case .duplicates: "Duplicates"
        case .unavailable: "Unavailable"
        case .updated: "After update"
        case .rawReview: "Check RAW support"
        case .folder(let path): FolderRow.label(path)
        case .album(let name): name
        }
    }
}

enum Ordering: String, CaseIterable, Codable {
    case added = "Import order", time = "Capture time", rating = "Highest rated"
}

enum Sheet: String, CaseIterable, Identifiable {
    case ingest, classicImport, export, album, credit, time, rename, statistics, findOriginals
    case savePreset, renamePreset, copySettings, syncSettings, smart, snapshot, removePhoto, perspective, panorama, double
    var id: String { rawValue }
}

@MainActor @Observable
final class Library {
    let project: Project
    let viewer: Imaging
    private(set) var worker: Imaging
    private let model: PhotoModel
    private(set) var photos: [Photo]
    private(set) var visible = VisiblePhotos()
    private var visiblePairs = 0
    // Selecting the same photo again is still a choice made during import.
    @ObservationIgnored private var selectionRevision = 0
    private(set) var selectedRange = false
    private var selectedIDs = Set<Photo.ID>()
    var selected: Set<Photo.ID> {
        get { selectedIDs }
        set { setSelection(newValue, keepTyping: false) }
    }
    private func setSelection(_ ids: Set<Photo.ID>, keepTyping: Bool) {
        selectedRange = false
        selectionRevision += 1
        if !keepTyping && ids != selectedIDs { finishTyping() }
        selectedIDs = ids
    }
    @ObservationIgnored var appliedPreset: AppliedPreset?
    @ObservationIgnored var gridPosition: Double?
    var current: Photo.ID? {
        willSet { if newValue != current { finishTyping() } }
        didSet {
            if oldValue != current {
                selectionRevision += 1
                if !develop { delayBuild() }
                if develop || loupe || workspace.full || comparison != nil { gridPosition = nil }
                keepingCandidate = false
                endPreview()
                keyboard.drag = nil
                if masking { masks.close() }
                draft = nil
                // A filter or rating can take the photo away. Its crop is saved once the list has settled.
                if let oldValue, let pendingCrop, undo?.isUndoing != true, undo?.isRedoing != true,
                   let slot = model.find(oldValue), let edits = cropped(photos[slot], with: pendingCrop.edits) {
                    saveCrop(photos[slot], edits, to: pendingCrop.selection, queue: true)
                    DispatchQueue.main.async { [weak self] in
                        if self?.error == nil { self?.retryGesture() }
                    }
                }
                crop.cancelDrag()
                pendingCrop = nil
                if (toolOpen || sampling) && originalOffline { endTools() }
                heldPanel = nil
                opening = nil
                if let matchStatus, status == matchStatus { status = "Ready" }
                matchStatus = nil
                if let current, develop || loupe || workspace.full { opened.insert(current) }
                if let active { readOrientation(of: [active]) }
                heal.clearSelection()
            }
            if develop { recordDevelopPhoto() }
        }
    }
    // Only a deliberate first opening from the grid may change brightness.
    // Loupe, stepping, culling and switching tools count as having seen the photo.
    @ObservationIgnored private var opened = Set<Photo.ID>()
    @ObservationIgnored var opening: Photo.ID?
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

    var canInspect: Bool { current != nil && sg_can_close_up(workspace) }
    var inspecting: Bool { sg_show_close_up(workspace) }
    var closeUpPoint: CGPoint?
    private(set) var workspace = sg_workspace_init() {
        didSet {
            if !workspace.close_up { closeUpPoint = nil }
            heldPanel = nil
            endPreview()
        }
    }
    var develop: Bool { workspace.develop }
    var loupe: Bool { workspace.loupe }
    let heal = HealTool()
    var healing: Bool { workspace.healing }
    var cropTool: Bool { workspace.crop }
    var sampling: Bool { workspace.sampling }
    var clipping: Bool { workspace.clipping }
    var masking: Bool { workspace.masking }
    @ObservationIgnored private(set) lazy var masks = MaskSession(host: self)
    var compare: Bool { workspace.compare }
    var comparison: Compare?
    var keepingCandidate = false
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
        if burstOffer != nil { burstOffer = nil }
        if let comparison { return comparison.send(action, in: self) }
        if originalOffline {
            switch action.editTarget {
            case .active: return true
            case .selection: if develop { return true }
            case .none: break
            }
        }
        switch action {
        case .addTarget: addToTarget(); return true
        case .stack: stackSelection(); return true
        case .unstack: unstack(); return true
        case .toggleStack: if let current { toggleStack(current) }; return true
        case .promote: promote(); return true
        default: break
        }
        if action == .comparePhotos {
            guard let session = Compare(self) else { return false }
            send(.grid)
            comparison = session
            session.focus(1, in: self)
            return true
        }
        if healing && heal.handle(action, in: self) { return true }
        if cropTool {
            switch action {
            case .escape:
                // Stop the drag first. Only then throw the crop away, with a number still being typed.
                if !crop.escape() { endTools() }
                return true
            case .swapCropAspect: crop.swap(); return true
            case .rotate(let turns):
                rotateCrop(turns)
                return true
            default: break
            }
        }
        if masking, masks.handle(action) {
            if action == .renameMask, masks.renaming != nil {
                if workspace.full { send(.full) }
                if !workspace.inspector { send(.inspector) }
            }
            return true
        }
        var next = workspace
        guard sg_workspace_send(&next, action.command) else { return false }
        if cropTool && !next.crop || healing && !next.healing || masking && !next.masking {
            guard keepTool() else { return true }
            next = workspace
            _ = sg_workspace_send(&next, action.command)
        }
        if !next.crop { crop.close() }
        if next.develop && !develop { recordDevelopPhoto() }
        if healing && !next.healing { heal.clearSelection() }
        opening = nil
        if let current, next.develop || next.loupe || next.full {
            if opened.insert(current).inserted, action == .develop { opening = current }
        }
        workspace = next
        if cropTool, let active { readOrientation(of: autoSync ? selection : [active]) }
        if keepingCandidate && !develop && !loupe {
            keepingCandidate = false
            refresh()
        }
        if case .gradient(let radial) = action { masks.arm(radial: radial) }
        else if !masking { masks.close() }
        else if action == .mask, workspace.zoom == 0, active?.edits.masks == nil {
            // At Fit there is nothing to pan. Let the first drag draw straight away.
            masks.arm(radial: false)
        }
        return true
    }

    func zoom(_ scale: Int) {
        sg_set_zoom(&workspace, UInt8(clamping: scale))
    }

    func endTools() {
        pendingCrop = nil
        masks.close()
        heal.clearSelection()
        crop.close()
        sg_end_tools(&workspace)
    }

    // A tonal slider can be dragged while Crop is open. Keep its transient
    // preview separate and merge just the framing into the latest edits.
    // A collection can hide any part of the selection before the crop is saved.
    struct PendingCrop {
        let edits: Edits
        var selection: Set<Photo.ID>
    }
    private var pendingCrop: PendingCrop? { didSet { if pendingCrop == nil, oldValue != nil { forgetCropSteps() } } }
    @ObservationIgnored private(set) lazy var crop = CropSession(library: self)
    var cropEdits: Edits {
        get { pendingCrop?.edits ?? active?.edits ?? Edits() }
        set {
            guard cropTool, current != nil, newValue != cropEdits else { return }
            stepCrop(to: newValue)
        }
    }

    // Until Return, Undo goes back one drag at a time. Afterwards the whole crop is one step.
    @ObservationIgnored private var cropSteps = NSObject()
    @ObservationIgnored private var leaving = false

    private func stepCrop(to edits: Edits) {
        let prior = cropEdits, steps = cropSteps
        guard let current else { return }
        supersedeWaitingEdit(on: current)
        pendingCrop = PendingCrop(edits: edits, selection: pendingCrop?.selection ?? selected)
        before = false
        guard !leaving else { return }
        let alone = startUndoStep()
        defer { if alone { endUndoStep() } }
        undo?.registerUndo(withTarget: steps) { [weak self] steps in
            MainActor.assumeIsolated {
                guard let self, self.cropSteps === steps, self.cropTool else { return }
                self.crop.cancelDrag()
                self.stepCrop(to: prior)
            }
        }
    }

    private func forgetCropSteps() {
        let old = cropSteps
        cropSteps = NSObject()
        guard let undo else { return }
        // Undo of another edit can end the crop. Leave its list alone until it is done.
        if undo.isUndoing || undo.isRedoing { DispatchQueue.main.async { undo.removeAllActions(withTarget: old) } }
        else { undo.removeAllActions(withTarget: old) }
    }

    func rotateCrop(_ turns: Int) {
        guard let active else { return }
        if !cropTool && !sg_sync_selection(workspace, selected.contains(active.id)) {
            transfer(editTargets) { $0.turning(turns) }
            return
        }
        if cropTool { crop.cancelDrag() }
        let result = active.turning(turns, draft: cropTool ? cropEdits : nil)
        if let notice = Preset.transformNotice([(active.name, result.omitted)]) { status = notice }
        else if cropTool { cropEdits = result.edits }
        else { saveCrop(active, result.edits, to: selected, queue: false) }
    }

    /// The style of the glow whose sliders Develop shows.
    var selectedGlow: UInt32 = 0

    var holdingDrag: Bool {
        keyboard.drag != nil || cropTool && crop.drag != nil || masking && masks.dragging || healing && heal.drag != nil
    }

    func cancelHeldDrag() {
        cancelSlider(holdingKeys: true)
        if cropTool { crop.cancelDrag() }
        if masking { masks.cancelDrag() }
        if healing { heal.cancelDrag() }
    }

    @ObservationIgnored var stagedMasks: (id: Photo.ID, before: MaskRecord?, after: MaskRecord?)?

    /// Crop and Heal each take the photo and the panels for themselves.
    var toolOpen: Bool { cropTool || healing }

    /// Saves what the open tool did so far. Only Escape and Cancel throw a crop away. False if it could not be saved.
    @discardableResult
    func keepTool(commitCrop: Bool = true) -> Bool {
        let slider = keyboard.drag != nil && (!presenting || saveFailure != nil)
        guard slider || toolOpen || masking && (masks.dragging || masks.sliding || masks.renaming != nil) else { return true }
        // A command such as Paste can finish a gesture in the same event.
        // Register its edit separately before the command gets its turn.
        let previous = ownUndoStep
        ownUndoStep = true
        defer { ownUndoStep = previous }
        guard WorkspaceKeys.finishEntry() else { return false }
        if slider {
            if stagedMasks == nil, heal.staged == nil, let active {
                finishAdjustment(on: active.id)
                guard draft == nil else { return false }
            }
            keyboard.drag = nil
        }
        if masking {
            masks.finish()
            return error == nil
        }
        if healing {
            if let drag = heal.drag { drag.release() } else { heal.finish(self) }
            return error == nil
        }
        guard cropTool else { return error == nil }
        // Undo of single drags ends here, so the last one needs no step.
        leaving = commitCrop
        crop.release()
        crop.finish()
        leaving = false
        guard commitCrop, let pending = pendingCrop, let active else { return true }
        // The steps go before the saved crop takes their place in Undo.
        pendingCrop = nil
        guard let updated = cropped(active, with: pending.edits) else { return true }
        saveCrop(active, updated, to: pending.selection, queue: false)
        if message == nil, self.active?.edits == updated { return true }
        pendingCrop = pending
        return false
    }

    /// Before leaving the project or quitting.
    func keepEverything() -> Bool {
        if canRetryGesture { retryGesture() }
        return keepCurrentEdit()
    }

    private func keepCurrentEdit() -> Bool {
        // A number counts even if another app has the key window.
        if let entry = keyboard.entry, entry.currentEditor() != nil, entry.window?.makeFirstResponder(nil) != true { return false }
        guard !canRetryGesture else { return false }
        return keepTool()
    }

    @ObservationIgnored private var reconnecting = Set<Photo.ID>()

    private func keepBeforeRelink(_ moving: Set<Photo.ID>) -> Bool {
        // Save open edits against the verified families before changing their keys.
        reconnecting = moving
        defer { reconnecting = [] }
        if !moving.isDisjoint(with: waitingEdits.keys) {
            retryGesture()
            guard !canRetryGesture else { return false }
        }
        guard let active else { return true }
        if !moving.contains(active.id) {
            // Crop keeps the selection it will save to. Heal never syncs repairs.
            let targets = pendingCrop?.selection ?? selected
            guard !healing, canEdit(active), sg_sync_selection(workspace, targets.contains(active.id)),
                  !moving.isDisjoint(with: targets) else { return true }
        }
        guard keepCurrentEdit(), draft == nil else { return false }
        if cropTool { endTools() }
        return true
    }

    private func cropped(_ photo: Photo, with pending: Edits) -> Edits? {
        var updated = photo.edits
        updated.restoreCrop(pending)
        return updated == photo.edits ? nil : updated
    }

    private func saveCrop(_ photo: Photo, _ edits: Edits, to targets: Set<Photo.ID>, queue: Bool) {
        savingGesture = true
        defer { savingGesture = false }
        // Like a slider release, use Auto Sync when the gesture is committed. Retries keep the resulting edits.
        if targets.count > 1 && sg_sync_selection(workspace, targets.contains(photo.id)) && issue(for: photo) != .offline {
            apply(edits, raw: photo.isRaw, to: targets, from: photo, queue: queue)
        } else if queue {
            waitingEdits[photo.id] = edits
        } else {
            change([photo.id], editsOnly: issue(for: photo) != .offline) { $0.edits = edits }
        }
    }

    func finishAdjustment(on id: Photo.ID) {
        guard let active, active.id == id, let draft, draft.id == id else { return }
        before = false
        saveGesture(active, draft.edits)
        // The save can resolve a relative RAW balance that was held in the draft.
        if reconnecting.isEmpty || self.active?.edits == resolvingBalance(draft).edits || canRetryGesture { self.draft = nil }
    }

    // A gesture already in progress needs only the project. A drive can
    // disappear before release, even while a draft pauses the monitor.
    func saveGesture(_ photo: Photo, _ edits: Edits, removingLastSample: Bool = false) {
        guard edits != photo.edits else { return }
        savingGesture = true
        defer { savingGesture = false }
        if issue(for: photo) == .offline { change([photo.id]) { $0.edits = edits } }
        else { commit(photo, edits, gesture: true, removingLastSample: removingLastSample) }
    }

    // Keep the actual edits for each photo, including Auto Sync recipients.
    // A retry must not depend on the current collection, selection or tool.
    @ObservationIgnored private var savingGesture = false
    private var waitingEdits = [Photo.ID: Edits]()
    var canRetryGesture: Bool { !waitingEdits.isEmpty }

    private func supersedeWaitingEdit(on id: Photo.ID) {
        guard waitingEdits[id] != nil else { return }
        // Auto Sync owns one gesture. Never replay just its other photos.
        waitingEdits.removeAll()
        error = nil
    }

    func retryGesture() {
        guard canRetryGesture else { return }
        let slots = model.positions(Set(waitingEdits.keys))
        guard slots.count == waitingEdits.count else {
            error = "A photo is no longer in this project."
            return
        }
        error = nil
        let changed = updated(slots) { photo in
            if let edits = waitingEdits[photo.id] { photo.edits = edits }
        }
        savingGesture = true
        defer { savingGesture = false }
        saveChanges(at: slots, changed, editsOnly: true)
    }

    func cropPreview(_ photo: Photo, showFullFrame: Bool = false) -> Photo {
        var item = previewPhoto(photo)
        if let heldPanel, photo.id == current {
            item.edits = withoutPanel(heldPanel, item.edits)
        }
        guard cropTool, photo.id == current else { return item }
        if let pendingCrop { item.edits.restoreCrop(pendingCrop.edits) }
        if showFullFrame { item.edits.showWholePhoto() }
        return item
    }

    var exportPresetAction: ExportPresets.Action? {
        didSet {
            sheetField?.cancel()
            sheetField = exportPresetAction == .save || exportPresetAction == .rename ? WorkspaceKeys.Typing(keyboard) : nil
        }
    }

    var subsetAction: SettingsSubsets.Action? {
        didSet {
            if case .name = subsetAction { sheetField = WorkspaceKeys.Typing(keyboard) }
            else if case .name = oldValue { sheetField?.cancel(); sheetField = nil }
        }
    }
    private(set) var copied: (source: Photo, groups: Set<EditGroup>)?
    func history(_ key: Photo.ID) -> [Edits]? {
        _ = photos
        return model.history(key)
    }
    let keyboard = WorkspaceKeys.Focus()
    // Only the two pictures read this. A slider draft can become an edit when
    // its control loses focus, so a preset must never be a draft itself.
    enum Choice {
        case preset(Preset), profile(Profile), grain(GrainType)

        func matches(_ other: Choice) -> Bool {
            switch (self, other) {
            case let (.preset(a), .preset(b)): a.id == b.id
            case let (.profile(a), .profile(b)): a == b
            case let (.grain(a), .grain(b)): a == b
            default: false
            }
        }
    }

    @ObservationIgnored private var pointerChoice: Choice?
    @ObservationIgnored private(set) var dwell: Task<Void, Never>?
    @ObservationIgnored private var resumeHover = ContinuousClock.now
    private var trial: Photo?
    private(set) var presetTrial: PresetTrial?
    private(set) var appliedTrial: PresetTrial?

    var canTryPreset: Bool {
        !presenting && comparison == nil && job == nil && !searchPending && !selected.isEmpty &&
            !toolOpen && !masking && !sampling && draft == nil && keyboard.drag == nil && heldPanel == nil
    }

    func tryPreset(_ preset: Preset? = nil) {
        guard canTryPreset, WorkspaceKeys.finishEntry(), canTryPreset else { return }
        let items = model.positions(selected, visible: true).map { visible[$0] }
        guard !items.isEmpty else { return }
        endPreview()
        appliedTrial = nil
        presetTrial = PresetTrial(items, hidden: PhotoCount(items.flatMap { hidden(behind: $0.id) }), viewer: viewer, issues: originalIssues, preset: preset)
    }

    func pinPreset(_ preset: Preset?) {
        cancelDwell()
        presetTrial?.choose(preset)
    }

    func applyTrial() {
        guard let session = presetTrial, session.summary.can_apply, let preset = session.pinned,
              pointerChoice == nil, error == nil, job == nil, !searchPending, !session.checking else { return }
        // A drive that says nothing leaves Try open, and Esc still closes it.
        let positions = session.positions
        session.checking = true
        Task { [weak self] in
            let stamps = await session.currentStamps(at: positions)
            session.checking = false
            guard let self, !closed, presetTrial === session, session.pinned?.reading == preset.reading,
                  session.positions == positions else { return }
            // The key press is long over. Its Undo step must not join whatever comes next.
            let previous = ownUndoStep
            ownUndoStep = true
            defer { ownUndoStep = previous }
            applyTrial(session, preset, stamps)
        }
    }

    private func applyTrial(_ session: PresetTrial, _ preset: Preset, _ stamps: [FileStamp?]) {
        guard session.summary.can_apply, pointerChoice == nil, error == nil, job == nil, !searchPending else { return }
        var slots = [Int](), changes = [Photo](), outdated = Set<Photo.ID>()
        for (index, stamp) in zip(session.positions, stamps) {
            let shown = session.items[index], change = session.plan[index]
            // The original can change or go away while the monitor waits for Try to close.
            guard selected.contains(shown.id), model.find(shown.id, visible: true) != nil, let slot = model.find(shown.id),
                  photos[slot].edits == shown.edits, photos[slot].digest == shown.digest, photos[slot].url == shown.url,
                  issue(for: shown) == nil, canEdit(photos[slot]), stamp == change.stamp else {
                outdated.insert(shown.id)
                continue
            }
            var photo = photos[slot]
            photo.edits = change.edits
            slots.append(slot)
            changes.append(photo)
        }
        guard outdated.isEmpty else { session.outdated(outdated); return }
        let previous = active
        saveChanges(at: slots, changes, editsOnly: true)
        guard error == nil else { return }
        if let previous, let edited = changes.first(where: { $0.id == previous.id }) {
            appliedPreset = AppliedPreset(preset: preset.id, photo: edited.id, before: previous.edits)
            appliedPreset?.follow(edited.edits)
        }
        let unread = session.items.indices.filter { session.plan[$0].skip == .unread && !session.excluded.contains(session.items[$0].id) }
        if !unread.isEmpty { readOrientation(of: unread.map { session.items[$0] }) }
        let applied = session.excluded.isEmpty
            ? session.transformNotice ?? "Applied \(preset.name) to \(PhotoCount(changes).label)."
            : "Applied to \(PhotoCount(changes).photos.formatted()) of \(session.total.photos.formatted()) · \(count(session.excluded).photos.formatted()) left out"
                + (session.transformNotice.map { " · " + $0 } ?? "")
        reportSkipped(session.count(.offline, .unreadable), unread: PhotoCount(unread.map { session.items[$0] }),
                      after: applied)
        appliedTrial = session
        endTrial()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            if self?.appliedTrial === session { self?.appliedTrial = nil }
        }
    }

    private func endTrial() {
        guard let session = presetTrial else { return }
        session.close()
        presetTrial = nil
        endPreview()
    }

    private func cancelDwell() {
        dwell?.cancel()
        dwell = nil
        pointerChoice = nil
    }

    func endPreview() {
        cancelDwell()
        if trial != nil { trial = nil }
        if presetTrial?.temporary != nil { presetTrial?.choose(nil, temporary: true) }
    }

    func endKeyboardPreview() {
        if pointerChoice == nil { endPreview() }
    }

    func suspendHover() {
        endPreview()
        resumeHover = .now + .milliseconds(140)
    }

    func hover(_ choice: Choice, inside: Bool = true) {
        guard inside else {
            guard pointerChoice?.matches(choice) == true else { return }
            guard presetTrial != nil else { endPreview(); return }
            // The next row takes over before the whole grid goes back to the preset it keeps.
            cancelDwell()
            dwell = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                self?.endPreview()
            }
            return
        }
        guard ContinuousClock.now >= resumeHover, NSEvent.pressedMouseButtons == 0, let photo = active else { return }
        if presetTrial == nil { endPreview() } else { cancelDwell() }
        pointerChoice = choice
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            guard let self, !Task.isCancelled, NSEvent.pressedMouseButtons == 0,
                  current == photo.id, active?.digest == photo.digest else { return }
            show(choice)
        }
    }

    func preview(_ choice: Choice) {
        if presetTrial == nil { endPreview() } else { cancelDwell() }
        show(choice)
    }

    private func show(_ choice: Choice) {
        if let presetTrial, case .preset(let preset) = choice {
            presetTrial.choose(preset, temporary: true)
            return
        }
        guard develop, !before, !toolOpen, !presenting, draft == nil, keyboard.drag == nil, heldPanel == nil,
              var photo = active, canEdit(photo) else { return }
        switch choice {
        case .profile(let profile): photo.edits.profile = profile
        case .grain(let type): photo.edits.grainType = type
        case .preset(let preset): photo.edits = preset.applying(to: photo).edits
        }
        trial = photo
    }

    func previewEdits(for photo: Photo) -> Edits? {
        guard let trial, trial.id == photo.id, trial.digest == photo.digest, current == photo.id,
              !presenting, !toolOpen, draft == nil, heldPanel == nil else { return nil }
        return trial.edits
    }

    // Menus care only when a drag starts or ends.
    private(set) var drafting = false
    // The original is read for Noise as soon as a drag needs it.
    private(set) var draftMixed = false
    @ObservationIgnored weak var developSurface: PhotoSurface?
    var draft: Photo? {
        didSet {
            if oldValue?.digest != draft?.digest, draft == nil || draft?.edits.masks != nil {
                viewer.trackBrushDrag(job == nil && !conserveMemory ? draft?.digest : nil)
            }
            if (oldValue == nil) != (draft == nil) { drafting = draft != nil }
            let mixed = draft?.edits.cameraNoise.mixed == true
            if mixed != draftMixed { draftMixed = mixed }
            if draft == nil { heal.staged = nil }
            if draft != nil || oldValue != nil { developSurface?.stage(draft, in: self) }
        }
    }

    struct SliderDrag {
        let id = UUID()
        let before: Bool
        var crop: PendingCrop?
        let repair: sg_repair, threshold: Double
        let brush: (size: Double, feather: Double, flow: Double)
        var cancelled = false
        /// Ends it like letting go of the button, for a release that never arrives.
        let release: @MainActor () -> Void
    }

    func beginSlider(release: @escaping @MainActor () -> Void = {}) -> UUID {
        endPreview()
        let drag = SliderDrag(before: before, crop: pendingCrop, repair: heal.brush, threshold: heal.threshold,
                              brush: (masks.brush.size, masks.brush.feather, masks.brush.flow), release: release)
        keyboard.drag = drag
        return drag.id
    }

    /// Whatever the same event does next is an Undo step of its own.
    func releaseDrag() {
        let previous = ownUndoStep
        ownUndoStep = true
        defer { ownUndoStep = previous }
        if let drag = keyboard.drag { drag.release() }
        else if holdingDrag { keepTool(commitCrop: false) }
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
        masks.cancelSlider()
        (heal.brush, heal.threshold) = (drag.repair, drag.threshold)
        (masks.brush.size, masks.brush.feather, masks.brush.flow) = drag.brush
        if cropTool {
            crop.cancelDrag()
            pendingCrop = drag.crop
        }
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
    var classicPlan: ClassicImport?
    var classicDone = false
    var classicProgress = 0
    var originalSearch: OriginalSearch?
    func currentSearch(_ search: OriginalSearch) -> OriginalSearch? {
        search.current(in: photos, model: model)
    }
    /// A question or message, also in front of Import and Export.
    var question: Bool { presetTrial != nil || upgrade != nil || originalSearch != nil || replacement != nil }
    var asking: Bool { question || error != nil }
    var presenting: Bool { asking || sheet != nil }

    // Only a dialogue covers the workspace and captures the selection.
    var onTransferPage: Bool { sheet == .ingest || sheet == .export }
    var dialogue: Sheet? { onTransferPage ? nil : sheet }
    var removedFromExport = [Photo.ID]()
    var canUndoRemoval: Bool { sheet == .export && !asking && exportSummary == nil && !removedFromExport.isEmpty }
    func undoRemoval() {
        guard canUndoRemoval, let id = removedFromExport.last else { return }
        guard let index = visibleIndex(id) else {
            error = "This photo is no longer visible. Check the filters in Library."
            return
        }
        select(visible[index], extending: true)
        if selected.contains(id) { removedFromExport.removeLast() }
    }
    @ObservationIgnored private var returnTo: Sheet?

    func discardGesture() {
        waitingEdits.removeAll()
        cancelPresentation()
    }

    func copyError() {
        guard let error else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(error, forType: .string)
    }

    func confirmError() {
        if saveFailure != nil { retrySave() }
        else if canRetryGesture { retryGesture() }
        else { cancelPresentation() }
    }

    func cancelPresentation() {
        if error != nil {
            // Clicking outside the message or pressing Escape isn't consent to lose an edit.
            guard saveFailure == nil, !canRetryGesture else { return }
            error = nil
            // UndoManager has finished moving each failed group to the other stack.
            while undo?.redoActionName == "Retry Undo" { undo?.redo() }
            while undo?.undoActionName == "Retry Redo" { undo?.undo() }
        } else if replacement != nil { replacement = nil }
        else if originalSearch != nil { originalSearch = nil }
        else if subsetAction != nil { subsetAction = nil }
        else if exportPresetAction != nil { exportPresetAction = nil }
        else if upgrade != nil { dismissUpgrade() }
        else if presetTrial != nil { endTrial() }
        else if sheet == .classicImport { closeClassic() }
        else if sheet == nil, exportSummary != nil { unreadExports.removeLast() }
        else if let previous = returnTo, job == nil {
            sheet = previous
            returnTo = nil
        }
        else { sheet = nil }
    }

    /// The photos a dialogue was opened with. Subject can finish behind it, so their edits can be old.
    private var whenOpened = (photos: [Photo](), source: Photo?.none)
    /// What a dialogue acts on: those photos as they are now.
    var sheetSelection: [Photo] { whenOpened.photos.compactMap { photoAtPath($0) } }
    var sheetSource: Photo? { whenOpened.source.flatMap { photoAtPath($0) } }
    /// Sync leaves these white balances alone, as the dialogue said when it opened.
    var sheetPendingBalance: Set<Photo.ID> { Set(whenOpened.photos.filter(\.pendingBalance).map(\.id)) }

    // Add replaces a temporary digest when it finishes reading a listed photo.
    private func photoAtPath(_ photo: Photo) -> Photo? { model.find(photo.id).map { photos[$0] } }
    private var sheetRevision: Int?

    func confirmProjectChange() -> Bool {
        let revision = sheetRevision
        sheet = nil
        do {
            guard project.saves.revision == revision else {
                throw Failure("The project changed. Check the photos and try again.")
            }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    var sheetTargets: Set<Photo.ID> { Set(whenOpened.photos.map(\.id)) }

    private(set) var editingSnapshot: Photo.Snapshot?
    private(set) var sheetField: WorkspaceKeys.Typing?
    var sheet: Sheet? {
        didSet {
            // A result belongs to one visit, including when the shortcut starts a new visit here.
            if oldValue == .export {
                exportPresetAction = nil
                viewedExport = nil
                exportAsked = false
                removedFromExport = []
            }
            if oldValue != sheet {
                returnTo = (oldValue == .ingest && sheet == .export || oldValue == .export && sheet == .ingest) ? oldValue : nil
            }
            if sheet != nil { burstOffer = nil }
            subsetAction = nil
            // Capture the selection only after committing the active tool.
            if sheet != nil, !keepTool() {
                sheet = nil
                return
            }
            keyboard.opening?.cancel()
            switch sheet {
            case .album, .smart, .rename, .savePreset, .renamePreset, .snapshot: sheetField = WorkspaceKeys.Typing(keyboard)
            default: sheetField = nil
            }
            sheetRevision = sheet == .removePhoto || sheet == .findOriginals ? project.saves.revision : nil
            // An import or a menu command can change the selection behind a dialogue.
            switch sheet {
            case .snapshot, .removePhoto, .savePreset:
                whenOpened = (active.map { [$0] } ?? [], active)
            case .album, .credit, .time, .findOriginals, .copySettings, .syncSettings, .perspective, .panorama, .double:
                whenOpened = (selection, active)
            default:
                whenOpened = ([], nil)
            }
            if sheet == .export, exportDraft == nil, exportSummary == nil, exportProgress == nil { exportDraft = ExportDraft() }
            if let sheetSource { readOrientation(of: [sheetSource]) }
            if sheet == nil { editingPreset = nil }
            if sheet != .double { double?.close(); double = nil }
            if sheet != .export { exportNotice = nil; exportAsked = false }
            if sheet == .ingest, importDraft == nil || offeredCard != nil || !reviewAdditions.isEmpty || !droppedFiles.isEmpty {
                importDraft?.probing?.cancel()
                importDraft = ImportDraft(keyboard: keyboard)
            }
            if sheet == .ingest { importDraft?.opened(in: self) }
            else { reviewAdditions = [] }
            if sheet != .findOriginals { reviewingMoves = false; locatingFolder = nil }
        }
    }
    var double: DoubleSession?
    var trackedFolders: [URL]
    var offlineFolders = [URL]()
    var scanningFolders = false
    var newPhotos = [URL]()
    var possibleMoves = [Photo]()
    var reviewAdditions = [URL]()
    var locatingFolder: URL?
    var reviewingMoves = false
    // The draft belongs to this project until the files are accepted or the source changes.
    var importDraft: ImportDraft?
    var droppedFiles = [URL]()
    var recentSources = [URL]()
    func discardImport() {
        importDraft?.probing?.cancel()
        importDraft = nil
        droppedFiles = []
        offeredCard = nil
        if job == nil { importCards.removeAll() }
        if sheet == .ingest { sheet = nil }
    }
    var offeredCard: URL?
    var importCards = Set<URL>()
    /// The photos of the last export that have no file yet.
    private(set) var exporting = [Photo.ID: ExportMark]()
    private(set) var exportOutcomes = [Photo.ID: ExportOutcome]()
    /// The photos of the last import that would make a stack or join one. Gone with the next action, not when
    /// something in the background updates the grid.
    private(set) var burstOffer: (photos: [Photo.ID], earlier: [Photo.ID], label: String)?
    private var driveWait = DriveWait()
    var waitingForDrive: String? { job == nil ? nil : driveWait.message }
    /// Stop was clicked and the job has yet to end. Its report follows, however long that takes.
    private(set) var stopping = false
    /// What the job has finished so far, in case its drive never lets it report.
    @ObservationIgnored private var completed: (() -> (count: String, files: [String]))?
    var progressMessage: String {
        if stopping { return "Stopping…" }
        if let waitingForDrive { return waitingForDrive }
        guard !reportedMissing.isEmpty, saveFailure == nil, !canRetryGesture else { return status }
        return status + (project.saves.hasPendingChanges ? " Saving…" : " Your edits are saved.")
    }

    @ObservationIgnored private var showingImportReceipt = false

    private func reportImport(_ receipt: ImportReceipt) {
        status = receipt.text
        weigh([receipt.added, receipt.skipped, receipt.failed].filter { $0.files > 0 }.map(\.label))
        showingImportReceipt = !receipt.cancelled && receipt.failed.files == 0 && receipt.added.files > 0
    }

    func clearImportReceipt() {
        if showingImportReceipt { status = "Ready" }
    }

    var status = "Ready" {
        didSet {
            heavyNumbers = []
            givenUp = nil
            showingImportReceipt = false
            exportedFolder = nil
            reportedMissing = []
            settingsNotice = nil
            skippedEdit = false
            statusIsAboutEdit = editing
            if !editing { otherStatus = status }
        }
    }
    /// The numbers of a finished import or export in `status`. They carry more weight on the line than its words.
    private(set) var heavyNumbers = [Range<String.Index>]()
    /// Each phrase starts with its number, and they come in this order.
    private func weigh(_ phrases: [String]) {
        var rest = status.startIndex
        heavyNumbers = phrases.compactMap { phrase in
            // 1 photo is no part of 21 photos.
            guard let place = status.range(of: "(?<![\\d,.])" + NSRegularExpression.escapedPattern(for: phrase), options: .regularExpression,
                                           range: rest..<status.endIndex),
                  let end = status[place].firstIndex(of: " ") else { return nil }
            rest = place.upperBound
            return place.lowerBound..<end
        }
    }
    /// Undo and Redo take back what such a message says, so it goes with them. Anything else on the line stays.
    @ObservationIgnored private var skippedEdit = false
    @ObservationIgnored private var statusIsAboutEdit = false
    @ObservationIgnored private var otherStatus = "Ready"
    @ObservationIgnored private var editing = false

    /// Whatever the line says in the same moment is about this edit.
    private func edited() {
        guard !editing else { return }
        editing = true
        DispatchQueue.main.async { [weak self] in self?.editing = false }
    }
    /// Takes `said` off the line, unless something else is there by now. An export that is still running shows how far it is again.
    private func unsay(_ said: String) {
        if status == said { status = job == nil ? "Ready" : otherStatus }
    }
    /// Find Exported Edit says this about one photo only.
    @ObservationIgnored var matchStatus: String?
    private(set) var upgrade: Project.Upgrade?
    @ObservationIgnored private var pendingBalances = [String: Set<Int>]()
    @ObservationIgnored private var unorientedCopies = [URL: [Int]]()

    private func dismissUpgrade() {
        do {
            // The previous version’s position is reachable only through this notice.
            savePosition()
            try project.saves.submit("the project update") { try $0.dismissUpgrade() }
            upgrade = nil
        } catch { self.error = error.localizedDescription }
    }

    func showUpdated() {
        let show = upgrade?.count ?? 0
        dismissUpgrade()
        guard upgrade == nil, show > 0 else { return }
        send(.grid)
        clearFilters()
        scope = .updated
    }

    private func resolvingBalance(_ photo: Photo) -> Photo {
        guard photo.pendingBalance, let frame = viewer.engine.frame(photo.digest) else { return photo }
        var resolved = photo
        resolved.resolveBalance(frame.asShotWhite)
        return resolved
    }

    private func trackBalance(_ photo: Photo, replacing old: Photo, at slot: Int) {
        if old.pendingBalance, !photo.pendingBalance || photo.digest != old.digest {
            pendingBalances[old.digest]?.remove(slot)
            if pendingBalances[old.digest]?.isEmpty == true { pendingBalances[old.digest] = nil }
        }
        if photo.pendingBalance { pendingBalances[photo.digest, default: []].insert(slot) }
    }

    private func indexPendingBalances() {
        pendingBalances = Dictionary(grouping: photos.indices.filter { photos[$0].pendingBalance }) { photos[$0].digest }.mapValues(Set.init)
    }

    private func resolveBalances(for digest: String) throws {
        guard !closed, let frame = viewer.engine.frame(digest), let slots = pendingBalances[digest]?.sorted() else { return }
        let changes = updated(slots) { $0.resolveBalance(frame.asShotWhite) }
        try save(changes)
        for (i, photo) in zip(slots, changes) { photos[i] = photo }
        pendingBalances[digest] = nil
        index(changed: slots)
    }

    // The original audit runs at open and when drives return. Never decode on the UI thread.
    func resolveBalances() async throws {
        for digest in pendingBalances.keys {
            try Task.checkCancellation()
            guard let slot = pendingBalances[digest]?.first(where: { issue(for: photos[$0]) == nil }) else { continue }
            if try await viewer.prepareEngine(photos[slot]) == .ready {
                try Task.checkCancellation()
                try resolveBalances(for: digest)
            }
        }
    }
    enum ErrorButton { case discard, confirm }
    var errorButton: ErrorButton?
    private var message: String?
    var saveFailure: String? { project.saves.failure }
    private var finishingPress = false
    var error: String? {
        get { finishingPress ? message : saveFailure ?? message }
        set { message = newValue; errorButton = nil; openReports.removeAll() }
    }

    @ObservationIgnored var createAfterRetry: (() -> Void)?

    func retrySave() {
        error = nil
        retryGesture()
        project.saves.retry()
        if let createAfterRetry, error == nil {
            self.createAfterRetry = nil
            createAfterRetry()
        }
    }

    private func save(_ changes: [Photo]) throws {
        guard let first = changes.first else { return }
        try project.saves.submit(first.name, finishingGesture: savingGesture || finishingPress) { try $0.save(changes) }
    }
    @ObservationIgnored var monitor: OriginalMonitor?
    private(set) var originalIssues = [URL: OriginalIssue]()
    private(set) var unavailableCount = PhotoCount.zero
    var checkingOriginals = false
    private(set) var originalRevision = 0

    // Retry a preview when its original comes back, not on every check while
    // it is still unavailable.
    func revision(for photo: Photo) -> Int { issue(for: photo) == nil ? originalRevision : 0 }

    func issue(for photo: Photo) -> OriginalIssue? { reconnecting.contains(photo.id) ? nil : originalIssues[photo.url] }

    var originalOffline: Bool { active.flatMap(issue(for:)) == .offline }

    /// Goes by the last check. A drive can take for ever to answer.
    private func canEdit(_ photo: Photo) -> Bool {
        // Saving a gesture needs only the catalogue, even while RAW white balance awaits the original.
        if reconnecting.contains(photo.id) { return true }
        let issue = issue(for: photo)
        return issue != .offline && viewer.canEdit(photo, issue: issue)
    }

    @ObservationIgnored var presence = OriginalPresence()
    @ObservationIgnored private var editCheck = 0
    private var reportedMissing = Set<URL>()
    @ObservationIgnored private var settingsNotice: String?

    func applyDNGUpdates(_ updates: [URL: OriginalAudit.Update]) async throws -> Bool {
        guard !updates.isEmpty else { return false }
        let updates = await Project.Saves.verifiedDNG(updates)
        guard !closed, !Task.isCancelled else { return false }
        let slots = photos.indices.filter { updates[photos[$0].url] != nil }
        let changes = try project.saves.dng(updates, for: slots.map { photos[$0] })
        guard !changes.isEmpty else { return false }
        let changed = zip(slots, changes).contains { photos[$0].digest != $1.digest }
        for (slot, photo) in zip(slots, changes) {
            moveUnread(photos[slot], to: photo)
            photos[slot] = photo
        }
        if changed {
            indexPendingBalances()
            index(changed: slots)
        }
        return changed
    }

    func showOriginalIssues(_ issues: [URL: OriginalIssue], complete: Bool = true) {
        // The drive can return between the edit and the very first audit.
        if complete, !reportedMissing.isEmpty, reportedMissing.allSatisfy({ issues[$0] != .offline }) {
            if let settingsNotice { edited(); status = settingsNotice }
            else { unsay(status) }
        }
        // A drive can go offline and return during one edit, while the
        // monitor is paused. Retry provisional RAW frames even then.
        originalRevision &+= 1
        defer { if complete { queueUnread() } }
        guard issues != originalIssues else { return }
        // Finish while the tool still owns its source and can read the draft.
        if let active, issues[active.url] == .offline, !originalOffline, keepTool() { endTools() }
        // Loupe can hold a picture that was only good enough while the drive was away.
        for photo in photos where originalIssues[photo.url] == .offline && issues[photo.url] == nil { viewer.discardLoupe(photo) }
        originalIssues = issues
        // What was read from a file that is not the original doesn't count.
        for slot in photos.indices where photos[slot].orientationRead != nil {
            guard let issue = issues[photos[slot].url], issue != .offline else { continue }
            photos[slot].forgetOrientation()
            if copied?.source.id == photos[slot].id { copied?.source.forgetOrientation() }
        }
        // A drive that is back can answer now.
        if monitor != nil { readOrientations() }
        indexAvailability()
        if scope == .unavailable { refresh() }
    }

    /// A drag of Noise that can't change the photo without its drive. Nobody saw its value, so it
    /// goes back as with Escape. The monitor only looks after a drag.
    func losesOriginal(_ photo: Photo) {
        guard let draft, draft.id == photo.id, draft.edits.cameraNoise != active?.edits.cameraNoise, !originalOffline else { return }
        cancelSlider(holdingKeys: true)
        showOriginalIssues(originalIssues.merging([photo.url: .offline]) { $1 }, complete: false)
    }

    private func indexAvailability() {
        let issues = originalIssues
        let missing = photos.indices.filter { issues[photos[$0].url] != nil }
        model.offline(missing.filter { $0 < model.count })
        unavailableCount = PhotoCount(files: missing.count, pairs: folders.pairs.values.count { pair in
            guard let raw = model.find(pair.raw), let jpeg = model.find(pair.jpeg) else { return false }
            return issues[photos[raw].url] != nil && issues[photos[jpeg].url] != nil
        })
    }

    func shootingSettings(_ photo: Photo) -> String {
        var settings = photo.cameraSettings
        if photo.isRaw, engineFrame(previewPhoto(photo))?.isoWarning != nil { settings.iso = nil }
        return settings.display
    }

    // Reading the revision updates the sliders when a photo finishes loading.
    func engineFrame(_ photo: Photo) -> EngineFrame? {
        _ = originalRevision
        return photo.isRaw ? viewer.engine.frame(photo.digest) : nil
    }

    // The photo on the stage, if it is a RAW. A new original
    // status starts another attempt, such as after a drive returns.
    struct EngineRequest: Equatable {
        let photo: Photo.ID
        let digest: String
        let issue: OriginalIssue?
        let colour: RawColour
        /// The first use of Noise needs the original again, the next ones don't.
        let mixed: Bool
    }
    var engineRequest: EngineRequest? {
        guard comparison == nil, develop || (loupe && !stepping), let photo = active, photo.isRaw, !photo.needsDetails else { return nil }
        return EngineRequest(photo: photo.id, digest: photo.digest, issue: issue(for: photo), colour: photo.edits.rawColour,
                             mixed: draftMixed || photo.edits.cameraNoise.mixed)
    }
    // Nil while preparing.
    // With a camera frame on show, only its noise is still being worked on.
    private(set) var engineState: (request: EngineRequest, state: EngineState?, savedProfile: Bool, cleaning: Bool)?

    func prepareEngine() async {
        guard let request = engineRequest, let photo = draftMixed ? draft : active else {
            engineState = nil
            return
        }
        let cleaning = viewer.engine.frame(photo.digest) != nil
        // The photo stays as it is meanwhile. Say so only if that takes a moment.
        if !cleaning { engineState = (request, nil, false, false) }
        let sign = cleaning ? Task {
            try await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled, engineRequest == request { engineState = (request, nil, false, true) }
        } : nil
        defer { sign?.cancel() }
        do {
            if viewer.hasEngineFrame(photo) {
                try resolveBalances(for: photo.digest)
                engineState = nil
                return
            }
            // Let quick steps through the filmstrip pass without starting work.
            try await Task.sleep(for: .milliseconds(200))
            let state = try await viewer.prepareEngine(photo)
            let saved = state == .offline ? await viewer.showsProfile(photo) : false
            try Task.checkCancellation()
            guard engineRequest == request else { return }
            if state == .ready { try resolveBalances(for: photo.digest) }
            sign?.cancel()
            engineState = (request, state, saved, cleaning)
            originalRevision &+= 1
        } catch is CancellationError { return }
        catch { self.error = error.localizedDescription }
    }

    var job: Task<Void, Never>? {
        didSet {
            (stopping, completed) = (false, nil)
            checkCopies()
        }
    }
    @ObservationIgnored private var folders: FolderIndex
    var originalFolders: Set<URL> { folders.originalFolders(photos) }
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
            if scope != oldValue { closeUpPoint = nil; endTrial(); burstOffer = nil; model.appendNew(false) }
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

    func photoCount(in folder: String) -> PhotoCount { folders.count(folder, recursive: includeSubfolders) }

    func toggleFolder(_ path: String) {
        folders.toggle(path)
        folderRows = folders.rows(recursive: includeSubfolders)
    }

    private(set) var savedFilters: [SavedFilter]
    @ObservationIgnored private var searchStarted = false
    var searchPending: Bool { !filter.search.isEmpty && model.search == nil }
    var filter = SavedFilter(name: "") {
        didSet {
            burstOffer = nil
            if searchPending && !searchStarted { startSearch() }
            refresh()
        }
    }

    private func startSearch() {
        searchStarted = true
        model.beginSearch()
        // On a small shoot, indexing takes less than a frame. Avoid laying
        // out an empty grid and rebuilding it for the first keystroke.
        if photos.count <= 1024 {
            model.search = PhotoSearch(photos)
            return
        }
        let snapshot = photos
        Task { [weak self] in
            let search = await Task.detached(priority: .userInitiated) { PhotoSearch(snapshot) }.value
            guard let self, model.search == nil else { return }
            model.search = search
            if !filter.search.isEmpty { refresh() }
        }
    }

    var metadata: MetadataFilter {
        get { filter.metadata }
        set { filter.metadata = newValue }
    }
    var personal = PersonalPresets.shared
    var editingPreset: Preset?
    var savedFolder: String?
    var presets = [Preset]()
    var presetFailures = [String]()
    var scanning = false
    weak var undo: UndoManager?
    var ordering = Ordering.added { didSet { burstOffer = nil; model.appendNew(false); refresh() } }
    var targetCollection: String? { didSet { if targetCollection != nil { unsay(Self.targetHint) } } }
    private static let targetHint = "Right-click a collection and choose Set as Target Collection"
    var albums = [String]() {
        didSet {
            if let targetCollection, !albums.contains(targetCollection) { self.targetCollection = nil }
        }
    }
    /// Photos in each place on the left, before any filter. Folders count themselves.
    private(set) var tally = [Scope: PhotoCount]()

    func count(_ ids: Set<Photo.ID>) -> PhotoCount {
        guard ids.count >= 2, !folders.pairs.isEmpty else { return PhotoCount(files: ids.count, pairs: 0) }
        let pairs = folders.pairs.values.count { ids.contains($0.raw) && ids.contains($0.jpeg) }
        return PhotoCount(files: ids.count, pairs: pairs)
    }

    var selectionCount: PhotoCount {
        selected.count == visible.count && comparison == nil ? PhotoCount(files: visible.count, pairs: visiblePairs) : count(selected)
    }
    var credits = [String]()
    /// One name is worth a filter too once other photos have none.
    private(set) var creditsDiffer = false
    /// How the right panel was left. Crop and a closed panel both remove its views.
    var panels = PanelMemory()
    var active: Photo? {
        model.find(current).map { photos[$0] }
    }
    /// Whether all of these are still here and none was rejected.
    func keeps(_ ids: [Photo.ID]) -> Bool { ids.allSatisfy { model.find($0).map { photos[$0].flag != .reject } == true } }
    var selection: [Photo] {
        if selected.count == 1, let active, selected.contains(active.id) { return [active] }
        let items = visible
        return model.positions(selected, visible: true).map { photos[items.slots[$0]] }
    }

    private static let warmPreview = Task.detached(priority: .utility) { sg_metal_warm() }

    convenience init(project: Project) throws {
        guard !project.saves.running else { throw Failure("Wait for the project to finish saving before reopening it.") }
        try self.init(project: project, loaded: project.loadUpdated(), folders: project.trackedFolders(), filters: project.savedFilters())
    }

    // Prepare the parent folders and the rows that refer to them together,
    // before Projects hands the project to the main actor.
    struct InitialIndex {
        var folders = FolderIndex()
        let model = PhotoModel()
        let position: ProjectPosition?

        init(_ project: Project, _ photos: [Photo]) {
            position = ProjectPosition.read(project)
            if let change = project.upgrade {
                model.updated = IndexSet(change.slots)
                model.rawReview = IndexSet(change.rawReview)
            }
            folders.update(photos)
            let searching = position?.filter.search.isEmpty == false
            if searching { model.search = PhotoSearch([]) }
            model.update(photos, at: Array(photos.indices), searchable: searching, folder: folders.folder)
        }
    }

    init(project: Project, loaded: [Photo], folders: [URL], filters: [SavedFilter], prepared: InitialIndex? = nil,
         memory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        _ = Self.warmPreview
        let initial = prepared ?? InitialIndex(project, loaded)
        self.folders = initial.folders
        model = initial.model
        self.project = project
        viewer = Imaging(previews: project.previews, memory: memory)
        upgrade = project.upgrade
        worker = Imaging(previews: project.previews, memory: memory)
        trackedFolders = folders
        savedFilters = filters
        let position = initial.position
        if let position {
            targetCollection = position.targetCollection
            searchStarted = model.search != nil
            includeSubfolders = position.includeSubfolders
            scope = position.scope
            ordering = position.ordering
            filter = position.filter
        }
        photos = loaded
        project.saves.beforeRelink = { [weak self] moving in
            guard let self else { return }
            guard keepBeforeRelink(moving) else { throw Failure(error ?? "Finish the current edit before reconnecting.") }
        }
        project.saves.refused = { [weak self] in
            guard let self else { return }
            errorButton = nil
            // A modal message between mouse down and mouse up steals a button
            // press. Quit and close still see the failed save immediately.
            guard keyboard.buttonDown() else { return }
            finishingPress = true
            Task {
                while keyboard.buttonDown() { try? await Task.sleep(for: .milliseconds(16)) }
                finishingPress = false
            }
        }
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.memoryChanged() }
        }
        pressure.activate()
        index(initial: true)
        if let position { resume(position) }
        // Only edited, unfinished references survive an interrupted Add.
        // Resume their checked read before the original audit starts.
        resumeAdding()
        unreadRAW = (try? project.unreadOriginals()) ?? [:]
        for photo in photos where !unreadRAW.isEmpty {
            if let reason = unreadRAW[photo.digest], !reason.isEmpty { viewer.knownUnreadable(photo, reason) }
        }
        queueUnread(reopened: true)
        #if TIMING
        WindowTiming.current = { [unowned self] in current?.value }
        #endif
    }

    func loadPresets(adding urls: [URL] = []) {
        guard !scanning else { return }
        scanning = true
        personal.reload()
        let key = "presetLocations"
        let saved = UserDefaults.standard.stringArray(forKey: key) ?? []
        let locations = Set((saved + urls.map(\.path)).map(PathKey.init)).map(\.value).sorted()
        if !urls.isEmpty { UserDefaults.standard.set(locations, forKey: key) }
        Task {
            let scan = await Task.detached(priority: .utility) {
                let home = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"].map { URL(fileURLWithPath: $0) }
                return Preset.discover(in: Preset.defaultLocations + locations.map { URL(fileURLWithPath: $0) }, within: home)
            }.value
            presets = scan.presets
            presetFailures = scan.failures
            scanning = false
        }
    }

    func visibleIndex(_ id: Photo.ID?) -> Int? {
        model.find(id, visible: true)
    }

    private func resume(_ position: ProjectPosition) {
        switch scope {
        case .folder(let path) where folders.range(path, recursive: true).isEmpty,
             .album(let path) where !albums.contains(path):
            scope = .all
        case .updated, .rawReview:
            scope = .all
        default: break
        }
        if scope == position.scope, let id = position.photo, let slot = model.find(id),
           photos[slot].digest == position.digest { reveal([id]) }
        if scope == position.scope, let index = visibleIndex(position.photo),
           visible[index].digest == position.digest {
            select(visible[index])
            gridPosition = position.scroll
            if position.develop { send(.develop) }
        } else {
            let index = sg_nearest_visible(visible.count, position.index, visibleIndex(position.next) ?? -1,
                                           visibleIndex(position.previous) ?? -1)
            if index >= 0 { select(visible[index]) }
        }
    }

    func index(initial: Bool = false, moved: Bool = false, changed: [Int] = [], restoring: [UInt64]? = nil) {
        // Compare keeps project positions. Undo can remove a copy or insert it again.
        // Discarding unfinished additions only removes newly appended slots.
        if moved && incoming == nil { comparison = nil }
        let photos = self.photos
        let rebuild = initial || moved || folders.indexedCount != photos.count
        if rebuild {
            if !initial { folders.update(photos, moved: moved) }
            let copies = photos.indices.filter { photos[$0].virtualCopy != nil && photos[$0].needsVerifiedOrientation }
            unorientedCopies = Dictionary(grouping: copies) { photos[$0].url }
            indexPendingBalances()
        }
        model.update(photos, at: changed, searchable: searchStarted, restoring: restoring, folder: folders.folder)
        model.update(photos, at: Array(model.count..<photos.count), searchable: searchStarted, folder: folders.folder)
        if let originalSearch { self.originalSearch = currentSearch(originalSearch) }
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
        var counts: [Scope: PhotoCount] = [
            .all: PhotoCount(files: photos.count, pairs: folders.pairs.count),
            .updated: PhotoCount(files: model.updated.count, pairs: 0),
            .rawReview: PhotoCount(files: model.rawReview.count, pairs: 0),
            .picks: .zero, .rejects: .zero, .duplicates: .zero
        ]
        var named = Set<String>(), people = Set<String>()
        for photo in photos {
            if photo.flag == .pick { counts[.picks, default: .zero].files += 1 }
            if photo.flag == .reject { counts[.rejects, default: .zero].files += 1 }
            if photo.virtualCopy == nil && model.duplicate(photo.digest) { counts[.duplicates, default: .zero].files += 1 }
            for album in photo.albums {
                named.insert(album)
                counts[.album(album), default: .zero].files += 1
            }
            people.insert(photo.photographer)
        }
        for pair in folders.pairs.values {
            guard let i = model.find(pair.raw), let j = model.find(pair.jpeg) else { continue }
            let raw = photos[i], jpeg = photos[j]
            if raw.flag == jpeg.flag && raw.flag != .none { counts[raw.flag == .pick ? .picks : .rejects, default: .zero].pairs += 1 }
            if model.updated.contains(i), model.updated.contains(j) { counts[.updated, default: .zero].pairs += 1 }
            if model.rawReview.contains(i), model.rawReview.contains(j) { counts[.rawReview, default: .zero].pairs += 1 }
            if model.duplicate(raw.digest), model.duplicate(jpeg.digest) { counts[.duplicates, default: .zero].pairs += 1 }
            for name in raw.albums.intersection(jpeg.albums) { counts[.album(name), default: .zero].pairs += 1 }
        }
        tally = counts
        albums = named.sorted()
        credits = people.subtracting([""]).sorted()
        creditsDiffer = people.count > 1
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
            try project.saves.submit("the collection") { try $0.saveFilters(updated) }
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
        case .updated: (SG_UPDATED, "")
        case .rawReview: (SG_RAW_REVIEW, "")
        case .album(let name): (SG_ALBUM, name)
        case .folder(let path): (SG_FOLDER, path)
        }
        let order = switch ordering {
        case .added: SG_ADDED
        case .time: SG_TIME
        case .rating: SG_RATING
        }
        guard !searchPending else { return ([], []) }
        return model.query(filter, scope: kind, term: term, recursive: includeSubfolders, ordering: order, facet: facet,
                           pairs: facet == nil ? [] : Array(folders.pairs.values))
    }

    func counts(for field: MetadataField) -> [MetadataValue: Int] {
        _ = visible
        let result = query(facet: field)
        return Dictionary(uniqueKeysWithValues: zip(result.slots, result.counts).map { (field.value(of: photos[$0]), $1) })
    }

    func refresh() {
        // Never expose the previous grid to Select All while text is pending.
        visible = searchPending ? model.hideAll() : VisiblePhotos(photos, slots: query().slots)
        visiblePairs = visible.count == photos.count ? folders.pairs.count : folders.pairs.values.count {
            model.find($0.raw, visible: true) != nil && model.find($0.jpeg, visible: true) != nil
        }
        // Compare can keep judging a photo after a mark filters it out, but not after Undo puts it into a closed stack.
        if comparison != nil || (keepingCandidate && selected.count == 1 && active != nil && closedStack(current) == nil) { return }
        if searchPending {
            selected.removeAll()
            current = nil
            return
        }
        let retained = model.positions(selected, visible: true)
        // A reconnected neighbour can leave this folder without changing the target of a slider.
        let keepTyping = retained.count != selected.count && keyboard.entry != nil && !autoSync && retained.contains { visible[$0].id == current }
        if retained.count != selected.count, !keepTyping, finishTyping() { refresh(); return }
        // Finish on the old selection before a filter removes the active photo.
        if retained.count != selected.count, heal.drag != nil || heal.staged != nil || masking && (masks.dragging || masks.sliding) {
            guard keepTool() else { return }
        }
        if retained.count != selected.count {
            var next = Set(retained.map { visible[$0].id })
            // Undoing a promotion or clearing a filter can fold the active
            // frame away. Stay on its stack instead of jumping to row one.
            if sheet != .export, let id = current, selected.contains(id), !next.contains(id),
               let slot = closedStack(id), let top = model.stack(at: slot)?.top {
                current = photos[top].id
                next.insert(photos[top].id)
            }
            setSelection(next, keepTyping: keepTyping)
        }
        reconcileAnchor()
    }

    private func reconcileAnchor() {
        let activeSelected = current.map { selected.contains($0) } ?? false
        switch sg_selection_anchor(visible.count, selected.count, activeSelected) {
        case SG_ANCHOR_KEEP: return
        case SG_ANCHOR_FIRST_SELECTED:
            current = visible.first { selected.contains($0.id) }?.id
        case SG_ANCHOR_FIRST_VISIBLE:
            // A filter can empty an open export. Never put another photo in the delivery.
            if sheet == .export { current = nil; return }
            current = visible.first?.id
            if let current { selected.insert(current) }
        case SG_ANCHOR_NONE:
            current = nil
            send(.grid)
        default: preconditionFailure("Unknown selection anchor")
        }
    }

    func selectAll() {
        burstOffer = nil
        guard !visible.isEmpty else { return }
        keepingCandidate = false
        selected = Set(visible.map(\.id))
        pendingCrop?.selection = selected
        reconcileAnchor()
    }

    /// The photo's slot, if a closed stack hides it from the grid.
    private func closedStack(_ id: Photo.ID?) -> Int? {
        guard !searchPending, let slot = model.find(id), let info = model.stack(at: slot), !info.expanded, slot != info.top else { return nil }
        return slot
    }

    /// Opens the stacks these photos are in and returns those that the grid shows then. Everything that selects by
    /// identity goes through here, so that a key never reaches a photo nobody sees.
    @discardableResult
    func reveal(_ ids: Set<Photo.ID>) -> Set<Photo.ID> {
        let closed = ids.compactMap(closedStack)
        for slot in closed { model.expand(at: slot, true) }
        if !closed.isEmpty { refresh() }
        return ids.filter { visibleIndex($0) != nil }
    }

    /// Selects those of the photos that the grid can show. The selection stays if it can show none.
    @discardableResult
    func select(_ ids: Set<Photo.ID>, current first: Photo.ID? = nil) -> Bool {
        let shown = reveal(ids)
        guard let place = visibleIndex(first.flatMap { shown.contains($0) ? $0 : nil }) ?? model.positions(shown, visible: true).first
        else { return false }
        select(visible[place])
        guard current == visible[place].id else { return false }
        selected = shown
        pendingCrop?.selection = selected
        return true
    }

    func select(_ photo: Photo, modifiers: NSEvent.ModifierFlags = [], extending: Bool = false) {
        guard !searchPending, !reveal([photo.id]).isEmpty else { return }
        burstOffer = nil
        comparison = nil
        if keepingCandidate, model.find(current, visible: true) == nil { selected.removeAll() }
        let id = photo.id
        // With Auto Sync the crop belongs to the photos selected until now.
        if id != current { guard keepTool() else { return } }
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
        case SG_SELECT_RANGE:
            selected = Set(visible[plan.lower..<plan.upper].lazy.map(\.id))
            selectedRange = selected.count > 1
        case SG_SELECT_ADD: selected.insert(id)
        case SG_SELECT_REMOVE:
            selected.remove(id)
            reconcileAnchor()
            return
        default: preconditionFailure("Unknown selection action")
        }
        current = id
        pendingCrop?.selection = selected
        before = false
    }

    private func reportSkipped(_ count: PhotoCount, unread: PhotoCount = .zero, after message: String = "") {
        guard error == nil else { return }
        var parts = message.isEmpty ? [] : [message]
        if count.files > 0 {
            let subject = count.files == 1 ? "the original is" : "the originals are"
            parts.append("Skipped \(count.label) because \(subject) offline or couldn’t be read.")
        }
        if unread.files > 0 {
            let reason = unread.files == 1 ? "Its original hasn’t" : "Their originals haven’t"
            parts.append("Skipped \(unread.label). \(reason) been read yet.")
        }
        if !parts.isEmpty {
            if !reconnecting.isEmpty { edited() }
            status = parts.joined(separator: " ")
            skippedEdit = message.isEmpty && count.files > 0
        }
    }

    func restoreStep(_ edits: Edits, on photo: Photo) {
        commit(photo, edits)
    }

    func commit(_ photo: Photo, _ edits: Edits, reset: Bool = false, gesture: Bool = false, removingLastSample: Bool = false,
                profileAction: ProfileAction = .change) {
        guard !reset || keepTool() else { return }
        endPreview()
        // A held pin still owns its staged position while an unrelated
        // adjustment lands. A changed repair or frame cancels it on save.
        if !gesture, heal.drag == nil { draft = nil }
        before = false
        let sync = sg_sync_selection(workspace, selected.contains(photo.id))
        if sync && !reset {
            // A slider can start or finish exactly at As Shot. Compare
            // the values it displayed, but keep As Shot on the active photo.
            let resolve = gesture && photo.edits.white != edits.white && (photo.edits.white == nil || edits.white == nil)
            apply(edits, raw: photo.isRaw, to: selected, from: photo, asShot: resolve ? engineFrame(photo)?.asShotWhite : nil,
                  removingLastSample: removingLastSample, profileAction: profileAction)
        } else {
            guard !sync || canEdit(photo) else { reportSkipped(PhotoCount(files: 1, pairs: 0)); return }
            updateEdits(sync ? selected : [photo.id]) { item in
                var result = reset ? item.initialEdits : edits
                if item.id != photo.id { result.repairs = item.edits.repairs }
                item.edits = result
            }
        }
    }

    func apply(_ edits: Edits, raw: Bool, to targets: Set<Photo.ID>, groups: Set<EditGroup> = [],
               from source: Photo? = nil, asShot: WhiteBalance? = nil, copying: Photo? = nil, cropSize: CGSize? = nil, preset: Bool = false, confirmation: String = "",
               queue: Bool = false, removingLastSample: Bool = false, profileAction: ProfileAction = .change) {
        if let source, !canEdit(source) { reportSkipped(PhotoCount(files: 1, pairs: 0)); return }
        guard queue || canChangeSelection else { return }
        let all = model.positions(targets), online = all.filter { canEdit(photos[$0]) }
        if profileAction == .tile, online.count != all.count {
            reportSkipped(PhotoCount(all.compactMap { canEdit(photos[$0]) ? nil : photos[$0] }))
            return
        }
        // A crop has to fit each photo, so both have to be known the right way up.
        let origin = source ?? copying, made = cropSize ?? origin?.cropSize
        let fits = edits.framing != nil && made != nil && (source.map { $0.edits.framing != edits.framing } ?? groups.contains(.crop))
        let unread = !fits ? [] : Set(online.filter { slot in
            photos[slot].id != source?.id && (photos[slot].needsOrientation || origin?.needsOrientation == true)
        })
        if !unread.isEmpty { readOrientation(of: [origin].compactMap(\.self) + unread.map { photos[$0] }) }
        let slots = online.filter { !unread.contains($0) }
        let offlineCount = all.count == online.count ? PhotoCount.zero : PhotoCount(all.compactMap { canEdit(photos[$0]) ? nil : photos[$0] })
        let unreadCount = PhotoCount(unread.map { photos[$0] })
        guard !slots.isEmpty else { reportSkipped(offlineCount, unread: unreadCount); return }
        do {
            let recipients = slots.filter { photos[$0].id != source?.id }
            // A drive may have reconnected while Sync was open. Keep the
            // white balances the dialogue promised to leave alone.
            let pending = sheet == .syncSettings ? sheetPendingBalance : []
            var candidate = source ?? copying
            candidate?.edits = edits
            var previous = source.map { resolvingBalance($0).edits }
            var change = candidate.map { resolvingBalance($0).edits } ?? edits
            if let asShot {
                if previous?.white == nil { previous?.white = asShot }
                if change.white == nil { change.white = asShot }
            }
            let (changes, skipped, skippedLimits) = try change.applying(
                to: recipients.map { photos[$0] }, fromRaw: raw, groups: groups, previous: previous,
                profileAction: profileAction, preservingBalance: pending, cropOf: made, preset: preset, removingLastSample: removingLastSample,
                asShot: { engineFrame($0)?.asShotWhite })
            let notice = Preset.transformNotice(zip(recipients, changes).map { (photos[$0].name, $1.omitted) })
            var replacements = Dictionary(uniqueKeysWithValues: zip(recipients, changes).map { (photos[$0].id, $1.edits) })
            if let source { replacements[source.id] = edits }
            if queue {
                for slot in slots {
                    let photo = photos[slot]
                    if let value = replacements[photo.id], value != photo.edits { waitingEdits[photo.id] = value }
                }
            } else {
                updateEdits(Set(replacements.keys)) { photo in
                    if let value = replacements[photo.id] { photo.edits = value }
                }
            }
            var message = notice == nil && job == nil && !searchPending && targets.count == slots.count ? confirmation : ""
            if skipped.files > 0 {
                message = raw && edits.relativeBalance
                    ? "White Balance skipped for \(skipped.label). Connect the original and copy again."
                    : "White Balance skipped for \(skipped.label)."
            }
            if let notice { message += (message.isEmpty ? "" : " ") + notice }
            if !skippedLimits.isEmpty {
                let names = skippedLimits.prefix(3).map(\.name).joined(separator: ", ")
                let more = skippedLimits.count > 3 ? " and \((skippedLimits.count - 3).formatted()) more" : ""
                message += (message.isEmpty ? "" : " ") + "Mask limit skipped for \(PhotoCount(skippedLimits).label) · \(names)\(more)"
            }
            let skipMasks = if let source {
                source.edits.masks != edits.masks && (source.edits.masks?.hasSubject == true || edits.masks?.hasSubject == true)
            } else { !preset && groups.contains(.masks) && edits.masks?.hasSubject == true }
            if skipMasks && !recipients.isEmpty {
                message += (message.isEmpty ? "" : " ") + "Masks skipped because the selection includes Subject."
            }
            reportSkipped(offlineCount, unread: unreadCount, after: message)
            if error == nil, notice != nil || !skippedLimits.isEmpty { settingsNotice = status }
        } catch { self.error = error.localizedDescription }
    }

    @ObservationIgnored private(set) lazy var orientations = OrientationReader { [weak self] in self?.take($0) }

    func applyOrientation(_ update: OriginalAudit.Orientation) throws {
        var slots = unorientedCopies[update.url] ?? []
        if let original = model.find(PathKey(update.url.path)) { slots.append(original) }
        slots = slots.filter {
            let photo = photos[$0]
            return photo.url == update.url && photo.digest == update.digest && photo.needsVerifiedOrientation
        }
        guard !slots.isEmpty else { return }
        let changes = try project.saves.orientation(update, for: slots.map { photos[$0] })
        for (slot, photo) in zip(slots, changes) {
            photos[slot] = photo
            if let source = copied?.source, source.id == photo.id, source.digest == photo.digest {
                copied?.source = photo.restoringChanges(from: source)
            }
        }
    }

    /// A header read without checking the original's digest stays in memory.
    private func take(_ found: [Photo]) {
        for photo in found where issue(for: photo).map({ $0 == .offline }) ?? true {
            if let slot = model.find(photo.id), photos[slot].digest == photo.digest { photos[slot].takeOrientation(from: photo) }
            if let source = copied?.source, source.id == photo.id, source.digest == photo.digest { copied?.source.takeOrientation(from: photo) }
        }
    }

    func resetBasic(_ group: BasicGroup) {
        guard develop, keepTool(), draft == nil, let photo = active, canEdit(photo) else { return }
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
        edits.profile = edits.profile.toggled
        commit(active, edits, profileAction: .toggle)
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

    @ObservationIgnored private var balanceNotice: Task<Void, Never>?

    func autoAdjust(_ photo: Photo, whiteBalance: Bool, point: CGPoint? = nil) {
        guard canEdit(photo) else { reportSkipped(PhotoCount(files: 1, pairs: 0)); return }
        guard keepTool() else { return }
        endTools()
        let photo = photos.first { $0.id == photo.id } ?? photo
        run { [self, autoSync, selected] in
            let reading = try await viewer.meter(photo, point: point, whiteBalance: whiteBalance)
            try Task.checkCancellation()
            // Metering may finish after another selection or slider drag.
            guard let active, photo.id == active.id, active.edits == photo.edits, draft == nil,
                  self.autoSync == autoSync, !autoSync || self.selected == selected else { return }
            switch reading {
            case .white(let white): setBalance(photo, white: white)
            case .shift(let warmth, let tint): setBalance(photo, warmth: warmth, tint: tint)
            case .exposure(let exposure):
                var edits = active.edits
                edits.exposure = (exposure * 100).rounded() / 100
                commit(photo, edits)
            }
            if point == nil, error == nil, self.active?.edits == photo.edits {
                balanceNotice?.cancel()
                status = "Already balanced"
                balanceNotice = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    if self?.status == "Already balanced" { self?.status = "Ready" }
                }
            }
        }
    }

    private var canChangeSelection: Bool { !searchPending || comparison != nil || keepingCandidate }

    var markTargets: Set<Photo.ID> {
        guard let current else { return [] }
        return sg_mark_selection(workspace) ? selected : [current]
    }

    func mark(_ update: (inout Photo.Mark) -> Void, on targets: Set<Photo.ID>? = nil) {
        guard canChangeSelection, !project.saves.paused else { return }
        let slots = model.positions(targets ?? markTargets)
        guard !slots.isEmpty else { return }
        // Unfinished Add rows may need inserting or withdrawing. Keep mixed
        // selections in one transaction with their cancellable Undo targets.
        if slots.contains(where: { photos[$0].needsDetails }) {
            saveChanges(at: slots, updated(slots) { update(&$0.mark) })
            return
        }
        let marks = slots.map { slot in
            var value = photos[slot].mark
            update(&value)
            return value
        }
        saveMarks(marks, at: slots)
    }

    private func saveMarks(_ marks: [Photo.Mark], at slots: [Int]) {
        guard let (slots, marks) = changes(at: slots, marks, same: { $0.mark == $1 }) else { return }
        burstOffer = nil
        do {
            let records = slots.map { photos[$0] }
            try project.saves.submit(records[0].name) { try $0.saveMarks(marks, in: records) }
        } catch {
            status = "Ready"
            self.error = "Changes weren’t saved. " + error.localizedDescription
            return
        }

        var next = photos
        var counts = tally
        let previous = slots.map { next[$0].mark }
        let ids = zip(slots, marks).map { slot, mark in
            let old = next[slot].mark
            if old.flag != mark.flag {
                // Use the other file's flag at this step, including changes earlier in the same batch.
                let partner = folders.partner(of: next[slot]).flatMap { model.find($0) }.map { next[$0].flag }
                func adjust(_ flag: Flag, by delta: Int) {
                    guard flag != .none else { return }
                    let scope: Scope = flag == .pick ? .picks : .rejects
                    counts[scope, default: .zero].files += delta
                    if partner == flag { counts[scope, default: .zero].pairs += delta }
                }
                adjust(old.flag, by: -1)
                adjust(mark.flag, by: 1)
            }
            next[slot].mark = mark
            return model.mark(mark, at: slot)
        }
        registerUndo { library in
            let resolved = ids.compactMap(library.model.slot)
            guard resolved.count == ids.count else { throw Failure("A photo is no longer in this project.") }
            library.saveMarks(previous, at: resolved)
        }
        photos = next
        tally = counts
        refresh()
    }

    var hasRecipients: Bool { selected.count > 1 && current.map(selected.contains) == true }
    var canSync: Bool { develop && hasRecipients && !originalOffline }

    func matchTotalExposures() {
        guard hasRecipients, !presenting, job == nil, draft == nil else { return }
        // AppKit also tries a menu key equivalent after a text view declines
        // the chord. A deliberate menu click may finish a numeric entry.
        if NSApp?.keyWindow?.firstResponder is NSTextView {
            guard let event = NSApp.currentEvent, event.type != .keyDown,
                  WorkspaceKeys.finishEntry() else { return }
        }
        guard let source = active else { return }
        guard canEdit(source) else { reportSkipped(PhotoCount(files: 1, pairs: 0)); return }
        switch source.matchedExposure(to: source) {
        case .missingMetadata:
            status = "Active photo needs aperture, shutter speed and ISO"
            return
        case .outOfRange:
            status = "Active exposure is outside ±5 EV"
            return
        case .matched: break
        }
        let unavailable = PhotoCount(selection.filter { $0.id != source.id && !canEdit($0) })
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
        reportSkipped(unavailable, after: status)
    }

    func syncImmediately() {
        guard !presenting, canSync, WorkspaceKeys.finishEntry(), keepTool(), draft == nil, let active else { return }
        let groups = active.copyGroups
        guard !groups.isEmpty else { status = "No changed settings to sync"; return }
        syncSettings(from: active, groups: groups)
    }

    private func syncSettings(from source: Photo, groups: Set<EditGroup>) {
        let targets = selected.subtracting([source.id])
        apply(source.edits, raw: source.isRaw, to: targets, groups: groups, copying: source,
              confirmation: "Synced settings to \(count(targets).label)")
    }

    func beginSettings(_ action: Sheet) {
        guard !presenting, WorkspaceKeys.finishEntry(), keepTool(), draft == nil, active != nil,
              action == .copySettings || (action == .syncSettings && canSync) else { return }
        sheet = action
    }

    func confirmSettings(_ groups: Set<EditGroup>) {
        guard sheet == .copySettings || sheet == .syncSettings, let sheetSource, !groups.isEmpty, error == nil else { return }
        guard draft == nil, let active, active.id == sheetSource.id, selected == sheetTargets else {
            sheet = nil
            error = "The selection changed. Review it and try again."
            return
        }
        if sheet == .copySettings {
            copied = (active, groups)
            if job == nil { status = "Copied settings from \(active.name)" }
        } else {
            syncSettings(from: active, groups: groups)
            guard error == nil else { return }
        }
        sheet = nil
    }

    var canPaste: Bool {
        copied != nil && current != nil && (!originalOffline || (sg_mark_selection(workspace) && hasRecipients))
    }

    var editTargets: Set<Photo.ID> {
        guard let current else { return [] }
        return sg_sync_selection(workspace, selected.contains(current)) ? selected : markTargets
    }

    func paste() {
        guard !presenting, WorkspaceKeys.finishEntry(), canPaste, keepTool(), draft == nil, let copied, current != nil else { return }
        let targets = editTargets
        apply(copied.source.edits, raw: copied.source.isRaw, to: targets, groups: copied.groups, copying: copied.source,
              confirmation: "Pasted settings to \(count(targets).label)")
    }

    func applyPrevious() {
        guard develop, !presenting, WorkspaceKeys.finishEntry(), keepTool(), draft == nil, let current,
              let previousPhoto else { return }
        apply(previousPhoto.edits, raw: previousPhoto.isRaw, to: [current], groups: Set(EditGroup.allCases), copying: previousPhoto)
    }

    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    @ObservationIgnored private var conserveMemory = false
    @ObservationIgnored private var direction = 1
    @ObservationIgnored private var pause: Task<Void, Never>?
    private(set) var stepping = false

    private func memoryChanged() {
        conserveMemory = !pressure.data.contains(.normal)
        PhotoBudget.memoryPressure(conserveMemory)
        Task { [viewer, worker, conserveMemory] in
            await viewer.engine.memoryPressure(conserveMemory)
            await worker.engine.memoryPressure(conserveMemory)
        }
        guard conserveMemory else { return }
        for job in preparing.values { job.cancel() }
        preparing.removeAll()
        let photo = active
        Task { [viewer, worker] in
            await viewer.trimCaches(keeping: photo)
            await worker.trimCaches(keeping: nil)
        }
    }

    private func delayBuild(after preview: Task<Void, Never>? = nil) {
        pause?.cancel()
        stepping = true
        pause = Task { [weak self] in
            await preview?.value
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            // A started ImageIO decode cannot be interrupted. Drain it before
            // the full draw starts allocating the original and its guides.
            for (key, job) in preparing where key.native {
                job.cancel()
                preparing[key] = nil
                await job.value
            }
            guard !Task.isCancelled else { return }
            stepping = false
            if !develop, loupe || workspace.full, let photo = active { try? await worker.renewThumbnail(photo) }
        }
    }

    private struct Request: Hashable {
        let digest: String
        let version: Int
        let edits: Edits
        let native: Bool
    }
    @ObservationIgnored private var preparing = [Request: Task<Void, Never>]()

    private func request(_ p: Photo, native: Bool) -> Request {
        Request(digest: p.digest, version: p.renderingVersion, edits: p.edits, native: native)
    }

    private func prepare(_ photo: Photo, native: Bool) {
        let key = request(photo, native: native)
        guard preparing[key] == nil, viewer.loupePreview(photo, native: native) == nil else { return }
        let visible = photo.id == current
        preparing[key] = Task(priority: visible ? .userInitiated : .utility) { [weak self, viewer] in
            if native && !visible && viewer.focusAhead > 1 {
                // Have Fit available if the key arrives before full detail.
                async let fit = viewer.savedLoupe(photo)
                await viewer.prepareLoupe(photo, native: true, visible: false)
                _ = await fit
            } else {
                await viewer.prepareLoupe(photo, native: native, visible: visible)
            }
            if !Task.isCancelled { self?.preparing[key] = nil }
        }
    }

    // On smaller Macs, wait for the selected picture before reading ahead.
    func focusVisible(_ photo: Photo) {
        guard current == photo.id, stepping, !develop else { return }
        delayBuild()
        if !conserveMemory, viewer.focusAhead == 1, let next = neighbor(direction) { prepare(next, native: true) }
    }

    // Keep a neighbour's in-flight read when it becomes the selected photo.
    func prepareLoupe(_ photo: Photo, native: Bool) async -> Imaging.Preview? {
        guard current == photo.id, !develop, !Task.isCancelled else { return nil }
        var candidates = [photo]
        let ahead = native && !conserveMemory && viewer.focusAhead > 1
        if ahead {
            candidates += [neighbor(direction), neighbor(2 * direction)].compactMap { $0 }
        } else if !native && !conserveMemory {
            candidates += [neighbor(direction), neighbor(2 * direction), neighbor(-direction)].compactMap { $0 }
        }
        let selected = request(photo, native: native)
        let wanted = candidates.map { request($0, native: native) }
        for (key, job) in preparing {
            if key.native {
                if key == request(photo, native: true) || wanted.contains(key) { continue }
            } else if native || wanted.contains(key) { continue }
            job.cancel()
            preparing[key] = nil
        }
        if !ahead { viewer.discardFocus(except: photo) }
        for candidate in candidates { prepare(candidate, native: native) }
        let job = preparing[selected]
        if native || stepping { delayBuild(after: job) }
        await job?.value
        return viewer.loupePreview(photo, native: native)
    }

    var nextCloseUp: Photo? {
        guard job == nil, !conserveMemory, let next = neighbor(direction), next.id != current,
              !next.needsDetails, issue(for: next) == nil else { return nil }
        return next
    }

    func neighbor(_ amount: Int) -> Photo? {
        guard let index = model.find(current, visible: true) else {
            guard keepingCandidate else { return nil }
            return amount < 0 ? visible.last : visible.first
        }
        let next = sg_neighbor(index, visible.count, amount)
        return next < 0 ? nil : visible[next]
    }

    /// With one photo on screen, moving inside a selection keeps it. In Grid the arrows select one photo.
    func keepsSelection(_ id: Photo.ID) -> Bool { (develop || loupe) && selected.contains(id) }

    func step(_ amount: Int, extend: Bool = false) {
        guard let next = neighbor(amount) else { return }
        direction = amount < 0 ? -1 : 1
        select(next, extending: extend || keepsSelection(next.id))
    }

    func transfer(_ targets: Set<Photo.ID>, always: [String] = [], _ receive: @escaping (Photo) -> Edits.Transfer) {
        var omitted = [(String, [String])]()
        change(targets, editsOnly: true, report: { Preset.transformNotice(omitted) }) { photo in
            let result = receive(photo)
            photo.edits = result.edits
            omitted.append((photo.name, always + result.omitted))
        }
    }

    func change(_ targets: Set<Photo.ID>? = nil, editsOnly: Bool = false, report: (() -> String?)? = nil,
                _ update: @escaping (inout Photo) -> Void) {
        guard canChangeSelection else { return }
        let ids = targets ?? selected
        let all = model.positions(ids)
        let indices = editsOnly ? all.filter { canEdit(photos[$0]) } : all
        let changed = updated(indices, update)
        saveChanges(at: indices, changed, editsOnly: editsOnly)
        if editsOnly {
            let notice = report?()
            reportSkipped(all.count == indices.count ? .zero : count(ids.subtracting(indices.map { photos[$0].id })), after: notice ?? "")
            if error == nil, notice != nil { settingsNotice = status }
        }
    }

    // Keep unchanged rows out of both the write and its Undo, including mixed selections.
    private func changes<Value>(at slots: [Int], _ values: [Value], same: (Photo, Value) -> Bool) -> ([Int], [Value])? {
        let changed = zip(slots, values).filter { !same(photos[$0], $1) }
        guard !changed.isEmpty else { return nil }
        return (changed.map(\.0), changed.map(\.1))
    }

    private func checkOriginals(_ changed: [Photo]) {
        // A late answer must never rewrite a newer edit or its Undo step. Try already checked before applying.
        editCheck &+= 1
        settingsNotice = nil
        guard monitor != nil, presetTrial == nil else { return }
        presence.ask(Set(changed.map(\.url))) { [weak self, editCheck] missing in
            guard let self, !closed, let monitor, !missing.isEmpty else { return }
            if self.editCheck == editCheck {
                let count = missing.count
                self.edited()
                let notice = settingsNotice
                let message = count == 1 ? "1 original is missing." : "\(count.formatted()) originals are missing."
                status = [notice, message].compactMap { $0 }.joined(separator: " ")
                settingsNotice = notice
                reportedMissing = missing
            }
            monitor.request()
        }
    }

    private func saveChanges(at indices: [Int], _ changed: [Photo], editsOnly: Bool = false) {
        do {
            // All edit replacements, including Undo, pass here before comparison or saving.
            var changed = changed.map(resolvingBalance)
            for i in changed.indices {
                guard let record = changed[i].edits.repairs, record != photos[indices[i]].edits.repairs else { continue }
                let size = repairSize(changed[i])
                changed[i].edits.repairs = try record.fitted(width: size.width, height: size.height)
            }
            guard let (indices, changed) = changes(at: indices, changed, same: { editsOnly ? $0.edits == $1.edits : $0 == $1 }) else { return }
            if editsOnly { before = false }
            burstOffer = nil
            let inverse = undo.map { _ in model.inverse(photos, slots: indices, replacingWith: changed, editsOnly: editsOnly) }
            try save(changed)
            if editsOnly && skippedEdit { unsay(status) }
            if let inverse {
                inverses.add(inverse)
                let pending = changed.contains(where: \.needsDetails) ? inverse : nil
                if let pending { pendingUndo.add(pending) }
                registerUndo(pending: pending) { library in
                    let (slots, records) = try library.model.resolve(inverse, in: library.photos)
                    library.saveChanges(at: slots, records, editsOnly: editsOnly)
                }
            }
            var next = photos
            for (i, p) in zip(indices, changed) {
                trackBalance(p, replacing: photos[i], at: i)
                if p.id == current, heal.drag != nil || heal.staged != nil {
                    // The pin under the mouse belongs to the framing and the repairs it was picked up in.
                    if !p.edits.sameRepairGeometry(as: photos[i].edits) { heal.cancelDrag() }
                }
                // The new save wins, including Undo, even on a photo that is no longer visible.
                if photos[i].edits != p.edits { supersedeWaitingEdit(on: p.id) }
                if photos[i].edits != p.edits, p.id == current {
                    endPreview()
                    // Undo, Reset or Paste may replace the underlying crop.
                    // Never reapply a stale guide over that change.
                    if pendingCrop != nil {
                        var priorCrop = p.edits
                        priorCrop.restoreCrop(photos[i].edits)
                        if priorCrop != p.edits { pendingCrop = nil }
                    }
                    model.remember(photos[i].edits, at: i)
                }
                if appliedPreset?.photo == p.id { appliedPreset?.follow(p.edits) }
                next[i] = p
            }
            photos = next
            if healing, let selected = heal.selected, selected >= active?.edits.repairs?.count ?? 0 { heal.selected = nil }
            // Edits do not change the search index, sort order or membership.
            if editsOnly {
                visible = VisiblePhotos(next, slots: visible.slots)
                if undo?.isUndoing != true, undo?.isRedoing != true { checkOriginals(changed) }
                return
            }
            if case .album(let title) = scope, !photos.contains(where: { $0.albums.contains(title) }) { scope = .all }
            index(changed: indices)
        } catch {
            status = "Ready"
            if savingGesture {
                for photo in changed { waitingEdits[photo.id] = photo.edits }
            }
            self.error = "Changes weren’t saved. " + error.localizedDescription
        }
    }

    private static let projectAction = "Project Change"
    private(set) var historyRevision = 0
    @ObservationIgnored private var ownUndoStep = false
    var editingText = false
    private static let exportWait = "Finish exporting first"
    var projectWait: String? {
        if sheet == .export || replacement != nil { return Self.exportWait }
        return job == nil ? nil : jobWait
    }
    private var jobWait: String?
    /// What Stop says about a finished file.
    @ObservationIgnored private var leftBehind: String?

    // Keep the standard Edit menu and text responder except when a project
    // action is at the top of either stack. The action itself checks again.
    func waitsForProject(redo: Bool) -> Bool {
        _ = historyRevision
        return (redo ? undo?.redoActionName : undo?.undoActionName) == Self.projectAction
    }

    // Give provisional edits separate targets so UndoManager can drop
    // empty actions from either stack without losing the rest of a group.
    @ObservationIgnored private let pendingUndo = NSHashTable<PhotoModel.Inverse>.weakObjects()
    @ObservationIgnored private let inverses = NSHashTable<PhotoModel.Inverse>.weakObjects()

    private static let undoSkipped = "Undo skipped while saving. Try again."
    private static let redoSkipped = "Redo skipped while saving. Try again."

    var saveNotice: String? {
        project.saves.notice ?? (status == Self.undoSkipped || status == Self.redoSkipped ? status : nil)
    }

    // Saving can finish before the next frame. Keep the refusal until the person retries.
    func skippedUndo(redo: Bool) {
        edited()
        status = redo ? Self.redoSkipped : Self.undoSkipped
    }

    func clearUndo() {
        undo?.removeAllActions(withTarget: self)
        for action in pendingUndo.allObjects { undo?.removeAllActions(withTarget: action) }
    }

    /// True if what is registered next is a step of its own, whatever else the same event does.
    private func startUndoStep() -> Bool {
        // A mark can hide the photo and discard its crop steps in this same event.
        // Removing those steps with the mark's group open leaves an empty Undo.
        guard ownUndoStep || pendingCrop != nil, let undo, undo.groupsByEvent, undo.groupingLevel == 0 else { return false }
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        return true
    }

    private func endUndoStep() {
        undo?.endUndoGrouping()
        undo?.groupsByEvent = true
    }

    func registerUndo(projectChange: Bool = false, pending: PhotoModel.Inverse? = nil,
                      _ action: @escaping @MainActor (Library) throws -> Void) {
        edited()
        let target: AnyObject = pending ?? self
        let alone = startUndoStep()
        defer { if alone { endUndoStep() } }
        undo?.registerUndo(withTarget: target) { [weak self] target in
            MainActor.assumeIsolated {
                guard let library = self else { return }
                library.burstOffer = nil
                let said = library.statusIsAboutEdit ? library.status : nil
                library.edited()
                // Native Undo can also arrive through the responder chain.
                if library.holdingDrag { library.cancelHeldDrag() }
                do {
                    if projectChange, let reason = library.projectWait { throw Failure(reason) }
                    try action(library)
                    if library.sampling { library.endTools() }
                    library.editCheck &+= 1
                } catch { library.error = error.localizedDescription }
                guard library.message != nil, let undo = library.undo else {
                    // Unless the step had something to say itself.
                    if let said { library.unsay(said) }
                    return
                }
                // Dismissing the error moves the failed group back without writing.
                undo.registerUndo(withTarget: target) { [weak library] _ in
                    MainActor.assumeIsolated {
                        library?.registerUndo(projectChange: projectChange, pending: pending, action)
                    }
                }
                undo.setActionName(undo.isUndoing ? "Retry Undo" : "Retry Redo")
            }
        }
        undo?.setActionName(projectChange ? Self.projectAction : "")
        historyRevision &+= 1
    }

    @ObservationIgnored private var jobGeneration = 0
    /// The job that Stop gave up on, until anything newer is said or started.
    @ObservationIgnored private var givenUp: Int?
    @ObservationIgnored private var journal: Project.Journal?
    @ObservationIgnored var workingFile: String?
    /// Photos an export or a copy has yet to finish, for the question before quitting.
    var unfinished: UnfinishedWork?

    /// Another project opens. A drive that comes back now must not start anything in this one.
    private(set) var closed = false { didSet { checkCopies() } }
    @ObservationIgnored private var wasMonitoring = false

    /// The only way to another project. Once this is true, no job of this one runs or starts any more,
    /// and the project refuses whatever still comes in from elsewhere.
    func close() -> Bool {
        guard job == nil, !presenting, !drafting, keepEverything() else { return false }
        masks.cancelSubject()
        project.saves.sealed = true
        wasMonitoring = monitor != nil
        stopMonitoring()
        closed = true
        return true
    }

    /// The other project didn't open.
    func reopen() {
        // From work that was refused in the meantime.
        error = nil
        if !project.saves.running {
            do { try project.hold(false) } catch { self.error = error.localizedDescription }
        }
        closed = false
        project.saves.sealed = false
        if wasMonitoring { startMonitoring() }
    }

    /// `finally` runs however the operation ends, and still belongs to the job.
    func run(wait: String? = nil, work: UnfinishedWork? = nil, finally: @escaping @MainActor () async -> Void = {}, _ operation: @escaping @MainActor () async throws -> Void) {
        guard job == nil, !closed, !project.saves.sealed else { return }
        burstOffer = nil
        jobWait = wait
        (leftBehind, givenUp) = (nil, nil)
        unfinished = work
        let generation = jobGeneration
        driveWait = DriveWait()
        job = Task { [driveWait] in
            defer {
                if generation == jobGeneration {
                    let wasExporting = exportProgress != nil
                    job = nil
                    jobWait = nil
                    workingFile = nil
                    journal = nil
                    // Reopening while Export Again checks the folder shows progress. If there was no
                    // batch, return to the photo or ask for a new destination once the check is over.
                    if wasExporting, sheet == .export, exportSummary == nil {
                        if exportNotice != nil { sheet = .export } else { sheet = nil }
                    }
                    if let leftBehind { status = "\(Task.isCancelled ? "Cancelled" : "Stopped"). \(leftBehind)" }
                }
            }
            do {
                try Task.checkCancellation()
                do { try await PhotoBudget.$waitingForDrive.withValue(driveWait.update) { try await operation() } }
                catch { await finally(); throw error }
                await finally()
            } catch {
                guard generation == jobGeneration else { return }
                if Task.isCancelled { status = "Cancelled" }
                else { self.error = error.localizedDescription; status = "Stopped" }
            }
        }
    }

    func stopJob() {
        guard let job, !stopping else { return }
        stopping = true
        // Stop also ends the reads that wait for a drive, so look first.
        let waiting = driveWait.message != nil
        job.cancel()
        // Time says nothing about a drive. A large photo can take a while to
        // open, and then the job still reports what it finished.
        guard waiting else { return }
        // Allow cooperative cancellation to report known results. Never wait
        // for a blocked system call, or call an unverified file a failure.
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if self.job == job { abandonJob() }
        }
    }

    private func discardPending(_ discard: [Int]) {
        guard let first = discard.first else { return }
        // A timed-out job can also discard older unfinished rows.
        if let comparison, comparison.slots.contains(where: { $0 >= first }) { self.comparison = nil }
        for action in pendingUndo.allObjects where model.discard(discard, from: action) {
            undo?.removeAllActions(withTarget: action)
        }
        model.remove(discard)
        let dropped = Set(discard)
        photos = photos.indices.compactMap { dropped.contains($0) ? nil : photos[$0] }
    }

    func abandonJob() {
        guard let job else { return }
        job.cancel()
        let generation = jobGeneration
        jobGeneration += 1
        let stoppedExport = exportProgress != nil, known = completed?()
        if stoppedExport {
            exportBatch = nil
            if sheet == .export { sheet = nil }
        }
        self.job = nil
        jobWait = nil
        unfinished = nil
        let adding = incoming?.copied == false
        project.saves.finishAdding()
        worker = Imaging(previews: project.previews, memory: viewer.memory)
        exporting = exporting.mapValues { _ in .unfinished }
        exportOutcomes = [:]
        if incoming != nil {
            // Keep edited provisional rows for recovery, just as on a crash.
            let discard = photos.indices.filter { photos[$0].needsDetails && !photos[$0].hasPendingEdits && photos[$0].id != draft?.id }
            discardPending(discard)
            index(moved: !discard.isEmpty, changed: Array(photos.indices.prefix(model.count)))
            incoming = nil
        }
        journal?.close()
        let names = journal?.pending.sorted().joined(separator: ", ") ?? workingFile ?? ""
        journal = nil
        workingFile = nil
        // Add never writes the original. Its readers may still be decoding
        // bytes in memory, so a slow cancellation says nothing about the drive.
        if adding {
            status = "Cancelled"
            givenUp = generation
            return
        }
        status = "The drive isn’t responding. " + (names.isEmpty
            ? "Check the files before trying again."
            : "The state of \(names) is unknown. Check before trying again.")
        if let known {
            status += " " + known.count
            if !known.files.isEmpty { error = ([error, status].compactMap { $0 } + known.files).joined(separator: "\n") }
        }
        if stoppedExport, workspace.full { error = status }
    }

    func locateOriginal(_ photo: Photo) {
        guard job == nil, !presenting, draft == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate Original"
        panel.prompt = "Reconnect"
        panel.message = photo.needsDetails
            ? "Confirm the file for “\(photo.name)”. Check the name, dimensions and capture time."
            : "Choose the original file for “\(photo.name)”. Reconnecting verifies the file and updates all virtual copies."
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let type = UTType(filenameExtension: photo.url.pathExtension) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        run { [self] in
            workingFile = file.lastPathComponent
            status = "Verifying \(file.lastPathComponent)…"
            let family = try await project.relinkInWorkspace(photo, to: file)
            applyRelinks([photo.url: family])
            if statusIsAboutEdit { edited() }
            status = (statusIsAboutEdit ? status + " " : "") + "Reconnected \(file.lastPathComponent)"
        }
    }

    func reconnect(_ matches: [FolderMatch]) {
        guard !matches.isEmpty else { return }
        run { [self] in
            workingFile = matches.count == 1 ? matches[0].photo.name : nil
            status = "Verifying originals…"
            let families = try await project.relinkInWorkspace(matches)
            applyRelinks(families)
            status = families.count == 1 ? "Reconnected 1 original" : "Reconnected \(families.count.formatted()) originals"
        }
    }

    // A verified destination is always vacant, so the new identities cannot
    // shadow other selections or history entries during this pass.
    func applyRelinks(_ families: [URL: [Photo]]) {
        let replacements = families.mapValues { family in
            Dictionary(uniqueKeysWithValues: family.map { ($0.virtualCopy, $0) })
        }
        var moved = [Int]()
        var relinked = [Photo.ID: Photo](), before = [Photo.ID: Photo]()
        for i in photos.indices {
            let old = photos[i]
            guard var updated = replacements[old.url]?[old.virtualCopy] else { continue }
            // The background read may have finished while the move was being checked.
            if updated.needsOrientation, updated.digest == old.digest { updated.takeOrientation(from: old) }
            if let source = copied?.source, source.id == old.id, source.digest == old.digest {
                copied?.source = updated.restoringChanges(from: source)
            }
            if lastDevelopID == old.id { lastDevelopID = updated.id }
            if previousDevelopID == old.id { previousDevelopID = updated.id }
            if current == old.id { current = updated.id }
            if draft?.id == old.id { draft = nil }
            if let mark = exporting.removeValue(forKey: old.id) { exporting[updated.id] = mark }
            (relinked[old.id], before[old.id]) = (updated, old)
            moved.append(i)
            viewer.engine.checked(updated.url)
            moveUnread(old, to: updated)
            photos[i] = updated
        }
        // The same photos are selected. Keep typing, and keep hidden crop
        // targets too, including the crop restored by cancelling a slider.
        func remap(_ ids: Set<Photo.ID>) -> Set<Photo.ID> {
            Set(ids.map { relinked[$0]?.id ?? $0 })
        }
        selectedIDs = remap(selectedIDs)
        if let ids = pendingCrop?.selection { pendingCrop?.selection = remap(ids) }
        if let ids = keyboard.drag?.crop?.selection { keyboard.drag?.crop?.selection = remap(ids) }
        func snapshot(_ photo: Photo) -> Photo { relinked[photo.id]?.restoringChanges(from: photo) ?? photo }
        whenOpened.photos = whenOpened.photos.map(snapshot)
        whenOpened.source = whenOpened.source.map(snapshot)
        removedFromExport = removedFromExport.map { relinked[$0]?.id ?? $0 }
        replacement?.relink(relinked, from: before)
        viewedExport?.relink(relinked, from: before)
        for i in unreadExports.indices { unreadExports[i].relink(relinked, from: before) }
        index(moved: true, changed: moved)
        let remaining = originalIssues.filter { families[$0.key] == nil }
        if remaining.isEmpty && scope == .unavailable { scope = .all }
        showOriginalIssues(remaining)
        if monitor != nil { startMonitoring() }
    }

    func resumeAdding(from volume: URL? = nil) {
        let unfinished = photos.filter { photo in
            guard photo.needsDetails, photo.virtualCopy == nil else { return false }
            guard let volume else { return true }
            return photo.url.standardizedFileURL.pathComponents.starts(with: volume.standardizedFileURL.pathComponents)
        }.map(\.url)
        if !unfinished.isEmpty { ingest(unfinished, destination: nil, photographer: "") }
    }

    /// The originals an Add under way has finished so far.
    @ObservationIgnored private(set) var incoming: (added: [URL], copied: Bool)?

    private func addReferences(_ files: [URL], batch: ImportBatch, written: Photo.Written? = nil,
                               follow: @escaping @MainActor () -> Bool) async throws {
        var queue = JobQueue(count: files.count)
        let generation = jobGeneration
        var listed = [Photo]()
        defer { if generation == jobGeneration { project.saves.finishAdding() } }
        func finishListing() {
            let discard = listed.compactMap { model.find($0.id) }.filter { i in
                photos[i].needsDetails && !photos[i].hasPendingEdits && draft?.id != photos[i].id
            }
            discardPending(discard)
            index(moved: !discard.isEmpty)
        }
        // Publish dated rows even when every reader is waiting for the screen.
        // Tell the consumer how far we got, including known and missing paths.
        let (progress, arrivals) = AsyncStream<Int>.makeStream()
        let listRows: @MainActor @Sendable () async throws -> Void = { [self] in
            defer { arrivals.finish() }
            var remaining = files[...], seen = Set<Photo.ID>()
            while !remaining.isEmpty {
                let group = remaining.prefix(listed.isEmpty ? 1 : listed.count == 1 ? 3 : 32)
                remaining = remaining.dropFirst(group.count)
                let rows = try await batch.list(Array(group)).filter { seen.insert($0.id).inserted }
                try Task.checkCancellation()
                defer { arrivals.yield(remaining.startIndex) }
                guard let first = rows.first else { continue }
                guard rows.allSatisfy({ model.find($0.id) == nil }) else { throw Failure("A photo is already in the project.") }
                try await project.saves.drain()
                try Task.checkCancellation()
                try project.reserveOrder(rows)
                let show = listed.isEmpty && follow()
                if show {
                    clearFilters()
                    scope = .all
                }
                if ordering == .time { model.appendNew(true) }
                listed.append(contentsOf: rows)
                photos.append(contentsOf: rows)
                index()
                if show { select(first) }
            }
        }
        // Resolve one original once, then replace every provisional digest
        // in its family in the same transaction, keeping each version's edits.
        var copies = [Photo.ID: [Photo.ID]]()
        for photo in photos where photo.needsDetails && photo.virtualCopy != nil {
            copies[PathKey(photo.url.path), default: []].append(photo.id)
        }
        var changed = [Photo.ID]()
        var receipts = OriginalAudit.Receipts()
        var failures = [String](), failed = [URL](), skipped = [URL]()
        async let listing: Void = listRows()
        await withTaskGroup(of: Int.self) { group in
            var updates = progress.makeAsyncIterator(), through = 0
            var readers = [Imaging]()
            var row = 0, next = 0, ready = Set<Int>()
            while let slot = queue.next() {
                unfinished?.left = files.count - queue.progress.completed
                while slot >= through {
                    guard let end = await updates.next() else { return }
                    through = end
                }
                guard !Task.isCancelled else { return }
                let file = files[slot]
                workingFile = file.lastPathComponent
                status = "Adding \((queue.progress.completed + 1).formatted()) of \(files.count.formatted())  ·  \(file.lastPathComponent)"
                // Known and missing paths have a queue slot but no new row.
                // Only advance the read window when its own file is due.
                if row < listed.count, listed[row].url == file {
                    if row == 0 { readers = await viewer.referenceReaders(listed[row], count: files.count) }
                    // A large file or another volume opens alone when due.
                    // Resume on the next row back on the internal drive.
                    next = max(next, row)
                    while !readers.isEmpty, next < min(row + readers.count, listed.count),
                          Imaging.canReadAhead(listed[next], from: listed[0]) {
                        let index = next, reader = readers[next % readers.count], photo = listed[next]
                        group.addTask(priority: .utility) { [viewer] in
                            // A failed prefetch can be retried when this row is due.
                            try? await viewer.prepareReference(photo, using: reader)
                            return index
                        }
                        next += 1
                    }
                    while row < next, ready.remove(row) == nil, let index = await group.next() { ready.insert(index) }
                    row += 1
                }
                do {
                    try Task.checkCancellation()
                    guard let pending = model.find(PathKey(file.path)).map({ photos[$0] }), pending.needsDetails else {
                        guard try await batch.transfer(file) == nil else { throw Failure("The file became available after scanning. Add it again.") }
                        skipped.append(file)
                        queue.finish(skipped: 1)
                        continue
                    }
                    // An offline Classic reference has no stamp until the drive returns.
                    guard let stamp = await batch.referenceStamp(pending) else {
                        skipped.append(file)
                        queue.finish(skipped: 1)
                        continue
                    }
                    var details = try await viewer.admitReference(pending)
                    if details.digest == written?.digest { details.written = written }
                    let currentStamp: FileStamp? = if pending.pendingStamp == nil { try await EngineQueue.stamp(pending) } else { stamp }
                    try await project.saves.drain()
                    try Task.checkCancellation()
                    guard let i = model.find(pending.id), photos[i].digest == pending.digest, photos[i].pendingStamp == pending.pendingStamp,
                          currentStamp == stamp else {
                        throw Failure("The photo changed during import.")
                    }
                    var slots = [i]
                    for id in copies[pending.id] ?? [] {
                        guard let slot = model.find(id), photos[slot].digest == pending.digest else {
                            throw Failure("The photo changed during import.")
                        }
                        slots.append(slot)
                    }
                    let family = slots.map { details.restoringChanges(from: photos[$0]) }
                    try project.save(family, admission: pending.digest)
                    for (slot, photo) in zip(slots, family) {
                        if current == photo.id { endPreview() }
                        photos[slot] = photo
                        if let pending = draft, pending.id == photo.id { draft = details.restoringChanges(from: pending) }
                        changed.append(photo.id)
                    }
                    incoming?.added.append(file)
                    receipts[file] = (stamp, details.digest)
                    queue.finish(written: 1)
                    if queue.progress.refresh { index(changed: changed.compactMap { model.find($0) }); changed.removeAll() }
                } catch is CancellationError { break }
                catch { queue.finish(failed: 1); failed.append(file); failures.append("\(file.path) · \(error.localizedDescription)") }
            }
        }
        do { try await listing }
        catch is CancellationError { /* Keep edited rows even if the next group never appeared. */ }
        catch {
            if generation == jobGeneration {
                index(changed: changed.compactMap { model.find($0) })
                finishListing()
            }
            await viewer.finishAdding(listed)
            throw error
        }
        // An abandoned group can drain after another Add starts. Only
        // release its own provisional records in that case.
        guard generation == jobGeneration else {
            await viewer.finishAdding(listed)
            return
        }
        unfinished = nil
        await viewer.finishAdding()
        guard generation == jobGeneration else { return }
        model.update(photos, at: changed.compactMap { model.find($0) }, searchable: searchStarted, folder: folders.folder)
        finishListing()
        var issues = originalIssues
        for file in files {
            if let i = model.find(PathKey(file.path)), photos[i].needsDetails { issues[file] = photos[i].pendingStamp == nil ? .offline : .unfinished }
            else if receipts[file] != nil { issues[file] = nil }
        }
        if issues != originalIssues { showOriginalIssues(issues) }
        if !receipts.isEmpty || !issues.isEmpty { startMonitoring(receipts: receipts) }
        if !receipts.isEmpty {
            // Wait for a place before opening another original. The photo
            // can be edited, removed or replaced while it waits.
            Task(priority: .utility) { [weak self] in
                await withDiscardingTaskGroup { group in
                    for file in files where receipts[file] != nil {
                        guard let self, !self.closed, !Task.isCancelled else { group.cancelAll(); return }
                        let id = PathKey(file.path)
                        guard let index = self.model.find(id) else { continue }
                        let pending = self.photos[index]
                        let release = await self.worker.startPhoto(pending, .preview)
                        guard !self.closed, !Task.isCancelled, let i = self.model.find(id),
                              self.photos[i].digest == pending.digest else { release(); continue }
                        let photo = self.photos[i], worker = self.worker, viewer = self.viewer
                        group.addTask {
                            defer { release() }
                            try? await release.hold { try await worker.previewReader().saveAdmittedLoupe(photo) }
                            viewer.discardLoupe(photo)
                        }
                    }
                }
            }
        }
        let shots = importDraft?.selection.shots ?? ImportedPhotos.Listing(review: files)
        reportImport(.init(added: shots.count(Set(incoming?.added ?? [])), skipped: shots.count(Set(skipped)), failed: shots.count(Set(failed)),
                           folder: nil, cancelled: queue.progress.completed < files.count))
        if !failures.isEmpty || error != nil {
            error = ([error, status].compactMap { $0 } + ImportReceipt.reasons(failures)).joined(separator: "\n")
        }
    }

    func merge(_ panorama: Panorama) {
        merge(panorama.photos, unusedPhotos: { panorama.unusedPhotos }) { [viewer] taken in try await viewer.merge(panorama, avoiding: taken) }
    }

    func merge(_ double: DoubleExposure) {
        merge(double.photos) { [viewer] taken in try await viewer.merge(double, avoiding: taken) }
    }

    /// Writes a double exposure again. If the app ends before the project knows the new file, a tracked folder must
    /// not offer it as a new photo.
    func update(_ photo: Photo, with double: DoubleExposure) {
        merge(double.photos, over: photo) { [viewer, saves = project.saves] taken in
            try await viewer.merge(double, over: photo, avoiding: taken) { digest in try await saves.perform { try $0.hide(digest) } }
        }
    }

    /// Saves one new photo next to the first of these and adds it to the project, or moves `old` there.
    /// Stop puts a finished one in the Trash.
    private func merge(_ parts: [Photo], over old: Photo? = nil, unusedPhotos: @escaping () -> [String] = { [] },
                       write: @escaping (_ taken: Set<PathKey>) async throws -> PublishedFile) {
        guard job == nil else { return }
        sheet = nil
        let work = UnfinishedWork(kind: .merging, left: 1, total: PhotoCount(files: 1, pairs: 0))
        let generation = jobGeneration
        var made: PublishedFile?
        run(wait: "Finish merging first", work: work, finally: { [self] in
            guard let made, model.find(PathKey(made.url.path)) == nil else { return }
            // A project that has just gone may have been saved with it.
            let place = project.atOriginalPath ? await made.takeBack() : .unknown, name = made.url.lastPathComponent
            let words: String? = switch place {
            case .trashed: "\(name) is in the Trash."
            case .left: "\(name) was left in the folder."
            case .unknown: "\(name) may still be in the folder."
            case .gone: nil
            }
            // Without an answer from the drive the job has already ended, with one word. Only its own word gets more.
            if generation == jobGeneration { leftBehind = words }
            else if let words, givenUp == generation { status = "Cancelled. \(words)" }
        }) { [self] in
            let revision = selectionRevision
            if old == nil { incoming = ([], false) }
            defer { if generation == jobGeneration { incoming = nil } }
            status = "Merging \(PhotoCount(files: parts.count, pairs: 0).label)…"
            let merged = try await write(Set(photos.map { PathKey($0.url.path) })), file = merged.url
            made = merged
            try Task.checkCancellation()
            guard generation == jobGeneration else { return }
            if let old { return try await move(old, to: merged, frame: parts[0]) }
            let batch = try await ImportBatch(engine: worker, destination: nil, photographer: parts[0].photographer, library: photos)
            try await addReferences([file], batch: batch, written: merged.written) { false }
            guard generation == jobGeneration, let place = model.find(PathKey(file.path)) else { return }
            let dated = photos[place].capture == parts[0].displayCapture
            if error == nil {
                let unused = unusedPhotos()
                let notice = unused.isEmpty ? "" : ". \(skippedPhotoNames(unused)) added nothing"
                status = "Saved \(file.lastPathComponent)" + notice + (dated ? "" : ". Couldn’t update the capture time.")
            }
            if revision == selectionRevision, model.find(photos[place].id, visible: true) != nil { select(photos[place]) }
        }
    }

    /// Moves a double exposure on to the file that Update has just written for it, with its edits and its virtual
    /// copies. Until the project is saved nothing has changed, and the last edit under the old name comes before that.
    private func move(_ photo: Photo, to made: PublishedFile, frame: Photo) async throws {
        let generation = jobGeneration
        var found = try await worker.withPhoto(frame, .importing) { [worker] in try await worker.ingest(made.url) }
        guard found.digest == made.written.digest, found.recipe != nil else { throw Failure("The new file can’t be opened. Nothing has changed.") }
        found.written = made.written
        var slots = [Int]()
        repeat {
            try await project.saves.drain()
            try Task.checkCancellation()
            guard generation == jobGeneration else { return }
            slots = photos.indices.filter { photos[$0].url == photo.url }
            guard !slots.isEmpty else { throw Failure.changedOriginal }
            guard keepBeforeRelink(Set(slots.map { photos[$0].id })) else { throw Failure(error ?? "Finish the current edit before updating.") }
        } while project.saves.hasPendingChanges
        let family = slots.map { photos[$0] }, moved = family.map { resolvingBalance($0.updated(from: found)) }
        try project.move(family, to: moved)
        applyRelinks([photo.url: moved])
        for (slot, old) in zip(slots, family) { model.fit(at: slot, from: old.uprightSize, to: found.uprightSize, inverses: inverses.allObjects) }
        if moved.contains(where: { $0.id == current }) { endPreview() }
        // Stop comes too late now, and so does Quit.
        let place = await Task { [viewer, photos] in await viewer.clear(family[0], in: photos) }.value
        guard generation == jobGeneration, error == nil else { return }
        let rest = switch place {
        case .trashed: ". The earlier file is in the Trash."
        case .left, .unknown: ". \(photo.name) stays in the folder."
        case .gone: ""
        }
        status = "Saved as \(made.url.lastPathComponent)" + rest
    }

    func ingest(_ files: [URL], destination: URL?, second: URL? = nil, subfolder: String? = nil, listed: [URL]? = nil, known: [URL: ImportedPhotos.Copy] = [:], others: String? = nil,
                photographer: String, reviewing: Bool = false, saved: CardImport.Destination? = nil,
                tracking: URL? = nil) {
        let discovery = reviewing ? monitor?.discovery : nil
        guard !reviewing || discovery != nil else { error = "Choose Library → Look for New Photos before importing."; return }
        // A photographer can keep culling while the card copies or Add lists files.
        let revision = selectionRevision, place = scope, filters = filter, position = gridPosition ?? 0
        let canFollow = selected.count <= 1 && comparison == nil && !keepingCandidate && filters.search.isEmpty
        @MainActor func follow() -> Bool {
            canFollow && revision == selectionRevision && scope == place && filter == filters && (gridPosition ?? 0) == position &&
                !presenting && !develop && !loupe && !workspace.full && comparison == nil && !keepingCandidate &&
                draft == nil && !toolOpen && (keyboard.view == nil || keyboard.free)
        }
        final class Folders { var made = [URL]() }
        let folders = Folders()
        let submitted = sheet == .ingest ? importDraft : nil
        let work = UnfinishedWork(kind: .importing, left: files.count, total: PhotoCount(urls: files))
        run(wait: "Finish importing first", work: work, finally: { await CardImport.removeEmpty(folders.made) }) { [self] in
            workingFile = files.count == 1 ? files[0].lastPathComponent : nil
            status = "Preparing import…"
            guard !files.isEmpty else { throw Failure("No supported photographs found.") }
            let generation = jobGeneration
            var folder: URL?, other: URL?, sources = Set<URL>(), parent: CardImport.Destination?
            let cards = importCards
            // A rejected destination leaves the source and ticks available for another try.
            @MainActor func accepted() {
                if let submitted, importDraft === submitted { importDraft = nil }
            }
            // With a second copy, a photo that the project has only goes to the drive that lacks it. Without one, a tick means copy it anyway.
            let wanted = second == nil ? Set(known.keys) : []
            if let destination {
                let copies = try await CardImport.prepareCopies(destination, second: second,
                    photographer: subfolder, saved: saved, cards: cards, files: files)
                folders.made = copies.made
                (folder, other, sources, parent) = (copies.folder, copies.second, copies.sources, copies.parent)
                try Task.checkCancellation()
            }
            let report = UUID()
            let batch = try await ImportBatch(engine: worker, destination: folder, photographer: photographer, library: photos,
                                              cameraFirst: folder != nil && !reviewing)
            try Task.checkCancellation()
            incoming = ([], folder != nil)
            defer { if generation == jobGeneration { incoming = nil } }
            if folder == nil && !reviewing {
                // Before the long part. Whatever Stop, Quit or an unreadable file leaves out comes back in the review.
                if let tracking, !trackingIncludes(tracking) { includeTrackedFolder(tracking) }
                var picture: Task<Void, Never>?
                if let submitted, let first = files.first, Imaging.raw.contains(first.pathExtension.lowercased()) {
                    picture = Task { await submitted.selection.prepareGrid(first) }
                }
                defer { picture?.cancel() }
                try await addReferences(files, batch: batch, follow: follow)
                if generation == jobGeneration, let incoming {
                    if !incoming.added.isEmpty || error == nil && !Task.isCancelled { accepted() }
                    offerBursts(incoming.added)
                }
                return
            }
            let backup: ImportBatch?
            if let other {
                backup = try await ImportBatch(engine: worker, destination: other, photographer: photographer, library: photos)
            } else { backup = nil }
            try Task.checkCancellation()
            let separate = try await batch.checkDrives(second: backup, cards: cards, sources: sources)
            try Task.checkCancellation()
            let plan = try await batch.plan(files, second: backup, wanted: wanted) { [self] checked, total in
                guard generation == jobGeneration else { return }
                status = "Checking \(checked.formatted()) of \(total.formatted()) earlier \(total == 1 ? "copy" : "copies")"
            }
            try Task.checkCancellation()
            if let folder { try await plan.checkSpace(folder, backup: other) }
            let listed = listed ?? files
            var progress = ImportBatch.Plan.Progress(plan)
            var invalid = Set<URL>()
            var receipts = OriginalAudit.Receipts()
            var failures = plan.failures
            let shots = submitted?.selection.shots ?? ImportedPhotos.Listing(review: listed)
            var failedFiles = Set<URL>()
            var first: Photo?
            var trimGrid = folder != nil && !reviewing && viewer.memory < 16 << 30
            @MainActor func showFirst(_ photo: Photo) {
                guard follow() else { return }
                clearFilters()
                scope = .all
                select(photo)
            }
            defer {
                if generation == jobGeneration {
                    index()
                    if let first {
                        if reviewing { showFirst(first) }
                        startMonitoring(receipts: receipts)
                        offerBursts(Array(progress.added.subtracting(invalid)), earlier: known.values.map(\.url))
                    }
                }
            }
            var reviewed = [Photo]()
            if generation == jobGeneration { completed = {
                let waiting = progress.waiting, checked = Set(waiting.map(\.source)).union(progress.imported(excluding: invalid))
                return (shots.count(checked).label + " copied and checked.",
                        (waiting.map(\.url) + reviewed.map(\.url)).map { "\($0.path) · Copied but not added." })
            } }
            var missing = [ImportBatch.File]()
            var left = PhotoCount.zero
            var openingFailures = [String]()
            var transferred = false
            // The reader takes everything available each time it catches up.
            let (copies, arrivals) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            @MainActor func opening() {
                guard generation == jobGeneration else { return }
                if !reviewing { unfinished?.left = (transferred ? progress.ready.count : files.count) - progress.opened }
                guard transferred, progress.opened < progress.ready.count else { return }
                let file = progress.ready[progress.opened].source
                workingFile = file.lastPathComponent
                status = "Opening \((progress.opened + 1).formatted()) of \(progress.ready.count.formatted())  ·  " + (folder == nil ? file.lastPathComponent : "Transfers finished" + (left.files == 0 ? "" : ", \(left.label) failed"))
            }
            // Keep the card moving while verified destinations open. The
            // transfer owns progress and disconnection until the last copy.
            let transfer: @MainActor @Sendable () async -> Void = { [self] in
                defer { arrivals.finish() }
                for (slot, planned) in plan.items.enumerated() {
                    if Task.isCancelled { break }
                    let file = planned.url
                    workingFile = file.lastPathComponent
                    let verb = folder == nil ? "Checking" : "Copying"
                    status = "\(verb) \((progress.completed + 1).formatted()) of \(plan.items.count.formatted())  ·  \(file.lastPathComponent)"
                    if folder != nil, slot == 0 { await batch.readAhead(planned) }
                    let next = folder != nil && slot + 1 < plan.items.count ? plan.items[slot + 1] : nil
                    async let reading: Void = batch.readAhead(next)
                    let before = progress.ready.count
                    do {
                        try Task.checkCancellation()
                        if !planned.sidecar { try await discovery?.validateAddition(file) }
                        if folder == nil {
                            let item = try await batch.transfer(file)
                            progress.finish(planned, original: item, failed: false)
                        } else {
                            let result = try await batch.copy(planned, second: backup)
                            progress.finish(planned, original: result.item, failed: !result.failures.isEmpty)
                            failures.append(contentsOf: result.failures)
                            // Without a new row nobody would hear about this RAW. The report still has to name a damaged one.
                            if let photo = result.known, unreadRAW[photo.digest] != nil { queueRead(photo, report: report) }
                        }
                    } catch is CancellationError { break }
                    catch {
                        progress.finish(planned, original: nil, failed: true)
                        if folder == nil { failedFiles.insert(file) }
                        failures.append("\(file.path) · \(error.localizedDescription)")
                    }
                    if !reviewing, progress.ready.count > before { arrivals.yield() }
                    // A slow next read cannot hold back a checked shot.
                    await reading
                }
                missing = progress.missing
                if folder != nil, generation == jobGeneration, missing.count < plan.items.count || failures.isEmpty && !Task.isCancelled {
                    accepted()
                    importCards.removeAll()
                }
                transferred = true
                left = shots.count(Set(missing.filter { !$0.sidecar }.map(\.url)))
                opening()
                if reviewing { arrivals.yield() }
            }
            async let copying: Void = transfer()
            let admit: @MainActor @Sendable (Int, ImportBatch.Original) async -> Bool = { [self] i, item in
                if !reviewing { await PhotoBudget.rowDuringEdit() }
                if Task.isCancelled { return false }
                let file = item.source
                do {
                    // Keep the first selection ready to edit while Copy runs.
                    // The final admission can then use the same place.
                    let keep = (!reviewing && first == nil) || transferred && i + 1 == progress.ready.count
                    let photo = try await batch.open(item, viewer: keep ? viewer : nil) { [self] photo, unread in
                        if folder == nil { try await discovery?.validateAddition(file) }
                        try Task.checkCancellation()
                        // Between grid refreshes the newest copies are not indexed yet.
                        if let existing = model.find(photo.id) ?? photos[model.count...].firstIndex(where: { $0.id == photo.id }) {
                            guard photos[existing].digest == photo.digest else {
                                throw Failure("Another photo in this project already uses this destination.")
                            }
                            return false
                        }
                        if !reviewing {
                            try await project.saves.drain()
                            try Task.checkCancellation()
                            try project.admit(photo, unread: unread)
                            photos.append(photo)
                            if unread {
                                unreadRAW[photo.digest] = unreadRAW[photo.digest] ?? ""
                                queueRead(photo, report: report)
                            }
                        }
                        return true
                    }
                    guard generation == jobGeneration else { return false }
                    let entered = progress.finishOpening(photo?.url)
                    opening()
                    guard entered, let photo else { return true }
                    if reviewing { reviewed.append(photo); return true }
                    if first == nil {
                        // Follow once, before the remaining copies open. Never
                        // take the selection back at the end of the batch.
                        first = photo
                        index()
                        showFirst(photo)
                    } else if progress.added.count.isMultiple(of: 4) || current == visible.last?.id { index() }
                    // Navigator and the histogram open the first selection even
                    // in Grid. The finished picture can outlive the full RAW.
                    if trimGrid, let first, first.isRaw, first.id == current,
                       !develop, !loupe, !workspace.full, comparison == nil, !drafting, viewer.hasEngineFrame(first) {
                        trimGrid = false
                        await viewer.returnToGrid()
                    }
                } catch is CancellationError { return false }
                catch {
                    failedFiles.insert(file)
                    progress.finishOpening(nil)
                    opening()
                    openingFailures.append("\(file.path) · \(error.localizedDescription)")
                }
                return true
            }
            for await _ in copies {
                guard !Task.isCancelled, generation == jobGeneration else { break }
                await batch.forOpening(progress.ready[progress.opened...], visit: admit)
            }
            await copying
            let transferFailures = failures.count
            failures += openingFailures
            guard generation == jobGeneration else { return }
            if !reviewing { unfinished = nil }
            workingFile = nil
            var changed: [URL]
            (changed, receipts) = await batch.recheck(added: progress.added)
            if let discovery {
                invalid = Set(changed)
                reviewed.removeAll { invalid.contains($0.url) }
                // After Stop, an Add leaves every photo in the list, while checked copies stay as with any Copy.
                // The file stamps notice another drive at the same path, also while the window is closed.
                if folder == nil { try await discovery.recheck(reviewed.map(\.url)) }
                guard generation == jobGeneration else { return }
                if let initial = reviewed.first {
                    // Stop keeps copies already checked by this review.
                    try await project.saves.drain()
                    guard generation == jobGeneration else { return }
                    try project.save(reviewed, admission: "")
                    accepted()
                    photos.append(contentsOf: reviewed)
                    first = initial
                    index()
                    let ids = try model.identities(reviewed.map(\.id))
                    registerUndo(projectChange: true) { try $0.removeVersions(ids, review: true) }
                }
                unfinished = nil
                if folder == nil {
                    let imported = progress.imported(excluding: invalid)
                    let skipped = Set(plan.items.prefix(progress.completed).map(\.url)).subtracting(imported).subtracting(failedFiles)
                    reportImport(.init(added: shots.count(imported), skipped: shots.count(skipped), failed: shots.count(failedFiles),
                                       folder: nil, cancelled: progress.completed < plan.items.count || !progress.waiting.isEmpty))
                    if !failures.isEmpty { error = ([status] + ImportReceipt.reasons(failures)).joined(separator: "\n") }
                    return
                }
            }
            if let backup {
                let other = await backup.recheck(added: progress.added)
                changed += other.changed
                receipts.merge(other.receipts) { first, _ in first }
            }
            failures += changed.map { "\($0.path) · The checked copy changed or disappeared." }
            let incomplete = transferFailures > 0 || !changed.isEmpty
            let firstCopies = await batch.newPhotos, secondCopies = await backup?.newPhotos ?? []
            let new = firstCopies.union(secondCopies), out = await batch.leftOut
            let sidecars = await batch.newSidecars.union(await backup?.newSidecars ?? [])
            guard generation == jobGeneration else { return }
            // Copies from an earlier import can be on a third drive.
            let drives = backup == nil ? "" : (separate ? " on " : " in ") + (out.isEmpty ? "both " : "two ") + (separate ? "drives" : "folders")
            let ticked = Set(files), unticked = Set(listed).subtracting(ticked), marked = unticked.compactMap { known[$0] }
            let copied = shots.count(new)
            let elsewhere = (backup == nil ? Array(out.values) : []) + marked
            var omitted = [String]()
            if !elsewhere.isEmpty {
                let copies = Set(unticked.filter { known[$0] != nil }).union(backup == nil ? Set(out.keys) : [])
                omitted.append("\(shots.count(copies).photos.formatted()) already in " + ImportedPhotos.places(elsewhere))
            }
            if unticked.count > marked.count { omitted.append("\(shots.count(unticked.filter { known[$0] == nil }).photos.formatted()) left unselected") }
            if let others { omitted.append(others + " not copied") }
            let waiting = progress.waiting
            let imported = shots.count(progress.imported(excluding: invalid)).photos
            let remaining = plan.items.dropFirst(progress.completed)
            // Stop can come between the two copies of one file.
            let half = remaining.first { new.contains($0.url) || sidecars.contains($0.url) }?.url, place = separate ? "on one drive" : "in one folder"
            let failed = shots.count(Set(missing.filter { !$0.sidecar }.map(\.url)).subtracting(remaining.map(\.url))).photos
            if failed > 0 { omitted.append("\(failed.formatted()) failed") }
            if !remaining.isEmpty || Task.isCancelled && !waiting.isEmpty {
                let uncopied = shots.count(Set(remaining.filter { !$0.sidecar && $0.url != half }.map(\.url)))
                status = uncopied.files == 0 ? "Cancelled." : "Cancelled. \(uncopied.label) not copied yet."
                if let half { status += " \(half.lastPathComponent) is only \(place)." }
                if !omitted.isEmpty { status += " \(omitted.joined(separator: ", "))." }
                if imported > 0 { status += " \(imported.formatted()) imported." }
            } else if incomplete {
                let reason = failures.first?.components(separatedBy: " · ").last ?? "Check the import report."
                status = (["Copy incomplete (\(imported.formatted()) imported)"] + omitted + [reason]).joined(separator: " · ")
            } else {
                let there = shots.count(ticked).photos - copied.photos - (backup == nil ? shots.count(Set(out.keys)).photos : 0)
                if there > 0 { omitted.insert("\(there) already" + (backup == nil ? " there" : drives), at: 0) }
                if !failedFiles.isEmpty { omitted.append("\(shots.count(failedFiles).label) could not be added") }
                // What was not copied comes first, because the offer to stack a burst can cut off the end.
                status = omitted.isEmpty ? "" : omitted.joined(separator: ", ") + " · "
                if !new.isEmpty {
                    status += (omitted.isEmpty && copied.photos > 1 && copied.pairs == 0 ? "All " : "") + copied.label + " copied and checked"
                    status += (firstCopies.isEmpty || secondCopies.isEmpty ? "" : drives) + "."
                } else if !sidecars.isEmpty {
                    status += (sidecars.count == 1 ? "1 XMP file" : "\(sidecars.count.formatted()) XMP files") + " copied and checked."
                } else { status += "Checked again, nothing new to copy." }
                if failures.isEmpty, let parent {
                    try project.saves.submit("the import destination") { try $0.remember(parent, for: photographer) }
                }
            }
            if !waiting.isEmpty {
                // The other half of a stopped pair is already counted above.
                let pending = Set(waiting.map(\.source))
                let partial = shots.jpeg.contains { pending.contains($0.key) != pending.contains($0.value) }
                let label = partial ? PhotoCount.fileLabel(pending.count) : shots.count(pending).label
                status += " \(label) copied but not added. Import again to add \(waiting.count == 1 ? "it" : "them")."
            }
            if !separate { status += " flowstate can’t tell whether the drives are separate." }
            if !new.isEmpty, remaining.isEmpty, !incomplete { weigh([copied.label]) }
            if !missing.isEmpty || !waiting.isEmpty || !failures.isEmpty || error != nil {
                var details = [error, status].compactMap { $0 }
                // A vanished drive can produce several errors per photo.
                // Keep those paths, and name every copy that failed to open.
                details += changed.isEmpty ? ImportReceipt.reasons(failures, nameAll: !openingFailures.isEmpty) : failures
                details += waiting.map { "\($0.url.path) · Copied but not added." }
                details += remaining.map { "\($0.url.path) · " + ($0.url == half ? "Only \(place)." : "Not copied yet.") }
                error = details.joined(separator: "\n")
                openReports.insert(report)
            }
        }
    }

    // Copy adds a RAW with its camera picture. What the project says about its own pixels, by contents: nothing once
    // they have been read, an empty reason until then, or why they can’t be.
    @ObservationIgnored private var unreadRAW = [String: String]()
    private typealias CopyCheck = (photo: Photo, report: UUID?)
    private var pendingRAW = [CopyCheck]()
    private var rawChecks = [String: Task<Void, Never>]()
    var checkingRAW: Int { pendingRAW.count + rawChecks.count }
    @ObservationIgnored private var openReports = Set<UUID>()
    private(set) var unreadableCopies = [(report: UUID?, reason: String)]()

    func showUnreadableCopies() {
        guard !unreadableCopies.isEmpty, error == nil else { return }
        error = unreadableCopies.map(\.reason).joined(separator: "\n")
        openReports = Set(unreadableCopies.compactMap(\.report))
        unreadableCopies.removeAll()
    }

    /// New metadata changes a RAW’s contents but not its pixels.
    private func moveUnread(_ old: Photo, to new: Photo) {
        guard old.digest != new.digest, let reason = unreadRAW[old.digest] else { return }
        unreadRAW[new.digest] = reason
        if !reason.isEmpty { viewer.knownUnreadable(new, reason) }
    }

    private func queueRead(_ photo: Photo, report: UUID? = nil) {
        // Copying a card again can meet a RAW that still waits from last time.
        if let i = pendingRAW.firstIndex(where: { $0.photo.digest == photo.digest }) {
            if let report { pendingRAW[i].report = report }
            return
        }
        pendingRAW.append((photo, report))
    }

    /// Go on with the RAWs that nobody has read when the project opens and when the drive returns. A damaged one is
    /// read again only on opening, because a newer flowstate may manage it.
    private func queueUnread(reopened: Bool = false) {
        guard !unreadRAW.isEmpty else { return }
        var known = Set(pendingRAW.map(\.photo.digest)).union(rawChecks.keys)
        for photo in photos where photo.isRaw && issue(for: photo) == nil {
            guard let reason = unreadRAW[photo.digest], reopened || reason.isEmpty, known.insert(photo.digest).inserted else { continue }
            queueRead(photo)
        }
        checkCopies()
    }

    private func checkCopies() {
        guard !closed, job == nil else {
            for task in rawChecks.values { task.cancel() }
            return
        }
        let width = viewer.memory < 24 << 30 ? 1 : 2, next = neighbor(1)?.id
        while rawChecks.count < (PhotoBudget.unedited ? width : 1) {
            // A cancelled one can still be finishing when its successor is due.
            func first(_ wanted: (Photo) -> Bool) -> Int? { pendingRAW.firstIndex { rawChecks[$0.photo.digest] == nil && wanted($0.photo) } }
            guard let slot = first({ $0.id == current }) ?? first({ $0.id == next }) ?? first({ _ in true }) else { return }
            let item = pendingRAW.remove(at: slot), photo = item.photo
            rawChecks[photo.digest] = Task(priority: .medium) { [weak self] in
                guard let self else { return }
                defer {
                    rawChecks[photo.digest] = nil
                    checkCopies()
                }
                await PhotoBudget.afterEdits()
                let release = await worker.startPhoto(photo, .preview)
                defer { release() }
                // Somebody may have removed the photo, or read the same contents in another file.
                guard let known = unreadRAW[photo.digest], photoAtPath(photo)?.digest == photo.digest else { return }
                let reason: String?
                do {
                    try Task.checkCancellation()
                    reason = try await release.hold { try await self.viewer.checkCopiedRAW(photo) }
                } catch is CancellationError { return queueRead(photo, report: item.report) }
                // The drive is away, the file is another one or Metal stopped. The photo stays unread until queueUnread.
                catch { return }
                unreadRAW[photo.digest] = reason
                if reason != known {
                    Task { try? await project.saves.perform { try $0.pixelsRead(photo.digest, failure: reason) } }
                    originalRevision &+= 1
                }
                guard let reason else { return viewer.discardLoupe(photo) }
                // Name it once. After that the warning on its tile stays, and only another Copy names it again.
                guard known.isEmpty || item.report != nil, !closed else { return }
                let text = "\(photo.url.path) · Copied but couldn’t be read. \(reason)"
                if let report = item.report, openReports.contains(report), let message {
                    self.message = message + "\n" + text
                } else { unreadableCopies.append((item.report, text)) }
            }
        }
    }

    struct ExportSummary {
        /// One number of the result, such as 2 skipped, and how the report draws each of these photos.
        struct Tally {
            let number: Int, label: String, cell: PhotoCell.Kind
        }
        /// Files with one reason, such as those that already existed.
        struct Note: Equatable {
            var names = [String]()
            let reason: String
        }

        let title: String
        var batch: DeliveryBatch
        var folder: URL { batch.folder }
        /// All photos of the batch, whatever became of them.
        let total: PhotoCount
        /// The whole result in one sentence.
        let counts: String
        let tally: [Tally]
        /// What else `counts` says, such as 1 photo without RAW.
        let remarks: [String]
        /// Every photo is in one of the numbers, and only in that one. Otherwise they all count files.
        let countsPhotos: Bool
        var skippedRaw = Set<Photo.ID>()
        var groups: [(reason: String, items: [DeliveryReport.Missing])]
        let details: [Note]
        var retry: DeliveryBatch?
        var outcomes: [Photo.ID: ExportOutcome]

        mutating func relink(_ candidates: [Photo.ID: Photo], from before: [Photo.ID: Photo]) {
            let moved = batch.relink(candidates, from: before)
            retry?.relink(moved, from: before)
            for i in groups.indices {
                for j in groups[i].items.indices { groups[i].items[j].relink(moved) }
            }
            for (old, photo) in moved {
                if skippedRaw.remove(old) != nil { skippedRaw.insert(photo.id) }
                if let outcome = outcomes.removeValue(forKey: old) { outcomes[photo.id] = outcome }
            }
        }
    }
    var exportDraft: ExportDraft?
    var exportAsked = false
    var exportBatch: DeliveryBatch?
    // Keep reports separate from the next delivery and its selection.
    private var unreadExports = [ExportSummary]()
    private var viewedExport: ExportSummary?
    var exportSummary: ExportSummary? { sheet == .export ? viewedExport : unreadExports.last }

    func showExportReport() {
        guard !presenting, exportProgress == nil, !unreadExports.isEmpty else { return }
        openExportReport()
    }

    private func openExportReport() {
        viewedExport = unreadExports.last
        sheet = .export
        if sheet == .export { unreadExports.removeLast() } else { viewedExport = nil }
    }

    var exportedFolder: URL?
    var exportNotice: String?
    var replacement: DeliveryBatch?

    // Read once. macOS may still return the old setting right after a change.
    private static var savedExport: DeliveryBatch.Previous??
    var previousExport: DeliveryBatch.Previous? {
        get {
            if let known = Self.savedExport { return known }
            var saved = UserDefaults.standard.data(forKey: "previousExport")
                .flatMap { try? JSONDecoder().decode(DeliveryBatch.Previous.self, from: $0) }
            if saved?.options.afterExport == nil { saved?.options.afterExport = AfterExport.saved }
            Self.savedExport = .some(saved)
            return saved
        }
        set {
            Self.savedExport = .some(newValue)
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "previousExport")
        }
    }

    func exportSelection() {
        guard canShow(.export) else { return }
        sheet = .export
    }

    func exportAgain() {
        guard job == nil, !presenting, !selected.isEmpty, WorkspaceKeys.finishEntry(), keepTool(), draft == nil else { return }
        guard let previous = previousExport else {
            exportNotice = nil
            sheet = .export
            return
        }
        let targets = selection
        let total = PhotoCount(files: targets.count, pairs: ImportedPhotos.Listing(export: targets).jpeg.count)
        run(wait: Self.exportWait, work: UnfinishedWork(left: targets.count, total: total)) { [self] in
            status = "Checking export folder…"
            let prepared = try await worker.prepareExport(targets, project: photos, repeating: previous, journal: Project.Journal(project))
            try Task.checkCancellation()
            status = "Ready"
            guard let batch = prepared else {
                exportNotice = "Previous folder unavailable. Choose another folder."
                sheet = .export
                return
            }
            let checked = await checkingRoom(batch)
            try Task.checkCancellation()
            if checked.asks() { replacement = checked } else { try await deliver(checked) }
        }
    }

    func confirmReplacement() {
        guard let batch = replacement, job == nil else { return }
        replacement = nil
        startExport(batch.updating { photoAtPath($0) })
    }

    // An export report can outlive a photo removed from the project.
    private func reportedPhoto(_ photo: Photo) -> Photo? {
        guard let found = photoAtPath(photo), found.sameOriginal(as: photo) else { return nil }
        return found
    }

    /// The edits used at export, on the originals as the project knows them now.
    func reportedPictures(_ summary: ExportSummary) -> [Photo] {
        summary.batch.pictures.map { reportedPhoto($0)?.restoringChanges(from: $0) ?? $0 }
    }

    private func remaining(_ item: DeliveryReport.Missing) -> Photo.ID? {
        reportedPhoto(item.source)?.id ?? item.partner.flatMap { reportedPhoto($0)?.id }
    }

    func remainingSkippedRaw(in summary: ExportSummary) -> Set<Photo.ID> {
        guard !summary.skippedRaw.isEmpty else { return [] }
        return Set(summary.batch.skippedRawPhotos.compactMap { reportedPhoto($0)?.id }).intersection(summary.skippedRaw)
    }

    func canRetry(_ summary: ExportSummary) -> Bool {
        summary.retry != nil && summary.groups.contains { $0.items.contains { remaining($0) != nil } }
    }

    func retryExport() {
        guard job == nil, let summary = exportSummary, let retry = summary.retry, canRetry(summary) else { return }
        // Refresh both siblings before deciding whether to warn.
        let batch = retry.updating { reportedPhoto($0) }.updating { photoAtPath($0) }
        // Close the old report now so Try Again can immediately reopen Export. Questions come back to it.
        let open = viewedExport != nil
        if open { sheet = nil }
        guard batch.count > 0 else { return }
        run(wait: Self.exportWait, work: UnfinishedWork(left: batch.count, total: batch.photoCount)) { [self] in
            let checked = await checkingRoom(batch)
            try Task.checkCancellation()
            guard checked.asks() else { return try await deliver(checked) }
            if open {
                unreadExports.append(summary)
                if sheet == nil || sheet == .export { openExportReport() }
            }
            replacement = checked
        }
    }

    /// Stands in for the drives in checks and captures.
    static var driveRoom: @Sendable (URL) async -> DriveRoom? = DriveRoom.read

    /// Looks at the drive again right before an export, which never waits longer than two seconds for it.
    func checkingRoom(_ batch: DeliveryBatch) async -> DeliveryBatch {
        let answer = Task { [worker, read = Self.driveRoom, drawn = exportDraft?.drawn ?? []] () -> String? in
            guard let drive = await read(batch.folder),
                  let size = try await worker.exportSize(batch.preview.files, options: batch.options, drawn: drawn),
                  size.crowds(drive) else { return nil }
            return size.label(drive)
        }
        let limit = Task { try await Task.sleep(for: .seconds(2)); answer.cancel() }
        defer { limit.cancel() }
        var batch = batch
        batch.shortage = try? await answer.value
        return batch
    }

    func showMissingExports() {
        guard let summary = exportSummary else { return }
        let ids = Set(summary.groups.flatMap { $0.items.compactMap { remaining($0) } })
            .union(remainingSkippedRaw(in: summary))
        if viewedExport != nil { unreadExports.append(summary) }
        sheet = nil
        if reveal(ids).count != ids.count { recall(SavedFilter(name: "")) }
        send(.grid)
        select(ids)
        gridPosition = nil
    }

    func export(_ batch: DeliveryBatch, reviewed: Set<Photo.ID> = []) {
        guard job == nil else { return }
        let batch = batch.updating { photoAtPath($0) }
        if batch.asks(reviewed: reviewed) {
            replacement = batch
            return
        }
        startExport(batch)
    }

    private func startExport(_ batch: DeliveryBatch) {
        if viewedExport != nil { sheet = nil }
        let dismissDraft = sheet == .export
        guard batch.count > 0 else {
            if dismissDraft { exportDraft = nil; sheet = nil }
            return
        }
        run(wait: Self.exportWait, work: UnfinishedWork(left: batch.count, total: batch.photoCount)) { [self] in
            // Start delivery before the restored workspace can queue previews.
            if dismissDraft, sheet == .export {
                exportDraft = nil
                sheet = nil
            }
            try await deliver(batch)
        }
    }

    private func deliver(_ batch: DeliveryBatch) async throws {
        exportBatch = batch
        previousExport = batch.previous
        if batch.options.format != .raw { batch.options.action.remember() }
        try Task.checkCancellation()
        let generation = jobGeneration
        journal = Project.Journal(project)
        exporting = Dictionary(batch.photoIDs.map { ($0, .waiting) }) { first, _ in first }
        defer {
            if generation == jobGeneration {
                exportBatch = nil
                exportOutcomes = [:]
                exporting = exporting.mapValues { _ in .unfinished }
            }
        }
        status = "Exporting 0 of \(batch.count.formatted())"
        let total = batch.photoCount
        unfinished = UnfinishedWork(left: batch.count, total: total)
        var results = [DeliveryReport]()
        // JPEG + RAW makes two files from one photo, and a RAW and JPEG that don't match are exported one by one. Each file can
        // end differently, so then all numbers count files. No photo stands in two of them.
        let countsPhotos = batch.options.format != .both && total.pairs == 0
        func size(_ number: Int) -> String { countsPhotos ? PhotoCount(files: number, pairs: 0).label : PhotoCount.fileLabel(number) }
        func exported() -> String { size(results.reduce(0) { $0 + $1.written.count }) + " exported" }
        completed = { (exported() + ".", []) }
        // An in-flight decoder may still be finishing a synchronous call.
        // Drain the cancelled checks before Export can open the same RAW.
        // Export itself reports any photos stopped during this wait.
        for task in rawChecks.values { await task.value }
        results = try await viewer.export(batch, journal: journal) { [self] finished, ids, report in
            guard generation == jobGeneration else { return }
            results.append(report)
            // Each proof represents one plan, which can have both a JPEG and a RAW.
            if let proof = report.photo { exportOutcomes[proof] = ExportOutcome(report) }
            for id in ids { exporting[id] = report.missing.contains { $0.source.id == id } ? .unfinished : nil }
            status = "Exporting \(finished.formatted()) of \(batch.count.formatted())"
            unfinished?.left = batch.count - finished
        }
        guard generation == jobGeneration else { return }
        let written = results.reduce(0) { $0 + $1.written.count }
        let skipped = results.flatMap(\.skippedFiles)
        let withoutRaw = results.compactMap(\.withoutRaw)
        let missing = results.flatMap(\.missing)
        // Stop leaves photos that never reported. The results have those, too.
        exporting = Dictionary(missing.map { ($0.source.id, .unfinished) }) { first, _ in first }
        let outcomes = Dictionary(results.compactMap { report in report.photo.map { ($0, ExportOutcome(report)) } }) { first, _ in first }
        let noTurn = "Cancelled before export finished."
        let failures = Dictionary(grouping: missing) { $0.reason ?? noTurn }
        let stopped = failures[noTurn]?.count ?? 0
        let groups = failures.map { ($0.key, $0.value) }.sorted { $0.0 != noTurn && ($1.0 == noTurn || $0.0 < $1.0) }
        // Stop can come after the last file. Then nothing was left out and the export has finished.
        var cancelled = stopped > 0
        let warnings = results.flatMap(\.warnings)
        var details = [ExportSummary.Note]()
        func describe(_ notices: [DeliveryReport.Notice]) {
            for (reason, files) in Dictionary(grouping: notices, by: \.reason).sorted(by: { $0.key < $1.key }) {
                let heading: String
                if reason == ExportConflict.skipped && files.count > 1 {
                    heading = "\(PhotoCount.fileLabel(files.count)) already existed. Choose Number in Export to keep both."
                } else {
                    heading = files.count == 1 ? reason : "\(PhotoCount.fileLabel(files.count))  ·  \(reason)"
                }
                details.append(.init(names: files.map(\.filename), reason: heading))
            }
        }
        describe(warnings)
        describe(skipped.map { .init($0.filename, $0.reason) } + withoutRaw.map { .init($0.name, "No RAW selected.") })
        var tally = [ExportSummary.Tally]()
        for (number, word, cell) in [(written, "exported", PhotoCell.Kind.filled), (skipped.count, "skipped", .quiet),
                                     (missing.count - stopped, "failed", .failed), (stopped, "unfinished", .quiet)] where number > 0 {
            // The first number says what they all count. Nothing exported leaves that to the failures.
            tally.append(.init(number: number, label: (tally.isEmpty ? size(number) : number.formatted()) + " " + word, cell: cell))
        }
        var remarks = [String]()
        if !withoutRaw.isEmpty { remarks.append("\(PhotoCount(withoutRaw).label) without RAW") }
        let skippedRaw = Set(results.compactMap(\.skippedRaw))
        if !skippedRaw.isEmpty { remarks.append(PhotoCount.skippedRaw(skippedRaw.count)) }
        func sentence() -> String { (tally.map(\.label) + remarks).joined(separator: "  ·  ") }
        var counts = sentence()
        let rendered = results.compactMap(\.renderedFile)
        var handoffFailed = false
        let action = batch.options.action
        if action != .nothing, !rendered.isEmpty, !cancelled {
            status = counts
            do {
                try await action.open(rendered)
                if case .application(let app) = action {
                    remarks.append("Sent \(rendered.count.formatted()) to \(app.name)")
                    counts = sentence()
                }
            } catch is CancellationError { cancelled = true }
            catch {
                handoffFailed = true
                details.insert(.init(reason: "\(action.title) failed after export. \(error.localizedDescription)"), at: 0)
            }
        }
        guard generation == jobGeneration else { return }
        if cancelled { counts = "Cancelled  ·  " + counts }
        describe(results.flatMap { report in
            report.written.compactMap { url in
                if let previous = report.replaced[url] { .init(url.lastPathComponent, "Replaced. " + previous) }
                else if cancelled { .init(url.lastPathComponent, "Exported.") }
                else { nil }
            }
        })
        if !cancelled, missing.isEmpty, skipped.isEmpty, skippedRaw.isEmpty, withoutRaw.isEmpty, warnings.isEmpty, !handoffFailed, written > 0,
           !results.contains(where: \.retainedPrevious) {
            status = counts
            weigh(tally.map(\.label))
            exportedFolder = batch.folder
            if sheet == .export {
                viewedExport = ExportSummary(title: "Exported", batch: batch, total: total, counts: counts, tally: tally, remarks: remarks, countsPhotos: countsPhotos,
                                             groups: [], details: [], retry: nil, outcomes: outcomes)
            }
            return
        }
        let title: String
        if cancelled { title = "Export cancelled" }
        else if !missing.isEmpty || handoffFailed { title = "Export incomplete" }
        else if written == 0 {
            title = "Nothing exported"
            remarks = []
            counts = sentence()
        } else if !skipped.isEmpty { title = countsPhotos ? "Some photos skipped" : "Some files skipped" }
        else if !skippedRaw.isEmpty { title = "RAW edits skipped" }
        else if !warnings.isEmpty { title = "Exported with warnings" }
        else { title = "Exported" }
        status = counts
        weigh(tally.map(\.label))
        let summary = ExportSummary(title: title, batch: batch, total: total, counts: counts, tally: tally, remarks: remarks, countsPhotos: countsPhotos,
                                    skippedRaw: skippedRaw, groups: groups,
                                    details: details, retry: batch.retry(results), outcomes: outcomes)
        if sheet == .export { viewedExport = summary }
        else {
            unreadExports.append(summary)
            // Never close a dialogue or commit an edit to show a background failure.
            if !cancelled, !missing.isEmpty || handoffFailed, !presenting, !toolOpen, !masking,
               !drafting, draft == nil, keyboard.view == nil || keyboard.free {
                openExportReport()
            }
        }
    }

    func addToCollection(_ name: String, dropped: [CollectionItem]) -> Bool {
        let known = Set(photos.map(\.id))
        let items = Set(dropped.map(\.id)).intersection(known)
        guard !items.isEmpty else { return false }
        let ids = items.isSubset(of: selected) ? selected : items
        change(ids) { $0.albums.insert(name) }
        guard error == nil else { return false }
        status = "Added \(count(ids).photos.formatted()) to \(name)"
        return true
    }

    private func addToTarget() {
        guard !presenting, !editingText, !selected.isEmpty, !searchPending, !toolOpen, !masking else { return }
        guard let targetCollection else {
            // Like a message about an edit, it goes and leaves what an export says.
            edited()
            status = Self.targetHint
            return
        }
        let targets = markTargets
        let additions = targets.filter { id in
            guard let slot = model.find(id) else { return false }
            return !photos[slot].albums.contains(targetCollection)
        }
        if !additions.isEmpty { change(additions) { $0.albums.insert(targetCollection) } }
        if error == nil { status = "Added \(count(additions).photos.formatted()) of \(count(targets).photos.formatted()) to \(targetCollection)" }
    }

    func replaceCollection(_ title: String, with newTitle: String?) {
        let wasTarget = targetCollection == title
        let ids = Set(photos.filter { $0.albums.contains(title) }.map(\.id))
        change(ids) { photo in
            photo.albums.remove(title)
            if let newTitle { photo.albums.insert(newTitle) }
        }
        if let newTitle, albums.contains(newTitle) {
            if wasTarget { targetCollection = newTitle }
            scope = .album(newTitle)
        }
    }
}

/// What an import did, in words that say where the photos are now.
struct ImportReceipt {
    var added = PhotoCount.zero, skipped = PhotoCount.zero, failed = PhotoCount.zero
    /// Nothing when the files stay where they are.
    let folder: URL?
    let cancelled: Bool

    var text: String {
        var parts = cancelled ? ["Cancelled."] : []
        if added.files == 0 { parts.append(folder == nil ? "No photos added." : "No photos copied.") }
        else if let folder { parts.append("\(added.label) copied to \(folder.lastPathComponent).") }
        else { parts.append("\(added.label) added. The \(added.files == 1 ? "file stays where it is" : "files stay where they are").") }
        if skipped.files > 0 { parts.append("\(skipped.label) already in the project.") }
        if failed.files > 0 { parts.append("\(failed.label) failed.") }
        return parts.joined(separator: " ")
    }

    /// One line for each reason, however many photos it stopped.
    static func reasons(_ failures: [String], nameAll: Bool = false) -> [String] {
        var order = [String](), groups = [String: [String]]()
        for failure in failures {
            let parts = failure.components(separatedBy: " · "), name = (parts[0] as NSString).lastPathComponent
            // macOS puts the name of the file into the reason.
            let reason = parts.count == 1 ? failure
                : parts.dropFirst().joined(separator: " · ").replacingOccurrences(of: " “\(name)”", with: "")
            if groups[reason] == nil { order.append(reason) }
            groups[reason, default: []].append(failure)
        }
        return order.map { reason in
            let lines = groups[reason, default: []]
            if lines.count == 1 || lines[0] == reason { return lines[0] }
            let shown = nameAll ? lines.count : min(3, lines.count)
            let names = lines.prefix(shown).map { ($0.components(separatedBy: " · ")[0] as NSString).lastPathComponent }.joined(separator: ", ")
            let more = lines.count > shown ? " and \((lines.count - shown).formatted()) more" : ""
            return "\(PhotoCount.fileLabel(lines.count)) · \(reason) (\(names)\(more))"
        }
    }

    /// A card pulled out part of the way.
    static func disconnected(_ card: URL, _ added: [URL]?) -> String {
        let label = "Card disconnected.", root = card.pathComponents
        // Photos added from a disk in the same import still open.
        let count = PhotoCount(urls: added?.filter { $0.pathComponents.starts(with: root) } ?? [])
        guard count.files > 0 else { return label + " Reconnect the card to import from it." }
        return label + " \(count.label) added so far. \(count.files == 1 ? "The file is" : "The files are") still on the card. Reconnect it to continue."
    }
}

extension Library {
    var canVersion: Bool {
        let finishing = healing || masking && (masks.dragging || masks.sliding)
        return comparison == nil && active?.needsDetails == false && !presenting && (draft == nil || finishing) && !cropTool && job == nil
    }

    func createCopy(edits: Edits? = nil) {
        guard canVersion, WorkspaceKeys.finishEntry(), keepTool(), let photo = active else { return }
        var copy = photo.copyVersion()
        let change = edits.map { photo.receiving($0) }
        if let change { copy.edits = change.edits }
        copy = resolvingBalance(copy)
        do {
            try save([copy])
            photos.append(copy)
            index()
            if scope == .duplicates { scope = .all }
            if model.find(copy.id, visible: true) != nil { select(copy) }
            let ids = try model.identities([copy.id])
            registerUndo(projectChange: true) { try $0.removeVersions(ids) }
            if let change, let notice = Preset.transformNotice([(copy.name, change.omitted)]) { status = notice }
        } catch { self.error = error.localizedDescription }
    }

    func askToRemove() {
        guard canVersion, WorkspaceKeys.finishEntry(), keepTool(), let photo = active else { return }
        sheet = .removePhoto
        whenOpened.photos = photo.virtualCopy == nil ? photos.filter { PathKey($0.url.path) == photo.id } : [photo]
    }

    func confirmRemoval() {
        guard sheet == .removePhoto else { return }
        let items = sheetSelection
        guard confirmProjectChange() else { return }
        do { try removeVersions(model.identities(items.map(\.id))) }
        catch { self.error = error.localizedDescription }
    }

    private func removeVersions(_ ids: [UInt64], review: Bool = false) throws {
        let slots = ids.compactMap(model.slot)
        guard slots.count == ids.count, !slots.isEmpty else { throw Failure("The selection changed. Try again.") }
        let removed = slots.map { photos[$0] }
        let first = removed[0]
        let parentKey = PathKey(first.url.path)
        let copyOnly = removed.count == 1 && first.virtualCopy != nil
        let parent = copyOnly && model.find(parentKey) != nil ? try model.identities([parentKey]).first : nil
        let histories = removed.map { model.history($0.id) ?? [] }
        let saved = try project.saves.remove(removed, forgetting: review)
        let survivors = photos.count - removed.count
        let updated = model.updated.intersection(IndexSet(slots))
        let rawReview = model.rawReview.intersection(IndexSet(slots))
        let follow = parent != nil && selected.contains(first.id) && !reveal([parentKey]).isEmpty
        // Keep a remaining selection. Otherwise take the next visible neighbour, or the previous one at the end.
        let gone = Set(removed.map(\.id))
        if !follow, let current, gone.contains(current), selected.isSubset(of: gone), let place = visibleIndex(current) {
            let next = visible[(place + 1)...].first { !gone.contains($0.id) }
                ?? visible[..<place].last { !gone.contains($0.id) }
            if let next { selected.insert(next.id) }
        }
        model.remove(slots)
        for slot in slots.reversed() { photos.remove(at: slot) }
        // Another photo can take over the path.
        for id in gone { exporting[id] = nil }
        if follow {
            current = parentKey
            selected.insert(parentKey)
        }
        index(moved: true)
        monitor?.request()
        registerUndo(projectChange: true) { library in
            var records = removed
            var existing = library.model.find(parentKey)
            if review {
                // A review contains independent originals, never one family to
                // reunite with a matching reimport.
                guard records.allSatisfy({ library.model.find($0.id) == nil }) else {
                    throw Failure("A reviewed photo has already been imported again.")
                }
            } else if let parent {
                guard let slot = library.model.slot(parent) ?? existing,
                      library.model.slot(parent) == slot || library.photos[slot].digest == first.digest else {
                    throw Failure("The original for this virtual copy is missing or has changed.")
                }
                records[0] = first.rejoining(library.photos[slot])
            } else if !copyOnly {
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
                throw Failure("This virtual copy is already in the project.")
            }
            let pending = Set(records.filter(\.pendingBalance).map(\.id))
            records = records.map(library.resolvingBalance)
            let resolved = Set(records.filter { !$0.pendingBalance && pending.contains($0.id) }.map(\.id))
            try library.project.saves.restore(saved, as: records, saving: resolved)
            if !copyOnly, let existing {
                library.model.remove([existing])
                library.photos.remove(at: existing)
            }
            for (slot, photo) in zip(slots, records) {
                library.photos.insert(photo, at: slot)
                library.model.updated.shift(startingAt: slot, by: 1)
                library.model.rawReview.shift(startingAt: slot, by: 1)
            }
            library.model.updated.formUnion(updated)
            library.model.rawReview.formUnion(rawReview)
            library.index(moved: true, changed: slots, restoring: ids)
            for (i, slot) in slots.enumerated() {
                for edits in histories[i].reversed() { library.model.remember(edits, at: slot) }
                let size = removed[i].uprightSize, now = records[i].uprightSize
                if size != now { library.model.fit(at: slot, from: size, to: now, inverses: library.inverses.allObjects) }
            }
            if library.model.find(records[0].id, visible: true) != nil { library.select(records[0]) }
            library.monitor?.request()
            library.registerUndo(projectChange: true) { try $0.removeVersions(ids, review: review) }
        }
    }

    func beginSnapshot(_ snapshot: Photo.Snapshot? = nil) {
        guard develop, canVersion, WorkspaceKeys.finishEntry(), keepTool() else { return }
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
        if error == nil { sheet = nil }
    }

    func deleteSnapshot(_ snapshot: Photo.Snapshot) {
        guard canVersion, let current else { return }
        change([current]) { photo in
            photo.snapshots?.removeAll { $0.id == snapshot.id }
            if photo.snapshots?.isEmpty == true { photo.snapshots = nil }
        }
    }

    func applySnapshot(_ snapshot: Photo.Snapshot) {
        guard canVersion, WorkspaceKeys.finishEntry(), keepTool(), let photo = active,
              photo.snapshots?.contains(where: { $0.id == snapshot.id }) == true else { return }
        // A snapshot belongs to one version, even with Auto Sync on.
        transfer([photo.id]) { $0.receiving(snapshot) }
    }
}

extension Library {
    var canStack: Bool {
        job == nil && comparison == nil && !presenting && !searchPending && !editingText &&
        !toolOpen && !masking && draft == nil && current != nil
    }

    func stack(_ id: Photo.ID?) -> sg_stack? {
        guard let slot = model.find(id) else { return nil }
        return model.stack(at: slot)
    }

    var selectionSummary: String {
        if searchPending { return "Searching…" }
        // The filmstrip has no numbers, so this says where you are.
        let total = PhotoCount(files: visible.count, pairs: visiblePairs)
        let place = visible.count > 1 ? visibleIndex(current).map { "\(($0 + 1).formatted()) of " } ?? "" : ""
        if model.matched > visible.count {
            return place + "\(visible.count.formatted()) shown · \((model.matched - visible.count).formatted()) hidden in stacks · \(selected.count.formatted()) selected"
        }
        if visiblePairs > 0 {
            let count = total.label
            if selected.count == 1, let index = visibleIndex(current) {
                return "\((index + 1).formatted())/\(visible.count.formatted()) · " + count
            }
            if selected.count == visible.count { return count + ", all selected" }
            return count + ", \(PhotoCount.fileLabel(selected.count)) selected"
        }
        return place + total.label + (visible.count > 1 ? ", \(selected.count.formatted()) selected" : "")
    }

    /// How many photos a closed stack hides behind this one.
    func hidden(behind id: Photo.ID) -> [Photo] {
        guard let info = stack(id), !info.expanded, !info.partial else { return [] }
        return model.members(at: info.top).compactMap { photos[$0].id == id ? nil : photos[$0] }
    }

    var activeStack: sg_stack? { stack(current) }
    var statisticsPhotos: [Photo] { model.allMatches(visible) }

    func toggleStack(_ id: Photo.ID) {
        guard canStack, let slot = model.find(id), let info = model.stack(at: slot), !info.partial else { return }
        let top = photos[info.top]
        model.expand(at: slot, !info.expanded)
        select(top)
        refresh()
        // Undo can take the stack away.
        edited()
        status = info.expanded ? "\(info.shots.formatted()) shots · 1 selected" : info.size
    }

    /// A stopped import offers nothing, as its last burst may be half there. The next one sees those frames too.
    /// `earlier` are photos that Import left on the card, because the project has them in another folder.
    private func offerBursts(_ files: [URL], earlier: [URL] = []) {
        guard !Task.isCancelled else { return }
        let added = files.compactMap { model.find(PathKey($0.path), visible: true) }.map { visible[$0].id }
        let earlier = earlier.compactMap { model.find(PathKey($0.path)) }.map { photos[$0].id }
        let plan = burstPlan(added, earlier)
        let offer = [plan.count == 0 ? nil : "Stack " + bursts(plan.count) + " (\(plan.shots.formatted()) shots)",
                     plan.grown == 0 ? nil : "Add " + PhotoCount(files: plan.joining, pairs: 0).short + " to " + stacks(plan.grown)].compactMap { $0 }
        if !offer.isEmpty { burstOffer = (added, earlier, offer.joined(separator: ", ")) }
    }

    /// What the added photos make together with the photos that were in their folders before, and with the rest of the card.
    private func burstPlan(_ added: [Photo.ID], _ earlier: [Photo.ID]) -> StackPlan {
        let fresh = Set(added.compactMap { model.find($0) })
        let places = Set(fresh.map { folders.folder(at: $0) })
        guard !places.isEmpty else { return StackPlan(photos, slots: []) }
        let slots = photos.indices.filter { photos[$0].virtualCopy == nil && !photos[$0].needsDetails && places.contains(folders.folder(at: $0)) }
        // A photo that is in both folders counts once.
        let here = Set(slots.map { photos[$0].digest })
        let others = places.count > 1 ? [] : earlier.compactMap { model.find($0) }.filter { !here.contains(photos[$0].digest) }
        return StackPlan(photos, slots: slots + others, model: model, fresh: fresh, together: others.isEmpty ? [] : Set(slots + others))
    }

    private func bursts(_ count: Int) -> String { count == 1 ? "1 burst" : "\(count.formatted()) bursts" }
    private func stacks(_ count: Int) -> String { count == 1 ? "1 stack" : "\(count.formatted()) stacks" }

    func stackBursts() {
        guard canStack else { return }
        let slots = selected.count > 1 ? model.positions(selected, visible: true).map { visible.slots[$0] } : visible.slots
        let originals = slots.filter { photos[$0].virtualCopy == nil && !photos[$0].needsDetails }
        let plan = StackPlan(photos, slots: originals, model: model)
        guard plan.members.isEmpty else { applyStacks(plan); return }
        // Photos from before 0.6.0, and cameras that only write whole seconds.
        let vague = originals.count { photos[$0].exif?.subsecond?.isEmpty != false }
        status = "No bursts found in " + PhotoCount(slots.map { photos[$0] }).label
            + (vague == 0 ? "" : " · \(vague) without an exact time. Select a burst and press ⌘G.")
    }

    func acceptBursts() {
        guard canStack, let offer = burstOffer else { return }
        applyStacks(burstPlan(offer.photos, offer.earlier))
    }

    private func stackSelection() {
        guard canStack, let slot = model.find(current), selected.count >= 2 else { return }
        let slots = model.positions(selected, visible: true).map { visible.slots[$0] }
        guard slots.count == selected.count, slots.contains(slot), slots.allSatisfy(canGroup) else {
            status = "Select originals outside existing stacks"
            return
        }
        applyStacks(StackPlan(photos, slots: slots, manualTop: slot))
    }

    private func canGroup(_ slot: Int) -> Bool {
        let photo = photos[slot]
        return photo.virtualCopy == nil && !photo.needsDetails && model.stack(at: slot) == nil
    }

    private func applyStacks(_ plan: StackPlan) {
        guard !plan.members.isEmpty else { status = "No separate shots to stack"; return }
        let changed = plan.members.map { member in
            var photo = photos[member.slot]
            photo.stack = member.stack
            return photo
        }
        saveChanges(at: plan.members.map(\.slot), changed)
        guard error == nil else { return }
        status = [plan.count == 0 ? nil : "\(plan.shots.formatted()) shots in " + stacks(plan.count),
                  plan.grown == 0 ? nil : "Added " + PhotoCount(files: plan.joining, pairs: 0).short + " to " + stacks(plan.grown)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func unstack() {
        guard canStack, let slot = model.find(current), let info = model.stack(at: slot), !info.partial else { return }
        let slots = model.members(at: slot)
        saveChanges(at: slots, updated(slots) { $0.stack = nil })
        if error == nil { status = "Unstacked \(info.shots.formatted()) shots" }
    }

    private func promote() {
        guard canStack, let slot = model.find(current), let info = model.stack(at: slot),
              !info.partial, info.number > 1 else { return }
        guard let plan = model.promotion(at: slot) else { return }
        savePromotion(plan.changes)
        if error == nil { status = "Moved shot \(info.number.formatted()) of \(info.shots.formatted()) to the top" }
    }

    private func savePromotion(_ plan: [sg_stack_change], picking winner: Int? = nil) {
        let changed = plan.map { change in
            var photo = photos[change.slot]
            photo.stack?.shot = change.shot
            if let winner {
                if change.slot == winner { photo.flag = .pick }
                else if change.reject { photo.flag = .reject }
            }
            return photo
        }
        saveChanges(at: plan.map(\.slot), changed)
    }

    var compareStack: [Int] {
        guard selected.count == 1, job == nil, let info = activeStack, !info.expanded else { return [] }
        return model.members(at: info.top, representatives: true)
    }

    func stackChoice(_ session: Compare) -> (changes: [sg_stack_change], label: String)? {
        guard session.stack, comparison === session,
              model.members(at: session.active, representatives: true) == session.slots,
              let plan = model.promotion(at: session.active) else { return nil }
        let counts = plan.decision
        var label = "Pick outlined shot"
        if counts.rejected > 0 {
            label += " · Reject \(counts.rejected)"
            if counts.files != counts.rejected { label += " (\(PhotoCount.fileLabel(counts.files)))" }
        }
        if counts.protected_shots > 0 { label += " · Keep \(counts.protected_shots) picked or rated" }
        return (plan.changes, label)
    }

    func chooseFromStack(_ session: Compare) {
        guard job == nil, !presenting, let choice = stackChoice(session) else { return }
        let winner = session.active
        savePromotion(choice.changes, picking: winner)
        guard error == nil else { return }
        comparison = nil
        model.expand(at: winner, false)
        selected = [photos[winner].id]
        current = photos[winner].id
        refresh()
        send(.grid)
        status = "Picked " + photos[winner].name + " · Rejected " + PhotoCount(choice.changes.compactMap { $0.reject ? photos[$0.slot] : nil }).label
    }
}

extension Library {
    private struct BeforeImport {
        let scope: Scope
        let filter: SavedFilter
        let selected: Set<Photo.ID>
        let current: Photo.ID?
    }

    func reviewClassic(_ url: URL) {
        guard job == nil, (!presenting || sheet == .ingest), WorkspaceKeys.finishEntry() else { return }
        classicPlan = nil
        classicDone = false
        classicProgress = 0
        sheet = .classicImport
        run(wait: "Finish reading the Lightroom catalogue first") { [self] in
            do {
                let plan = try await project.reviewClassic(url, existing: photos)
                try Task.checkCancellation()
                classicPlan = plan
            } catch {
                sheet = nil
                throw error
            }
        }
    }

    func importClassic() {
        guard let plan = classicPlan, plan.count > 0, !classicDone, sheet == .classicImport else { return }
        run(wait: "Finish importing first") { [self] in
            let updated: [UInt64]
            let prior: [Photo]
            let changes: [(Int, Photo)]
            do {
                updated = plan.updates.isEmpty ? [] : try model.identities(plan.updates.map(\.id))
                changes = try classicChanges(updated, plan.updates)
                prior = changes.map { photos[$0.0] }
                try await project.importClassic(plan) { classicProgress = $0 }
            } catch {
                classicPlan = nil
                sheet = nil
                throw error
            }
            let before = BeforeImport(scope: scope, filter: filter, selected: selected, current: current)
            for (slot, photo) in changes { photos[slot] = photo }
            photos.append(contentsOf: plan.photos)
            index(changed: changes.map(\.0))
            let ids = plan.photos.isEmpty ? [] : try model.identities(plan.photos.map(\.id))
            registerUndo(projectChange: true) { try $0.undoClassic(ids, updated: updated, prior: prior, before: before) }
            classicDone = true
            status = "Imported " + plan.total.label
        }
    }

    func closeClassic(undoImport: Bool = false) {
        if let job { job.cancel(); return }
        let first = classicPlan?.photos.first ?? classicPlan?.updates.first
        classicPlan = nil
        sheet = nil
        guard classicDone, let first else { return }
        classicDone = false
        if undoImport {
            undo?.undo()
        } else {
            comparison = nil
            send(.grid)
            clearFilters()
            scope = .all
            select(first)
            startMonitoring()
            resumeAdding()
        }
    }

    // A provisional photo can finish loading or move between Undo and Redo.
    // Follow the model identity and restore only what the import changed.
    private func classicChanges(_ ids: [UInt64], _ values: [Photo]) throws -> [(Int, Photo)] {
        try zip(ids, values).map { id, value in
            guard let slot = model.slot(id) else { throw Failure("The imported photos changed. Try again.") }
            var photo = photos[slot]
            photo.edits = value.edits
            photo.classicNote = value.classicNote
            return (slot, photo)
        }
    }

    private func undoClassic(_ ids: [UInt64], updated: [UInt64], prior: [Photo], before: BeforeImport) throws {
        let slots = ids.compactMap(model.slot)
        let start = slots.first ?? photos.count
        guard slots.count == ids.count, slots.elementsEqual(start..<(start + ids.count)) else {
            throw Failure("The imported photos changed. Try again.")
        }
        let records = slots.map { photos[$0] }
        let changes = try classicChanges(updated, prior)
        let transferred = changes.map { photos[$0.0] }
        let saved = try project.saves.remove(records, undoClassic: true, restoringEdits: changes.map(\.1))
        for (slot, photo) in changes { photos[slot] = photo }
        if !slots.isEmpty {
            model.remove(slots)
            photos.removeSubrange(start..<(start + slots.count))
        }
        index(moved: !slots.isEmpty, changed: changes.map(\.0))
        scope = before.scope
        filter = before.filter
        select(before.selected, current: before.current)
        startMonitoring()
        status = "Import undone"
        registerUndo(projectChange: true) { library in
            guard slots.isEmpty || start <= library.photos.count && records.allSatisfy({ library.model.find($0.id) == nil }) else {
                throw Failure("A photo is already in this project.")
            }
            let redo = try library.classicChanges(updated, transferred)
            try library.project.saves.restore(saved, as: records, reapplyingEdits: redo.map(\.1))
            for (slot, photo) in redo { library.photos[slot] = photo }
            if !redo.isEmpty { library.index(changed: redo.map(\.0)) }
            if !slots.isEmpty {
                library.photos.insert(contentsOf: records, at: start)
                library.index(moved: true, changed: slots, restoring: ids)
            }
            library.registerUndo(projectChange: true) { try $0.undoClassic(ids, updated: updated, prior: prior, before: before) }
            library.startMonitoring()
            library.resumeAdding()
        }
    }
}

extension sg_stack {
    /// Photos count only where RAW and JPEG of a shot make a difference.
    var size: String { "\(shots.formatted()) shots" + (files == shots ? "" : " · " + PhotoCount.fileLabel(files)) }
}
