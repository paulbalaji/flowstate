import Grain
import GrainZig
import SwiftUI

extension Library {
    // The picture is already upright. Only the Develop geometry remains.
    func withRepairView<T>(_ photo: Photo, _ body: (inout sg_spot_view, Int, Int) throws -> T) throws -> T {
        let size = repairSize(photo)
        return try photo.edits.withEngineSettings(edge: 2048, geometryOnly: true) { settings in
            var view = sg_spot_view(width: size.width, height: size.height, settings: settings, orientation: 1)
            var w = 0, h = 0
            guard sg_develop_size(size.width, size.height, settings, &w, &h) == 0 else {
                throw Failure("Could not locate the spot in this crop.")
            }
            return try body(&view, w, h)
        }
    }
}

struct HealGuide: Sendable {
    // Picking a repair source uses the plain photo at a different size.
    struct Source: Sendable {
        let width, height: Int
        let rgb: [Float]

        // Core Graphics supplies upright linear pixels in top-to-bottom row order.
        init(_ image: CGImage, width: Int, height: Int) throws {
            self.width = width
            self.height = height
            let format = CGBitmapInfo.byteOrder32Little.rawValue | CGBitmapInfo.floatComponents.rawValue |
                CGImageAlphaInfo.premultipliedLast.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.linearSRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 32,
                                          bytesPerRow: width * 16, space: space, bitmapInfo: format),
                  let data = context.data else { throw Failure("Could not read this photo for Heal.") }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = data.assumingMemoryBound(to: Float.self)
            rgb = withExtendedLifetime(context) {
                [Float](unsafeUninitializedCapacity: width * height * 3) { buffer, count in
                    for i in 0..<width * height {
                        for channel in 0..<3 { buffer[i * 3 + channel] = pixels[i * 4 + channel] }
                    }
                    count = buffer.count
                }
            }
        }
    }

    let width, height: Int
    private let contrast: [Float]

    init(_ image: CGImage, width: Int, height: Int) throws {
        let source = try Source(image, width: width, height: height)
        var values = [Float](repeating: 0, count: width * height)
        try RepairRecord.check(sg_spot_contrast(source.rgb, source.rgb.count, width, height, &values))
        self.width = width
        self.height = height
        contrast = values
    }

    func spots(threshold: Double) throws -> CGImage {
        var data = Data(count: contrast.count)
        try data.withUnsafeMutableBytes { bytes in
            try RepairRecord.check(sg_visualise_spots(contrast, contrast.count, Float(threshold / 100),
                                                      bytes.bindMemory(to: UInt8.self).baseAddress))
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { throw Failure("Could not show spots.") }
        return image
    }
}

struct HealCanvas: View {
    let lib: Library
    let photo: Photo
    /// The part of the picture on screen, from 0 to 1.
    let region: CGRect
    let pan: (CGPoint) -> Void
    @ViewState private var guide: HealGuide.Source?
    @ViewState private var overlay: (picture: Picture, image: CGImage)?
    @ViewState private var detection: (picture: Picture, guide: HealGuide)?

    private struct Picture: Equatable {
        let source: Photo.RenderID
        let edits: Edits
        let revision: Int
    }

    private struct Display: Equatable {
        let picture: Picture
        let threshold: Double
    }

    private var guideStart: Edits {
        var start = photo.edits.withoutAdjustments
        start.profile = photo.edits.profile
        return start
    }

    var body: some View {
        let tool = lib.heal
        let picture = tool.showSpots ? Picture(source: photo.renderID, edits: photo.edits, revision: lib.revision(for: photo)) : nil
        let display = picture.map { Display(picture: $0, threshold: tool.threshold) }
        ZStack {
            if let overlay, overlay.picture == picture {
                GeometryReader { area in
                    let whole = CGSize(width: area.size.width / region.width, height: area.size.height / region.height)
                    Image(decorative: overlay.image, scale: 1).resizable()
                        .frame(width: whole.width, height: whole.height)
                        .offset(x: -region.minX * whole.width, y: -region.minY * whole.height)
                }.clipped()
            }
            if let guide {
                HealInput(lib: lib, photo: photo, region: region, pan: pan, guide: guide, selected: tool.selected, hidden: tool.hidden,
                          diameter: tool.item(photo).pin.size)
                    .pointer(.crosshair)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: guideStart) {
            guide = nil
            var plain = photo
            plain.edits = guideStart
            // With the same noise reduction Heal can use the original that Develop has open.
            plain.edits.apply(photo.edits, groups: [.colorNoise])
            do {
                let image = try await lib.viewer.preview(plain, edge: 2048)
                let size = lib.repairSize(plain)
                let scale = min(1, 1024 / Double(max(size.width, size.height)))
                let w = Int((Double(size.width) * scale).rounded()), h = Int((Double(size.height) * scale).rounded())
                let next = try await Task.detached { try HealGuide.Source(image, width: w, height: h) }.value
                try Task.checkCancellation()
                guide = next
            } catch { if !Task.isCancelled { lib.status = error.localizedDescription } }
        }
        // Threshold can retry a failed preview. Successful changes reuse
        // the contrast map until the picture itself changes.
        .task(id: display) {
            guard !Task.isCancelled else { return }
            guard let display else { detection = nil; overlay = nil; return }
            do {
                try await lib.viewer.withCanvas(photo) {
                    try Task.checkCancellation()
                    if detection?.picture != display.picture {
                        detection = nil
                        overlay = nil
                        let image = try await lib.viewer.preview(photo, edge: 2048)
                        try Task.checkCancellation()
                        let guide = try await Task.detached {
                            try HealGuide(image, width: image.width, height: image.height)
                        }.value
                        try Task.checkCancellation()
                        detection = (display.picture, guide)
                    }
                    guard let detection else { return }
                    let next = try await Task.detached { try detection.guide.spots(threshold: display.threshold) }.value
                    try Task.checkCancellation()
                    overlay = (display.picture, next)
                }
            } catch {
                if !Task.isCancelled { overlay = nil; lib.status = error.localizedDescription }
            }
        }
    }
}

struct HealInput: NSViewRepresentable {
    let lib: Library
    let photo: Photo
    let region: CGRect
    let pan: (CGPoint) -> Void
    let guide: HealGuide.Source
    let selected: Int?
    let hidden: Bool
    let diameter: Double
    @Environment(\.focusPhoto) private var focusPhoto

