import CoreImage
import Foundation
import GrainZig

// The book is immutable. Copies, snapshots and the render queue can share
// its nodes. The mask JSON contains only the heads and decides equality.
final class BrushBook: @unchecked Sendable {
    let handle: OpaquePointer
    init(_ handle: OpaquePointer) { self.handle = handle }
    deinit { sg_brush_release(handle) }
    func packed() throws -> Data {
        var length = 0
        guard let bytes = sg_brush_pack(handle, &length) else { throw Failure("Could not save the masks.") }
        defer { sg_bytes_free(bytes, length) }
        return Data(bytes: bytes, count: length)
    }
    var guided: Bool { sg_brush_guided(handle) }
}

extension MaskRecord {
    package var needsGuide: Bool { limited || book?.guided == true }

    package mutating func readEditBrushes(_ data: Data?) throws {
        guard try !MaskSet(self).newer else { throw Failure("This mask needs a newer version of flowstate.") }
        try readBrushes(from: data ?? Data())
        if incomplete { throw Failure("Part of a mask is missing.") }
    }

    mutating func readBrushes(from data: Data) throws {
        let set = try MaskSet(self)
        guard !set.newer else { return }
        var restored: OpaquePointer?
        defer { withExtendedLifetime(set) {} }
        let status = data.withUnsafeBytes { bytes in
            sg_brush_unpack(set.handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &restored)
        }
        guard status == 0 else { throw Failure("Could not read the saved masks.") }
        book = restored.map(BrushBook.init)
    }

    mutating func readBrushes(_ db: OpaquePointer) {
        guard let set = try? MaskSet(self), !set.newer else { return }
        var restored: OpaquePointer?
        defer { withExtendedLifetime(set) {} }
        guard sg_project_brushes(db, set.handle, &restored) == 0 else {
            brushFailure = String(cString: sg_project_error(db))
            return
        }
        book = restored.map(BrushBook.init)
    }
}

extension MaskSet {
    func saved(_ first: MaskRecord?, _ other: MaskRecord? = nil, lift: OpaquePointer? = nil) throws -> MaskRecord? {
        guard var result = record else {
            if sg_masks_count(handle) > 0 { throw Failure("Could not save the masks.") }
            return nil
        }
        defer { withExtendedLifetime((first, other)) {} }
        var book: OpaquePointer?
        let status = sg_brush_select(handle, first?.book?.handle, other?.book?.handle, lift, &book)
        if status == 5 { throw Failure("This photo’s saved masks exceed 64 MiB.") }
        guard status == 0 else { throw Failure("Part of a mask is missing.") }
        result.book = book.map(BrushBook.init)
        return result
    }
}

// Top-left, upright sRGB from the unedited original. Use the same guide
// to paint and to replay, independently of the crop or display scale.
package final class BrushGuide: @unchecked Sendable {
    package let width, height: Int
    package let rgba: Data?
    let digest: String?
    private let lock = NSLock()
    private var limits: OpaquePointer?
    private var dragging = false

    func trackLimits(_ active: Bool) {
        lock.withLock {
            dragging = active
            if !active, let limits {
                let before = UInt64(sg_limits_bytes(limits))
                sg_limits_end_drag(limits)
                PhotoBudget.detail(from: before, to: UInt64(sg_limits_bytes(limits)))
            }
        }
    }

    init(width: Int, height: Int, rgba: Data?, photo: Photo? = nil) {
        (self.width, self.height, self.rgba) = (width, height, rgba)
        digest = photo?.digest
    }

    deinit {
        if let limits {
            let bytes = UInt64(sg_limits_bytes(limits))
            sg_limits_release(limits)
            PhotoBudget.detail(from: bytes, to: 0)
        }
    }

    package func matches(_ photo: Photo) -> Bool {
        digest == photo.digest
    }

    func withPixels<T>(_ body: (UnsafePointer<UInt8>?) -> T) -> T {
        guard let rgba else { return body(nil) }
        return rgba.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress) }
    }

    func prepared(_ record: MaskRecord) throws -> MaskSet {
        let set = try MaskSet(record)
        try bind(set.handle, book: record.book)
        return set
    }

    func bind(_ set: OpaquePointer, book: BrushBook?, live: OpaquePointer? = nil, layer: Int? = nil) throws {
        defer { withExtendedLifetime(book) {} }
        // A single overlay only reads its own limit. While the original
        // loads, another mask's limit must not hide this one's strokes.
        if sg_masks_limited(set), layer == nil || rgba != nil {
            let bound = lock.withLock {
                let before = UInt64(sg_limits_bytes(limits))
                let ok = withPixels { pixels in
                    guard let pixels else { return false }
                    return sg_limits_bind(set, &limits, UInt32(width), UInt32(height), pixels, dragging)
                }
                PhotoBudget.detail(from: before, to: UInt64(sg_limits_bytes(limits)))
                return ok
            }
            guard bound else { throw Failure("Could not match the mask to the original photo.") }
        }
        let ok = withPixels { pixels in
            if let layer, let book {
                return sg_brush_bind_layer(set, book.handle, UInt32(width), UInt32(height), pixels, layer)
            }
            return sg_brush_bind(set, book?.handle, UInt32(width), UInt32(height), pixels, live)
        }
        guard ok else {
            throw Failure("Could not draw the saved masks.")
        }
    }
}

