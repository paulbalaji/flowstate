import Grain
import GrainZig
import SwiftUI

// Keep catalogue slots, not positions in the grid. A mark can immediately
// change both the sort order and which photos match a filter.
@MainActor @Observable final class Compare {
    let original: Set<Photo.ID>
    let slots: [Int]
    var state: sg_comparison

    init?(_ lib: Library) {
        guard !lib.develop, lib.job == nil, let current = lib.current else { return nil }
        let selected = lib.selected
        var positions = [Photo.ID: Int]()
        for i in lib.photos.indices { positions[lib.photos[i].id] = i }
        let order = lib.visible.compactMap { photo in
            selected.count <= 2 || selected.contains(photo.id) ? positions[photo.id] : nil
        }
        guard order.count > 1, let first = order.firstIndex(where: { lib.photos[$0].id == current }) else { return nil }
        let second = order.firstIndex { lib.photos[$0].id != current && selected.contains(lib.photos[$0].id) }
        original = selected
        slots = order
        state = sg_compare_start(order.count, first, second ?? order.count, selected.count)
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
        sg_compare_move(&state, slot, delta.x, delta.y, jump)
        focus(slot, in: lib)
    }

    // Compare owns these keys only while its canvas has the workspace.
    func handle(_ input: String, modifiers: NSEvent.ModifierFlags, repeating: Bool, in lib: Library) -> Bool {
        guard modifiers.isDisjoint(with: [.command, .option, .control]) else { return false }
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
            let chosen = lib.photos[index(0)].id
            lib.comparison = nil
            lib.selected = original
            lib.selected.insert(chosen)
            lib.current = chosen
            lib.refresh()
            lib.send(.grid)
        case .develop, .loupe:
            lib.comparison = nil
            lib.refresh()
            lib.send(action)
        case .space, .zoom: state.zoom.toggle()
        case .magnify(let direction): state.zoom = direction > 0
        case .navigate(let direction, _): step(direction, in: lib)
        case .flag, .rate, .star, .label: return false
        default: break
        }
        return true
    }
}

extension Library {
    // Keep Shift-to-advance on the candidate track. A mark on the chosen
    // photo moves to the first candidate without skipping it.
    func cull(_ key: WorkspaceShortcut) -> Bool {
        let advance: Bool
        let update: (inout Photo) -> Void
        switch key {
        case let .flag(value, next): advance = next; update = { $0.flag = value }
        case let .rate(value, next): advance = next; update = { $0.rating = value }
        case let .label(value, next):
            advance = next
            let clear = sg_mark_selection(workspace) && comparison == nil
                ? selection.allSatisfy { $0.colourLabel == value } : active?.colourLabel == value
            update = { $0.colourLabel = clear ? nil : value }
        case let .star(delta):
            advance = false
            update = { $0.rating = Int(sg_next_rating(Int32(clamping: $0.rating), Int32(delta))) }
        default: return false
        }
        if let comparison {
            change([photos[comparison.active].id], update)
            if advance && error == nil {
                if comparison.state.active == 0 { comparison.focus(1, in: self) }
                else { comparison.step(1, in: self) }
            }
        } else {
            let next = advance ? neighbor(1)?.id : nil
            mark(update)
            if let next, error == nil, let item = visible.first(where: { $0.id == next }) { select(item) }
        }
        return true
    }
}

struct ColourMark: View {
    let label: ColourLabel
    var body: some View {
        let colour: Color = switch label {
        case .red: .red
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        }
        Text(String(label.rawValue)).font(.figures(10)).foregroundStyle(Color.active)
            .padding(.horizontal, 3).background(colour.opacity(0.4)).overlay(alignment: .bottom) { colour.frame(height: 2) }
            .accessibilityLabel(String(describing: label).capitalized + " label")
    }
}
