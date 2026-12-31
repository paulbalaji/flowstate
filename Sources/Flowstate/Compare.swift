import Grain
import GrainZig
import SwiftUI

// Keep project slots, not positions in the grid. A mark can immediately
// change both the sort order and which photos match a filter.
@MainActor @Observable final class Compare {
    let original: Set<Photo.ID>
    let slots: [Int]
    let stack: Bool
    var state: sg_comparison
    private var areas: [Photo.RenderID: CGPoint]? = [:]

    func prepareArea(_ photo: Photo) async {
        guard areas != nil, let frame = photo.focusFrame, let area = await photo.focusArea(),
              !Task.isCancelled else { return }
        areas?[frame] = area
    }

    func zoom(_ enabled: Bool, in lib: Library) {
        if enabled, let areas {
            for slot in 0..<state.count {
                if let frame = lib.photos[index(slot)].focusFrame, let point = areas[frame] {
                    sg_compare_centre(&state, slot, point.x, point.y)
                }
            }
            self.areas = nil
        }
        state.zoom = enabled
    }

    init?(_ lib: Library) {
        guard lib.canComparePhotos, let current = lib.current else { return nil }
        let selected = lib.selected
        let visible = lib.job == nil ? lib.visible.slots : lib.visible.slots.filter { !lib.photos[$0].needsDetails }
        let members = lib.compareStack
        stack = !members.isEmpty
        let order = stack ? members : (selected.count <= 2 ? visible : visible.filter { selected.contains(lib.photos[$0].id) })
        guard order.count > 1 else { return nil }
        let first, second: Int?
        if !stack, lib.job == nil, selected.count <= 2 {
            // Compare follows the entire grid here. Its index already knows both positions.
            first = lib.visibleIndex(current)
            second = selected.filter { $0 != current }.compactMap { lib.visibleIndex($0) }.min()
        } else {
            first = order.firstIndex { lib.photos[$0].id == current }
            second = order.firstIndex { lib.photos[$0].id != current && selected.contains(lib.photos[$0].id) }
        }
        guard let first else { return nil }
        original = selected
        slots = order
        state = sg_compare_start(order.count, first, second ?? order.count, stack ? order.count : selected.count)
    }

    func pane(_ slot: Int) -> sg_compare_pane { sg_compare_get(state, slot) }
    func index(_ slot: Int) -> Int { slots[pane(slot).index] }
    var active: Int { index(state.active) }

    // Prefetch at most one frame either side, using exactly the same order
    // as the arrow keys, including when the first photo has just changed.
    var upcoming: [sg_compare_pane] {
        var panes = (0..<state.count).map(pane)
        for direction: Int32 in [1, -1] {
            var next = state
            sg_compare_step(&next, direction)
            let other = sg_compare_get(next, next.active)
            if !panes.contains(where: { $0.index == other.index }) { panes.append(other) }
        }
        return panes
    }

    func focus(_ slot: Int, in lib: Library) {
        state.active = slot
        let photo = lib.photos[active]
        lib.current = photo.id
        lib.selected = [photo.id]
    }

    func step(_ direction: Int, in lib: Library) {
        sg_compare_step(&state, Int32(direction))
        focus(state.active, in: lib)
    }

    func swap(in lib: Library) {
        sg_compare_swap(&state)
        focus(state.active, in: lib)
    }

    func move(_ slot: Int, by delta: CGPoint, jump: Bool, in lib: Library) {
        areas = nil
        sg_compare_move(&state, slot, delta.x, delta.y, jump)
        focus(slot, in: lib)
    }

    // Compare owns these keys only while its canvas has the workspace.
    func handle(_ input: String, modifiers: NSEvent.ModifierFlags, repeating: Bool, in lib: Library) -> Bool {
        if stack, modifiers.contains(.command), modifiers.isDisjoint(with: [.option, .control, .shift]),
           input == "\r" || input == "\u{3}" {
            if !repeating { lib.chooseFromStack(self) }
            return true
        }
        guard modifiers.isDisjoint(with: [.command, .option, .control]) else { return false }
        if modifiers.contains(.shift), state.zoom {
            let delta: CGPoint
            switch input {
            case "\u{f700}": delta = CGPoint(x: 0, y: -0.05)
            case "\u{f701}": delta = CGPoint(x: 0, y: 0.05)
            case "\u{f702}": delta = CGPoint(x: -0.05, y: 0)
            case "\u{f703}": delta = CGPoint(x: 0.05, y: 0)
            default: return false
            }
            move(state.active, by: delta, jump: false, in: lib)
            return true
        }
        if !modifiers.contains(.shift) {
            switch input.lowercased() {
            case "\r", "\u{3}": if !repeating { swap(in: lib) }
            case "k": if !repeating { state.locked.toggle() }
            case "\u{f700}": focus((state.active + state.count - 1) % state.count, in: lib)
            case "\u{f701}": focus((state.active + 1) % state.count, in: lib)
            default: return false
            }
            return true
        }
        return false
    }

    func send(_ action: WorkspaceShortcut, in lib: Library) -> Bool {
        switch action {
        case .escape, .grid, .comparePhotos:
            let chosen = lib.photos[stack ? slots[0] : index(0)].id
            lib.comparison = nil
            // A mark can have taken the photo out of the filter. The grid then moves on.
            if !lib.select(original.union([chosen]), current: chosen) { lib.refresh() }
            lib.send(.grid)
        case .develop, .loupe:
            lib.comparison = nil
            if let id = lib.current { lib.reveal([id]) }
            lib.keepingCandidate = true
            lib.send(action)
        case .space, .zoom: zoom(!state.zoom, in: lib)
        case .magnify(let direction): zoom(direction > 0, in: lib)
        case .navigate(let direction, _): step(direction, in: lib)
        case .flag, .rate, .star: return false
        default: break
        }
        return true
    }
}

extension Library {
    var canComparePhotos: Bool {
        guard !develop else { return false }
        if job == nil, selected.count == 1, activeStack?.expanded == false { return true }
        guard visible.count > 1 else { return false }
        if job == nil { return true }
        guard incoming?.copied == false, let active, !active.needsDetails else { return false }
        return visible.contains {
            !$0.needsDetails && $0.id != active.id && (selected.count < 2 || selected.contains($0.id))
        }
    }

    // Keep Shift-to-advance on the candidate track. A mark on the chosen
    // photo moves to the first candidate without skipping it.
    func cull(_ key: WorkspaceShortcut) -> Bool {
        let advance: Bool
        let update: (inout Photo.Mark) -> Void
        switch key {
        case let .flag(value, next): advance = next; update = { $0.flag = value }
        case let .rate(value, next): advance = next; update = { $0.rating = value }
        case let .star(delta):
            advance = false
            update = { $0.rating = Int(sg_next_rating(Int32(clamping: $0.rating), Int32(delta))) }
        default: return false
        }
        guard !project.saves.paused else { return true }
        if let comparison {
            mark(update, on: selected)
            if advance && error == nil {
                if comparison.state.active == 0 { comparison.focus(1, in: self) }
                else { comparison.step(1, in: self) }
            }
        } else {
            let next = advance ? neighbor(1)?.id : nil
            mark(update)
            if let next, error == nil, let index = visibleIndex(next) { select(visible[index], extending: keepsSelection(next)) }
        }
        return true
    }
}