package struct BrushTip: Equatable, Sendable {
    package var radius, feather, flow: Float
    package var followEdges: Bool
    package init(radius: Float, feather: Float, flow: Float, followEdges: Bool = false) {
        (self.radius, self.feather, self.flow, self.followEdges) = (radius, feather, flow, followEdges)
    }
}

package enum BrushTarget: Sendable {
    case new
    case append(Int, MaskCombine)
    case paint(Int, Int)
}

// One serial owner, one selected brush. Discard on Escape, Undo, failed
// save or a change of photo. A successful lift keeps the warm tile pool.
package final class BrushSession {
    private let drag: OpaquePointer
    private let guide: BrushGuide
    package var edgeGuide: BrushGuide? { guide.rgba == nil ? nil : guide }
    private var target: BrushTarget
    private var parent: OpaquePointer?
    private var prepared: MaskSet?
    private var active: MaskSet?
    private let frame: MaskFrame
    package private(set) var photo: Photo
    package private(set) var mask = 0
    package private(set) var part = 0

    private let recording: Bool

    package convenience init(recording photo: Photo, width: Int, height: Int, target: BrushTarget) throws {
        try self.init(photo, guide: BrushGuide(width: width, height: height, rgba: nil), target: target, recording: true)
    }

    fileprivate init(_ photo: Photo, guide: BrushGuide, target: BrushTarget, recording: Bool = false) throws {
        self.recording = recording
        self.photo = photo
        self.guide = guide
        self.target = target
        frame = MaskFrame(photo, width: guide.width, height: guide.height)
        if case let .paint(mask, part) = target {
            guard let record = photo.edits.masks, let book = record.book else { throw Failure("Select a brush to paint with.") }
            let set = try MaskSet(record)
            defer { withExtendedLifetime(set) {} }
            guard let head = sg_brush_parent(set.handle, book.handle, mask, part) else {
                throw Failure("Select a brush to paint with.")
            }
            parent = head
        }
        let opened = recording ? sg_brush_recorder() : guide.withPixels { [parent] pixels in
            sg_brush_open(UInt32(guide.width), UInt32(guide.height), pixels, parent)
        }
        guard let opened else {
            throw Failure("Could not prepare this brush.")
        }
        drag = opened
    }

    deinit { sg_brush_close(drag) }

    private func changed(_ node: OpaquePointer?) throws -> MaskSet {
        let action: sg_mask_action
        var combine: UInt32 = 0
        switch target {
        case .new: action = SG_MASK_NEW
        case let .append(index, operation):
            (action, mask, combine) = (SG_MASK_APPEND, index, operation.rawValue)
        case let .paint(index, position):
            (action, mask, part) = (SG_MASK_RESHAPE, index, position)
        }
        let set = try photo.edits.masks.map(MaskSet.init)
        defer { withExtendedLifetime(set) {} }
        var next: OpaquePointer?, selected = 0, index = 0
        guard sg_masks_node(set?.handle, action, mask, part, combine, node, &next, &selected, &index) == 0, let next else {
            throw Failure("This brush cannot change that mask.")
        }
        (mask, part) = (selected, index)
        return MaskSet(next, newer: false)
    }

    package func down(_ tip: BrushTip, erase: Bool = false, previewEdge: Int? = nil) throws {
        guard active == nil, tip.flow > 0, !erase || parent != nil,
              sg_brush_down(drag, sg_brush_settings(radius: tip.radius, feather: tip.feather,
                            flow: erase ? -tip.flow : tip.flow, follow: tip.followEdges ? 1 : 0)) else {
            throw Failure("Could not start this stroke.")
        }
        // The live component keeps the same plane across lifts. Bind
        // the other brushes just once for this selection.
        if prepared == nil {
            let set = try changed(nil)
            if !recording { try guide.bind(set.handle, book: photo.edits.masks?.book, live: drag) }
            prepared = set
        }
        active = prepared
        // Prime the patch and its sharpening threshold before the first dab.
        // A second stroke can start before the canvas has settled.
        if let previewEdge, let active, !photo.isRaw, photo.edits.sharpens,
           (photo.edits.finishing?.luminance ?? 0) == 0, (photo.edits.finishing?.chroma ?? 0) == 0 {
            sg_brush_changed(active.handle)
            _ = try preview(edge: previewEdge)
        }
    }

    package func input(_ point: CGPoint?, in size: CGSize, pressure: Float = 1) throws {
        guard let active else { throw Failure("Start a stroke first.") }
        guard let point else { sg_brush_break(drag); return }
        let status = frame.withPoints(size) { view, x, y in
            sg_brush_input(drag, view, sg_mask_point(x: point.x * x, y: point.y * y), pressure)
        }
        if status == 5 { throw Failure("This stroke exceeds 1 MiB.") }
        guard status == 0 else { throw Failure("Could not paint this stroke.") }
        sg_brush_changed(active.handle)
    }

    fileprivate var draw: ((Edits, MaskSet, Int) throws -> CanvasFrame)?

    package func overlay(edge: Int, colour: [Float]?) -> CGImage? {
        guard let active else { return nil }
        return frame.paint(active, mask: mask, edge: edge, colour: colour, native: true)
    }

    package func preview(edge: Int) throws -> CanvasFrame {
        guard let active, let draw else { throw Failure("Start a stroke first.") }
        return try draw(photo.edits, active, edge)
    }

    // The host saves this record and its nodes together, including Auto Sync.
    package func lift() throws -> Photo {
        guard active != nil else { throw Failure("Start a stroke first.") }
        active = nil
        var node: OpaquePointer?
        let status = sg_brush_lift(drag, parent, &node)
        if status == 5 { throw Failure("This photo’s saved masks exceed 64 MiB.") }
        guard status == 0 else { throw Failure("Could not finish this stroke.") }
        guard let node else { return photo }
        defer { sg_brush_node_release(node) }
        let set = try changed(node)
        var next = photo
        next.edits.masks = try set.saved(photo.edits.masks, lift: node)
        target = .paint(mask, part)
        photo = next
        parent = node
        return next
    }
}

