import Grain
import SwiftUI

/// The Crop tool on the photo. The frame stays level in the middle and the
/// photo moves and turns under it, so a drag never waits for a new picture.
struct CropCanvas: View {
    let session: CropSession
    let photo: Photo
    let image: CGImage
    /// Quarter turns already in the picture, and those asked for.
    let drawn, turns: Int
    @Environment(\.accessibilityReduceMotion) private var still
    @ViewState private var line: (from: CGPoint, to: CGPoint)?

    var body: some View {
        GeometryReader { area in
            if let frame = session.frame, let anchor = session.anchor {
                let view = CropView(area: area.size, photo: frame.photo)
                CropPicture(anchorX: anchor.x, anchorY: anchor.y, scale: view.scale(turning: frame, from: session.turned), area: view, frame: frame, image: image,
                            quarters: turns - drawn, turning: session.turning, line: line)
                    .overlay {
                        CropPointer(session: session, view: view, frame: frame, levelling: session.levelling,
                                    settle: settle, line: { line = $0 })
                    }
                    .accessibilityElement()
                    .accessibilityLabel("Crop frame, \(Int(frame.size.width.rounded())) by \(Int(frame.size.height.rounded())) pixels")
            }
        }
        .onAppear { learn() }
        .onChange(of: "\(photo.id) \(image.width) \(image.height) \(drawn)") { learn() }
    }

    private func learn() { session.learn(photo, shown: CGSize(width: image.width, height: image.height), turns: drawn) }

    private func settle(_ change: () -> Void) {
        if still { change() } else { withAnimation(.easeOut(duration: 0.18), change) }
    }
}

/// Between points in the view and pixels of the photo.
private struct CropView: Equatable {
    let area: CGSize
    var scale: Double
    var middle: CGPoint { CGPoint(x: area.width / 2, y: area.height / 2) }

    init(area: CGSize, photo: CGSize) {
        self.area = area
        // Room around the whole photo for its handles and for turning.
        let margin = min(26, min(area.width, area.height) * 0.08)
        scale = max(0.001, min((area.width - 2 * margin) / photo.width, (area.height - 2 * margin) / photo.height))
    }

    /// Smaller while turning, so the photo's corners stay in view. A photo that
    /// was already cut off keeps that much, or it would jump at the first move.
    func scale(turning frame: CropFrame, from start: CropFrame?) -> Double {
        guard let start else { return scale }
        func room(_ frame: CropFrame) -> Double {
            let photo = frame.photo
            return [CGPoint.zero, CGPoint(x: photo.width, y: 0), CGPoint(x: 0, y: photo.height), CGPoint(x: photo.width, y: photo.height)]
                .map { point($0, anchor: frame.centre, degrees: frame.degrees) }
                .reduce(1) { min($0, (middle.x - 4) / max(1, abs($1.x - middle.x)), (middle.y - 4) / max(1, abs($1.y - middle.y))) }
        }
        return scale * min(1, room(frame) / room(start))
    }

    /// Where a photo pixel lands while `anchor` is in the middle.
    func point(_ p: CGPoint, anchor: CGPoint, degrees: Double) -> CGPoint {
        let a = degrees * .pi / 180, x = p.x - anchor.x, y = p.y - anchor.y
        return CGPoint(x: middle.x + scale * (cos(a) * x + sin(a) * y), y: middle.y + scale * (cos(a) * y - sin(a) * x))
    }

    func rect(_ frame: CropFrame, anchor: CGPoint) -> CGRect {
        let centre = point(frame.centre, anchor: anchor, degrees: frame.degrees)
        return CGRect(x: centre.x - frame.size.width * scale / 2, y: centre.y - frame.size.height * scale / 2,
                      width: frame.size.width * scale, height: frame.size.height * scale)
    }
}

