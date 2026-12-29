import SwiftUI

// A slider, the canvas and the filmstrip all share the same shortcuts.
// Keep text commands, sheets, popovers and other windows with their own responder.
struct WorkspaceKeys: NSViewRepresentable {
    @FocusedValue(\.slider) private var sliderFocused
    @FocusedValue(\.presetRow) private var presetFocused
    let focus: Focus
    let presenting: Bool
    let suspendHover: @MainActor () -> Void
    let handle: @MainActor (NSEvent) -> Bool

    // Apply a pending numeric entry before reading or replacing edits. A
    // later focus change must not write the old field over a batch action.
    static func finishEntry() -> Bool {
        guard let window = NSApp?.currentEvent?.window ?? NSApp?.keyWindow,
              window.firstResponder is NSTextView else { return true }
        return window.makeFirstResponder(nil)
    }

    // A drag owns the keyboard from mouse down. A photo change revokes
    // its token synchronously, before another event can reach a new binding.
    @MainActor @Observable final class Focus {
        weak var view: KeyView?
        // The canvas lends its focus binding while on screen. Reading it in
        // the key handler keeps focus changes out of the workspace layout.
        @ObservationIgnored var canvasFocus: FocusState<Bool>.Binding?
        var drag: Library.SliderDrag?
        var buttonDown = { NSEvent.pressedMouseButtons & 1 != 0 }
        /// The slider number being typed.
        weak var entry: EntryField?
        // An error disables the field before SwiftUI sees the change. Keep its
        // claim on typing until the workspace is enabled again.
        private(set) weak var interruptedField: NSTextField?
        private var selection = NSRange()
        @ObservationIgnored fileprivate var waiting: [NSEvent]?

        func interruptTyping() {
            waiting = nil
            guard let editor = view?.window?.firstResponder as? NSTextView else { return }
            interruptedField = editor.delegate as? NSTextField
            // Disabling the field discards marked text. Its selection can
            // extend beyond the committed text that AppKit will restore.
            selection = editor.hasMarkedText()
                ? NSRange(location: editor.markedRange().location, length: 0)
                : editor.selectedRange()
        }

        func resumeTyping() {
            guard interruptedField != nil else { return }
            // On macOS 15 makeFirstResponder can succeed without an editor while
            // SwiftUI is still enabling the field. Keep keys sent straight after Escape.
            waiting = []
            DispatchQueue.main.async { [self] in
                guard let keys = waiting else { return }
                defer { waiting = nil; interruptedField = nil }
                guard let field = interruptedField, let window = field.window else { return }
                window.contentView?.layoutSubtreeIfNeeded()
                guard field.window === window, field.isEnabled,
                      !(window.firstResponder is NSTextView) || field.currentEditor() != nil,
                      window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView,
                      NSMaxRange(selection) <= editor.string.utf16.count else { return }
                editor.setSelectedRange(selection)
                for key in keys { editor.keyDown(with: key) }
            }
        }

        /// Keyboard navigation in System Settings, which Control-F7 also changes.
        var reachesAll = { NSApp.isFullKeyboardAccessEnabled }

        /// Every slider on screen. macOS versions disagree about the next one, so Tab follows this list.
        let rows = NSHashTable<SliderRow.Place>.weakObjects()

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
        view.monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDragged, .rightMouseDown]) { [weak view, suspendHover] event in
            if event.type != .keyDown {
                if let window = view?.window, window === event.window || window === event.window?.parent { suspendHover() }
                return event
            }
            guard let view, let window = view.window, view.acceptsKeys, event.window === window else { return event }
            // Text owns plain letters and digits, even between the field losing
            // its editor and the error giving it back. Bypass photo key equivalents.
            if window.firstResponder is NSTextView || focus.interruptedField != nil,
               event.modifierFlags.isDisjoint(with: [.command, .control]),
               let key = event.charactersIgnoringModifiers?.first, key.isLetter || key.isNumber {
                if focus.waiting != nil { focus.waiting?.append(event) }
                else if window.firstResponder is NSTextView { window.sendEvent(event) }
                return nil
            }
            if let editor = window.firstResponder as? NSTextView {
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
        view.presenting = presenting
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
    let keyboard: WorkspaceKeys.Focus
    let enabled, focused: Bool
    let focus: () -> Void
    let step: (_ direction: Int, _ coarse: Bool, _ fine: Bool) -> Void

    final class Place: NSView {
        var enabled = false, focused = false
        var focus = {}
        var step: (Int, Bool, Bool) -> Void = { _, _, _ in }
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
    }
}
