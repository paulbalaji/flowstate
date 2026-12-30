import Grain
import SwiftUI

/// The coverage and the marks of the masks, over exactly the photo's pixels.
struct MaskCanvas: View {
    let session: MaskSession
    let visible: CGRect

    var body: some View {
        content.task(id: session.photo?.id) { await session.learnFrame() }
            .task(id: session.photo?.edits.masks) { await session.restoreGuide() }
            .task(id: session.picking) { if session.picking { await session.restoreGuide() } }
            .onChange(of: session.photo?.id) { session.stopPicking() }
            .onChange(of: session.photo?.edits) { _, _ in session.brush.photoChanged(in: session) }
    }

    @ViewBuilder private var content: some View {
        if let frame = session.frame {
            let hover = session.hovered.flatMap { id in session.items.firstIndex { $0.id == id } }
            ZStack {
                if hover == nil, session.overlayShown, let image = session.brush.overlay {
                    Image(image, scale: 1, label: Text("Mask overlay")).resizable().interpolation(.medium)
                        .allowsHitTesting(false)
                } else if let record = session.photo?.edits.masks,
                          let mask = hover ?? (session.overlayShown && !session.newBrush ? session.selectedIndex : nil),
                          !session.items[mask].locked {
                    MaskOverlay(request: .init(frame: frame, record: record, mask: mask, colour: session.colour, quick: hover != nil || session.dragging, guided: session.guide != nil), guide: session.guide)
                        .id(session.items[mask].id)
                }
                if let hover {
                    Text(session.items[hover].name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(Color.active).padding(.horizontal, 5).photoPlate(5)
                        .frame(maxWidth: max(0, visible.width - 24))
                        .position(x: visible.midX, y: visible.maxY - 24).allowsHitTesting(false)
                }
                // Keep this one view from the press to the release. The first step of a
                // drag creates the mask, and a replaced view would lose the pointer.
                MaskMarks(session: session, scene: .init(frame: frame, items: session.items, mask: session.selectedIndex,
                                                         part: session.selectedPartIndex, quiet: hover != nil || session.quiet, drawing: session.pending != nil || session.picking,
                                                         sample: session.picking ? session.cursor : nil,
                                                         tip: session.brush.armed ? session.brush.tip : nil, visible: visible))
            }
        } else { Color.clear.allowsHitTesting(false) }
    }
}

private enum MaskPicture {
    case loading, ready(CGImage), needsOriginal, failed

    init(_ image: CGImage?, record: MaskRecord, guide: BrushGuide?) {
        if let image { self = .ready(image) }
        else { self = guide == nil && record.needsGuide ? .needsOriginal : .failed }
    }
}

private struct MaskOverlay: View {
    struct Request: Equatable {
        let frame: MaskFrame
        let record: MaskRecord
        let mask: Int
        let colour: MaskSession.OverlayColour
        /// Fewer pixels keep up with the pointer. The full size follows on release.
        let quick, guided: Bool
    }
    let request: Request
    let guide: BrushGuide?
    @ViewState private var picture = MaskPicture.loading

    var body: some View {
        Color.clear
            .overlay {
                switch picture {
                case .loading: EmptyView()
                case .ready(let image): Image(image, scale: 1, label: Text("Mask overlay")).resizable().interpolation(.medium)
                case .needsOriginal: Text("This mask needs the original.").padding(5).photoPlate(5)
                case .failed: Text("Couldn’t draw this mask.").padding(5).photoPlate(5)
                }
            }
            .allowsHitTesting(false)
            .task(id: request) {
                let next = await MaskPainter.shared.overlay(request, guide)
                if !Task.isCancelled { picture = MaskPicture(next, record: request.record, guide: guide) }
            }
    }

    private actor MaskPainter {
        static let shared = MaskPainter()

        func overlay(_ request: Request, _ guide: BrushGuide?) -> CGImage? {
            guard !Task.isCancelled else { return nil }
            return request.frame.paint(request.record, mask: request.mask, edge: request.quick ? 768 : 2048, colour: request.colour.rgb + [0.5], guide: guide)
        }
    }
}

/// Coverage in black and white, as in Lightroom's list.
struct MaskThumbnail: View {
    let frame: MaskFrame
    let record: MaskRecord
    let mask: Int
    let guide: BrushGuide?
    let shapes: MaskSet
    let digest: String
    @ViewState private var picture = MaskPicture.loading

