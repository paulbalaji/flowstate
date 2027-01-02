import CoreGraphics
import Foundation
import GrainZig

/// A photo's masks exactly as the engine reads and writes them. It is saved as
/// text, so a record from a newer version of flowstate keeps every byte.
package struct MaskRecord: Codable, Hashable, Sendable {
    package let json: String
    var book: BrushBook?
    var brushFailure: String?
    var incomplete: Bool { brushFailure != nil || book.map { sg_brush_incomplete($0.handle) } == true }
    package var hasSubject: Bool { book.map { sg_has_subject($0.handle) } ?? false }
    var active: Bool {
        guard brushFailure == nil, let set = try? MaskSet(self), !set.newer else { return true }
        return withExtendedLifetime(set) { sg_masks_active(set.handle) }
    }

    var changesSaturation: Bool {
        guard let set = try? MaskSet(self) else { return false }
        return withExtendedLifetime(set) { sg_masks_change_saturation(set.handle) }
    }

    /// Zero if the masks leave the photo's own Noise as it is. Two records with the same value need the same camera frame.
    func noise(over amount: Double) -> UInt64 {
        guard brushFailure == nil, let set = try? MaskSet(self), !set.newer else { return 0 }
        let key = withExtendedLifetime(set) { sg_masks_noise(set.handle, Float(amount)) }
        // Paint that is found again changes no word of the record.
        return key != 0 && incomplete ? ~key : key
    }

    func changesExposure(lowerOnly: Bool = false) -> Bool {
        guard let set = try? MaskSet(self) else { return false }
        return withExtendedLifetime(set) { sg_masks_change_exposure(set.handle, lowerOnly) }
    }
    package var maskWarning: String? {
        guard let book, sg_brush_incomplete(book.handle), let set = try? MaskSet(self) else { return nil }
        defer { withExtendedLifetime((set, book)) {} }
        let names = set.items(width: 1, height: 1).enumerated().compactMap { index, item in
            sg_mask_missing(book.handle, set.handle, index) ? item.name : nil
        }
        return "Missing mask data for " + names.joined(separator: ", ") + ". Other adjustments still apply."
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.json == rhs.json && lhs.brushFailure == rhs.brushFailure && lhs.maskWarning == rhs.maskWarning }
    package func hash(into hasher: inout Hasher) { hasher.combine(json) }

    let limited: Bool
    var needsPlane: Bool { limited || book != nil }

    package init(json: String) {
        self.json = json
        struct Header: Decodable { let version: UInt32 }
        limited = (try? JSONDecoder().decode(Header.self, from: Data(json.utf8)))?.version == 2
    }

    // A book changes the resolution used for painting. Missing brush
    // data can change the picture without changing a component.
    package func samePaintSource(as other: Self) -> Bool {
        if incomplete || other.incomplete { return book === other.book && self == other }
        return needsPlane == other.needsPlane
    }

    package init(from decoder: any Decoder) throws {
        self.init(json: try decoder.singleValueContainer().decode(String.self))
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(json)
    }
}

package enum MaskCombine: UInt32, CaseIterable, Sendable {
    case add, subtract, intersect
}

package struct MaskGradient: Equatable, Sendable {
    var raw: sg_gradient

    package init(radial: Bool) {
        raw = sg_gradient()
        raw.kind = UInt32(radial ? SG_MASK_RADIAL : SG_MASK_LINEAR)
    }

    init(_ raw: sg_gradient) { self.raw = raw }

    package var radial: Bool { raw.kind == UInt32(SG_MASK_RADIAL) }
    /// How soft the edge of a radial gradient is, from 0 to 100.
    package var feather: Double {
        get { raw.feather * 100 }
        set { raw.feather = max(0, min(newValue / 100, 1)) }
    }

    package static func == (a: Self, b: Self) -> Bool {
        a.raw.kind == b.raw.kind && a.raw.a.x == b.raw.a.x && a.raw.a.y == b.raw.a.y && a.raw.b.x == b.raw.b.x &&
            a.raw.b.y == b.raw.b.y && a.raw.angle == b.raw.angle && a.raw.feather == b.raw.feather
    }
}