extension EngineFrame {
    // Live strokes and saved masks both follow the original before noise reduction and Heal.
    func brushImage() throws -> CIImage {
        let start = Edits()
        return CIImage(cgImage: try applying(start).image(start, edge: 0, geometryOnly: false))
    }
}

extension Imaging {
    nonisolated func brushGuide(_ width: Int, _ height: Int, guided: Bool, photo: Photo? = nil, source: () throws -> CIImage) throws -> BrushGuide {
        var bytes: Data?
        if guided {
            let image = try source()
            // Lend the complete pages to Metal during the first limit pass.
            let count = width * height * 4, pixels = try Self.allocatePages(count)
            context.render(image, toBitmap: pixels, rowBytes: width * 4, bounds: image.extent, format: .RGBA8, colorSpace: Self.rgb)
            bytes = Data(bytesNoCopy: pixels, count: count, deallocator: .unmap)
        }
        return BrushGuide(width: width, height: height, rgba: bytes, photo: photo)
    }

    nonisolated func brushMasks(_ edits: Edits, _ width: Int, _ height: Int, source: () throws -> CIImage) throws -> MaskSet? {
        guard let record = edits.masks, record.needsPlane else { return nil }
        let set = try MaskSet(record)
        // Develop omits inactive masks. Still bind incomplete books so
        // missing layers are identified before inversion or subtraction.
        if !record.incomplete, !sg_masks_active(set.handle) { return set }
        try brushGuide(width, height, guided: record.needsGuide, source: source).bind(set.handle, book: record.book)
        return set
    }

    nonisolated func brushMasks(_ edits: Edits, on camera: EngineFrame) throws -> MaskSet? {
        try brushMasks(edits, camera.width, camera.height) { try camera.brushImage() }
    }

    private func rawGuide(_ camera: EngineFrame, for photo: Photo, reusing guide: BrushGuide? = nil) throws -> BrushGuide {
        if let guide, guide.matches(photo) { return guide }
        try checkMemory(camera.width, camera.height)
        return try brushGuide(camera.width, camera.height, guided: true, photo: photo) { try camera.brushImage() }
    }