    private struct Request: Equatable {
        let frame: MaskFrame
        let record: MaskRecord
        let mask: Int
        let guided: Bool
        let shapes: MaskSet
        let digest: String

        static func == (a: Self, b: Self) -> Bool {
            a.frame == b.frame && a.mask == b.mask && a.guided == b.guided && a.digest == b.digest &&
                a.record.samePaintSource(as: b.record) && a.shapes.sameCoverage(as: b.shapes, mask: a.mask)
        }
    }

    var body: some View {
        Color.well
            .overlay {
                switch picture {
                case .loading: EmptyView()
                case .ready(let image): Image(decorative: image, scale: 1).resizable().scaledToFit()
                case .needsOriginal: Image(systemName: "hourglass")
                case .failed: Image(systemName: "exclamationmark.triangle")
                }
            }
            .accessibilityHidden(true)
            .task(id: Request(frame: frame, record: record, mask: mask, guided: guide != nil, shapes: shapes, digest: digest)) {
                let (frame, record, mask, guide) = (frame, record, mask, guide)
                let next = await Task.detached { frame.paint(record, mask: mask, edge: 96, colour: nil, guide: guide) }.value
                if !Task.isCancelled { picture = MaskPicture(next, record: record, guide: guide) }
            }
    }
}

private struct MaskMarks: NSViewRepresentable {
    let session: MaskSession
    let scene: MaskMarksView.Scene
    @Environment(\.focusPhoto) private var focusPhoto

    func makeNSView(context: Context) -> MaskMarksView { MaskMarksView(session: session) }
    func updateNSView(_ view: MaskMarksView, context: Context) { (view.scene, view.focusPhoto) = (scene, focusPhoto) }
}

/// Draws the lines and passes the pointer on. Clicks beside a mark go through to the photo.
final class MaskMarksView: NSView {
    struct Scene: Equatable {
        var frame: MaskFrame?
        var items = [MaskItem]()
        var mask, part: Int?
        var quiet = false
        /// Waiting for the drag that draws a new gradient.
        var drawing = false
        var sample: CGPoint?
        var tip: BrushTip?
        var visible = CGRect.infinite
    }

    private let session: MaskSession
    var focusPhoto: () -> Void = {}
    var scene = Scene() {
        didSet {
            guard scene != oldValue else { return }
            needsDisplay = true
            if scene.drawing != oldValue.drawing || scene.tip != oldValue.tip { window?.invalidateCursorRects(for: self); updateCursor() }
        }
    }
    private var pressed: CGPoint? { didSet { if (pressed == nil) != (oldValue == nil) { listen(pressed != nil) } } }
    private var pointer: CGPoint? { didSet { if scene.tip != nil { needsDisplay = true } } }
    private var painting = false
    private var monitor: Any?
    private var shows: NSCursor?