    static func dismantleNSView(_ view: SpotView, coordinator: ()) {
        if let tool = view.input?.lib.heal, tool.drag === view { tool.cancelDrag() }
    }

    func makeNSView(context: Context) -> SpotView { SpotView() }
    func updateNSView(_ view: SpotView, context: Context) {
        view.input = self
        view.needsDisplay = true
    }

    final class SpotView: NSView {
        override var isFlipped: Bool { true }
        var input: HealInput?
        private var path = [sg_spot_point]()
        private var action = Int32(-1)
        private var item = sg_repair()
        private var index = 0
        private var cursor: CGPoint?

        func clearPath() {
            path.removeAll(keepingCapacity: true)
            needsDisplay = true
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        /// At 100% the photo still scrolls under the brush.
        override func scrollWheel(with event: NSEvent) {
            guard let input, input.region.width < 1 || input.region.height < 1 else { return super.scrollWheel(with: event) }
            let step = event.hasPreciseScrollingDeltas ? 1.0 : 10
            func moved(_ middle: CGFloat, _ part: CGFloat, _ delta: CGFloat, _ length: CGFloat) -> CGFloat {
                min(1 - part / 2, max(part / 2, middle - delta * step * part / length))
            }
            input.pan(CGPoint(x: moved(input.region.midX, input.region.width, event.scrollingDeltaX, bounds.width),
                              y: moved(input.region.midY, input.region.height, event.scrollingDeltaY, bounds.height)))
        }

        override func mouseMoved(with event: NSEvent) {
            cursor = convert(event.locationInWindow, from: nil)
            needsDisplay = true
            updateCursor()
        }
        override func mouseExited(with event: NSEvent) {
            cursor = nil
            needsDisplay = true
            if input?.lib.heal.drag !== self { NSCursor.arrow.set() }
        }
        override func cursorUpdate(with event: NSEvent) { updateCursor() }

        override func viewWillMove(toWindow next: NSWindow?) {
            if next == nil, window?.isKeyWindow == true { NSCursor.arrow.set() }
            super.viewWillMove(toWindow: next)
        }

        /// The same hands as in Crop. A crosshair paints.
        private func updateCursor() {
            guard let window, window.isKeyWindow, let input, let photo = input.lib.active, photo.id == input.photo.id else { return }
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let held = input.lib.heal.drag === self
            guard held || visibleRect.contains(point) else { return }
            var over = held ? action : -1, hit = 0
            if !held, !input.hidden, let record = photo.edits.repairs {
                try? input.lib.withRepairView(photo) { view, w, h in
                    try record.withSpots { over = sg_spots_pick($0, &view, pixel(point, w, h), 6 * CGFloat(w) * input.region.width / bounds.width, input.selected ?? -1, &hit) }
                }
            }
            let cursor: NSCursor = over < 0 ? .crosshair : over == Int32(SG_SPOT_RESIZE) ? .resizeLeftRight : held ? .closedHand : .openHand
            cursor.set()
        }

        override func mouseDown(with event: NSEvent) {
            guard let input, input.lib.healing, WorkspaceKeys.finishEntry(), input.lib.draft == nil,
                  let photo = input.lib.active, photo.id == input.photo.id else { return }
            let lib = input.lib
            input.focusPhoto()
            let point = convert(event.locationInWindow, from: nil)
            do {
                try lib.withRepairView(photo) { view, w, h in
                    let at = pixel(point, w, h)
                    try (photo.edits.repairs ?? .empty).withSpots { set in
                        action = input.hidden ? -1 : sg_spots_pick(set, &view, at, 6 * CGFloat(w) * input.region.width / bounds.width, input.selected ?? -1, &index)
                        if action < 0 {
                            index = sg_spots_count(set)
                            item = lib.heal.brush
                            lib.heal.selected = nil
                        } else {
                            guard sg_spots_item(set, index, &item) else { throw Failure("Could not select the repair.") }
                            lib.heal.selected = index
                            lib.heal.brush = item
                        }
                    }
                    path = [at]
                    lib.heal.drag = self
                }
                updateCursor()
                cursor = nil
                needsDisplay = true
            } catch { lib.status = error.localizedDescription }
        }

        private func pixel(_ point: CGPoint, _ w: Int, _ h: Int) -> sg_spot_point {
            let region = input?.region ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            return sg_spot_point(x: (region.minX + point.x * region.width / bounds.width) * CGFloat(w),
                                 y: (region.minY + point.y * region.height / bounds.height) * CGFloat(h))
        }

        override func mouseDragged(with event: NSEvent) {
            guard let input, input.lib.heal.drag === self, let first = path.first,
                  let photo = input.lib.active, photo.id == input.photo.id else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            do {
                try input.lib.withRepairView(photo) { view, w, h in
                    let to = pixel(point, w, h)
                    if action < 0 {
                        path.append(to)
                        needsDisplay = true
                    } else {
                        var moved = item
                        try RepairRecord.check(sg_spot_drag(&view, &moved.pin, UInt32(action), first, to))
                        try input.lib.heal.stage(input.lib, photo, command: SG_REPAIR_UPDATE, index: index, item: moved)
                    }
                }
            } catch { input.lib.status = error.localizedDescription }
        }

        override func mouseUp(with event: NSEvent) { release() }

        /// The stroke or pin as it is on screen becomes the repair.
        func release() {
            guard let input, input.lib.heal.drag === self else { return }
            let lib = input.lib
            defer { lib.heal.cancelDrag(); updateCursor() }
            guard lib.healing, let photo = lib.active, photo.id == input.photo.id else { return }
            if action < 0 {
                do {
                    try lib.heal.stage(lib, photo, command: SG_REPAIR_ADD, index: index,
                                       item: item, path: path, guide: input.guide)
                    lib.heal.selected = index
                } catch { lib.status = error.localizedDescription; return }
            }
            // Saving can filter this photo out. The stroke is over by then.
            lib.heal.drag = nil
            lib.heal.finish(lib)
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let input else { return }
            let photo = input.photo
            try? input.lib.withRepairView(photo) { view, w, h in
                let region = input.region
                func screen(_ p: sg_spot_point) -> CGPoint {
                    CGPoint(x: (p.x / CGFloat(w) - region.minX) * bounds.width / region.width,
                            y: (p.y / CGFloat(h) - region.minY) * bounds.height / region.height)
                }
                func ring(_ p: CGPoint, _ radius: CGFloat) -> NSBezierPath {
                    NSBezierPath(ovalIn: CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius))
                }
                func stroke(_ shape: NSBezierPath) {
                    NSColor.black.withAlphaComponent(0.65).setStroke()
                    shape.lineWidth = 2.5
                    shape.stroke()
                    NSColor.white.withAlphaComponent(0.9).setStroke()
                    shape.lineWidth = 1
                    shape.stroke()
                }
                var edge = [sg_spot_point](repeating: .init(), count: 34)
                func outline(_ from: sg_spot_point, _ to: sg_spot_point, _ diameter: Double, into shape: NSBezierPath) {
                    guard sg_spot_outline(&view, from, to, diameter, &edge, edge.count) else { return }
                    shape.move(to: screen(edge[0]))
                    for p in edge.dropFirst() { shape.line(to: screen(p)) }
                    shape.close()
                }
                func dab(_ at: sg_spot_point, _ diameter: Double) {
                    let shape = NSBezierPath()
                    outline(at, at, diameter, into: shape)
                    stroke(shape)
                }
                if action < 0, var previous = path.first {
                    let paint = NSBezierPath()
                    for point in path {
                        outline(previous, point, item.pin.size, into: paint)
                        previous = point
                    }
                    NSColor.white.withAlphaComponent(0.38).setFill()
                    paint.fill()
                } else if let cursor { dab(pixel(cursor, w, h), input.diameter) }
                guard !input.hidden, let record = photo.edits.repairs else { return }
                try record.withSpots { set in
                    for i in 0..<sg_spots_count(set) {
                        var repair = sg_repair(), points = sg_spot_points()
                        guard sg_spots_item(set, i, &repair), sg_spot_handles(&view, &repair.pin, &points) == 0 else { continue }
                        let target = screen(points.target)
                        stroke(ring(target, 3))
                        if input.selected == i {
                            let source = screen(points.source), resize = screen(points.resize)
                            let line = NSBezierPath()
                            line.move(to: target)
                            line.line(to: source)
                            stroke(line)
                            dab(points.target, repair.pin.size)
                            dab(points.source, repair.pin.size)
                            stroke(ring(resize, 2))
                        }
                    }
                }
            }
        }
    }
}