private struct CropPicture: View, @preconcurrency Animatable {
    /// The photo pixel in the middle of the view, and the size. Only these glide.
    var anchorX, anchorY, scale: Double
    let area: CropView
    let frame: CropFrame
    let image: CGImage
    let quarters: Int
    let turning: Bool
    let line: (from: CGPoint, to: CGPoint)?

    @Environment(\.displayScale) private var pixels

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(anchorX, anchorY), scale) }
        set { (anchorX, anchorY, scale) = (newValue.first.first, newValue.first.second, newValue.second) }
    }

    private var view: CropView {
        var view = area
        view.scale = scale
        return view
    }

    var body: some View {
        let anchor = CGPoint(x: anchorX, y: anchorY), photo = frame.photo
        let shown = CGSize(width: photo.width * view.scale, height: photo.height * view.scale)
        let centre = view.point(CGPoint(x: photo.width / 2, y: photo.height / 2), anchor: anchor, degrees: frame.degrees)
        let odd = quarters % 2 != 0
        ZStack {
            Image(decorative: image, scale: 1).resizable()
                .frame(width: odd ? shown.height : shown.width, height: odd ? shown.width : shown.height)
                .rotationEffect(.degrees(Double(quarters) * 90 - frame.degrees))
                .position(centre)
            Canvas { context, size in marks(&context, size, anchor) }
        }
        .frame(width: view.area.width, height: view.area.height).clipped()
    }

    private func marks(_ context: inout GraphicsContext, _ size: CGSize, _ anchor: CGPoint) {
        let rect = view.rect(frame, anchor: anchor), photo = frame.photo
        // Dim the photo, not the table around it.
        var outside = Path()
        outside.addLines([.zero, CGPoint(x: photo.width, y: 0), CGPoint(x: photo.width, y: photo.height), CGPoint(x: 0, y: photo.height)]
            .map { view.point($0, anchor: anchor, degrees: frame.degrees) })
        outside.closeSubpath()
        context.drawLayer { layer in
            var window = Path(CGRect(origin: .zero, size: size).insetBy(dx: -2, dy: -2))
            window.addRect(rect)
            layer.clip(to: window, style: FillStyle(eoFill: true))
            // The stroke covers the photo's soft edge once it's turned.
            layer.opacity = 0.66
            layer.fill(outside, with: .color(.well))
            layer.stroke(outside, with: .color(.well), lineWidth: 1.5)
        }

        func stroke(_ path: Path, _ strength: Double, width: Double = 1) {
            context.stroke(path, with: .color(.well.opacity(0.35 * strength)), lineWidth: width + 1.2)
            context.stroke(path, with: .color(.active.opacity(strength)), lineWidth: width)
        }
        // A light and a dark line side by side, each one pixel of the screen.
        // Whichever the photo hides, the other one shows, at the same weight.
        let hair = 1 / pixels
        func grid(_ fractions: [Double], _ strength: Double) {
            for (colour, shift, weight) in [(Color.active, 0.0, 0.9), (.well, hair, 0.55)] {
                var path = Path()
                for f in fractions {
                    let x = ((rect.minX + f * rect.width) * pixels).rounded() / pixels + shift
                    let y = ((rect.minY + f * rect.height) * pixels).rounded() / pixels + shift
                    path.addRect(CGRect(x: x, y: rect.minY, width: hair, height: rect.height))
                    path.addRect(CGRect(x: rect.minX, y: y, width: rect.width, height: hair))
                }
                context.fill(path, with: .color(colour.opacity(weight * strength)))
            }
        }
        if turning { grid([1, 2, 4, 5, 7, 8].map { $0 / 9 }, 0.45) }
        grid([1.0 / 3, 2.0 / 3], 0.75)
        stroke(Path(rect), 0.9)
        context.fill(handles(rect), with: .color(.well.opacity(0.5)))
        context.fill(handles(rect, inset: 0.6), with: .color(.active))

        if let line {
            var path = Path()
            path.addLines([line.from, line.to])
            stroke(path, 1, width: 1.4)
            for end in [line.from, line.to] {
                let dot = Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6))
                context.fill(dot, with: .color(.active))
                context.stroke(dot, with: .color(.well.opacity(0.6)), lineWidth: 1)
            }
        }
    }

    /// Corners and short bars just outside the frame, so they cover none of the picture.
    private func handles(_ r: CGRect, inset: Double = 0) -> Path {
        let thick = 3.4, corner = min(18, r.width / 3, r.height / 3)
        let o = r.insetBy(dx: -thick, dy: -thick)
        var path = Path()
        func bar(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            path.addRect(CGRect(x: x, y: y, width: w, height: h).insetBy(dx: inset, dy: inset))
        }
        for x in [o.minX, o.maxX - corner] { for y in [o.minY, o.maxY - thick] { bar(x, y, corner, thick) } }
        for x in [o.minX, o.maxX - thick] { for y in [o.minY, o.maxY - corner] { bar(x, y, thick, corner) } }
        if r.width > 90 { for y in [o.minY, o.maxY - thick] { bar(r.midX - 9, y, 18, thick) } }
        if r.height > 90 { for x in [o.minX, o.maxX - thick] { bar(x, r.midY - 9, thick, 18) } }
        return path
    }
}

