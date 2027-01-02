import CoreImage
import CryptoKit
import Foundation
import GrainZig
import ImageIO
import Metal
import os

package enum EngineState: Equatable, Sendable {
    case ready
    case offline
    // Unsupported photos too. They show the reason and never another rendering.
    case failed(String)
}

package struct UnsupportedByEngine: LocalizedError {
    package let errorDescription: String?
    package init(_ reason: String = "This camera or RAW format isn’t supported yet.") {
        errorDescription = reason
    }
}

package struct RawColour: Equatable, Sendable {
    var amount: Float = 0
    var detail: Float = 50
    var smoothness: Float = 50
}

/// What the camera frame goes through before the profile.
package struct CameraNoise: Equatable, Sendable {
    var colour = RawColour()
    /// How much of the photo's cleaned mosaic is in the frame. With none, the
    /// noise filter after the profile still applies.
    var mix: Mix?
    package var mixed: Bool { mix != nil }

    struct Mix: Equatable, Sendable {
        let amount: Float
        /// Stands for the masks that use Noise.
        let masks: UInt64
    }
}

extension sg_noise {
    init(_ edits: Edits, clean: OpaquePointer?, masks: OpaquePointer? = nil) {
        let colour = edits.rawColour
        self.init(clean: clean, amount: Float(edits.finishing?.luminance ?? 0), masks: masks,
                  colour: colour.amount, detail: colour.detail, smoothness: colour.smoothness)
    }
}

extension Edits {
    package var rawColour: RawColour {
        guard let f = finishing, f.chroma != 0 else { return RawColour() }
        return RawColour(amount: Float(f.chroma), detail: Float(f.chromaDetail), smoothness: Float(f.smoothness))
    }

    /// For a Bayer mosaic. Ask `EngineFrame.wanted` about one photo.
    package var cameraNoise: CameraNoise {
        let amount = Float(finishing?.luminance ?? 0), local = masksNoise
        return CameraNoise(colour: rawColour, mix: amount == 0 && local == 0 ? nil : .init(amount: amount, masks: local))
    }

    var masksNoise: UInt64 { masks?.noise(over: finishing?.luminance ?? 0) ?? 0 }

    package var profile: Profile {
        get { basic?.profile ?? .colour }
        set {
            var settings = basic ?? BasicEdits()
            settings.profile = newValue
            basic = settings == BasicEdits() ? nil : settings
        }
    }
}