package struct MaskPart: Identifiable, Equatable, Sendable {
    package let id, name: String
    package let combine: MaskCombine
    package let invert: Bool
    package let brush, subject: Bool
    /// Nil for a group, brush or Subject.
    package let gradient: MaskGradient?
}

package struct MaskLimit: Equatable, Sendable {
    package var low = 0.0, high = 100.0, width = 50.0
    package var picks: [[Float]] = []
    package init() {}

    fileprivate init(_ raw: sg_mask_limit) {
        (low, high, width) = (Double(raw.low), Double(raw.high), Double(raw.width))
        picks = withUnsafeBytes(of: raw.picks) { bytes in
            let rgb = bytes.bindMemory(to: Float.self)
            return (0..<Int(raw.count)).map { Array(rgb[3 * $0 ..< 3 * $0 + 3]) }
        }
    }

    fileprivate var raw: sg_mask_limit {
        var value = sg_mask_limit()
        (value.low, value.high, value.width, value.count) = (Float(low), Float(high), Float(width), UInt32(picks.count))
        withUnsafeMutableBytes(of: &value.picks) { bytes in
            let rgb = bytes.bindMemory(to: Float.self)
            for (i, channel) in picks.joined().enumerated() { rgb[i] = channel }
        }
        return value
    }
}

package struct MaskItem: Identifiable, Equatable, Sendable {
    package let id, name: String
    /// What a mask was made with when this version cannot read it.
    package let lockedKind: String?
    package let enabled, invert: Bool
    package let amount: Double
    package let limit: MaskLimit?
    package let parts: [MaskPart]
    /// In the order of `MaskSlider.all`.
    package let values: [Double]
    /// Lightroom's word for a kind of mask that this version cannot read.
    package var lockedTitle: String {
        let known = [("brush", "Brush"), ("paint", "Brush"), ("subject", "Subject"), ("sky", "Sky"), ("background", "Background"),
                     ("people", "People"), ("person", "People"), ("object", "Object"), ("landscape", "Landscape"),
                     ("rangemask", "Range"), ("image", "Subject or Sky"), ("luminance", "Luminance Range"), ("color", "Colour Range"), ("colour", "Colour Range"), ("depth", "Depth Range"), ("gradient", "Gradient")]
        let kind = (lockedKind ?? "").lowercased()
        // A gradient with a slider value that masks do not have here yet.
        if let slider = lockedKind, slider.hasPrefix("Local") {
            return slider.dropFirst(5).replacingOccurrences(of: "2012", with: "")
        }
        return known.first { kind.contains($0.0) }?.1 ?? "Other"
    }

    package var locked: Bool { lockedKind != nil }
}

package struct MaskSlider: Identifiable, Sendable {
    package let id: Int
    package let name, group: String
    package let range: ClosedRange<Double>
    package let digits: Int
    package let start = 0.0

    /// The list itself is in Zig/mask_edit.zig.
    package static let all: [MaskSlider] = {
        var found = [MaskSlider](), slider = sg_mask_slider()
        while sg_mask_slider_at(found.count, &slider) {
            found.append(MaskSlider(id: found.count, name: String(cString: slider.name), group: String(cString: slider.group),
                                    range: slider.lower...slider.upper, digits: Int(slider.digits)))
        }
        return found
    }()
}

package enum MaskChange: Sendable {
    case new(MaskGradient)
    case append(mask: Int, MaskGradient, MaskCombine)
    case reshape(mask: Int, part: Int, MaskGradient)
    case combine(mask: Int, part: Int, MaskCombine)
    case invertPart(mask: Int, part: Int), deletePart(mask: Int, part: Int)
    case duplicate(mask: Int), delete(mask: Int), reorder(mask: Int, to: Int)
    case rename(mask: Int, String), enable(mask: Int), invert(mask: Int)
    case limit(mask: Int, MaskLimit?)
    case amount(mask: Int, Double), slide(mask: Int, slider: Int, Double), reset(mask: Int)
}