    package func savedGuide(_ photo: Photo, picking: Bool = false) async throws -> BrushGuide? {
        guard picking || photo.edits.masks?.needsGuide == true else { return nil }
        if let guide = activeGuide, guide.matches(photo) { return guide }
        let guide = try await originalGuide(photo)
        activeGuide = guide
        await engine.share(guide)
        return guide
    }

    private func originalGuide(_ photo: Photo) async throws -> BrushGuide {
        if photo.isRaw { return try await rawGuide(engine.brushSource(photo).frame, for: photo) }
        let source = try await decodePicture(photo)
        let w = Int(source.extent.width), h = Int(source.extent.height)
        try checkMemory(w, h)
        return try brushGuide(w, h, guided: true, photo: photo) { source }
    }

    package func brush(_ photo: Photo, target: BrushTarget, guide: BrushGuide? = nil, followEdges: Bool = true) async throws -> sending BrushSession {
        if let reason = photo.edits.masks?.brushFailure { throw Failure(reason) }
        let guided = followEdges || photo.edits.masks?.needsGuide == true
        let raw = photo.isRaw ? try await engine.brushSource(photo) : nil
        let renderer = try CanvasFrame.Renderer()
        let session: BrushSession
        let display = CIContext(mtlDevice: renderer.queue.device, options: [.cacheIntermediates: false])
        if let (camera, data) = raw {
            try checkMemory(camera.width, camera.height)
            let source = guided ? try rawGuide(camera, for: photo, reusing: guide)
                : BrushGuide(width: camera.width, height: camera.height, rgba: nil)
            session = try BrushSession(photo, guide: source, target: target)
            // Paint with Noise changes the camera frame with every dab. Nothing
            // but the paint itself says so, and each dab starts from the original.
            let local = photo.edits.masksNoise != 0
            if local { try camera.untouched().clean(for: photo.edits, data: data) }
            let repaired = try local ? nil : camera.applying(photo.edits, .init(data: data))
            session.draw = { edits, set, edge in
                let frame = try repaired ?? camera.untouched().frame.applying(edits, .init(masks: set))
                let image = try frame.image(edits, edge: edge, geometryOnly: false, prepared: set)
                return try CanvasFrame(renderer: renderer, context: display, image: CIImage(cgImage: image))
            }
        } else {
            let stamp = try await FileStamp.requireOriginal(photo.url)
            let source = try await decodePicture(photo)
            let w = Int(source.extent.width), h = Int(source.extent.height)
            try checkMemory(w, h)
            let guide = try (guided && guide?.matches(photo) == true ? guide : nil) ?? brushGuide(w, h, guided: guided, photo: photo) { source }
            var samples = try proPhoto(source, w, h)
            try photo.edits.repairs?.apply(to: &samples, width: w, height: h, nativeEdge: max(w, h))
            let pixels = samples
            guard try await FileStamp.requireOriginal(photo.url) == stamp else { throw Failure.changedOriginal }
            session = try BrushSession(photo, guide: guide, target: target)
            let picture = try PicturePreview(source, samples: pixels, nativeEdge: max(w, h), repairs: photo.edits.repairs)
            if picture.opaque {
                var last: (edge: Int, frame: CanvasFrame, book: BrushBook?)?
                session.draw = { edits, set, edge in
                    let previous = last?.edge == edge && last?.book === edits.masks?.book ? last?.frame : nil
                    last = nil
                    var region = sg_brush_region()
                    let image = try withUnsafeMutablePointer(to: &region) { bounds in
                        try picture.render(edits, edge: edge, device: renderer.queue.device, prepared: set,
                                           keepBrushTarget: true, reuse: previous == nil ? nil : bounds)
                    }
                    let frame = try CanvasFrame(renderer: renderer, context: display, image: image,
                                                previous: previous, region: region)
                    last = (edge, frame, edits.masks?.book)
                    return frame
                }
            } else {
                session.draw = { edits, set, edge in
                    let image = try edits.withEngineSettings(edge: edge, prepared: set) { develop in
                        try edits.withPictureSettings(develop) { settings in
                            try Self.engineImage(w, h, develop, alpha: true) { output, cols, rows in
                                sg_rgb_look(pixels, w, h, max(w, h), &settings, output.baseAddress, cols, rows)
                            }
                        }
                    }
                    return try CanvasFrame(renderer: renderer, context: display, image: CIImage(cgImage: image))
                }
            }
        }
        return session
    }
}
