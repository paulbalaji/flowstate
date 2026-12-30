import Grain
import SwiftUI

/// What masks need from whichever Develop shows the photo.
@MainActor protocol MaskHost: AnyObject {
    /// The photo being edited, including a change that is still going on.
    var maskPhoto: Photo? { get }
    var viewer: Imaging { get }
    var status: String { get set }
    var brushEdge: Int { get }
    var keyboard: WorkspaceKeys.Focus { get }
    func repairSize(_ photo: Photo) -> (width: Int, height: Int)
    /// Show masks without saving them.
    func stage(masks: MaskRecord?)
    /// Save what is shown, as one Undo step.
    func saveStagedMasks(removingLastSample: Bool)
    func discardStagedMasks()
    /// The whole photo without edits, the right way up.
    func uneditedPicture(of photo: Photo) async -> CGSize?
}

/// The state of the Masking tool that is not part of the photo: what is
/// selected, a gradient about to be drawn, the drag going on and the overlay.
@MainActor @Observable
final class MaskSession {
    enum OverlayColour: Int, CaseIterable {
        case red, green, blue, grey

        var name: String {
            switch self {
            case .red: "Red"
            case .green: "Green"
            case .blue: "Blue"
            case .grey: "Light grey"
            }
        }
        var rgb: [Float] {
            switch self {
            case .red: [0.93, 0.16, 0.14]
            case .green: [0.18, 0.78, 0.30]
            case .blue: [0.20, 0.42, 0.98]
            case .grey: [0.88, 0.88, 0.88]
            }
        }
        var colour: Color { Color(red: Double(rgb[0]), green: Double(rgb[1]), blue: Double(rgb[2])) }
    }

    /// A gradient that the next drag on the photo draws.
    struct Pending: Equatable {
        let radial: Bool
        /// Nil starts a new mask.
        let part: MaskCombine?
    }

    struct Target: Equatable {
        let mask, part: Int
        let grip: UInt32
    }

    private struct Drag {
        let photo: Photo.ID
        let from: CGPoint
        /// Nil while drawing a new gradient.
        let target: Target?
        let shape: MaskGradient
        /// Where the drawn gradient ended up, once the pointer has moved far enough.
        var drawn: (record: MaskRecord, mask: Int, part: Int)?
        let base: MaskRecord?
        let selection: (mask: String?, part: String?)
        var moved = false
    }

    @ObservationIgnored weak var host: (any MaskHost)?
    @ObservationIgnored private var parsed: (photo: Photo.ID, turned: Bool, record: MaskRecord, items: [MaskItem], set: MaskSet?)?
    private var maskID: String?
    private var partID: String?
    private(set) var pending: Pending?
    private var drag: Drag?
    private(set) var sliding = false
    /// Lines step aside while a slider moves and come back with the pointer.
    private(set) var quiet = false
    private var pinned = false
    private var shaped = false
    /// Whether each photo was taken with the camera turned, once known.
    private var sideways = [String: Bool]()
    let brush = BrushTool()
    var guide: BrushGuide?
    private(set) var picking = false
    private(set) var cursor = CGPoint(x: 0.5, y: 0.5)
    private var pickStart: CGPoint?
    private var pickPhoto: Photo.ID?

    enum Mode: String, CaseIterable { case off = "Off", brightness = "Brightness", colour = "Colour" }
    var mode: Mode {
        if picking { return .colour }
        guard let limit = selected?.limit else { return .off }
        return limit.picks.isEmpty ? .brightness : .colour
    }

    func chooseLimit(_ mode: Mode) {
        guard !dragging, let mask = selectedIndex, let photo else { return }
        pending = nil
        if mode == .colour {
            guard (selected?.limit?.picks.count ?? 0) < 5 else { return }
            brush.close()
            (picking, pickPhoto, quiet) = (true, photo.id, false)
            cursor = CGPoint(x: 0.5, y: 0.5)
            announce("Click or drag to sample a colour. Use the arrow keys and Return.")
        } else {
            stopPicking()
            guard self.mode != mode else { return }
            send(.limit(mask: mask, mode == .brightness ? MaskLimit() : nil))
            (shaped, quiet) = (true, false)
        }
    }

