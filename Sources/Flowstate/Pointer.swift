import SwiftUI

extension View {
    /// Show what a drag or click does here. `pointerStyle` needs macOS 15.
    /// Pass `dragging` only while the drag lasts. It then also applies outside the view.
    func pointer(_ cursor: NSCursor?, dragging: NSCursor? = nil, round: Bool = false) -> some View {
        modifier(PointerModifier(cursor: cursor, dragging: dragging, round: round))
    }
}

private struct PointerModifier: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    let cursor, dragging: NSCursor?
    let round: Bool

    // An overlay would take the clicks. Behind the content, gestures still work.
    func body(content: Content) -> some View {
        content.background(PointerArea(cursor: enabled ? dragging ?? cursor : nil,
                                       held: enabled && dragging != nil, round: round))
    }
}

private struct PointerArea: NSViewRepresentable {
    let cursor: NSCursor?
    let held, round: Bool

    func makeNSView(context: Context) -> PointerView { PointerView(round: round) }
    func updateNSView(_ view: PointerView, context: Context) { view.show(cursor, held: held) }
}

/// Set the pointer rather than push it, so there is nothing to pop when a view goes away.
class PointerView: NSView {
    // Neighbouring sliders share one cursor, so remember which view set it.
    private static weak var owner: PointerView?
    fileprivate let round: Bool
    private var cursor: NSCursor?
    private var held = false

    init(round: Bool = false) {
        self.round = round
        super.init(frame: .zero)
        clipsToBounds = true // Otherwise visibleRect reaches past the view.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [
            .cursorUpdate, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect
        ], owner: self))
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(settle), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(clear), name: NSWindow.didResignKeyNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    private var wanted: Bool {
        guard let window, window.isKeyWindow else { return false }
        if held { return true }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point) && (!round || NSBezierPath(ovalIn: bounds).contains(point))
    }

    func show(_ next: NSCursor?, held holding: Bool) {
        guard next !== cursor || holding != held else { return }
        clear()
        cursor = next
        held = holding
        refresh()
    }

    private func refresh() {
        guard let cursor, wanted else { return clear() }
        // A drag keeps its pointer while it crosses other views.
        if let owner = Self.owner, owner !== self, owner.held { return }
        cursor.set()
        Self.owner = self
    }

    @objc private func clear() {
        guard Self.owner === self else { return }
        Self.owner = nil
        // A text field may already have set its own.
        if NSCursor.current === cursor { NSCursor.arrow.set() }
    }

    // A view can appear, or its window can become active, under a still mouse.
    // AppKit sets the arrow after either one, so wait for it to finish.
    @objc private func settle() {
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        settle()
    }

    override func cursorUpdate(with event: NSEvent) {
        if cursor != nil, wanted { refresh() } else { super.cursorUpdate(with: event) }
    }
    override func mouseEntered(with event: NSEvent) { refresh() }
    override func mouseMoved(with event: NSEvent) { refresh() }
    override func mouseExited(with event: NSEvent) { if !held { clear() } }

    override func viewWillMove(toWindow window: NSWindow?) {
        if window == nil { show(nil, held: false) }
        super.viewWillMove(toWindow: window)
    }
}

/// A press on a control, in the coordinates of that control.
struct Press {
    let start: CGPoint
    var point: CGPoint
    var fine: Bool
    var first = true
    /// The second of two clicks in a row that both stayed in place. A click soon after a drag is none.
    var double = false
    var translation: CGSize { CGSize(width: point.x - start.x, height: point.y - start.y) }
}

extension View {
    /// Everything in the panels that can be held: sliders, their numbers, the curve and the wheels.
    /// The drag belongs to the photo it started on. Photo keys wait for the release, and Escape, Undo or a
    /// change of photo ends it. `reset` follows every end, `ended` only a drag that counts. `sized` takes a
    /// scroll or pinch over it.
    func hold(_ cursor: NSCursor, dragging: NSCursor? = nil, round: Bool = false, help: String = "",
              changed: @escaping (Press) -> Void, ended: @escaping (Press) -> Void,
              sized: ((_ factor: Double, _ point: CGPoint) -> Void)? = nil, reset: @escaping () -> Void = {}) -> some View {
        modifier(Hold(cursor: cursor, dragging: dragging ?? cursor, round: round, help: help, changed: changed, ended: ended, sized: sized, reset: reset))
    }
}