/// Owns one engine handle. Read-only after creation, except while painting,
/// which needs a set of its own.
package final class MaskSet {
    let handle: OpaquePointer
    /// Written by a newer version. It can be kept or removed, never changed.
    package let newer: Bool

    init(_ handle: OpaquePointer, newer: Bool) { (self.handle, self.newer) = (handle, newer) }

    package init(_ record: MaskRecord) throws {
        let bytes = Array(record.json.utf8)
        var found: OpaquePointer?
        let status = sg_masks_read(bytes, bytes.count, &found)
        guard let found, status == 0 || status == 3 else { throw Failure("This photo’s masks could not be read.") }
        (handle, newer) = (found, status == 3)
    }

    /// The masks in a preset file, or nil when it has none that can be read as a list.
    /// One that this version cannot draw stays in the list, locked, with all it said.
    package static func preset(_ found: OpaquePointer) -> MaskRecord? {
        // The preset owns these masks, so only their text leaves.
        guard let masks = sg_preset_settings(found).pointee.develop?.pointee.masks, sg_masks_count(masks) > 0 else { return nil }
        var count = 0
        guard let bytes = sg_masks_json(masks, &count) else { return nil }
        return MaskRecord(json: String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
    }

    deinit { sg_masks_release(handle) }

    /// Nil when no masks are left, so a photo without masks saves nothing.
    package var record: MaskRecord? {
        guard newer || sg_masks_count(handle) > 0 else { return nil }
        var count = 0
        guard let bytes = sg_masks_json(handle, &count) else { return nil }
        return MaskRecord(json: String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
    }

    package func sameCoverage(as other: MaskSet, mask: Int) -> Bool {
        self === other || withExtendedLifetime((self, other)) {
            sg_masks_same_coverage(handle, other.handle, mask)
        }
    }

    /// The photo's upright size turns shapes from presets into ordinary ones.
    package func items(width: Int, height: Int) -> [MaskItem] {
        (0..<sg_masks_count(handle)).compactMap { index in
            var item = sg_mask_item()
            guard sg_masks_item(handle, index, &item) else { return nil }
            let parts = (0..<item.parts).compactMap { slot -> MaskPart? in
                var part = sg_mask_part()
                guard sg_masks_part(handle, index, slot, width, height, &part) else { return nil }
                return MaskPart(id: part.id.text, name: part.name.text, combine: MaskCombine(rawValue: part.combine) ?? .add,
                                invert: part.invert, brush: part.gradient.kind == 2, subject: part.gradient.kind == 3,
                                gradient: part.editable ? MaskGradient(part.gradient) : nil)
            }
            return MaskItem(id: item.id.text, name: item.name.text, lockedKind: item.locked ? item.kind.text : nil,
                            enabled: item.enabled, invert: item.invert, amount: item.amount, limit: item.limit.map { MaskLimit($0.pointee) }, parts: parts,
                            values: MaskSlider.all.map { sg_masks_value(handle, index, $0.id) })
        }
    }

    package static func apply(_ change: MaskChange, to record: MaskRecord?) throws -> (record: MaskRecord?, mask: Int, part: Int) {
        let set = try record.map(MaskSet.init)
        var raw = sg_mask_change(), gradient: MaskGradient?, name = [UInt8]()
        switch change {
        case .new(let shape): (raw.action, gradient) = (SG_MASK_NEW, shape)
        case .append(let mask, let shape, let combine):
            (raw.action, raw.mask, gradient, raw.combine) = (SG_MASK_APPEND, mask, shape, combine.rawValue)
        case .reshape(let mask, let part, let shape): (raw.action, raw.mask, raw.part, gradient) = (SG_MASK_RESHAPE, mask, part, shape)
        case .combine(let mask, let part, let combine):
            (raw.action, raw.mask, raw.part, raw.combine) = (SG_MASK_COMBINE, mask, part, combine.rawValue)
        case .invertPart(let mask, let part): (raw.action, raw.mask, raw.part) = (SG_MASK_INVERT_PART, mask, part)
        case .deletePart(let mask, let part): (raw.action, raw.mask, raw.part) = (SG_MASK_DELETE_PART, mask, part)
        case .duplicate(let mask): (raw.action, raw.mask) = (SG_MASK_DUPLICATE, mask)
        case .delete(let mask): (raw.action, raw.mask) = (SG_MASK_DELETE, mask)
        case .reorder(let mask, let to): (raw.action, raw.mask, raw.to) = (SG_MASK_REORDER, mask, to)
        case .rename(let mask, let text): (raw.action, raw.mask, name) = (SG_MASK_RENAME, mask, Array(text.utf8))
        case .enable(let mask): (raw.action, raw.mask) = (SG_MASK_ENABLE, mask)
        case .invert(let mask): (raw.action, raw.mask) = (SG_MASK_INVERT, mask)
        case .limit(let mask, let value):
            guard (value?.picks.count ?? 0) <= 5, value?.picks.allSatisfy({ $0.count == 3 }) != false else {
                throw Failure("Choose up to five colours.")
            }
            (raw.action, raw.mask, raw.limited) = (SG_MASK_LIMIT, mask, value != nil)
            if let value { raw.limit = value.raw }
        case .amount(let mask, let value): (raw.action, raw.mask, raw.value) = (SG_MASK_AMOUNT, mask, value)
        case .slide(let mask, let slider, let value):
            (raw.action, raw.mask, raw.slider, raw.value) = (SG_MASK_SLIDE, mask, slider, value)
        case .reset(let mask): (raw.action, raw.mask) = (SG_MASK_RESET, mask)
        }
        var next: OpaquePointer?, mask = 0, part = 0
        var shape = gradient?.raw ?? sg_gradient()
        let status = name.withUnsafeBufferPointer { text in
            withUnsafePointer(to: &shape) { shape in
                raw.text = sg_text(bytes: text.baseAddress, count: text.count)
                raw.gradient = gradient == nil ? nil : shape
                return sg_masks_change(set?.handle, &raw, &next, &mask, &part)
            }
        }
        guard status == 0, let next else { throw Failure("This change to the mask isn’t possible.") }
        return (try MaskSet(next, newer: false).saved(record), mask, part)
    }

    /// What Auto Sync leaves on another photo. When the two can't be combined, its own masks stay.
    static func sync(_ target: MaskRecord?, from before: MaskRecord?, to after: MaskRecord?,
                     removingLastSample: Bool, skipped: inout Bool) -> MaskRecord? {
        guard after?.hasSubject != true, before?.hasSubject != true else { return target }
        return merging(target, from: before, to: after, removingLastSample: removingLastSample, skipped: &skipped)
    }

    // A gesture edits the photo it started on. Keep other changes that
    // arrived in the meantime, including a Subject on this same original.
    package static func merging(_ target: MaskRecord?, from before: MaskRecord?, to after: MaskRecord?) -> MaskRecord? {
        if target == before { return after }
        var skipped = false
        return merging(target, from: before, to: after, removingLastSample: false, skipped: &skipped)
    }

    private static func merging(_ target: MaskRecord?, from before: MaskRecord?, to after: MaskRecord?,
                                removingLastSample: Bool, skipped: inout Bool) -> MaskRecord? {
        do {
            let mine = try target.map(MaskSet.init), old = try before.map(MaskSet.init), new = try after.map(MaskSet.init)
            var next: OpaquePointer?
            guard sg_masks_sync(mine?.handle, old?.handle, new?.handle, removingLastSample, &skipped, &next) == 0, let next else {
                return target
            }
            return try MaskSet(next, newer: false).saved(target, after)
        } catch { return target }
    }

    /// The photo's own masks followed by a preset's. Nil when the two can't be combined.
    static func add(_ added: MaskRecord, to target: MaskRecord?) -> MaskRecord? {
        guard let new = try? MaskSet(added), !new.newer else { return nil }
        if target == nil { return added }
        var mine: MaskSet?
        if let target {
            guard let set = try? MaskSet(target) else { return nil }
            mine = set
        }
        var next: OpaquePointer?
        guard sg_masks_add(mine?.handle, new.handle, &next) == 0, let next else { return nil }
        return try? MaskSet(next, newer: false).saved(target, added)
    }

    /// The masks of one Lightroom photo. They follow the sides of the file, which `orientation` turns.
    /// The ones that cannot be drawn are left out.
    package static func stored(_ record: MaskRecord, orientation: Int) -> MaskRecord? {
        var next: OpaquePointer?
        guard let set = try? MaskSet(record), let turn = UInt32(exactly: orientation),
              sg_masks_stored(set.handle, turn, &next) == 0, let next else { return nil }
        return try? MaskSet(next, newer: false).saved(record)
    }

    /// Restore a group in place without overwriting masks from a newer version.
    static func replace(_ target: MaskRecord?, with source: MaskRecord?) -> MaskRecord? {
        guard source?.hasSubject != true else { return target }
        guard let target else { return source }
        // One that can't be read is as worth keeping as one from a newer version.
        guard let mine = try? MaskSet(target), !mine.newer else { return target }
        return source
    }
}

private extension sg_text {
    var text: String { String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self) }
}

/// Where the photo ends up on screen: its size and everything that moves
/// pixels. Points are measured in a view of any size that shows the whole result.
package struct MaskFrame: Equatable, Sendable {
    package enum Line: Int, Sendable { case full, middle, none }

    package let width, height: Int
    let edits: Edits
    let orientation: UInt32

    /// Photos keep the size the sensor recorded. `sideways` says that the camera was turned.
    package init(_ photo: Photo, sideways: Bool = false) {
        self.init(photo, width: sideways ? photo.height : photo.width, height: sideways ? photo.width : photo.height)
    }

    package init(_ photo: Photo, width: Int, height: Int) {
        (self.width, self.height) = (width, height)
        var edits = Edits()
        (edits.crop, edits.framing, edits.turns) = (photo.edits.crop, photo.edits.framing, photo.edits.turns)
        (edits.centerX, edits.centerY) = (photo.edits.centerX, photo.edits.centerY)
        edits.finishing = photo.edits.finishing
        self.edits = edits
        orientation = photo.edits.masks.flatMap { try? MaskSet($0) }.map { set in
            var count = 0
            // The engine keeps the frame of reference it was given.
            guard let bytes = sg_masks_json(set.handle, &count) else { return 1 }
            struct Header: Decodable { let orientation: UInt32? }
            return (try? JSONDecoder().decode(Header.self, from: Data(bytes: bytes, count: count)))?.orientation ?? 1
        } ?? 1
    }

    /// Edge 0 keeps the original size.
    private func withView<T>(edge: Int = 0, native: Bool = false, _ body: (UnsafePointer<sg_mask_view>, Int, Int) -> T) -> T? {
        let long = max(width, height, 1), scale = !native && edge > 0 ? min(1, Double(edge) / Double(long)) : 1
        let w = max(1, Int((Double(width) * scale).rounded())), h = max(1, Int((Double(height) * scale).rounded()))
        return try? edits.withEngineSettings(edge: native ? edge : 0, geometryOnly: true) { settings in
            var outWidth = 0, outHeight = 0
            guard sg_develop_size(w, h, settings, &outWidth, &outHeight) == 0 else { return nil }
            var view = sg_mask_view(width: w, height: h, settings: settings, orientation: orientation)
            return body(&view, outWidth, outHeight)
        }
    }

    func withPoints<T>(_ size: CGSize, _ body: (UnsafePointer<sg_mask_view>, CGFloat, CGFloat) -> T?) -> T? {
        guard size.width > 0, size.height > 0 else { return nil }
        return withView { body($0, CGFloat($1) / size.width, CGFloat($2) / size.height) } ?? nil
    }

    package func sample(_ guide: BrushGuide, from start: CGPoint, to end: CGPoint, in size: CGSize) -> [Float]? {
        guard guide.width == width, guide.height == height else { return nil }
        return withPoints(size) { view, x, y in
            var rgb = [Float](repeating: 0, count: 3)
            let a = sg_mask_point(x: start.x * x, y: start.y * y), b = sg_mask_point(x: end.x * x, y: end.y * y)
            return guide.withPixels { bytes in
                guard let bytes else { return nil }
                return sg_mask_pick(view, bytes, a, b, &rgb) ? rgb : nil
            }
        }
    }

    /// The result's size in pixels.
    package var size: CGSize { withView { CGSize(width: $1, height: $2) } ?? .zero }

    package struct Marks: Equatable, Sendable {
        package var lines = [[CGPoint]]()
        package var move = CGPoint.zero, rotate = CGPoint.zero, feather = CGPoint.zero
        /// Both ends of a linear gradient, or the four ends of a radial one.
        package var ends = [CGPoint]()
    }

    package func marks(_ gradient: MaskGradient, in size: CGSize) -> Marks? {
        withPoints(size) { view, x, y in
            func point(_ p: sg_mask_point) -> CGPoint { CGPoint(x: p.x / x, y: p.y / y) }
            var shape = gradient.raw, handles = sg_mask_points()
            guard sg_mask_handles(view, &shape, &handles) == 0 else { return nil }
            let run = Int(SG_MASK_RUN)
            var points = [sg_mask_point](repeating: sg_mask_point(), count: 3 * run)
            guard sg_mask_outline(view, &shape, &points, points.count) == 0 else { return nil }
            var marks = Marks()
            marks.lines = (0..<(gradient.radial ? 2 : 3)).map { points[($0 * run)..<(($0 + 1) * run)].map(point) }
            (marks.move, marks.rotate, marks.feather) = (point(handles.move), point(handles.rotate), point(handles.feather))
            marks.ends = [point(handles.first), point(handles.second)]
            if gradient.radial {
                // Half way round the sampled oval, and three quarters round.
                marks.ends += [marks.lines[0][(run - 1) / 2], marks.lines[0][(run - 1) * 3 / 4]]
            }
            return marks
        }
    }

    package func grip(_ gradient: MaskGradient, at point: CGPoint, in size: CGSize, tolerance: CGFloat) -> UInt32? {
        withPoints(size) { view, x, y in
            var shape = gradient.raw
            let grip = sg_mask_grip(view, &shape, sg_mask_point(x: point.x * x, y: point.y * y), tolerance * max(x, y))
            return grip > 0 ? UInt32(grip) : nil
        }
    }

    /// Nil grip draws a new gradient from one point to the other.
    package func drag(_ gradient: MaskGradient, grip: UInt32?, from: CGPoint, to: CGPoint, in size: CGSize, shift: Bool) -> MaskGradient? {
        withPoints(size) { view, x, y in
            var shape = gradient.raw
            let start = sg_mask_point(x: from.x * x, y: from.y * y), end = sg_mask_point(x: to.x * x, y: to.y * y)
            let status = grip.map { sg_mask_pull(view, &shape, $0, start, end, shift) }
                ?? sg_mask_drag(view, &shape, UInt32(SG_MASK_CREATE), start, end, shift)
            return status == 0 ? MaskGradient(shape) : nil
        }
    }

    /// One mask's coverage, in a colour for the photo or in grey for the list.
    package func paint(_ record: MaskRecord, mask: Int, edge: Int, colour: [Float]?, guide: BrushGuide? = nil) -> CGImage? {
        guard let set = try? MaskSet(record), !set.newer else { return nil }
        if record.needsPlane {
            let source = guide ?? BrushGuide(width: width, height: height, rgba: nil)
            do { try source.bind(set.handle, book: record.book, layer: mask) } catch { return nil }
        }
        return paint(set, mask: mask, edge: edge, colour: colour, native: record.needsPlane)
    }

    func paint(_ set: MaskSet, mask: Int, edge: Int, colour: [Float]?, native: Bool) -> CGImage? {
        guard colour == nil || colour?.count == 4 else { return nil }
        return withView(edge: edge, native: native) { view, w, h in
            var pixels = Data(count: w * h * 4)
            let status = pixels.withUnsafeMutableBytes { bytes in
                sg_masks_paint(set.handle, mask, view, colour, bytes.bindMemory(to: UInt8.self).baseAddress, w * h * 4)
            }
            guard status == 0, let provider = CGDataProvider(data: pixels as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        } ?? nil
    }
}