    func stopPicking() {
        guard picking else { return }
        picking = false
        pickStart = nil
        pickPhoto = nil
    }

    func changeLimit(_ key: WritableKeyPath<MaskLimit, Double>, _ value: Double) {
        guard !dragging, let mask = selectedIndex, var next = selected?.limit else { return }
        next[keyPath: key] = value
        if key == \.low { next.low = min(next.low, next.high) }
        if key == \.high { next.high = max(next.high, next.low) }
        (sliding, shaped, quiet) = (true, true, false)
        stage(.limit(mask: mask, next))
    }

    func removeSample(_ index: Int) {
        guard let mask = selectedIndex, var next = selected?.limit, next.picks.indices.contains(index) else { return }
        next.picks.remove(at: index)
        send(.limit(mask: mask, next.picks.isEmpty ? nil : next), removingLastSample: next.picks.isEmpty)
        if next.picks.isEmpty { stopPicking() }
    }

    func startPick(_ p: CGPoint, in size: CGSize) {
        guard picking, guide != nil else { return }
        movePick(p, in: size)
        pickStart = cursor
    }

    func movePick(_ p: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        cursor = CGPoint(x: min(1, max(0, p.x / size.width)), y: min(1, max(0, p.y / size.height)))
    }

    private func sample() -> [Float]? {
        guard let guide, let photo, photo.id == pickPhoto, guide.matches(photo) else { return nil }
        return frame?.sample(guide, from: pickStart ?? cursor, to: cursor, in: CGSize(width: 1, height: 1))
    }

    func finishPick() {
        guard picking, pickStart != nil, let mask = selectedIndex else { return }
        let rgb = sample()
        pickStart = nil
        guard let rgb else { host?.status = "Choose a colour inside the original photo."; return }
        var next = selected?.limit ?? MaskLimit()
        if next.picks.isEmpty { next = MaskLimit() }
        guard next.picks.count < 5 else { return }
        next.picks.append(rgb)
        send(.limit(mask: mask, next))
        (shaped, quiet) = (true, false)
        announce("Sample \(next.picks.count) of 5, \(Self.channels(rgb))")
        if next.picks.count == 5 { stopPicking() }
    }

    static func channels(_ rgb: [Float]) -> String {
        "Red \(Int(rgb[0].rounded())), green \(Int(rgb[1].rounded())), blue \(Int(rgb[2].rounded()))"
    }