private struct CropPointer: NSViewRepresentable {
    let session: CropSession
    let view: CropView
    let frame: CropFrame
    let levelling: Bool
    let settle: (() -> Void) -> Void
    let line: ((from: CGPoint, to: CGPoint)?) -> Void

    func makeNSView(context: Context) -> CropPointerView { CropPointerView(session) }
    func updateNSView(_ target: CropPointerView, context: Context) {
        (target.map, target.frameNow, target.settle, target.line) = (view, frame, settle, line)
        if target.levelling != levelling { target.levelling = levelling; target.updateCursor() }
    }
}

/// Takes the pointer over the whole canvas: handles, inside and outside.
final class CropPointerView: NSView {
    private let session: CropSession
    fileprivate var map: CropView?
    fileprivate var frameNow: CropFrame?
    fileprivate var settle: (() -> Void) -> Void = { $0() }
    fileprivate var line: ((from: CGPoint, to: CGPoint)?) -> Void = { _ in }
    fileprivate var levelling = false
    /// Where the button went down. The drag starts a few points later, so a click changes nothing.
    private var pressed: (point: CGPoint, drag: CropSession.Drag, centre: CGPoint, scale: Double)?
    private var last = CGPoint.zero
    private var moving = false
    private var shows: NSCursor?

    init(_ session: CropSession) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    // At rest the frame is in the middle of the view.
    private func drag(at point: CGPoint, command: Bool) -> CropSession.Drag? {
        guard let map, let frameNow else { return nil }
        if levelling || command { return .level }
        let grip = CropFrame.grip(size: CGSize(width: frameNow.size.width * map.scale, height: frameNow.size.height * map.scale),
                                  from: CGSize(width: point.x - map.middle.x, height: point.y - map.middle.y))
        return grip == .inside ? .move : grip.isEmpty ? .turn : .resize(grip)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, !levelling { return settle { session.reset() } }
        guard let map, let drag = drag(at: point, command: event.modifierFlags.contains(.command)) else { return }
        // A slider keeps the keyboard until something else takes it.
        window?.makeFirstResponder(nil)
        (pressed, last, moving) = ((point, drag, map.middle, map.scale), point, false)
        updateCursor()
    }

    override func mouseDragged(with event: NSEvent) {
        last = convert(event.locationInWindow, from: nil)
        pull(shift: event.modifierFlags.contains(.shift))
    }

    // Shift can go down or up while the pointer rests.
    override func flagsChanged(with event: NSEvent) {
        if moving { pull(shift: event.modifierFlags.contains(.shift)) }
        updateCursor(command: event.modifierFlags.contains(.command))
        super.flagsChanged(with: event)
    }