// Owns one prepared original. ARC releases it once, after the last render
// that uses it, including on eviction, cancellation and project close.
package final class EngineFrame: @unchecked Sendable {
    let handle: OpaquePointer
    let width, height: Int
    package let originalSize: CGSize
    var nativeEdge: Int { Int(max(originalSize.width, originalSize.height)) }
    private let asShot: sg_raw_settings
    private(set) var noise: CameraNoise
    let repairs: RepairRecord?
    // A filtered or repaired plane borrows its source's calibration.
    private let source: EngineFrame?
    /// A reduced frame that can take any Noise without the original.
    let staged: Bool

    /// The photo from its cleaned mosaic. Only the frame that was decoded has one.
    private enum Cleaned {
        case unmade, impossible
        case ready(OpaquePointer)
    }
    private let cleaned: OSAllocatedUnfairLock<Cleaned>

    init?(restoring bytes: inout Data, size: Int, noise: CameraNoise) {
        var dimensions = [Int](repeating: 0, count: 4)
        guard let frame = bytes.withUnsafeMutableBytes({
            sg_raw_restore($0.bindMemory(to: UInt8.self).baseAddress, size, &dimensions)
        }) else { return nil }
        var settings = sg_raw_settings()
        guard sg_raw_as_shot(frame, nil, 0, &settings) == 0 else {
            sg_raw_release(frame)
            return nil
        }
        source = nil
        self.noise = noise
        repairs = nil
        staged = false
        cleaned = OSAllocatedUnfairLock(uncheckedState: sg_raw_cleans(frame) ? .unmade : .impossible)
        originalSize = CGSize(width: dimensions[2], height: dimensions[3])
        (handle, width, height, asShot) = (frame, dimensions[0], dimensions[1], settings)
    }

    private static func graphicsFailure() -> Unfinished {
        Logger().error("Metal could not finish RAW processing")
        return Unfinished("Couldn’t finish this photo. Try again.")
    }

    static func checkDamage(_ raw: Data, status: Int32 = 0) throws {
        if status == SG_RAW_DAMAGED || raw.withUnsafeBytes({ sg_raw_damaged($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) {
            throw Failure("This RAW file is damaged or incomplete.")
        }
    }

    static func checkHeader(_ raw: Data) throws {
        let status = raw.withUnsafeBytes { sg_raw_check($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        try check(status, raw)
    }

    private static func check(_ status: Int32, _ raw: Data) throws {
        if status == SG_RAW_GRAPHICS_FAILURE { throw Self.graphicsFailure() }
        if status != 0 { try Self.checkDamage(raw, status: status) }
        if let reason = sg_raw_problem(status) { throw UnsupportedByEngine(String(cString: reason)) }
        if status == 1 { throw UnsupportedByEngine() }
        if status == 15 { throw Failure("Extract a single photo from this RAW burst on the camera first.") }
        if status == 16 { throw Failure("This reduced Canon RAW can’t be opened in Develop yet.") }
        if status == 11 { throw Failure("Multiple exposures aren’t supported yet.") }
        if status == 12 { throw Failure("High Efficiency RAW isn’t supported yet. Choose lossless compression on the camera.") }
        if status == 13 { throw Failure("This photo needs a lens correction that flowstate doesn’t support yet.") }
        if status == 5 { throw Failure("Could not develop this RAW.") }
        if status != 0 {
            Logger().error("RAW preparation failed with status \(status)")
            throw Failure("Could not open this RAW file. Check the original and its compression setting.")
        }
    }

    init(_ raw: Data, cleaning: Bool = false, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) throws {
        try Task.checkCancellation()
        try PhotoBudget.checkRaw(raw, memory: memory)
        var frame: OpaquePointer?, w = 0, h = 0
        var input = sg_raw_input()
        input.built_in = true
        input.keeps_sensor = cleaning
        let status = raw.withUnsafeBytes { bytes in
            sg_raw_prepare(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &input, &frame, &w, &h)
        }
        try Self.check(status, raw)
        guard let frame else {
            throw Failure("Could not open this RAW file. Check the original and its compression setting.")
        }
        var settings = sg_raw_settings()
        guard sg_raw_as_shot(frame, nil, 0, &settings) == 0 else {
            sg_raw_release(frame)
            throw Failure("Could not read this photo’s white balance.")
        }
        source = nil
        noise = CameraNoise()
        repairs = nil
        staged = false
        cleaned = OSAllocatedUnfairLock(uncheckedState: sg_raw_cleans(frame) ? .unmade : .impossible)
        originalSize = CGSize(width: w, height: h)
        (handle, width, height, asShot) = (frame, w, h, settings)
    }

    // Bind the strokes while this private decode still has its original samples.
    // Export can then replace those samples in place without keeping a second RAW.
    static func forExport(_ raw: Data, edits: Edits, imaging: Imaging, prepared: MaskSet? = nil) throws -> (EngineFrame, MaskSet?) {
        let frame = try EngineFrame(raw, cleaning: edits.cameraNoise.mix != nil, memory: imaging.memory)
        let decoded = try frame.untouched()
        try Imaging.checkMemory(frame.width, frame.height, memory: imaging.memory)
        let masks = try prepared ?? imaging.brushMasks(edits, on: frame)
        try frame.filterInPlace(edits.rawColour)
        // The cleaned samples come after the first ones have made room, and go before the full-size render.
        if let clean = try decoded.clean(for: edits, data: raw), let next = frame.wanted(edits).mix {
            defer { frame.dropCleaned() }
            try Self.mix(edits, clean, into: frame.handle, masks: next.masks == 0 ? nil : masks ?? edits.masks.map(MaskSet.init))
            frame.noise.mix = next
        }
        return (frame, masks)
    }

    // A high ISO import develops at full size before reduction. Its private
    // frame can give up the original samples once Colour Noise is applied.
    static func forImport(_ raw: Data, start: Edits) throws -> EngineFrame {
        let frame = try EngineFrame(raw)
        try PhotoBudget.checkReader()
        if frame.needsFit { try frame.filterInPlace(start.rawColour) }
        return frame
    }

    func filterInPlace(_ next: RawColour) throws {
        guard next.amount > 0 else { return }
        try Task.checkCancellation()
        let result = sg_raw_export_colour(handle, next.amount, next.detail, next.smoothness)
        if result == SG_RAW_GRAPHICS_FAILURE { throw Self.graphicsFailure() }
        guard result == 0 else { throw Unfinished("Could not reduce colour noise in this RAW photo.") }
        noise.colour = next
    }

    // `borrowing` keeps the source, whose calibration or samples the new frame reads.
    private init(_ source: EngineFrame, handle: OpaquePointer, width: Int, height: Int, noise: CameraNoise? = nil,
                 repairs: RepairRecord? = nil, borrowing: Bool = false, staged: Bool = false) {
        self.source = borrowing ? source : nil
        self.noise = noise ?? source.noise
        self.repairs = repairs
        self.staged = staged
        cleaned = OSAllocatedUnfairLock(uncheckedState: source.cleans ? .unmade : .impossible)
        originalSize = source.originalSize
        (self.handle, self.width, self.height, asShot) = (handle, width, height, source.asShot)
    }

    /// A small frame of a panorama, which develops like its first photo.
    init(joined frame: OpaquePointer, width: Int, height: Int, original: CGSize) throws {
        var settings = sg_raw_settings()
        guard sg_raw_as_shot(frame, nil, 0, &settings) == 0 else {
            sg_raw_release(frame)
            throw Failure("Could not read this photo’s white balance.")
        }
        source = nil
        noise = CameraNoise()
        staged = false
        cleaned = OSAllocatedUnfairLock(uncheckedState: .impossible)
        repairs = nil
        originalSize = original
        (handle, self.width, self.height, asShot) = (frame, width, height, settings)
    }

    /// A finished picture as a double exposure takes it, row by row, as both
    /// together may be large. `original` is the size it stands for.
    convenience init(picture: CIImage, original: CGSize? = nil, imaging: Imaging) throws {
        let extent = picture.extent, width = Int(extent.width), height = Int(extent.height), rows = 512
        try Imaging.checkMemory(width, height, memory: imaging.memory)
        guard let frame = sg_picture_create(width, height) else { throw Failure("Could not read the image.") }
        do {
            let strip = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: width * min(rows, height) * 4)
            defer { strip.deallocate() }
            guard let pixels = strip.baseAddress else { throw Failure("Could not read the image.") }
            for y in stride(from: 0, to: height, by: rows) {
                let count = min(rows, height - y)
                let box = CGRect(x: extent.minX, y: extent.maxY - CGFloat(y + count), width: extent.width, height: CGFloat(count))
                try autoreleasepool { try imaging.renderProPhoto(picture.cropped(to: box), width, pixels) }
                sg_picture_put(frame, pixels, y, count)
            }
        } catch {
            sg_raw_release(frame)
            throw error
        }
        try self.init(joined: frame, width: width, height: height, original: original ?? extent.size)
    }

    deinit {
        dropCleaned()
        sg_raw_release(handle)
    }

    private var root: EngineFrame { source?.root ?? self }

    /// Whether Noise works on this photo's mosaic. Other files keep the filter after the profile.
    package var cleans: Bool {
        if case .impossible = cleaned.withLockUnchecked({ $0 }) { return false }
        return source?.cleans ?? true
    }

    /// The frame as decoded, which is the only one that can be cleaned. A frame that holds
    /// Noise already has no way to ask for the original again.
    struct Decoded {
        let frame: EngineFrame

        fileprivate init(_ frame: EngineFrame) { self.frame = frame }

        /// Made once from the original's bytes. Nil if this photo has none to give.
        @discardableResult func clean(for edits: Edits, data: Data?) throws -> OpaquePointer? {
            guard frame.cleans, edits.cameraNoise.mix != nil else { return nil }
            if let ready = frame.cleanedHandle { return ready }
            guard let data else { throw Failure.unreadableOriginal }
            try Task.checkCancellation()
            var made: OpaquePointer?
            let status = data.withUnsafeBytes {
                sg_raw_clean(frame.handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, { Task.isCancelled }, &made)
            }
            if status == 9 { throw CancellationError() }
            if status == SG_RAW_GRAPHICS_FAILURE { throw graphicsFailure() }
            // The same bytes opened before.
            guard status == 0 else { throw Unfinished("Could not reduce noise in this RAW photo.") }
            return frame.cleaned.withLockUnchecked { kept in
                if case .ready(let earlier) = kept {
                    sg_raw_release(made)
                    return earlier
                }
                kept = made.map(Cleaned.ready) ?? .impossible
                return made
            }
        }
    }

    private var cleanedHandle: OpaquePointer? {
        if case .ready(let frame) = root.cleaned.withLockUnchecked({ $0 }) { return frame }
        return nil
    }

    func withCleaned<T>(_ body: (OpaquePointer?) throws -> T) rethrows -> T {
        try withExtendedLifetime(self) { try body(cleanedHandle) }
    }

    /// Whether these edits need the original's bytes, even with this frame at hand.
    func needsBytes(_ edits: Edits) -> Bool { !holds(edits) && wanted(edits).mix != nil && cleanedHandle == nil }

    /// Nothing may be mixing from it any more.
    func dropCleaned() {
        cleaned.withLockUnchecked { kept in
            if case .ready(let frame) = kept {
                sg_raw_release(frame)
                kept = .unmade
            }
        }
    }

    private static func mix(_ edits: Edits, _ clean: OpaquePointer, into frame: OpaquePointer, masks: MaskSet?) throws {
        var noise = sg_noise(edits, clean: clean, masks: masks?.handle)
        let status = withExtendedLifetime(masks) { sg_raw_mix(frame, &noise) }
        if status == SG_RAW_GRAPHICS_FAILURE { throw graphicsFailure() }
        guard status == 0 else { throw Unfinished("Could not reduce noise in this RAW photo.") }
    }

    /// Noise as these edits want it in this photo's camera frame.
    func wanted(_ edits: Edits) -> CameraNoise {
        cleans ? edits.cameraNoise : CameraNoise(colour: edits.rawColour)
    }

    func holds(_ edits: Edits) -> Bool { noise == wanted(edits) }

    /// A quick tile can add Noise after the profile, but cannot undo a different copy's Noise.
    func plain(for edits: Edits) -> Bool { noise.mix == nil && colour == edits.rawColour }

    /// Only export and import filter the decoded frame in place, and never ask for another.
    func untouched() throws -> Decoded {
        guard root.noise == CameraNoise() else { throw Failure.unreadableOriginal }
        return Decoded(root)
    }

    var colour: RawColour { noise.colour }

    func suits(_ edits: Edits) -> Bool { repairs == edits.repairs && holds(edits) }

    /// What a change to Noise can need besides the frame: the original's bytes
    /// for the first one, and masks bound at full size if they are painted or limited.
    struct Extra {
        var data: Data?
        var imaging: Imaging?
        var masks: MaskSet?
    }

    // Recalculate from the original on a change, never from an earlier pass.
    // Repairs come last, so moving one keeps the filtered plane.
    func applying(_ edits: Edits, _ extra: Extra = Extra()) throws -> EngineFrame {
        suits(edits) ? self : try whole.filtered(edits, extra).repaired(edits.repairs, previous: self)
    }

    // This frame before any repair.
    fileprivate var whole: EngineFrame { repairs == nil ? self : source ?? self }

    // Fit and thumbnails repair the reduced frame, so a marker can be dragged live.
    func preview(_ edits: Edits, edge: Int = 2048, _ extra: Extra = Extra()) throws -> EngineFrame {
        // Colour Noise can be reduced along with the size. Only Noise needs a full-size frame.
        let source = whole.wanted(edits).mix == nil ? whole : try whole.filtered(edits, extra)
        return try source.reduced(edge: edge, changing: source.wanted(edits)).repaired(edits.repairs)
    }

    /// Everything but Noise, which the filter after the profile stands in for
    /// until this tile is drawn from its original.
    func quickPreview(_ edits: Edits, edge: Int = 2048) throws -> EngineFrame {
        try whole.reduced(edge: edge, changing: CameraNoise(colour: edits.rawColour)).repaired(edits.repairs)
    }

    // The frame for Loupe's file. Noisy photos are reduced after developing,
    // as Fit does in Develop once it settles.
    func forLoupe(_ edits: Edits, _ extra: Extra = Extra()) throws -> EngineFrame {
        needsFit ? try applying(edits, extra) : try preview(edits, extra)
    }

    /// Fit for a drag of Noise, which then no longer needs the original.
    func staged(_ edits: Edits, edge: Int = 2048, data: Data?) throws -> EngineFrame {
        let decoded = try untouched(), base = decoded.frame
        guard let clean = try decoded.clean(for: edits, data: data) else { return try quickPreview(edits, edge: edge) }
        let (w, h) = base.size(edge: edge)
        var noise = sg_noise(edits, clean: clean), frame: OpaquePointer?
        let status = sg_raw_reduce_stages(base.handle, w, h, &noise, &frame)
        if status == SG_RAW_GRAPHICS_FAILURE { throw Self.graphicsFailure() }
        guard status == 0, let frame else { throw Unfinished("Could not prepare a preview of this RAW photo.") }
        return EngineFrame(base, handle: frame, width: w, height: h, noise: CameraNoise(colour: edits.rawColour), staged: true)
    }

    func draws(_ edits: Edits) -> Bool { holds(edits) || staged && noise.colour == edits.rawColour }

    /// A staged frame at one setting of Noise and its masks.
    func stage(_ edits: Edits, masks: MaskSet?) throws -> EngineFrame {
        if holds(edits) { return self }
        var frame: OpaquePointer?
        let next = wanted(edits)
        let status = withExtendedLifetime(masks) { sg_raw_stage(handle, next.mix?.amount ?? 0, masks?.handle, &frame) }
        if status == SG_RAW_GRAPHICS_FAILURE { throw Self.graphicsFailure() }
        guard status == 0, let frame else { throw Unfinished("Could not prepare a preview of this RAW photo.") }
        return EngineFrame(self, handle: frame, width: width, height: height, noise: next, borrowing: true)
    }

    func repaired(_ record: RepairRecord?, previous: EngineFrame? = nil) throws -> EngineFrame {
        guard let record else { return self }
        var frame: OpaquePointer?
        let w = Int(originalSize.width), h = Int(originalSize.height)
        try record.fitted(width: w, height: h).withSpots { spots in
            guard let previous, previous.source === self, let prior = previous.repairs,
                  record.count > 1, record.count == prior.count else {
                return try RepairRecord.check(sg_raw_repair(handle, spots, nil, &frame))
            }
            defer { withExtendedLifetime(previous) {} }
            try prior.fitted(width: w, height: h).withSpots { old in
                var change = sg_repair_change(frame: previous.handle, spots: old)
                try RepairRecord.check(sg_raw_repair(handle, spots, &change, &frame))
            }
        }
        guard let frame else { throw Failure("Could not apply this repair.") }
        return EngineFrame(self, handle: frame, width: width, height: height, repairs: record, borrowing: true)
    }

    private func filtered(_ edits: Edits, _ extra: Extra) throws -> EngineFrame {
        if holds(edits) { return self }
        let decoded = try untouched(), base = decoded.frame
        let clean = try decoded.clean(for: edits, data: extra.data), next = base.wanted(edits)
        if next == CameraNoise() { return base }
        // Masks can need the untouched frame, so bind them before the large copy.
        var masks: MaskSet?
        if let local = next.mix?.masks, local != 0, let record = edits.masks {
            do { masks = try extra.masks ?? (record.needsPlane ? extra.imaging?.brushMasks(edits, on: base) : MaskSet(record)) }
            catch let error as Failure { throw Unfinished(error.localizedDescription) }
            guard masks != nil else { throw Unfinished("Could not draw the saved masks.") }
        }
        var handle: OpaquePointer?
        let status = sg_raw_colour(base.handle, next.colour.amount, next.colour.detail, next.colour.smoothness, &handle)
        if status == SG_RAW_GRAPHICS_FAILURE { throw Self.graphicsFailure() }
        guard status == 0, let handle else {
            throw Unfinished("Could not reduce colour noise in this RAW photo.")
        }
        let frame = EngineFrame(base, handle: handle, width: width, height: height, noise: next, borrowing: true)
        if let clean { try Self.mix(edits, clean, into: handle, masks: masks) }
        return frame
    }

    package var isoWarning: String? { sg_raw_iso_warning(handle).map { String(cString: $0) } }
    package var partialDamage: Bool { sg_raw_partial_damage(handle) }
    package var primaryOnly: Bool { sg_raw_primary_only(handle) }
    package var lensWarning: Bool { sg_raw_lens_warning(handle) }
    package var estimatedColour: Bool { sg_raw_estimated(handle) }
    package var estimatedWhiteBalance: Bool { sg_raw_estimated_white(handle) }

    package var asShotWhite: WhiteBalance { WhiteBalance(asShot.temperature, asShot.tint) }

    // Nil if the values read as this photo's own, so typing them restores As Shot.
    package func stored(_ white: WhiteBalance) -> WhiteBalance? {
        abs(white.temperature - asShot.temperature) < 0.5 && abs(white.tint - asShot.tint) < 0.5 ? nil : white
    }

    // The copy owns its pixels and can outlive the full frame.
    func reduced(edge: Int, changing next: CameraNoise? = nil) throws -> EngineFrame {
        // Fit consumes camera averages even when each covers just one sensor pixel.
        if edge >= max(width, height) && next == nil { return self }
        let (w, h) = size(edge: edge)
        var frame: OpaquePointer?
        let status: Int32
        if let next, next != noise {
            let colour = next.colour
            status = sg_raw_colour_reduce((source ?? self).handle, w, h, colour.amount, colour.detail, colour.smoothness, &frame)
        } else {
            status = sg_raw_reduce(handle, w, h, &frame)
        }
        if status == SG_RAW_GRAPHICS_FAILURE { throw Self.graphicsFailure() }
        guard status == 0, let frame else {
            Logger().error("RAW preview failed with status \(status)")
            throw Unfinished("Could not prepare a preview of this RAW photo.")
        }
        return EngineFrame(self, handle: frame, width: w, height: h, noise: next)
    }

    private func size(edge: Int) -> (Int, Int) {
        let scale = min(1, Double(edge) / Double(max(width, height)))
        return (Int((Double(width) * scale).rounded()), Int((Double(height) * scale).rounded()))
    }

    // Only the square under the eyedropper, from the picture with these edits.
    func area(under point: CGPoint, edits: Edits) throws -> EngineFrame {
        try edits.withEngineSettings(edge: 0, geometryOnly: true) { settings in
            var w = 0, h = 0
            guard sg_develop_size(width, height, settings, &w, &h) == 0 else { throw Failure("Could not apply these settings.") }
            var frame: OpaquePointer?, size = [0, 0]
            let status = sg_raw_meter_area(handle, settings, Imaging.square(point, width: w, height: h), &frame, &size)
            if status == 3 { throw Failure("That area is outside the photo. Choose another one.") }
            guard status == 0, let frame else { throw Failure("Could not measure this photo (\(status)).") }
            return EngineFrame(self, handle: frame, width: size[0], height: size[1])
        }
    }

    func exportWhite(_ edits: Edits) -> WhiteBalance {
        let chosen = settings(edits)
        return WhiteBalance(chosen.temperature, chosen.tint)
    }

    func settings(_ edits: Edits) -> sg_raw_settings {
        var settings = asShot
        settings.exposure_ev = edits.exposure
        settings.cancelled = Imaging.cancelled(width, height)
        if let white = edits.rawWhite(asShotWhite) {
            settings.custom_white = true
            settings.temperature = min(max(white.temperature, 2000), 50_000)
            settings.tint = min(max(white.tint, -150), 150)
        }
        return settings
    }

    // A drag of Noise draws between three stages, and a mask's edge can cross what one pixel averages at Fit.
    // So Fit at rest is the same picture however the photo got there.
    var needsFit: Bool { sg_raw_needs_fit(handle, 0) || noise.mix != nil }
    /// The camera has already brightened it area by area.
    var isProcessed: Bool { sg_raw_processed(handle) }

    // Returns 16-bit ProPhoto RGB with every edit, cropped and resized.
    func image(_ edits: Edits, edge: Int, geometryOnly: Bool, prepared: MaskSet? = nil) throws -> CGImage {
        var settings = settings(edits)
        return try edits.withEngineSettings(edge: edge, geometryOnly: geometryOnly, raw: true, mixed: noise.mix != nil, prepared: prepared) { develop in
            settings.develop = develop
            return try Imaging.engineImage(width, height, develop) { output, w, h in
                let profile = edits.profile.isMonochrome && develop.pointee.film.table == nil ? SG_MONOCHROME : SG_COLOUR
                let status = sg_raw_profile(handle, Int32(profile), output.baseAddress, w, h, &settings)
                if status == 4 { throw Failure("Could not read this camera’s colour information.") }
                return status
            }
        }
    }
}

// Construct off the decode queue. Once published only EngineQueue
// renders from the handle, which borrows the original camera frame.
private final class NativeGuides: @unchecked Sendable {
    let camera: EngineFrame
    let rect: CGRect
    let edits: Edits
    let handle: OpaquePointer

    private init(_ camera: EngineFrame, _ rect: CGRect, _ edits: Edits, _ handle: OpaquePointer) {
        self.edits = edits
        (self.camera, self.rect, self.handle) = (camera, rect, handle)
    }

    deinit { sg_guides_release(handle) }

    @concurrent static func prepare(_ camera: EngineFrame, edits: Edits, rect: CGRect, scene: Bool) async -> NativeGuides? {
        guard !Task.isCancelled else { return nil }
        let box = sg_region(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height))
        var settings = camera.settings(edits)
        return try? edits.withEngineSettings(edge: 0, raw: true, mixed: camera.noise.mix != nil) { develop in
            settings.develop = develop
            guard let handle = sg_guides_prepare(camera.handle, &settings, box, scene) else { return nil }
            return NativeGuides(camera, rect, edits, handle)
        }
    }

    @concurrent func complete() async {
        guard !Task.isCancelled else { return }
        var settings = camera.settings(edits)
        try? edits.withEngineSettings(edge: 0, raw: true, mixed: camera.noise.mix != nil) { develop in
            settings.develop = develop
            _ = sg_guides_complete(handle, &settings)
        }
    }

    func texture(_ edits: Edits, light: PicturePreview?, device: MTLDevice) throws -> CIImage? {
        var settings = camera.settings(edits)
        let wanted = camera.wanted(edits)
        return try edits.withEngineSettings(edge: 0, raw: true, mixed: wanted.mix != nil) { develop in
            settings.develop = develop
            return try PicturePreview.image(device, width: Int(rect.width), height: Int(rect.height)) { target in
                if camera.noise == wanted { return sg_guides_texture(handle, &settings, light?.handle, nil, target) }
                return camera.withCleaned { clean in
                    guard wanted.mix == nil || clean != nil else { return false }
                    var noise = sg_noise(edits, clean: wanted.mix == nil ? nil : clean, masks: nil)
                    return sg_guides_texture(handle, &settings, light?.handle, &noise, target)
                }
            }
        }
    }

    func image(_ edits: Edits) throws -> CGImage? {
        let w = Int(rect.width), h = Int(rect.height)
        var pixels = Data(count: w * h * 8)
        var settings = camera.settings(edits)
        let ok = try edits.withEngineSettings(edge: 0, raw: true, mixed: camera.noise.mix != nil) { develop in
            settings.develop = develop
            return pixels.withUnsafeMutableBytes { buffer in
                sg_guides_render(handle, &settings, buffer.bindMemory(to: UInt16.self).baseAddress)
            }
        }
        guard ok else { return nil }
        return try Imaging.wrapCameraRGB16(pixels, width: w, height: h, proPhoto: true)
    }
}

// Prepare apart from the actor that draws previews. A cancelled request
// leaves the queue before opening the original.
package actor EngineQueue {
    private weak var maskGuide: BrushGuide?
    func share(_ guide: BrushGuide) { maskGuide = guide }

    nonisolated let reductions: RawPreviews

    init(previews: URL) { reductions = RawPreviews(previews) }

    private struct Cache {
        // The reduced frame as decoded, and with its latest Noise and repairs.
        var frames = [(digest: String, frame: EngineFrame, drawn: EngineFrame?)]()
        var failures = [String: String]()
        var mismatches = [URL: (digest: String, stamp: FileStamp)]()
        var unsupported = Set<String>()
    }
    private nonisolated let cache = OSAllocatedUnfairLock(initialState: Cache())
    // Keep only the current decoded original alongside the reduced neighbours.
    // A section and its guides borrow this exact frame, including noise
    // reduction and repairs. Replacing the frame drops both in one step.
    private struct Original {
        let digest: String
        let frame: EngineFrame
        var fitOnly = false
        var section: (rect: CGRect, preview: PicturePreview)?
        var guides: NativeGuides?
        var light: PicturePreview?
    }
    private var original: Original?

    // A developed pan also belongs to one virtual copy and set of edits.
    private final class Pan {
        var source: Photo.RenderID?
        let edits: Edits
        let painted: CGImage?
        var scene = sg_scene()

        init(_ photo: Photo, painted: CGImage? = nil) {
            source = photo.renderID
            edits = photo.edits
            self.painted = painted
            if painted != nil { PhotoBudget.detail(from: 0, to: bytes) }
        }

        var bytes: UInt64 {
            if let painted { return UInt64(painted.bytesPerRow * painted.height) }
            return UInt64(scene.rect.width * scene.rect.height * 3 * MemoryLayout<Float>.stride)
        }

        deinit {
            let previous = bytes
            sg_scene_release(&scene)
            PhotoBudget.detail(from: previous, to: 0)
        }
    }
    private var pan: Pan?
    private var detailExpiry: Task<Void, Never>?
    private var underPressure = false

    package var hasPanDetail: Bool { pan?.source != nil && (pan?.scene.pixels != nil || pan?.painted != nil) }
    package var hasOriginal: Bool { original != nil }

    // Unmapping a large section on the detail queue delays live edits.
    // Drop its key now and free the pixels at the next settled request.
    package func invalidatePan() {
        if pan?.painted != nil { endPan() }
        else { pan?.source = nil }
    }

    package func endPan() {
        detailExpiry?.cancel()
        detailExpiry = nil
        pan = nil
    }

    // A burst of detail requests can straddle the start of an export.
    // Drop native samples but let the short-lived result serve those crops.
    func releaseNativeSamples() {
        original = nil
        finished = nil
        if detailExpiry == nil { endPan() }
    }

    private func expireDetail() {
        detailExpiry?.cancel()
        detailExpiry = Task {
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled { endPan() }
        }
    }

    package func memoryPressure(_ active: Bool) {
        underPressure = active
        reductions.memoryPressure(active)
        if active {
            endPan()
            // Native detail must still work if the drive has gone away.
            if original?.fitOnly == true { retainOnly(nil) }
        }
    }

    private struct Finished {
        let digest: String
        let size: CGSize
        let samples: PictureSamples
        var repaired: (record: RepairRecord, samples: PictureSamples)?
    }
    private var finished: Finished?

    // Compare, Navigator and thumbnails can share the last two Fit results.
    private var fits = [(source: Photo.RenderID, edits: Edits, image: CGImage)]()
    private var preparingGuides = false

    package func prepareGuides(_ photo: Photo, rect: CGRect, scene: Bool) async {
        guard photo.edits.masks?.limited != true, let frame = decoded(photo.digest), frame.suits(photo.edits), !Task.isCancelled, !preparingGuides else { return }
        preparingGuides = true
        defer { preparingGuides = false }
        if original?.guides?.rect != rect || original?.guides?.edits != photo.edits {
            original?.guides = nil
            let result = await NativeGuides.prepare(frame, edits: photo.edits, rect: rect, scene: scene)
            guard !Task.isCancelled, original?.frame === frame else { return }
            original?.guides = result
        }
        // Finite windows can answer a drag before the scene maps arrive.
        // A cancelled preparation resumes here on the next idle request.
        // At 200% the noise slider only needs the finite guides.
        if scene { await original?.guides?.complete() }
    }

    package func guidedImage(_ photo: Photo, rect: CGRect) throws -> CGImage? {
        guard photo.edits.masks?.limited != true, decoded(photo.digest)?.suits(photo.edits) == true, let guides = original?.guides, guides.rect == rect else { return nil }
        return try guides.image(photo.edits)
    }

    // The whole photo at Fit, whose light every glowing section shares.
    private func light(for photo: Photo) throws -> PicturePreview? {
        guard photo.edits.glow?.active == true, let whole = frame(photo) ?? ready(photo) else { return nil }
        if original?.light?.camera !== whole {
            original?.light = nil
            original?.light = try PicturePreview(whole)
        }
        return original?.light
    }

    // Navigator and histogram may still be rendering Fit on Imaging.
    // Draw the section on the original's serial queue, sharing the
    // thread-safe context and immutable pipelines of the visible frame.
    package func dragDetail(_ photo: Photo, rect: CGRect, over base: CanvasFrame) async throws -> CanvasFrame? {
        guard let source = decoded(photo.digest), max(rect.width, rect.height) <= 4096 else { return nil }
        // The first step of Noise cleans the mosaic. The picture stays until then.
        if source.needsBytes(photo.edits) {
            guard try await Self.stamp(photo) != nil else { return nil }
            let data = try await read(photo)
            guard decoded(photo.digest) === source else { return nil }
            try source.untouched().clean(for: photo.edits, data: data)
        }
        let changing = !source.holds(photo.edits)
        if changing && (source.repairs != nil || photo.edits.repairs != nil || photo.edits.glow?.active == true) { return nil }
        // Moving a repair changes only the pixels under it.
        let frame = changing || source.suits(photo.edits) ? source : try native(photo)
        if original?.section?.rect != rect { original?.section = (rect, try PicturePreview(frame, region: rect)) }
        // A single task can draw many frames before it yields. Release
        // temporary images and textures after each one, as at Fit.
        return try autoreleasepool {
            let glow = try light(for: photo)
            let image: CIImage
            var prepared: MaskSet?
            if let record = photo.edits.masks, record.limited {
                guard let maskGuide, maskGuide.matches(photo) else { return nil }
                prepared = try maskGuide.prepared(record)
            }
            if let live = try original?.section?.preview.section(photo.edits, light: glow, device: base.texture.device, prepared: prepared) {
                image = live
            } else if prepared != nil {
                return nil
            } else if let guides = original?.guides, guides.rect == rect, guides.camera === frame,
                      let live = try guides.texture(photo.edits, light: glow, device: base.texture.device) {
                image = live
            } else if changing {
                return nil
            } else if let tile = try guidedImage(photo, rect: rect) {
                image = CIImage(cgImage: tile)
            } else { return nil }
            try Task.checkCancellation()
            return try CanvasFrame(renderer: base.renderer, context: base.context, image: image)
        }
    }

    // The native photo stays available, even offline.
    func trimCaches(keeping photo: Photo?) {
        fits.removeAll { $0.source != photo?.renderID || $0.edits != photo?.edits }
        cache.withLock { cache in
            cache.frames.removeAll { held in photo.map { held.digest != $0.digest || !held.frame.draws($0.edits) } ?? true }
        }
    }

    package func retainOnly(_ digest: String?) {
        if original?.digest != digest { original = nil }
        if finished?.digest != digest { finished = nil }
        if digest == nil || pan?.source?.digest != digest { endPan() }
    }

    // A slider change cancels the old tile, but still needs the same
    // original. Let the zoom own its read until the photo changes.
    func prepareOriginal(_ photo: Photo, imaging: Imaging) async throws {
        try Task.checkCancellation()
        _ = try native(photo, .init(data: try await unread(photo), imaging: imaging))
    }

    /// Asks the drive apart from this actor, so that one that says nothing leaves it to the other photos.
    func open(_ photo: Photo, read: Bool) async throws -> (stamp: FileStamp, data: Data?)? {
        guard let stamp = try await Self.stamp(photo) else { return nil }
        return (stamp, read ? try await self.read(photo) : nil)
    }

    /// Nil if the original at hand is all that these edits need.
    private func unread(_ photo: Photo) async throws -> Data? {
        photo.isRaw && decoded(photo.digest)?.needsBytes(photo.edits) != false ? try await open(photo, read: true)?.data : nil
    }

    @concurrent package static func stamp(_ photo: Photo) async throws -> FileStamp? { try await photo.askStamp() }

    @concurrent nonisolated func read(_ photo: Photo, limit: Int? = nil, stamp: FileStamp? = nil) async throws -> Data {
        let raw = try await Imaging.originalBytes(photo, limit: limit ?? Imaging.originalLimit(photo.url))
        try verify(photo, raw, stamp: stamp)
        return raw
    }

    // Only a completed comparison can refuse a file. A failed read says nothing about its contents.
    nonisolated func verify(_ photo: Photo, _ raw: Data, stamp: FileStamp? = nil) throws {
        let digest = PreviewKey.hex(SHA256.hash(data: raw))
        try Task.checkCancellation()
        guard photo.matchesAcceptedBytes(raw, hash: digest) else {
            if let stamp { cache.withLock { $0.mismatches[photo.url] = (photo.digest, stamp) } }
            throw Failure.changedOriginal
        }
        checked(photo.url)
        if photo.isRaw { Imaging.recordBaseline(photo, raw) }
    }

    // A folder event alone (for instance a new sidecar) leaves the same refusal in place.
    package nonisolated func checked(_ url: URL, unless stamp: FileStamp? = nil) {
        cache.withLock {
            if let failed = $0.mismatches[url], failed.stamp != stamp { $0.mismatches[url] = nil }
        }
    }

    // Lend a matching native frame to one Fit draw. Never replace the
    // current photo or retain a second original for the brush.
    func paintedSource(_ photo: Photo, imaging: Imaging) throws -> EngineFrame? {
        guard let frame = decoded(photo.digest) else { return nil }
        if frame.suits(photo.edits) { return frame }
        // Each step of Noise in a painted mask needs another frame, but not another decode.
        guard let record = photo.edits.masks, photo.edits.masksNoise != 0, !frame.needsBytes(photo.edits) else { return nil }
        let masks = try maskGuide.flatMap { $0.matches(photo) ? try $0.prepared(record) : nil }
        return try frame.applying(photo.edits, .init(imaging: imaging, masks: masks))
    }

    // A brush may outlive the view. Check the file even on a hit, and let
    // the session retain the frame without changing the current zoom or pan.
    func brushSource(_ photo: Photo) async throws -> (frame: EngineFrame, data: Data) {
        let data = try await read(photo)
        if let original, original.digest == photo.digest { return (original.frame, data) }
        return (try EngineFrame(data), data)
    }

    // A speculative decode must never hold this actor while the next photo
    // waits. The canvas cancels on navigation, including during the read.
    package func prepareZoom(_ photo: Photo) async {
        guard !underPressure, original == nil, !Task.isCancelled,
              let size = frame(photo.digest)?.originalSize, size.width * size.height <= 65_000_000,
              let frame = try? await Self.openOriginal(photo, data: read(photo), applyingEdits: true),
              !Task.isCancelled, !underPressure, original == nil else { return }
        original = Original(digest: photo.digest, frame: frame)
    }

    /// Only a grid tile passes `imaging`. Nothing moves its sliders, so its cleaned mosaic can go at once.
    @concurrent private static func openOriginal(_ photo: Photo, data: Data, applyingEdits: Bool, imaging: Imaging? = nil,
                                                 behind first: EngineQueue? = nil) async throws -> EngineFrame {
        try Task.checkCancellation()
        let frame = try EngineFrame(data)
        try Task.checkCancellation()
        if let first, !PhotoBudget.idle { try await first.waitForSingleReader() }
        guard applyingEdits else { return frame }
        let edited = try frame.applying(photo.edits, .init(data: data, imaging: imaging))
        if imaging != nil { frame.dropCleaned() }
        return edited
    }

    private func decoded(_ digest: String) -> EngineFrame? {
        if let original, original.digest == digest { return original.frame }
        return nil
    }

    private func native(_ photo: Photo, keep: Bool = true, _ extra: EngineFrame.Extra = .init()) throws -> EngineFrame {
        if keep { retainOnly(photo.digest) }
        let frame: EngineFrame
        if let source = decoded(photo.digest) {
            if source.suits(photo.edits) {
                if keep { original?.fitOnly = false }
                return source
            }
            if keep { endPan() }
            frame = try source.applying(photo.edits, extra)
        } else {
            guard let data = extra.data else { throw Failure.unreadableOriginal }
            frame = try EngineFrame(data).applying(photo.edits, extra)
        }
        try Task.checkCancellation()
        if keep, frame.width * frame.height <= 65_000_000 { original = Original(digest: photo.digest, frame: frame) }
        return frame
    }

    // Keep full-size work on the original's queue. The visible canvas
    // can still answer a new drag from its reduced frame.
    func fit(_ photo: Photo, keep: Bool, imaging: Imaging, picture: CIImage?, grid: Bool = false) async throws -> CGImage? {
        try Task.checkCancellation()
        if let match = fits.last(where: { $0.source == photo.renderID && $0.edits == photo.edits }) {
            return match.image
        }
        guard photo.isRaw || photo.needsCropFit || (!grid && photo.needsSharpFit), let stamp = try await Self.stamp(photo) else { return nil }
        let image: CGImage
        if photo.isRaw {
            let frame: EngineFrame
            if grid {
                let data = decoded(photo.digest)?.needsBytes(photo.edits) == true ? try await read(photo) : nil
                if let held = decoded(photo.digest) {
                    frame = try held.applying(photo.edits, .init(data: data, imaging: imaging))
                } else {
                    let read = try await readForGrid(photo, imaging, stamp: stamp, refine: true)
                    frame = try await openForGrid(photo, imaging, read, refine: true)
                }
            } else {
                let data = decoded(photo.digest)?.needsBytes(photo.edits) != false ? try await read(photo) : nil
                frame = try native(photo, keep: keep, .init(data: data, imaging: imaging))
            }
            let result = grid ? try await gridFit(photo, frame, imaging) : try rawFit(photo, frame, imaging)
            guard let refined = result else { return nil }
            image = refined
        } else {
            if keep { retainOnly(photo.digest) }
            guard let space = Imaging.proPhotoSpace() else { throw Failure("Could not read the image.") }
            let crop: CGImage
            if let picture {
                crop = try imaging.develop(picture, edits: photo.edits, edge: 2048, nativeEdge: 0, format: .RGBA16, outputSpace: space)
                guard try await FileStamp.requireOriginal(photo.url) == stamp else { throw Failure.changedOriginal }
            } else {
                crop = try await imaging.exportFrame(photo, edge: 2048, format: .RGBA16, outputSpace: space).image
            }
            image = try photo.mayHaveAlpha
                ? Imaging.onWhite(imaging.context.convert(crop, format: .RGBA8, space: Imaging.rgb)) : crop
        }
        try Task.checkCancellation()
        if fits.count == 2 { fits.removeFirst() }
        fits.append((photo.renderID, photo.edits, image))
        return image
    }

    // Grid already owns a photo reservation. Its immutable camera frame
    // can finish while the queue prepares the next photo or answers a drag.
    @concurrent private nonisolated func gridFit(_ photo: Photo, _ frame: EngineFrame, _ imaging: Imaging) async throws -> CGImage? {
        try Task.checkCancellation()
        guard frame.needsFit || frame.noise.mix != nil || photo.needsCropFit else { return nil }
        return try rawFit(photo, frame, imaging)
    }

    private nonisolated func rawFit(_ photo: Photo, _ frame: EngineFrame, _ imaging: Imaging) throws -> CGImage {
        try Imaging.checkMemory(frame.width, frame.height, memory: imaging.memory)
        let masks = try imaging.brushMasks(photo.edits, on: frame)
        return try frame.image(photo.edits, edge: 2048, geometryOnly: false, prepared: masks)
    }

    package static let limit = 6

    /// The reduced frame with exactly these edits, or nil until it is ready. A mask
    /// limited to a range has its planes in `masks`, from the drag that moves it.
    nonisolated func frame(_ photo: Photo, masks: MaskSet? = nil) -> EngineFrame? {
        let edits = photo.edits
        guard let held = held(photo.digest, where: { $0.draws(edits) }) else { return nil }
        checked(photo.url)
        if held.frame.suits(edits) { return held.frame }
        if let drawn = held.drawn, drawn.suits(edits) { return drawn }
        guard let next = try? { () throws -> EngineFrame in
            let base = if let drawn = held.drawn?.whole, drawn.holds(edits) { drawn } else {
                try held.frame.stage(edits, masks: held.frame.holds(edits) ? nil : masks ?? Self.reducedMasks(edits, on: held.frame))
            }
            return try base.repaired(edits.repairs, previous: held.drawn)
        }() else { return nil }
        cache.withLock { cache in
            if let index = cache.frames.lastIndex(where: { $0.frame === held.frame }) { cache.frames[index].drawn = next }
        }
        return next
    }

    /// Whether `frame(photo)` can answer, without drawing anything. Good for all but the photo's Noise.
    nonisolated func ready(_ photo: Photo) -> EngineFrame? { held(photo.digest) { $0.draws(photo.edits) }?.frame }

    /// What stays on show without the original that Noise needs. Everything else is as edited.
    /// The filter after the profile comes close on a frame without Noise. One that holds some can't change it any more.
    nonisolated func standIn(_ photo: Photo) throws -> (frame: EngineFrame, source: Imaging.Preview.Source)? {
        let plain = held(photo.digest) { $0.plain(for: photo.edits) }
        guard let frame = (plain ?? held(photo.digest) { $0.colour == photo.edits.rawColour })?.frame else { return nil }
        return (try frame.whole.repaired(photo.edits.repairs), plain == nil ? .earlierNoise : .approximateNoise)
    }

    /// Paint follows Fit's own pixels during a drag, as in `Imaging.drawCanvas`.
    private nonisolated static func reducedMasks(_ edits: Edits, on frame: EngineFrame) throws -> MaskSet? {
        guard let record = edits.masks, edits.masksNoise != 0 else { return nil }
        guard !record.limited else { throw Failure("Could not match the mask to the original photo.") }
        return try BrushGuide(width: frame.width, height: frame.height, rgba: nil).prepared(record)
    }

    package nonisolated func frame(_ digest: String) -> EngineFrame? { held(digest) { _ in true }?.frame }

    private nonisolated func held(_ digest: String, where fits: (EngineFrame) -> Bool) -> (frame: EngineFrame, drawn: EngineFrame?)? {
        cache.withLockUnchecked { cache in
            guard let index = cache.frames.lastIndex(where: { $0.digest == digest && fits($0.frame) }) else { return nil }
            let entry = cache.frames.remove(at: index)
            cache.frames.append(entry)
            return (entry.frame, entry.drawn)
        }
    }

    nonisolated func recordFailure(_ reason: String?, for photo: Photo) {
        cache.withLock { $0.failures[photo.digest] = reason }
    }

    nonisolated func failure(_ digest: String) -> String? { cache.withLock { $0.failures[digest] } }
    nonisolated func readFailure(_ photo: Photo) -> String? {
        cache.withLock { $0.mismatches[photo.url]?.digest == photo.digest } ? Failure.changedOriginal.localizedDescription : nil
    }
    nonisolated func unsupported(_ digest: String) -> Bool { cache.withLock { $0.unsupported.contains(digest) } }

    /// While Noise is `moving`, Fit gets the stages for the next steps as well.
    func prepare(_ photo: Photo, imaging: Imaging, moving: Bool = false) async throws -> EngineState {
        // The original audit needs only the as-shot balance. It must not
        // replace another photo's open detail when a drive reconnects.
        if photo.pendingBalance { return try await reduce(photo, retain: .none).state }
        // On smaller Macs keep the unfiltered source and reduce directly
        // into Fit. Only native detail needs a second full-size plane.
        let keep = imaging.memory >= 16 << 30
        if !keep { retainOnly(photo.digest) }
        return try await reduce(photo, retain: keep ? .native : .fit, imaging: imaging, moving: moving).state
    }

    // Finish a tile that has already waited for stillness while we have
    // the original. Never hold it across the delay or evict Develop's.
    func prepareThumbnail(_ photo: Photo, imaging: Imaging, refine: Bool) async throws -> (EngineFrame?, CGImage?) {
        let result = try await reduce(photo, retain: .none, grid: imaging, refine: refine)
        let prepared = frame(photo) ?? result.frame
        guard let original = result.original,
              photo.hasEdits, !photo.pendingBalance, photo.edits.masks?.needsPlane != true,
              let fit = try await gridFit(photo, original, imaging) else { return (prepared, nil) }
        return (prepared, try imaging.gridImage(fit))
    }

    // A cold filmstrip read must not occupy the actor serving a zoomed drag.
    // Only the reduced frame comes back, leaving the open original in place.
    @concurrent private static func tile(_ photo: Photo, data: Data) async throws -> EngineFrame {
        try Task.checkCancellation()
        let source = try EngineFrame(data)
        try Task.checkCancellation()
        var plain = photo.edits
        plain.repairs = nil
        return try source.quickPreview(plain)
    }

    // PhotoBudget bounds the whole Grid. Keep the first decodes serial
    // while the shader library starts and on smaller Macs.
    private var unpacking = 0

    private func readForGrid(_ photo: Photo, _ imaging: Imaging, stamp: FileStamp?, refine: Bool) async throws -> (data: Data, first: EngineQueue?) {
        let data = try await read(photo, stamp: stamp)
        let pair = imaging.memory >= 16 << 30 && imaging.memory < 24 << 30
        while unpacking > 0 && (!refine || underPressure || imaging.memory < 16 << 30 ||
            pair && (unpacking >= 2 || !PhotoBudget.idle)) {
            try await Task.sleep(for: .milliseconds(16))
        }
        return (data, pair && unpacking == 1 ? self : nil)
    }

    private func openForGrid(_ photo: Photo, _ imaging: Imaging, _ read: (data: Data, first: EngineQueue?), refine: Bool) async throws -> EngineFrame {
        unpacking += 1
        defer { unpacking -= 1 }
        return try await Self.openOriginal(photo, data: read.data, applyingEdits: refine, imaging: imaging, behind: read.first)
    }

    // If a drag started during decode, finish one RAW before filtering the other.
    private var waitingForTurn = false

    private func waitForSingleReader() async throws {
        // When another reader has already replaced the first, both
        // remaining reads may have started second. Only one may wait.
        guard !waitingForTurn else { return }
        waitingForTurn = true
        defer { waitingForTurn = false }
        while unpacking > 1 && !PhotoBudget.idle {
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    // An immediate thumbnail and Fit both skip refinement. Only Fit may
    // keep the unfiltered frame for the first slider adjustment.
    private enum Retention { case none, fit, native }

    // Without either, Noise can wait: `frame` in the result may hold everything
    // but that. The canvas only ever gets what `frame(photo)` returns.
    private func reduce(_ photo: Photo, retain: Retention, imaging: Imaging? = nil, grid: Imaging? = nil, refine: Bool = false, moving: Bool = false) async throws
        -> (state: EngineState, original: EngineFrame?, frame: EngineFrame?) {
        try Task.checkCancellation()
        let quick = retain == .none && !refine
        func ready() -> EngineFrame? {
            self.ready(photo) ?? (quick ? held(photo.digest) { $0.plain(for: photo.edits) }?.frame : nil)
        }
        if let frame = ready() { return (.ready, nil, frame) }
        if unsupported(photo.digest), let reason = failure(photo.digest) { return (.failed(reason), nil, nil) }
        let stamp = try await Self.stamp(photo)
        // Without its drive, a photo that is open can still show everything but a first use of Noise.
        guard stamp != nil || decoded(photo.digest) != nil else { return (.offline, nil, nil) }
        if let stamp {
            checked(photo.url, unless: stamp)
            if let reason = readFailure(photo) { return (.failed(reason), nil, nil) }
        }
        let lacking = decoded(photo.digest)?.needsBytes(photo.edits) == true, away = stamp == nil && lacking
        if away, let plain = held(photo.digest, where: { $0.plain(for: photo.edits) }) { return (.offline, nil, plain.frame) }
        let moving = moving && photo.edits.cameraNoise.mix != nil
        var verified = false
        do {
            let full: EngineFrame?
            let frame: EngineFrame
            // A held decode can reduce directly. Avoid reading and hashing
            // the last saved setting on every pointer sample.
            var held = decoded(photo.digest)
            var data: Data?
            let quick = quick || away
            if !quick, lacking {
                data = try await read(photo, stamp: stamp)
                held = decoded(photo.digest)
                if let frame = ready() { return (.ready, nil, frame) }
            }
            if held == nil, !moving, let stamp, let stored = reductions.read(photo, stamp: stamp, quick: quick) {
                full = nil
                frame = stored
                if retain == .native { retainOnly(photo.digest) }
            } else if retain == .none, !refine, held == nil, original != nil, !underPressure, unpacking == 0 {
                full = nil
                let data = try await read(photo, stamp: stamp)
                verified = true
                if let frame = ready() { return (.ready, nil, frame) }
                unpacking += 1
                defer { unpacking -= 1 }
                frame = try await Self.tile(photo, data: data)
                try Task.checkCancellation()
                if let frame = ready() { return (.ready, nil, frame) }
                if let stamp { reductions.save(frame, for: photo, stamp: stamp) }
            } else {
                var plain = photo.edits
                plain.repairs = nil
                let source: EngineFrame
                if let held {
                    verified = true
                    source = refine && !quick ? try held.applying(photo.edits, .init(data: data, imaging: grid)) : held
                } else if let grid {
                    let read = try await readForGrid(photo, grid, stamp: stamp, refine: refine)
                    verified = true
                    // A reduction that arrived while queued can supply a quick tile, never Fit.
                    if !refine, let frame = ready() { return (.ready, nil, frame) }
                    source = try await openForGrid(photo, grid, read, refine: refine)
                    // The canvas may have prepared the same RAW during the read.
                    if let frame = ready() { return (.ready, refine ? source : nil, frame) }
                } else {
                    let bytes = try await Imaging.originalBytes(photo, limit: Imaging.originalLimit(photo.url))
                    if let frame = ready() { return (.ready, nil, frame) }
                    // The original on screen before goes first, so there are never two at full size.
                    if retain == .native { retainOnly(photo.digest) }
                    // Decode the same immutable bytes while checking the original.
                    // Publish neither a frame nor a decode error before verification.
                    async let verification: Void = verify(photo, bytes, stamp: stamp)
                    let opened = Result { try EngineFrame(bytes) }
                    try await verification
                    verified = true
                    try Task.checkCancellation()
                    if let frame = ready() { return (.ready, nil, frame) }
                    let camera = try opened.get()
                    data = bytes
                    source = retain == .native ? try camera.applying(photo.edits, .init(data: bytes, imaging: imaging)) : camera
                    if retain != .none, !underPressure, source.width * source.height <= 65_000_000 {
                        retainOnly(photo.digest)
                        original = Original(digest: photo.digest, frame: source, fitOnly: retain == .fit)
                    }
                }
                full = refine && !quick ? source : nil
                if quick { frame = try source.quickPreview(plain) }
                else if moving { frame = try source.staged(plain, data: data) }
                else { frame = try source.preview(plain, .init(data: data, imaging: grid ?? imaging)) }
                try Task.checkCancellation()
                // Only a fresh decode verified the digest against this file.
                if held == nil, let stamp { reductions.save(frame, for: photo, stamp: stamp) }
            }
            try Task.checkCancellation()
            cache.withLock { cache in
                // A failure stands until another attempt succeeds.
                cache.failures[photo.digest] = nil
                // Three stages are as large as three photos. Only the one on screen keeps them.
                cache.frames.removeAll { $0.frame.staged || frame.staged && $0.digest == photo.digest && $0.frame.colour == frame.colour }
                cache.mismatches[photo.url] = nil
                if cache.frames.count == Self.limit { cache.frames.removeFirst() }
                cache.frames.append((photo.digest, frame, nil))
            }
            return (away ? .offline : .ready, full, frame)
        } catch is CancellationError { throw CancellationError() }
        catch let error as Unfinished { return (.failed(error.localizedDescription), nil, nil) }
        catch {
            try Task.checkCancellation()
            if verified {
                cache.withLock {
                    $0.failures[photo.digest] = error.localizedDescription
                    if error is UnsupportedByEngine { $0.unsupported.insert(photo.digest) }
                }
            }
            return (.failed(error.localizedDescription), nil, nil)
        }
    }
}

extension Imaging {
    // Apply exposure before the camera curve, and white balance and B&W Mix
    // while the RAW colours are still available.
    static func baked(_ edits: Edits) -> Edits {
        var saved = Edits()
        saved.profile = edits.profile
        // The proxy already carries the print. Both layers of grain must
        // wait for the final crop and display size.
        if var film = edits.profile.film {
            film.grain = 0
            saved.profile = .film(film)
        }
        saved.white = edits.white
        saved.exposure = edits.exposure
        if let whites = edits.basic?.whites, whites != 0 {
            var basic = saved.basic ?? BasicEdits()
            basic.whites = whites
            saved.basic = basic
        }
        saved.repairs = edits.repairs
        // The camera response depends on the noise reduction amounts.
        if let detail = edits.finishing, detail.luminance != 0 || detail.chroma != 0 {
            saved.apply(edits, groups: [.luminanceNoise, .colorNoise])
        }
        if edits.profile.isMonochrome, let mix = edits.colour?.grayMixer {
            var colour = ColourEdits()
            colour.grayMixer = mix
            saved.colour = colour
        }
        return saved
    }

    static func balanceKey(_ saved: Edits) -> String {
        func tenths(_ values: [Double]) -> String { values.map { "_\(Int(($0 * 10).rounded()))" }.joined() }
        let white = saved.white.map { "white" + tenths([$0.temperature, $0.tint]) } ?? "asshot"
        let mix = saved.colour?.grayMixer.map { bands in "_mix" + tenths(ColourEdits.names.map { bands[$0] ?? 0 }) } ?? ""
        return white + mix
    }

    static func engineKey(_ photo: Photo) throws -> PreviewKey {
        let saved = Self.baked(photo.edits)
        if photo.renderingVersion >= 4 {
            // Hash exactly the edits used to draw this preview, including
            // fractional white balance and B&W Mix in a stable band order.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let digest = SHA256.hash(data: try encoder.encode(saved))
            return key(photo, "raw_" + PreviewKey.hex(digest))
        }
        // Older offline previews are still shown as out of date.
        if saved.finishing != nil { return key(photo, "raw_" + (try PreviewKey.picture(saved))) }
        let whites = saved.basic?.whites ?? 0
        let curve = whites == 0 ? "" : "_whites\(whites.bitPattern)"
        let exposure = saved.exposure == 0 ? "" : "_ev\(saved.exposure.bitPattern)"
        return key(photo, saved.profile.rawValue + "_" + balanceKey(saved) + exposure + curve)
    }

    // The saved picture to draw from. A noisy photo may only have the grid's so far.
    package nonisolated func engineProxy(_ photo: Photo) -> URL? {
        guard let key = try? Self.engineKey(photo), !Self.exists(file(key)),
              let quick = quickProxy(photo), Self.exists(quick) else { return try? file(Self.engineKey(photo)) }
        return quick
    }

    package nonisolated func availableProxy(_ photo: Photo) async -> URL? {
        if let proxy = engineProxy(photo), Self.exists(proxy) { return proxy }
        return await loupeProxy(photo)
    }

    private nonisolated func loupeProxy(_ photo: Photo) async -> URL? { try? await savedFile(Self.engineKey(photo), of: photo) }

    private nonisolated func quickProxy(_ photo: Photo) -> URL? {
        (try? Self.engineKey(photo)).flatMap { file(Self.key(photo, "quick_" + $0.picture)) }
    }

    package nonisolated func prepareEngine(_ photo: Photo) async throws -> EngineState {
        try await withPhoto(photo, .screen) {
            try Task.checkCancellation()
            return try await engine.prepare(photo, imaging: self)
        }
    }

    package nonisolated func hasEngineFrame(_ photo: Photo) -> Bool { engine.ready(photo) != nil }

    // Why nothing can be drawn for this photo.
    package nonisolated func engineFailure(_ photo: Photo) -> String? {
        // After Undo the frame from before may be there again.
        guard photo.isRaw, let reason = engine.failure(photo.digest), !hasEngineFrame(photo) else { return nil }
        return reason
    }

    package func showsProfile(_ photo: Photo) -> Bool {
        !photo.isRaw || engine.frame(photo) != nil ||
            engineProxy(photo).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    // Every engine call writes 16-bit ProPhoto RGB at the size the edits ask for.
    static func engineImage(_ width: Int, _ height: Int, _ develop: UnsafePointer<sg_develop_settings>,
                            alpha: Bool = false,
                            _ draw: (UnsafeMutableBufferPointer<UInt16>, Int, Int) throws -> Int32) throws -> CGImage {
        var w = 0, h = 0
        guard sg_develop_size(width, height, develop, &w, &h) == 0 else { throw Failure("Could not apply these settings.") }
        // A full-size RGB16 output can leave hundreds of MB in the
        // allocator between exports. Give its pages back with the image.
        let count = w * h * 8
        var pixels = try Data(bytesNoCopy: allocatePages(count), count: count, deallocator: .unmap)
        let status = try pixels.withUnsafeMutableBytes { try draw($0.bindMemory(to: UInt16.self), w, h) }
        if status == 9 { throw CancellationError() }
        guard status == 0 else { throw Failure("Could not apply these settings (\(status)).") }
        return try wrapCameraRGB16(pixels, width: w, height: h, proPhoto: true, alpha: alpha)
    }

    // Large pictures stop between steps. A preview takes milliseconds, and the
    // next one reuses its work.
    static func cancelled(_ width: Int, _ height: Int) -> (@convention(c) () -> Bool)? {
        max(width, height) > 2048 ? { Task.isCancelled } : nil
    }

    // The engine works on whole pictures. Say so before it asks for more memory
    // than the Mac has, since a failed allocation would close the app.
    func checkMemory(_ width: Int, _ height: Int) throws { try Self.checkMemory(width, height, memory: memory) }

    static func checkMemory(_ width: Int, _ height: Int, memory: UInt64) throws {
        let pixels = Double(width) * Double(height)
        guard pixels <= Double(PhotoBudget.maximumPixels(memory)) else {
            let needed = pixels * Self.bytesPerPixel
            throw Failure("This photo is too large to edit on this Mac. It needs about \(Int((needed / 1e9).rounded(.up))) GB of memory.")
        }
    }

    package nonisolated func needsFit(_ photo: Photo, prepared: EngineFrame? = nil, canvas: Bool = false) -> Bool {
        guard photo.edits.masks?.needsOriginal != true, !photo.needsDetails, !photo.pendingBalance else { return false }
        // Only the resting canvas and its histogram need the original for sharpening.
        if photo.needsCropFit || (canvas && photo.needsSharpFit) { return true }
        guard photo.isRaw else { return false }
        if let frame = prepared ?? engine.frame(photo) { return frame.needsFit || !frame.holds(photo.edits) }
        return sg_raw_needs_fit(nil, photo.cameraSettings.iso ?? 0) || photo.format != "RAF" && photo.edits.cameraNoise.mix != nil
    }

    package func settledCanvas(_ photo: Photo, over base: CanvasFrame, main: Bool) async throws -> CanvasFrame? {
        try await withPhoto(photo, .screen, bytesPerPixel: 48) {
            guard base.source == .rendered, let image = try await engine.fit(photo, keep: main, imaging: self, picture: activeOriginal(photo)) else { return nil }
            try Task.checkCancellation()
            return try CanvasFrame(renderer: base.renderer, context: context, image: CIImage(cgImage: image),
                                   nativeSize: base.nativeSize)
        }
    }

    /// The finished picture for the grid. Nil if the original is away.
    package func settledThumbnail(_ photo: Photo, revision: Int = 0, after quick: Preview) async throws -> Preview? {
        let key = try requestTile(photo)
        return try await drawTile(photo, key: key, revision: revision, fit: true) { _ in
            try Task.checkCancellation()
            let image = try await engine.fit(photo, keep: false, imaging: self, picture: activeOriginal(photo), grid: true)
            try Task.checkCancellation()
            // `needsFit` goes by the ISO alone until the original is open. Many cameras need nothing finer at that ISO.
            if image == nil, await originalIsAway(photo) { return nil }
            let preview = settle(try image.map { Preview(try gridImage($0)) } ?? quick, for: photo)
            keepTile(preview, for: photo, key: key)
            return preview
        }
    }

    nonisolated func gridImage(_ image: CGImage) throws -> CGImage {
        try develop(CIImage(cgImage: image), edits: Edits(), edge: 640,
                    nativeEdge: max(image.width, image.height), geometryOnly: true)
    }

    nonisolated func develop(_ frame: EngineFrame, edits: Edits, edge: Int, geometryOnly: Bool = false,
                             prepared: MaskSet? = nil) throws -> CGImage {
        try Task.checkCancellation()
        try Self.checkMemory(frame.width, frame.height, memory: memory)
        let prepared = try geometryOnly ? nil : prepared ?? brushMasks(edits, on: frame)
        let image = try frame.image(edits, edge: edge, geometryOnly: geometryOnly, prepared: prepared)
        try Task.checkCancellation()
        return try context.convert(image, format: .RGBA8, space: Self.rgb)
    }

    // The same edits on a finished RGB picture. Its native edge tells the engine
    // how large the original is.
    package nonisolated func develop(_ picture: CIImage, edits: Edits, edge: Int, nativeEdge: Int, geometryOnly: Bool = false,
                 format: CIFormat = .RGBA8, outputSpace: CGColorSpace = Imaging.rgb, profileApplied: Bool = false) throws -> CGImage {
        try Task.checkCancellation()
        let width = Int(picture.extent.width), height = Int(picture.extent.height)
        try Self.checkMemory(width, height, memory: memory)
        let image = try autoreleasepool {
            let prepared = try geometryOnly ? nil : brushMasks(edits, width, height) { picture }
            return try edits.withEngineSettings(edge: edge, geometryOnly: geometryOnly, profileApplied: profileApplied, prepared: prepared) { develop in
                try (geometryOnly ? Edits() : edits).withPictureSettings(develop) { settings in
                    settings.cancelled = Self.cancelled(width, height)
                    return try Self.engineImage(width, height, develop, alpha: true) { output, w, h in
                        // The last stage writes only after all input reads, including
                        // alpha and a possible Metal retry. Reuse the full-size pages.
                        guard let target = output.baseAddress else { return 2 }
                        let temporary = width * height > w * h ? try PictureSamples(width: width, height: height) : nil
                        defer { withExtendedLifetime(temporary) {} }
                        let source = temporary?.pixels ?? target
                        try renderProPhoto(picture, width, source)
                        try edits.repairs?.apply(to: source, width: width, height: height, nativeEdge: nativeEdge)
                        return sg_rgb_look(source, width, height, max(nativeEdge, width, height), &settings, target, w, h)
                    }
                }
            }
        }
        try Task.checkCancellation()
        return try context.convert(image, format: format, space: outputSpace)
    }

    // Colour management in and out. Core Image changes nothing else here.
    nonisolated func proPhoto(_ picture: CIImage, _ width: Int, _ height: Int) throws -> [UInt16] {
        try [UInt16](unsafeUninitializedCapacity: width * height * 4) { pixels, count in
            guard let address = pixels.baseAddress else { throw Failure("Could not read the image.") }
            try renderProPhoto(picture, width, address)
            count = pixels.count
        }
    }

    nonisolated func renderProPhoto(_ picture: CIImage, _ width: Int, _ address: UnsafeMutablePointer<UInt16>) throws {
        guard let space = Self.proPhotoSpace() else { throw Failure("Could not read the image.") }
        // Core Image also allocates a conversion target. Bound it on smaller
        // Macs. Core Image counts from the bottom, the samples from the top.
        let height = Int(picture.extent.height)
        let rows = memory < 16 << 30 && width * height > 2048 * 2048 ? 256 : max(1, height)
        for y in stride(from: 0, to: height, by: rows) {
            try Task.checkCancellation()
            var box = picture.extent
            box.size.height = CGFloat(min(rows, height - y))
            box.origin.y = picture.extent.maxY - CGFloat(y) - box.height
            context.render(picture, toBitmap: address + y * width * 4, rowBytes: width * 8, bounds: box, format: .RGBA16, colorSpace: space)
        }
    }

    // Before and After asks for the unedited picture too, so that one replaces nothing.
    package nonisolated func show(_ file: URL, for photo: Photo, new: Bool = false) {
        var before = photo
        before.edits = photo.initialEdits
        guard let key = try? Self.engineKey(photo), let unedited = try? Self.engineKey(before), key != unedited else { return }
        // Add shows a photo before it saves the unedited picture, and Stop can prevent
        // that. Undo on a lost drive needs it, so until then nothing goes.
        let safe = Self.exists(engineProxy(before)) || Self.exists(previousRAWFile(unedited))
        saved.show(file, for: photo, new: new, replacing: safe)
    }

    // A batch edit may reach the grid before a photo has opened in Develop.
    func engineProxyPreview(_ photo: Photo, edge: Int, geometryOnly: Bool, prepared reduction: EngineFrame?) async throws -> CGImage? {
        guard let own = await loupeProxy(photo), let ready = await availableProxy(photo) else { return nil }
        let edits = photo.edits, loupe = edge == 2048
        let proxyEdge = edits.needsDetail ? 2048 : edge
        func saved(_ data: Data) -> CGImage? {
            Self.previewSource(data).flatMap { Self.thumbnail($0, edge: proxyEdge) }
        }
        var proxy = Self.read(loupe ? own : ready, edge: proxyEdge)
        if proxy != nil { show(loupe ? own : ready, for: photo) }
        if proxy == nil {
            // Masks come after the saved picture, also when they use Noise.
            let neutral = Self.baked(edits)
            let frame: EngineFrame, prepared = (reduction ?? engine.frame(photo)).flatMap { $0.noise.mix?.masks ?? 0 == 0 ? $0 : nil }
            if let prepared {
                frame = prepared
            } else {
                // A grid cell has no pending Develop frame to replace an As Shot stand-in.
                let needsWhite = edge == 640 && edits.white != nil
                guard photo.rendering?.earlier != nil || edits.profile.film != nil || needsWhite || edits.exposure != 0 || (edits.basic?.whites ?? 0) != 0 ||
                      (edits.finishing?.luminance ?? 0) != 0 || (edits.finishing?.chroma ?? 0) != 0 || edits.repairs != nil,
                      let stamp = try? await photo.askStamp(), !stamp.placeholder else { return nil }
                let data = try await engine.read(photo), camera = try EngineFrame(data)
                frame = try loupe ? camera.forLoupe(neutral, .init(data: data)) : camera.quickPreview(neutral)
            }
            let rendered: CGImage
            // Use the same reduced RAW as Develop. Don't hold the first
            // visible tile behind shader compilation at launch.
            if edge == 640, photo.hasEdits, frame.nativeEdge > 2048,
               sg_metal_ready(), let device = MTLCreateSystemDefaultDevice() {
                rendered = try autoreleasepool {
                    let picture = try PicturePreview(frame).render(neutral, edge: 0, device: device)
                    guard let image = context.createCGImage(picture, from: picture.extent, format: .RGBA8, colorSpace: Self.rgb) else {
                        throw Failure("Could not draw the preview.")
                    }
                    return image
                }
            } else {
                rendered = try develop(frame, edits: neutral, edge: 2048)
            }
            let data = try jpeg(rendered, quality: 0.94)
            // Reducing a noisy RAW first takes less than half the time and is good
            // enough for the grid. Loupe only borrows that picture while offline.
            let exact = frame.holds(neutral) && (!frame.needsFit || (loupe && prepared == nil))
            if let file = exact ? own : photo.hasEdits ? quickProxy(photo) : nil,
               (try? self.saved.write(data, to: file)) != nil {
                show(file, for: photo, new: true)
            }
            if edge == 640, !geometryOnly, !photo.hasEdits,
               let small = try? saveThumbnail(rendered, for: photo),
               let image = saved(small) { return image }
            proxy = saved(data)
        }
        guard let proxy else { return nil }
        // Add and Copy have already rendered the default picture for Grid.
        if edge == 640, !geometryOnly, !photo.hasEdits { return proxy }
        return try developProxy(proxy, photo: photo, edge: edge, geometryOnly: geometryOnly)
    }

    nonisolated func developProxy(_ proxy: CGImage, photo: Photo, edge: Int, geometryOnly: Bool) throws -> CGImage {
        var edits = photo.edits
        // Do not apply the RAW adjustments a second time.
        edits.exposure = 0
        edits.basic?.whites = 0
        edits.finishing?.luminance = 0
        edits.finishing?.chroma = 0
        edits.repairs = nil
        edits.warmth = 0
        edits.tint = nil
        edits.colour?.grayMixer = nil
        return try develop(CIImage(cgImage: proxy), edits: edits, edge: edge, nativeEdge: max(photo.width, photo.height), geometryOnly: geometryOnly, profileApplied: true)
    }
}

extension EngineQueue {
    // Serial with decode, separate from the preview actor. New pointer
    // samples can keep moving the last drawable while a region is in flight.
    func region(_ photo: Photo, rect: CGRect, imaging: Imaging, panning: Bool) async throws -> CGImage? {
        try Task.checkCancellation()
        let data = photo.edits.masks?.book == nil ? try await unread(photo) : nil
        retainOnly(photo.digest)
        if let pan, pan.source != photo.renderID || pan.edits != photo.edits || pan.edits.masks?.book !== photo.edits.masks?.book {
            endPan()
        }
        // With the original guide, native detail can read the same limit
        // planes as Fit. A crop must not retain the entire finished image.
        var prepared: MaskSet?
        if photo.isRaw, let masks = photo.edits.masks, masks.limited, masks.book == nil,
           let maskGuide, maskGuide.matches(photo) {
            if decoded(photo.digest) != nil, try Imaging.digest(photo.url) != photo.digest {
                endPan()
                throw Failure.changedOriginal
            }
            prepared = try maskGuide.prepared(masks)
        } else if let masks = photo.edits.masks, masks.needsPlane {
            if panning || masks.limited, let image = pan?.painted {
                do {
                    let digest = try await PhotoBudget.reading(photo.url) { try Imaging.digest(photo.url) }
                    if digest != photo.digest {
                        let stamp = try await FileStamp.requireOriginal(photo.url)
                        guard try await stamp.identity(photo.url, of: photo, digest: digest) == .same else { throw Failure.changedOriginal }
                    }
                } catch {
                    endPan()
                    throw error
                }
                if detailExpiry != nil { expireDetail() }
                return image.cropping(to: rect)
            }
            endPan()
            let image = try await imaging.exportFrame(photo, edge: 0, format: .RGBA16, outputSpace: Imaging.proPhotoSpace() ?? Imaging.rgb).image
            try Task.checkCancellation()
            let keep = panning && imaging.memory >= 24 << 30
            if keep || masks.limited, !underPressure, image.width * image.height <= 65_000_000 {
                pan = Pan(photo, painted: image)
                if !keep { expireDetail() }
            }
            return image.cropping(to: rect)
        }
        let camera: EngineFrame?
        let size: CGSize
        if photo.isRaw {
            let source = try native(photo, .init(data: data, imaging: imaging, masks: prepared))
            camera = source
            size = source.originalSize
        } else {
            camera = nil
            if finished == nil {
                guard let stamp = try? await photo.askStamp(), !stamp.placeholder else { return nil }
                let decoded: CIImage
                if let picture = await imaging.activeOriginal(photo) {
                    guard try await stamp.originalDigest(photo.url) == photo.digest else { throw Failure.changedOriginal }
                    decoded = picture
                } else { decoded = try await imaging.decodePicture(photo) }
                let dimensions = decoded.extent.size
                let samples = try PictureSamples(width: Int(dimensions.width), height: Int(dimensions.height))
                try imaging.renderProPhoto(decoded, Int(dimensions.width), samples.pixels)
                try Task.checkCancellation()
                guard try await stamp.recheckOriginal(photo.url, digest: photo.digest) != nil else { throw Failure.changedOriginal }
                retainOnly(photo.digest)
                if pan?.edits != photo.edits { endPan() }
                finished = Finished(digest: photo.digest, size: dimensions, samples: samples)
            }
            guard let samples = finished?.samples, let dimensions = finished?.size else { return nil }
            size = dimensions
            if photo.edits.repairs != finished?.repaired?.record {
                finished?.repaired = nil
                if let record = photo.edits.repairs {
                    finished?.repaired = (record, try samples.repairing(record, width: Int(size.width), height: Int(size.height)))
                }
            }
        }
        let w = Int(size.width), h = Int(size.height)
        // Up to 195 MB at 16 GiB. With more headroom keep an already
        // developed original (up to 780 MB) instead of copying a quarter.
        if panning, !underPressure, imaging.memory >= 16 << 30,
           w * h <= 65_000_000, pan == nil {
            pan = Pan(photo)
            pan?.scene.whole = imaging.memory >= 24 << 30
        }
        let box = sg_region(x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height))
        var pixels = Data(count: box.width * box.height * 8)
        let result = try photo.edits.withEngineSettings(edge: 0, raw: camera != nil, mixed: camera?.noise.mix != nil, prepared: prepared) { develop in
            pixels.withUnsafeMutableBytes { buffer in
                let target = buffer.bindMemory(to: UInt16.self).baseAddress
                let samples = finished?.repaired?.samples ?? finished?.samples
                func draw(_ scene: UnsafeMutablePointer<sg_scene>?) -> Int32 {
                    if let camera {
                        var raw = camera.settings(photo.edits)
                        raw.develop = develop
                        let maps = original?.guides.flatMap { $0.camera === camera && $0.edits == photo.edits ? $0 : nil }
                        return withExtendedLifetime(maps) {
                            sg_native_region(camera.handle, &raw, nil, nil, w, h, box, target, scene, maps?.handle)
                        }
                    }
                    guard let samples else { return 1 }
                    return photo.edits.withPictureSettings(develop) { settings in
                        settings.cancelled = Imaging.cancelled(w, h)
                        return sg_native_region(nil, nil, samples.pixels, &settings, w, h, box, target, scene, nil)
                    }
                }
                if panning, let pan {
                    let previous = pan.bytes
                    defer { PhotoBudget.detail(from: previous, to: pan.bytes) }
                    return draw(&pan.scene)
                }
                return draw(nil)
            }
        }
        try Task.checkCancellation()
        guard result == 0 else { throw Failure("Could not draw the full-size detail (\(result)).") }
        return try Imaging.wrapCameraRGB16(pixels, width: box.width, height: box.height, proPhoto: true, alpha: camera == nil)
    }
}

extension CIContext {
    func convert(_ picture: CGImage, format: CIFormat, space: CGColorSpace) throws -> CGImage {
        // Both RAW and finished pictures already have the same ProPhoto16
        // codes as the native view. An extra conversion rounds the shadows.
        if format == .RGBA16 && space == picture.colorSpace { return picture }
        let image = CIImage(cgImage: picture)
        guard let result = createCGImage(image, from: image.extent, format: format, colorSpace: space) else {
            throw Failure("Could not create the image.")
        }
        return result
    }
}