    private func announce(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func pickKey(_ event: NSEvent) -> Bool {
        guard picking, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        let step = event.modifierFlags.contains(.shift) ? 0.1 : 0.01
        switch event.keyCode {
        case 123: cursor.x = max(0, cursor.x - step)
        case 124: cursor.x = min(1, cursor.x + step)
        case 125: cursor.y = min(1, cursor.y + step)
        case 126: cursor.y = max(0, cursor.y - step)
        case 36, 76:
            if !event.isARepeat, pickStart == nil { pickStart = cursor; finishPick() }
            return true
        case 53: stopPicking(); return true
        default: return false
        }
        if let rgb = sample() {
            announce("\(Int((cursor.x * 100).rounded()))% across, \(Int((cursor.y * 100).rounded()))% down. \(Self.channels(rgb))")
        }
        return true
    }

    var hovered: String?
    var colour: OverlayColour = .red
    private(set) var nameField: WorkspaceKeys.Typing?
    var renaming: String? {
        didSet {
            nameField?.cancel()
            nameField = renaming == nil ? nil : host.map { WorkspaceKeys.Typing($0.keyboard) }
        }
    }

    init(host: any MaskHost) { self.host = host }

    // MARK: Reading

    var photo: Photo? { host?.maskPhoto }
    private var record: MaskRecord? { photo?.edits.masks }

    /// Nothing is drawn or painted until the photo's orientation is known.
    func learnFrame() async {
        guard let photo, sideways[photo.digest] == nil, let size = await host?.uneditedPicture(of: photo) else { return }
        learnFrame(of: photo, portrait: size.height > size.width)
    }

    func learnFrame(of photo: Photo, portrait: Bool) {
        sideways[photo.digest] = photo.width != photo.height && portrait != (photo.height > photo.width)
    }

    private func read() -> (items: [MaskItem], set: MaskSet?) {
        guard let photo, let record = photo.edits.masks else { return ([], nil) }
        let turned = sideways[photo.digest] == true
        if let parsed, parsed.photo == photo.id, parsed.turned == turned, parsed.record == record { return (parsed.items, parsed.set) }
        // A record that cannot be read is kept like one from a newer version.
        let set = try? MaskSet(record)
        let found = (set?.items(width: turned ? photo.height : photo.width, height: turned ? photo.width : photo.height) ?? [], set)
        parsed = (photo.id, turned, record, found.0, found.1)
        return found
    }

    var items: [MaskItem] { read().items }
    /// The photo's masks were made in a newer version. They stay as they are.
    var newer: Bool { record != nil && read().set?.newer != false }
    var shapes: MaskSet? { read().set }
    fileprivate var originalMasks: MaskRecord? {
        if let drag { return drag.base }
        return record
    }

    var dragging: Bool { drag != nil || brush.drawing || pickStart != nil }
    var newBrush: Bool {
        if case .new = brush.target { return true }
        return false
    }

    var selectedIndex: Int? {
        let items = items
        return items.firstIndex { $0.id == maskID } ?? (items.isEmpty ? nil : 0)
    }
    var selected: MaskItem? { selectedIndex.map { items[$0] } }
    var selectedPartIndex: Int? {
        guard let selected, !selected.locked, !selected.parts.isEmpty else { return nil }
        return selected.parts.firstIndex { $0.id == partID } ?? 0
    }

    var overlayShown: Bool {
        if newBrush { return pinned || shaped }
        guard let selected, !selected.locked, !(sliding && quiet) else { return false }
        return pinned || shaped
    }

    // MARK: Changing

    func select(mask: String, part: String? = nil) {
        if renaming != nil, !WorkspaceKeys.finishEntry() { return }
        stopPicking()
        cancelSubject()
        if maskID != mask || part != nil { partID = part }
        hovered = nil
        maskID = mask
        pending = nil
        resumeBrush()
        renaming = nil
        quiet = false
    }

    @discardableResult
    private func stage(_ change: MaskChange) -> Bool {
        guard !newer, let result = try? MaskSet.apply(change, to: record) else { return false }
        // The first mask counts as selected until another is chosen. Say so before the list changes.
        let (mask, part) = (selected?.id, selectedPartIndex.flatMap { selected?.parts[$0].id })
        host?.stage(masks: result.record)
        switch change {
        case .new, .append, .duplicate: choose(result.mask, result.part)
        default:
            let item = items.first { $0.id == mask }
            if item != nil, part == nil || item?.parts.contains(where: { $0.id == part }) == true { (maskID, partID) = (mask, part) }
            else { choose(result.mask, result.part) }
        }
        return true
    }

    private func choose(_ mask: Int, _ part: Int) {
        let items = items
        guard items.indices.contains(mask) else { (maskID, partID) = (nil, nil); return }
        maskID = items[mask].id
        partID = items[mask].parts.indices.contains(part) ? items[mask].parts[part].id : nil
    }

    func resumeBrush() {
        guard let mask = selectedIndex, let part = selectedPartIndex, items[mask].parts[part].brush else {
            brush.close()
            return
        }
        brush.arm(.paint(mask, part), in: self)
    }

    func armBrush(part: MaskCombine? = nil) {
        stopPicking()
        cancelSubject()
        guard !newer, !sliding, part == nil || selected?.locked == false else { return }
        cancelDrag()
        pending = nil
        shaped = true
        quiet = false
        if let part, let index = selectedIndex { brush.arm(.append(index, part), in: self) }
        else { brush.arm(.new, in: self) }
    }

    func saveStroke(_ photo: Photo, mask: Int, part: Int) {
        host?.stage(masks: photo.edits.masks)
        host?.saveStagedMasks(removingLastSample: false)
        choose(mask, part)
    }

    func restoreGuide() async {
        guard let photo, let host, guide?.matches(photo) != true else { return }
        guide = nil
        do {
            let next = try await host.viewer.savedGuide(photo, picking: picking)
            if !Task.isCancelled, self.photo?.digest == photo.digest { guide = next }
        } catch {
            if !Task.isCancelled { stopPicking(); host.status = error.localizedDescription }
        }
    }

    /// One change and one Undo step.
    func send(_ change: MaskChange, removingLastSample: Bool = false) {
        guard !dragging else { return }
        if stage(change) {
            host?.saveStagedMasks(removingLastSample: removingLastSample)
            if brush.armed { resumeBrush() }
        }
    }

    /// Inverts what the row of a mask stands for. See `MaskItem.inverted`.
    func invert(_ mask: Int) {
        guard let item = items[safe: mask] else { return }
        send(item.parts.count == 1 ? .invertPart(mask: mask, part: 0) : .invert(mask: mask))
    }

    func slide(_ slider: Int, _ value: Double) { slide { .slide(mask: $0, slider: slider, value) } }
    func setAmount(_ value: Double) { slide { .amount(mask: $0, value) } }

    private func slide(_ change: (Int) -> MaskChange) {
        guard !dragging, let mask = selectedIndex else { return }
        (sliding, shaped, quiet) = (true, false, true)
        stage(change(mask))
    }

    /// The Feather slider changes the shape, so it shows the overlay instead.
    func soften(_ feather: Double) {
        guard !dragging, let mask = selectedIndex, let part = selectedPartIndex,
              var shape = items[mask].parts[part].gradient, shape.radial else { return }
        shape.feather = feather
        (sliding, shaped, quiet) = (true, true, false)
        stage(.reshape(mask: mask, part: part, shape))
    }

    func finishSlider() {
        sliding = false
        host?.saveStagedMasks(removingLastSample: false)
    }

    /// A gradient or stroke still being drawn is not the slider's to discard.
    func cancelSlider() {
        guard !dragging else { return }
        sliding = false
        host?.discardStagedMasks()
    }

    // MARK: Tool

    @ObservationIgnored private var detection: Task<Void, Never>?

    func cancelSubject() {
        detection?.cancel()
        detection = nil
    }

    func selectSubject(part: MaskCombine? = nil) {
        stopPicking()
        cancelSubject()
        guard !newer, !dragging, !sliding, let source = photo, let imaging = host?.viewer,
              part == nil || selected?.locked == false else { return }
        pending = nil
        brush.close()
        host?.status = "Ready"
        let target = part == nil ? nil : selectedIndex
        detection = Task { [weak self] in
            do {
                let result = try await imaging.subject(source, addingTo: target, combine: part ?? .add)
                guard !Task.isCancelled, let self, source.id == photo?.id, source.digest == photo?.digest,
                      source.edits == photo?.edits, drag == nil, !sliding else { return }
                host?.stage(masks: result.record)
                choose(result.mask, result.part)
                (shaped, quiet) = (true, false)
                host?.saveStagedMasks(removingLastSample: false)
            } catch {
                if !Task.isCancelled, self?.photo?.id == source.id { self?.host?.status = error.localizedDescription }
            }
        }
    }

    func arm(radial: Bool, part: MaskCombine? = nil) {
        stopPicking()
        cancelSubject()
        cancelDrag()
        guard !newer, part == nil || selected?.locked == false else { return }
        brush.close()
        pending = Pending(radial: radial, part: part)
    }

    func toggleOverlay() {
        if overlayShown { (pinned, shaped) = (false, false) } else { pinned = true }
    }

    func close() {
        stopPicking()
        cancelSubject()
        cancelDrag()
        brush.close()
        guide = nil
        hovered = nil
        pending = nil
        renaming = nil
        (shaped, quiet) = (false, false)
    }

    /// Keys while Masking is open. False leaves the key to the workspace.
    func handle(_ key: WorkspaceShortcut) -> Bool {
        switch key {
        case .escape:
            if picking { stopPicking(); return true }
            // First the drag, then the gradient about to be drawn. After that Escape closes Masking.
            if cancelDrag() { return true }
            if brush.armed { brush.close(); shaped = false; return true }
            guard pending != nil else { return false }
            pending = nil
        case .brushSize(let delta, let feather):
            if feather { brush.feather = min(100, max(0, brush.feather + Double(delta) * 5)) }
            else { brush.size = min(100, max(1, brush.size + Double(delta))) }
        case .maskOverlay(let next):
            if next { colour = OverlayColour(rawValue: (colour.rawValue + 1) % OverlayColour.allCases.count) ?? .red }
            else { toggleOverlay() }
        case .invertMask:
            if let mask = selectedIndex, let part = selectedPartIndex { send(.invertPart(mask: mask, part: part)) }
        case .deleteMask: deleteSelected()
        case .stepMask(let delta, let reorder): step(delta, reorder: reorder)
        case .renameMask: if let selected, !selected.locked { renaming = selected.id }
        default: return false
        }
        return true
    }

    /// Up and Down go through the masks and the gradients of the selected one.
    private func step(_ delta: Int, reorder: Bool) {
        guard !dragging, let mask = selectedIndex else { return }
        let items = items, next = mask + delta
        if reorder {
            if items.indices.contains(next) { send(.reorder(mask: mask, to: next)) }
            return
        }
        if let part = selectedPartIndex, items[mask].parts.indices.contains(part + delta) {
            return select(mask: items[mask].id, part: items[mask].parts[part + delta].id)
        }
        guard items.indices.contains(next) else { return }
        let parts = items[next].locked ? [] : items[next].parts
        select(mask: items[next].id, part: (delta > 0 ? parts.first : parts.last)?.id)
    }

    private func deleteSelected() {
        guard !dragging, pending == nil, let mask = selectedIndex else { return }
        if let part = selectedPartIndex { send(.deletePart(mask: mask, part: part)) } else { send(.delete(mask: mask)) }
    }

    // MARK: On the photo

    var frame: MaskFrame? {
        guard let photo else { return nil }
        if let guide, guide.matches(photo) { return MaskFrame(photo, width: guide.width, height: guide.height) }
        return sideways[photo.digest].map { MaskFrame(photo, sideways: $0) }
    }

    /// The selected gradient first, then its mask, then the pins of other masks.
    func target(at point: CGPoint, in size: CGSize) -> Target? {
        guard let frame, let mask = selectedIndex else { return nil }
        let items = items
        func grip(_ mask: Int, _ part: Int, _ reach: CGFloat) -> UInt32? {
            items[mask].parts[part].gradient.flatMap { frame.grip($0, at: point, in: size, tolerance: reach) }
        }
        if let part = selectedPartIndex {
            if let found = grip(mask, part, 11) { return Target(mask: mask, part: part, grip: found) }
            for other in items[mask].parts.indices.reversed() where other != part {
                if let found = grip(mask, other, 9) { return Target(mask: mask, part: other, grip: found) }
            }
        }
        for other in items.indices.reversed() where other != mask && !items[other].parts.isEmpty && !items[other].locked {
            if grip(other, 0, 9) == 1 { return Target(mask: other, part: 0, grip: 1) }
        }
        return nil
    }

    func press(at point: CGPoint, in size: CGSize) -> Bool {
        guard drag == nil, !newer, frame != nil, let photo else { return false }
        let selection = (maskID, partID)
        if let pending {
            drag = Drag(photo: photo.id, from: point, target: nil, shape: MaskGradient(radial: pending.radial),
                        base: record, selection: selection)
            return true
        }
        guard let target = target(at: point, in: size), let shape = items[target.mask].parts[target.part].gradient else { return false }
        drag = Drag(photo: photo.id, from: point, target: target, shape: shape, base: record, selection: selection)
        choose(target.mask, target.part)
        quiet = false
        return true
    }

    func pull(to point: CGPoint, in size: CGSize, shift: Bool) {
        guard var drag, let frame else { return }
        guard drag.photo == photo?.id else { cancelDrag(); pending = nil; return }
        // A press alone neither draws nor moves anything.
        guard drag.moved || hypot(point.x - drag.from.x, point.y - drag.from.y) >= 3 else { return }
        drag.moved = true
        self.drag = drag
        guard let shape = frame.drag(drag.shape, grip: drag.target?.grip, from: drag.from, to: point, in: size, shift: shift) else { return }
        if let target = drag.target {
            guard let result = try? MaskSet.apply(.reshape(mask: target.mask, part: target.part, shape), to: drag.base) else { return }
            host?.stage(masks: result.record)
        } else if let drawn = drag.drawn {
            // Keep the IDs from the first step.
            guard let result = try? MaskSet.apply(.reshape(mask: drawn.mask, part: drawn.part, shape), to: drawn.record) else { return }
            host?.stage(masks: result.record)
        } else {
            let change: MaskChange = if let part = pending?.part, let mask = selectedIndex { .append(mask: mask, shape, part) } else { .new(shape) }
            guard let result = try? MaskSet.apply(change, to: drag.base), let record = result.record else { return }
            host?.stage(masks: record)
            drag.drawn = (record, result.mask, result.part)
            self.drag = drag
            choose(result.mask, result.part)
        }
        (shaped, quiet) = (true, false)
    }

    func finish() {
        if pickStart != nil { finishPick(); stopPicking() }
        brush.finish(in: self)
        release()
        if sliding { finishSlider() }
    }

    func release() {
        guard let drag else { return }
        guard drag.photo == photo?.id else { cancelDrag(); pending = nil; return }
        self.drag = nil
        // A click without a drag draws nothing. The tool stays ready.
        guard drag.moved, drag.target != nil || drag.drawn != nil else { return }
        pending = nil
        host?.saveStagedMasks(removingLastSample: false)
    }

    /// True when there was something to call off.
    @discardableResult
    func cancelDrag() -> Bool {
        if picking { stopPicking(); return true }
        if brush.drawing { brush.discard(); return true }
        guard let drag else { return false }
        self.drag = nil
        (maskID, partID) = drag.selection
        shaped = false
        host?.discardStagedMasks()
        return true
    }

    func pointerEntered() { if !sliding { quiet = false } }
}

extension Library: MaskHost {
    var maskPhoto: Photo? { originalOffline ? nil : active.map(previewPhoto) }
    var brushEdge: Int { workspace.zoom != 0 ? 0 : 2048 }

    func stage(masks: MaskRecord?) {
        guard let active else { return }
        if stagedMasks == nil { stagedMasks = (active.id, self.masks.originalMasks, masks) }
        else { stagedMasks?.after = masks }
        var staged = active
        staged.edits.masks = masks
        draft = staged
        before = false
    }

    func saveStagedMasks(removingLastSample: Bool = false) {
        guard let change = stagedMasks else { return }
        discardStagedMasks()
        guard let active, change.id == active.id else { return }
        var edits = active.edits
        edits.masks = MaskSet.merging(edits.masks, from: change.before, to: change.after)
        saveGesture(active, edits, removingLastSample: removingLastSample)
    }

    func discardStagedMasks() {
        stagedMasks = nil
        draft = nil
    }

    func uneditedPicture(of photo: Photo) async -> CGSize? {
        // Saved with the photo, so this also answers while the original is offline.
        guard let image = try? await viewer.load(photo, edge: 512, original: true).image else { return nil }
        return CGSize(width: image.width, height: image.height)
    }
}
