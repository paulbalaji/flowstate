import Grain
import SwiftUI

// A slider, the canvas and the filmstrip all share the same shortcuts.
// Keep text commands, sheets, popovers and other windows with their own responder.
struct WorkspaceKeys: NSViewRepresentable {
    @FocusedValue(\.slider) private var sliderFocused
    @FocusedValue(\.presetRow) private var presetFocused
    let focus: Focus
    var library: Library?
    let suspendHover: @MainActor () -> Void
    let handle: @MainActor (NSEvent) -> Bool

    // Apply a pending numeric entry before reading or replacing edits. A
    // later focus change must not write the old field over a batch action.
    static func finishEntry() -> Bool {
        guard let window = NSApp?.currentEvent?.window ?? NSApp?.keyWindow,
              window.firstResponder is NSTextView else { return true }
        return window.makeFirstResponder(nil)
    }

    /// Created by the action that opens a field, before SwiftUI can build it.
    /// Only the same request can collect its keys, even if another field opens.
    @MainActor final class Typing {
        private weak var focus: Focus?
        fileprivate var keys = [NSEvent]()

        init(_ focus: Focus) {
            self.focus = focus
            focus.opening = self
        }

        var pending: Bool { focus?.opening === self }
        func cancel() { if pending { focus?.opening = nil } }

        func deliver(to field: NSTextField) {
            guard pending, let window = field.window, let editor = field.currentEditor() as? NSTextView else { return }
            cancel()
            defer { keys.removeAll() }
            for event in keys {
                guard window === event.window, window.firstResponder === editor, field.currentEditor() === editor else { break }
                if event.modifierFlags.contains(.command) || (event.keyCode == 53 && focus?.view?.presenting == true) {
                    NSApp.sendEvent(event)
                } else { editor.keyDown(with: event) }
            }
        }
    }

    // A drag owns the keyboard from mouse down. A photo change revokes
    // its token synchronously, before another event can reach a new binding.
    @MainActor @Observable final class Focus {
        weak var view: KeyView?
        @ObservationIgnored weak var opening: Typing?
        // The canvas lends its focus binding while on screen. Reading it in
        // the key handler keeps focus changes out of the workspace layout.
        @ObservationIgnored var canvasFocus: FocusState<Bool>.Binding?
        var drag: Library.SliderDrag?
        var buttonDown = { NSEvent.pressedMouseButtons & 1 != 0 }
        /// The slider number being typed.
        weak var entry: EntryField?

        /// Keyboard navigation in System Settings, which Control-F7 also changes.
        var reachesAll = { NSApp.isFullKeyboardAccessEnabled }

        /// Every slider on screen. macOS versions disagree about the next one, so Tab follows this list.
        let rows = NSHashTable<SliderRow.Place>.weakObjects()
        var inspectValues = false

        /// Where the keyboard goes next, until SwiftUI has moved it there. No row means the photo.
        private(set) var asked: (row: SliderRow.Place?, until: Date)?
        func ask(_ row: SliderRow.Place?) { asked = (row, Date(timeIntervalSinceNow: 1)) }
        func arrived() { asked = nil }

        /// From the next key on, although SwiftUI moves its focus later.
        func focusPhoto() {
            if canvasFocus?.wrappedValue == true { arrived() } else { ask(nil) }
            canvasFocus?.wrappedValue = true
        }

        /// Counts the clicks in the top bar that give the photo the keyboard.
        var photoAsked = 0
        private var pending: (row: SliderRow.Place?, until: Date)? { asked.flatMap { $0.until > Date() ? $0 : nil } }
        var pendingRow: SliderRow.Place? { pending?.row }

