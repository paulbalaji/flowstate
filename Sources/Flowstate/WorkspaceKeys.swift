import SwiftUI

// A slider, the canvas and the filmstrip all share the same shortcuts.
// Keep text commands, sheets, popovers and other windows with their own responder.
struct WorkspaceKeys: NSViewRepresentable {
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
    @MainActor final class Focus {
        weak var view: KeyView?
        var drag: Library.SliderDrag?
        /// The slider number being typed.
        weak var entry: NSTextField?
        /// Keyboard navigation in System Settings, which Control-F7 also changes.
        var reachesAll = { NSApp.isFullKeyboardAccessEnabled }

        enum Owner { case drag, slider, photo, control, external }

        func owner(slider: Bool, browsing: Bool) -> Owner {
            guard let view, view.acceptsKeys, !view.presenting,
                  !(view.window?.firstResponder is NSTextView) else { return .external }
            if drag != nil { return .drag }
            if slider { return .slider }
            return browsing ? .photo : .control
        }
    }

    final class KeyView: NSView {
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
            if let editor = window.firstResponder as? NSTextView {
                guard view.presenting, event.keyCode == 53, !editor.hasMarkedText() else { return event }
            }
            return view.handle?(event) == true ? nil : event
        }
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.presenting = presenting
        view.handle = handle
    }

    static func dismantleNSView(_ view: KeyView, coordinator: ()) {
        if let monitor = view.monitor { NSEvent.removeMonitor(monitor) }
        view.handle = nil
    }
}