    private func pull(shift: Bool) {
        guard let pressed else { return }
        if !moving {
            guard hypot(last.x - pressed.point.x, last.y - pressed.point.y) >= 3 else { return }
            moving = true
            session.press(pressed.drag)
        }
        // Escape can end the drag while the button is still down.
        guard session.drag != nil else { return line(nil) }
        if pressed.drag == .level { return line((pressed.point, last)) }
        func angle(_ p: CGPoint) -> Double { atan2(p.y - pressed.centre.y, p.x - pressed.centre.x) * 180 / .pi }
        let swept = (angle(last) - angle(pressed.point)).remainder(dividingBy: 360)
        session.pull(by: CGSize(width: (last.x - pressed.point.x) / pressed.scale, height: (last.y - pressed.point.y) / pressed.scale),
                     swept: swept, shift: shift, minimum: 28 / pressed.scale)
    }

    override func mouseUp(with event: NSEvent) {
        guard let pressed else { return }
        let drawn = CGSize(width: last.x - pressed.point.x, height: last.y - pressed.point.y)
        self.pressed = nil
        line(nil)
        if moving, session.drag != nil {
            // A very short line says nothing about the horizon.
            let level = pressed.drag == .level && hypot(drawn.width, drawn.height) >= 20
            settle { session.release(line: level ? drawn : nil) }
        }
        moving = false
        updateCursor()
    }

    // MARK: Cursor

    override func mouseMoved(with event: NSEvent) { updateCursor(command: event.modifierFlags.contains(.command)) }
    override func mouseEntered(with event: NSEvent) { updateCursor() }
    override func cursorUpdate(with event: NSEvent) { updateCursor() }
    override func mouseExited(with event: NSEvent) { if pressed == nil { show(nil) } }

    fileprivate func updateCursor(command: Bool = NSEvent.modifierFlags.contains(.command)) {
        guard let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard pressed != nil || visibleRect.contains(point) else { return show(nil) }
        guard let drag = pressed?.drag ?? drag(at: point, command: command) else { return show(nil) }
        show(Self.cursor(drag, held: pressed != nil))
    }

    static func cursor(_ drag: CropSession.Drag, held: Bool) -> NSCursor {
        switch drag {
        case .level: .crosshair
        case .move: held ? .closedHand : .openHand
        case .turn: turn
        case .resize([.left, .top]), .resize([.right, .bottom]): falling
        case .resize([.right, .top]), .resize([.left, .bottom]): rising
        case .resize(.left), .resize(.right): .resizeLeftRight
        default: .resizeUpDown
        }
    }

    private func show(_ cursor: NSCursor?) {
        if let cursor { cursor.set() } else if shows != nil { NSCursor.arrow.set() }
        shows = cursor
    }

    override func viewWillMove(toWindow window: NSWindow?) {
        if window == nil { show(nil) }
        super.viewWillMove(toWindow: window)
    }

    // macOS 14 has no public cursors for turning or for the diagonals.
    private static let turn = symbol("arrow.trianglehead.2.clockwise.rotate.90", or: "arrow.clockwise")
    private static let falling = symbol("arrow.up.left.and.arrow.down.right", or: "arrow.up.left")
    private static let rising = symbol("arrow.up.right.and.arrow.down.left", or: "arrow.up.right")

    private static func symbol(_ name: String, or older: String) -> NSCursor {
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: older, accessibilityDescription: nil) else { return false }
            for (colour, weight) in [(NSColor.white, NSFont.Weight.black), (.black, .medium)] {
                let style = NSImage.SymbolConfiguration(pointSize: 13, weight: weight).applying(.init(paletteColors: [colour]))
                guard let drawn = symbol.withSymbolConfiguration(style) else { continue }
                drawn.draw(at: NSPoint(x: rect.midX - drawn.size.width / 2, y: rect.midY - drawn.size.height / 2),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 11, y: 11))
    }
}