    init(session: MaskSession) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    // MARK: Pointer

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local), scene.visible.contains(local) else { return nil }
        return pressed != nil || scene.drawing || scene.tip != nil || session.target(at: local, in: bounds.size) != nil ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard WorkspaceKeys.finishEntry() else { return }
        focusPhoto()
        let point = convert(event.locationInWindow, from: nil)
        if session.picking { session.startPick(point, in: bounds.size) }
        else if scene.tip != nil {
            painting = session.brush.begin(point, in: bounds.size, erase: event.modifierFlags.contains(.option), session: session)
            guard painting else { return }
            pointer = point
        } else if !session.press(at: point, in: bounds.size) { return super.mouseDown(with: event) }
        pressed = point
        updateCursor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard pressed != nil else { return super.mouseDragged(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        pressed = point
        if session.picking { session.movePick(point, in: bounds.size) }
        else if painting { paint(point) }
        else { pull(event) }
    }

    private func paint(_ point: CGPoint) {
        let sample = scene.visible.contains(point) ? point : nil
        if sample != nil || pointer != nil { session.brush.move(sample, session: session) }
        pointer = sample
    }

    // Shift can go down or up while the pointer rests. This view never has the keyboard, so ask for it.
    private func listen(_ on: Bool) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = on ? NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.pull(event) }
            return event
        } : nil
    }

    private func pull(_ event: NSEvent) {
        guard let pressed else { return }
        guard !painting, session.dragging else { return }
        session.pull(to: pressed, in: bounds.size, shift: event.modifierFlags.contains(.shift))
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed != nil else { return super.mouseUp(with: event) }
        if session.picking {
            session.movePick(convert(event.locationInWindow, from: nil), in: bounds.size)
            session.finishPick()
        } else if painting {
            let point = convert(event.locationInWindow, from: nil)
            if point != pressed { paint(point) }
            session.brush.finish(in: session)
            painting = false
            pointer = scene.visible.contains(point) ? point : nil
        } else { session.release() }
        pressed = nil
        updateCursor()
    }

    override func mouseEntered(with event: NSEvent) { session.pointerEntered(); mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) { pointer = convert(event.locationInWindow, from: nil); updateCursor() }
    override func cursorUpdate(with event: NSEvent) { updateCursor() }
    override func mouseExited(with event: NSEvent) { if pressed == nil { pointer = nil; show(nil) } }

    private func updateCursor() {
        guard let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let content = window.contentView, hit = content?.hitTest(content?.superview?.convert(window.mouseLocationOutsideOfEventStream, from: nil) ?? .zero)
        guard pressed != nil || hit === self else { return show(nil) }
        if scene.tip != nil {
            if pointer == nil { pointer = point }
            return show(Self.clearPointer)
        }
        if scene.drawing { return show(.crosshair) }
        guard let target = session.target(at: point, in: bounds.size) else { return show(nil) }
        if target.grip == 1 { return show(pressed == nil ? .openHand : .closedHand) }
        if target.grip == 4 { return show(Self.turn) }
        guard let gradient = scene.items[safe: target.mask]?.parts[safe: target.part]?.gradient,
              let marks = scene.frame?.marks(gradient, in: bounds.size) else { return show(.arrow) }
        // The handles on one axis of the shape stretch along that axis.
        let second = gradient.radial && (target.grip == 3 || target.grip == 7)
        let end = marks.ends[second ? 1 : 0]
        show(abs(end.x - marks.move.x) >= abs(end.y - marks.move.y) ? .resizeLeftRight : .resizeUpDown)
    }

    private func show(_ cursor: NSCursor?) {
        if let cursor { cursor.set() } else if shows != nil { NSCursor.arrow.set() }
        shows = cursor
    }

    private static let clearPointer = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    /// macOS has no public pointer for turning.
    private static let turn: NSCursor = {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let symbol = NSImage(systemSymbolName: "arrow.trianglehead.2.clockwise.rotate.90", accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil) else { return false }
            for (colour, weight) in [(NSColor.black, NSFont.Weight.black), (.white, .medium)] {
                let style = NSImage.SymbolConfiguration(pointSize: 13, weight: weight).applying(.init(paletteColors: [colour]))
                guard let drawn = symbol.withSymbolConfiguration(style) else { continue }
                drawn.draw(at: NSPoint(x: rect.midX - drawn.size.width / 2, y: rect.midY - drawn.size.height / 2),
                           from: .zero, operation: .sourceOver, fraction: 1)
            }
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 11, y: 11))
    }()

    override func viewWillMove(toWindow window: NSWindow?) {
        if window == nil {
            if painting, pressed != nil { session.cancelDrag() }
            painting = false
            show(nil)
            pressed = nil
        }
        super.viewWillMove(toWindow: window)
    }

    // MARK: Drawing

    private static let light = NSColor(Color.ink), dark = NSColor(Color.well)

    override func draw(_ dirtyRect: NSRect) {
        guard let frame = scene.frame else { return }
        if let sample = scene.sample {
            let p = CGPoint(x: sample.x * bounds.width, y: sample.y * bounds.height)
            ring(p)
            dot(p, 1, filled: true)
            return
        }
        if let tip = scene.tip {
            guard let point = pointer, frame.size.width > 0 else { return }
            let radius = CGFloat(tip.radius) * CGFloat(max(frame.width, frame.height)) * bounds.width / frame.size.width
            Self.drawBrush(point, radius: radius, feather: CGFloat(tip.feather))
            return
        }
        func marks(_ mask: Int, _ part: Int) -> MaskFrame.Marks? {
            scene.items[safe: mask]?.parts[safe: part]?.gradient.flatMap { frame.marks($0, in: bounds.size) }
        }
        for mask in scene.items.indices where mask != scene.mask && !scene.items[mask].locked {
            if let other = marks(mask, 0) { dot(other.move, 3, filled: false) }
        }
        guard let mask = scene.mask, let selected = scene.part else { return }
        if !scene.quiet {
            for part in scene.items[mask].parts.indices where part != selected {
                guard let other = marks(mask, part) else { continue }
                for line in other.lines { stroke(line, strength: 0.4) }
                dot(other.move, 3, filled: false)
            }
        }
        guard let shape = marks(mask, selected) else { return }
        guard !scene.quiet else { return dot(shape.move, 4.5, filled: true) }
        let radial = scene.items[mask].parts[selected].gradient?.radial == true
        for (index, line) in shape.lines.enumerated() {
            // The middle of a linear gradient and the start of the feather are guides, not edges.
            stroke(line, strength: index == 1 ? 0.6 : 1, dashed: index == 1)
        }
        // A short stem ties the turning handle to its shape.
        if radial { stroke([shape.ends[3], shape.rotate], strength: 0.6) }
        for end in shape.ends { dot(end, 3.5, filled: true) }
        if radial { dot(shape.feather, 3.5, filled: false) }
        ring(shape.rotate)
        dot(shape.move, 5, filled: true)
    }

    private func path(_ points: [CGPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        var drawing = false
        // Far outside the view nothing shows, and huge coordinates slow the drawing down.
        let near = bounds.insetBy(dx: -4 * bounds.width - 100, dy: -4 * bounds.height - 100)
        for point in points {
            guard point.x.isFinite, point.y.isFinite, near.contains(point) else { drawing = false; continue }
            if drawing { path.line(to: point) } else { path.move(to: point) }
            drawing = true
        }
        return path
    }

    private func stroke(_ points: [CGPoint], strength: CGFloat, dashed: Bool = false) {
        let line = path(points)
        line.lineWidth = 3
        Self.dark.withAlphaComponent(0.4 * strength).setStroke()
        line.stroke()
        line.lineWidth = 1
        if dashed { line.setLineDash([5, 4], count: 2, phase: 0) }
        Self.light.withAlphaComponent(strength).setStroke()
        line.stroke()
    }

    static func drawBrush(_ point: CGPoint, radius: CGFloat, feather: CGFloat) {
        let rings = NSBezierPath()
        for r in [max(1, radius), radius * (1 - feather)] where r > 0 {
            rings.appendOval(in: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
        }
        for (ink, width) in [(NSColor.black.withAlphaComponent(0.8), 2.0), (.white, 0.9)] {
            ink.setStroke()
            rings.lineWidth = width
            rings.stroke()
        }
    }

    private func dot(_ point: CGPoint, _ radius: CGFloat, filled: Bool) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let circle = NSBezierPath(ovalIn: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
        (filled ? Self.light : Self.dark.withAlphaComponent(0.75)).setFill()
        circle.lineWidth = 3
        Self.dark.withAlphaComponent(0.6).setStroke()
        circle.stroke()
        circle.fill()
        circle.lineWidth = 1
        (filled ? Self.dark : Self.light).setStroke()
        circle.stroke()
    }

    private func ring(_ point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let disc = NSBezierPath(ovalIn: CGRect(x: point.x - 6.5, y: point.y - 6.5, width: 13, height: 13))
        Self.dark.withAlphaComponent(0.75).setFill()
        disc.fill()
        // An open arc with a head, the usual sign for turning.
        let arc = NSBezierPath()
        arc.appendArc(withCenter: point, radius: 3.6, startAngle: 20, endAngle: 300)
        arc.lineWidth = 1.2
        Self.light.setStroke()
        arc.stroke()
        let end = arc.currentPoint, head = NSBezierPath()
        head.move(to: CGPoint(x: end.x + 2.6, y: end.y + 0.4))
        head.line(to: CGPoint(x: end.x - 0.9, y: end.y - 2.2))
        head.line(to: CGPoint(x: end.x - 0.7, y: end.y + 2.1))
        head.close()
        Self.light.setFill()
        head.fill()
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