        /// The sliders in the same panel as the focused one, from top to bottom.
        func panelRows() -> (rows: [SliderRow.Place], focused: Int)? {
            let current = pending.map(\.row) ?? rows.allObjects.first { $0.focused && $0.window != nil }
            guard let focused = current else { return nil }
            func place(_ row: NSView) -> CGPoint { row.convert(CGPoint(x: row.bounds.minX, y: row.bounds.midY), to: nil) }
            let panel = rows.allObjects.filter {
                $0.enabled && $0.window === focused.window && $0.enclosingScrollView === focused.enclosingScrollView && !$0.isHiddenOrHasHiddenAncestor
            }.map { (row: $0, at: place($0)) }.sorted { ($1.at.y, $0.at.x) < ($0.at.y, $1.at.x) }.map(\.row)
            return panel.firstIndex { $0 === focused }.map { (panel, $0) }
        }

        /// Nobody is typing. Anything but a text field got the keyboard from macOS, which picks a control when the last one goes.
        var free: Bool { view?.window.map { !($0.firstResponder is NSTextView) } ?? false }

        enum Owner { case drag, slider, photo, control, external }

        func owner(slider: Bool, browsing: Bool) -> Owner {
            guard let view, view.acceptsKeys,
                  !(view.window?.firstResponder is NSTextView) else { return .external }
            if view.presenting { return slider ? .slider : .external }
            if drag != nil { return .drag }
            if let pending { return pending.row == nil ? .photo : .slider }
            if slider { return .slider }
            return browsing ? .photo : .control
        }
    }

    final class KeyView: NSView {
        var sliderFocused = false, presetFocused = false
        private var menuOpen = false
        @objc func menuBegan() { menuOpen = true }
        @objc func menuEnded() { menuOpen = false }

        var acceptsKeys: Bool {
            guard let window else { return false }
            return window.isKeyWindow && !menuOpen && window.attachedSheet == nil && NSApp.modalWindow == nil
        }

        var presenting = false
        var monitor: Any?
        var handle: (@MainActor (NSEvent) -> Bool)?
    }

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        focus.view = view
        let centre = NotificationCenter.default
        centre.addObserver(view, selector: #selector(KeyView.menuBegan), name: NSMenu.didBeginTrackingNotification, object: nil)
        centre.addObserver(view, selector: #selector(KeyView.menuEnded), name: NSMenu.didEndTrackingNotification, object: nil)
        let inputs: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .scrollWheel, .leftMouseDragged, .rightMouseDown]
        view.monitor = NSEvent.addLocalMonitorForEvents(matching: inputs) { [weak view, weak focus, weak library, suspendHover] event in
            if event.type == .keyDown || event.type == .leftMouseDown || event.type == .rightMouseDown,
               let window = view?.window, event.window === window { library?.clearImportReceipt() }
            if event.type == .leftMouseDown { return event }
            if event.type != .keyDown {
                if let window = view?.window, window === event.window || window === event.window?.parent { suspendHover() }
                return event
            }
            guard let view, let window = view.window, view.acceptsKeys, event.window === window else { return event }
            // The editor stays in place underneath the error. Check the live
            // message because Escape and the next key can arrive in one turn.
            if let library, library.error != nil {
                let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
                if modifiers == .command {
                    let key = event.characters(byApplyingModifiers: .command)
                    if key == "q" { return event }
                    if key == "c", !event.isARepeat { library.copyError() }
                    return nil
                }
                if event.isARepeat { return nil }
                if event.keyCode == 48, modifiers.isSubset(of: .shift) {
                    // With at most two buttons, Tab and Shift-Tab go to the same place.
                    library.errorButton = library.saveFailure == nil && library.canRetryGesture && library.errorButton != .discard ? .discard : .confirm
                } else if modifiers.isEmpty {
                    switch event.keyCode {
                    case 53: library.cancelPresentation()
                    case 49 where library.errorButton == .discard: library.discardGesture()
                    case 36, 49, 76: library.confirmError()
                    default: break
                    }
                }
                return nil
            }
            if let typing = focus?.opening, !(window.firstResponder is NSTextView) || !typing.keys.isEmpty {
                if event.modifierFlags.contains(.command), event.characters(byApplyingModifiers: .command) == "q" { return event }
                typing.keys.append(event)
                return nil
            }
            if let editor = window.firstResponder as? NSTextView {
                // Bypass the photo's key equivalents while typing.
                if event.modifierFlags.isDisjoint(with: [.command, .control]),
                   let key = event.charactersIgnoringModifiers?.first, key.isLetter || key.isNumber {
                    window.sendEvent(event)
                    return nil
                }
                // An exhausted field editor forwards even canUndo and undo() to the window.
                // Only run a named text action of its own. Always consume the shortcut.
                if event.modifierFlags.contains(.command), event.modifierFlags.isDisjoint(with: [.control, .option]),
                   event.characters(byApplyingModifiers: .command) == "z" {
                    guard !editor.hasMarkedText(), let undo = editor.undoManager, undo !== window.undoManager else { return nil }
                    let redo = event.modifierFlags.contains(.shift)
                    let action = redo ? undo.redoActionName : undo.undoActionName
                    let inherited = redo ? window.undoManager?.redoActionName : window.undoManager?.undoActionName
                    guard !action.isEmpty, action != inherited else { return nil }
                    if redo { undo.redo() } else { undo.undo() }
                    editor.didChangeText()
                    return nil
                }
                guard view.presenting, event.keyCode == 53, !editor.hasMarkedText() else { return event }
            }
            return view.handle?(event) == true ? nil : event
        }
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.sliderFocused = sliderFocused == true
        view.presetFocused = presetFocused == true
        view.presenting = library?.presenting == true
        view.handle = handle
    }