private struct Hold: ViewModifier {
    @Environment(Library.self) private var lib
    @Environment(\.isEnabled) private var enabled
    let cursor, dragging: NSCursor
    let round: Bool
    let help: String
    let changed, ended: (Press) -> Void
    let sized: ((Double, CGPoint) -> Void)?
    let reset: () -> Void

    func body(content: Content) -> some View {
        content.allowsHitTesting(false).overlay(HoldArea(lib: lib, enabled: enabled, hold: self))
            // The frame VoiceOver draws.
            .contentShape(Rectangle()).accessibilityHint(help)
    }
}

private struct HoldArea: NSViewRepresentable {
    let lib: Library
    let enabled: Bool
    let hold: Hold

    func makeNSView(context: Context) -> HoldView { HoldView(round: hold.round) }
    func updateNSView(_ view: HoldView, context: Context) {
        view.area = self
        view.toolTip = hold.help.isEmpty ? nil : hold.help
        view.point()
    }
}

/// Takes the mouse in AppKit. While SwiftUI follows a drag, macOS 27 drops every key.
final class HoldView: PointerView {
    fileprivate var area: HoldArea?
    private var token: UUID?
    private var press: Press?
    private var still = false

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        guard area?.enabled == true, bounds.contains(local), !round || NSBezierPath(ovalIn: bounds).contains(local) else { return nil }
        return self
    }

    fileprivate func point() {
        guard let area else { return }
        show(area.enabled || token != nil ? token == nil ? area.hold.cursor : area.hold.dragging : nil, held: token != nil)
    }

    private func move(_ event: NSEvent) {
        guard let area, area.lib.ownsDrag(token) else { return }
        press?.point = convert(event.locationInWindow, from: nil)
        press?.fine = event.modifierFlags.contains(.shift)
        if let press { area.hold.changed(press) }
        press?.first = false
    }

    override func mouseDown(with event: NSEvent) {
        guard let area else { return }
        // A number typed elsewhere belongs to the edit before this one.
        area.lib.finishTyping()
        let start = convert(event.locationInWindow, from: nil)
        (token, press) = (area.lib.beginSlider { [weak self] in self?.release() }, Press(start: start, point: start, fine: false))
        point()
        move(event)
    }

    override func mouseDragged(with event: NSEvent) { move(event) }

    override func scrollWheel(with event: NSEvent) {
        guard let sized = area?.hold.sized, area?.enabled == true else { return super.scrollWheel(with: event) }
        // A mouse wheel counts lines.
        let distance = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 10)
        if distance != 0 { sized(exp(min(60, max(-60, distance)) * 0.0035), convert(event.locationInWindow, from: nil)) }
    }

    override func magnify(with event: NSEvent) {
        guard let sized = area?.hold.sized, area?.enabled == true else { return super.magnify(with: event) }
        sized(max(0.1, 1 + event.magnification), convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        press?.point = convert(event.locationInWindow, from: nil)
        release(clicks: event.clickCount)
    }

    private func release(clicks: Int = 1) {
        guard let area, var press else { return }
        let before = still, owned = area.lib.ownsDrag(token)
        still = hypot(press.translation.width, press.translation.height) < 4
        press.double = before && still && clicks == 2
        if owned {
            area.lib.keyboard.drag = nil
            area.hold.ended(press)
        }
        drop()
        area.hold.reset()
    }

    private func drop() {
        if let token, area?.lib.keyboard.drag?.id == token { area?.lib.cancelSlider() }
        (token, press) = (nil, nil)
        point()
    }

    override func viewWillMove(toWindow window: NSWindow?) {
        if window == nil, token != nil {
            drop()
            if let area { DispatchQueue.main.async { area.hold.reset() } }
        }
        super.viewWillMove(toWindow: window)
    }
}