    static func dismantleNSView(_ view: KeyView, coordinator: ()) {
        if let monitor = view.monitor { NSEvent.removeMonitor(monitor) }
        view.handle = nil
    }
}

struct CanvasFocus: ViewModifier {
    let keyboard: WorkspaceKeys.Focus
    let tabbing: Bool
    @FocusState private var browsing: Bool

    func body(content: Content) -> some View {
        content.focusable().focusEffectDisabled().focused($browsing)
            .overlay {
                if tabbing && browsing {
                    Rectangle().strokeBorder(Color.well, lineWidth: 3).allowsHitTesting(false)
                    Rectangle().strokeBorder(Color.active, lineWidth: 1.5).allowsHitTesting(false)
                }
            }
            .onAppear {
                keyboard.canvasFocus = $browsing
                keyboard.focusPhoto()
            }
            .onChange(of: browsing) { if browsing { keyboard.arrived() } }
            .onDisappear { keyboard.canvasFocus = nil }
    }
}

/// Marks where a slider is and how to give it the keyboard.
struct SliderRow: NSViewRepresentable {
    struct Number {
        let control: EditControl
        var targets: [String] = []
        let write: (Double) -> Void

        var key: String {
            var names = targets[...]
            return control.editKey.split(separator: ".").map {
                $0 == "*" ? names.popFirst() ?? "*" : String($0)
            }.joined(separator: ".")
        }
    }

    let keyboard: WorkspaceKeys.Focus
    let enabled, focused: Bool
    let focus: () -> Void
    let step: (_ direction: Int, _ coarse: Bool, _ fine: Bool) -> Void
    var numbers: [Number] = []

    final class Place: NSView {
        var enabled = false, focused = false
        var focus = {}
        var step: (Int, Bool, Bool) -> Void = { _, _, _ in }
        var numbers: [Number] = []
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Place {
        let view = Place()
        keyboard.rows.add(view)
        return view
    }

    func updateNSView(_ view: Place, context: Context) {
        // The slider asked for has it, or another one was clicked meanwhile.
        if focused, !view.focused || keyboard.asked?.row === view { keyboard.arrived() }
        (view.enabled, view.focused, view.focus, view.step) = (enabled, focused, focus, step)
        view.numbers = numbers
    }
}
