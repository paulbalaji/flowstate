import CoreImage
import CryptoKit
import GrainZig
import ImageIO
import Metal
import os
import UniformTypeIdentifiers

package struct ExportApp: Sendable, Codable, Hashable {
    package let identifier: String
    package let path: String

    package init(identifier: String, path: String) {
        self.identifier = identifier
        self.path = path
    }
}

package enum AfterExport: Sendable, Codable, Hashable {
    case nothing, finder, application(ExportApp)
}

package struct ExportOptions: Sendable, Codable, Equatable {
    package var conflict = ExportConflict.skip
    package var afterExport: AfterExport?
    package var action: AfterExport { afterExport ?? .nothing }
    package var format = ExportFormat.jpeg
    package var includeCredit = false
    package var longEdge = 0
    // TIFF only. JPEGs are always sRGB.
    package var space = ExportSpace.proPhoto
    package var quality = 0.8
    package var maxJPEGBytes: Int?
    package var prefix = ""
    package var startNumber = 1
    package var padSequence = true
    package init() {}

    package static func byteLimit(kilobytes: Int) -> Int? {
        let bytes = sg_delivery_bytes(Int64(kilobytes))
        return bytes > 0 ? Int(bytes) : nil
    }
}

extension Photo {
    var canPreviewInLoupe: Bool {
        !needsDetails && !hasEdits && (isRaw || format == "JPG" || format == "JPEG")
    }

    package func retryPreviewOnReconnect(edge: Int, original: Bool = false) -> Bool { isRaw }

    var mayHaveAlpha: Bool { ["HEIC", "PNG", "TIF", "TIFF"].contains(format) }

    // Sharpening after reduction misses edges that affect the average at Fit.
    var needsSharpFit: Bool { max(width, height) > 2048 && edits.sharpens }

    var needsCropFit: Bool {
        max(width, height) > 2048 && (edits.framing != nil || edits.crop != .original)
    }

    package func needsRawPreview(edge: Int) -> Bool {
        isRaw && (edge == 2048 || edge == 512 || edge == 256)
    }
}

extension Edits {
    var needsDetail: Bool { repairs != nil || framing != nil || crop.ratio != nil || (finishing?.grain ?? 0) > 0 }
}

extension MaskRecord {
    // Every picture with these is drawn from the original, so Fit is sharp from the start.
    var needsOriginal: Bool { limited || book != nil && (!hasSubject || book?.guided == true) }
}

package actor Imaging {
    private var livePicture: PicturePreview?
    weak var activeGuide: BrushGuide?
    private nonisolated let exportRender: ExportRender?
    private var dragGuide: BrushGuide? {
        didSet {
            guard oldValue !== dragGuide else { return }
            oldValue?.trackLimits(false)
            dragGuide?.trackLimits(true)
        }
    }
    private let requestedDrag = OSAllocatedUnfairLock<String?>(initialState: nil)
    private var brushDrag: String?
    private var brushInput: (frame: EngineFrame, record: MaskRecord, masks: MaskSet)?

    // Publish before SwiftUI can request the first frame. A separate task can
    // arrive after Fit has already cached a full render for the whole drag.
    package nonisolated func trackBrushDrag(_ digest: String?) {
        requestedDrag.withLock { $0 = digest }
        if digest == nil { Task { await updateBrushDrag() } }
    }

    private func stopBrushDrag() {
        requestedDrag.withLock { $0 = nil }
        updateBrushDrag()
    }

    private func updateBrushDrag() {
        let digest = requestedDrag.withLock { $0 }
        guard digest != brushDrag else { return }
        brushDrag = digest
        dragGuide = digest != nil && activeGuide?.digest == digest ? activeGuide : nil
        brushInput = nil
    }

    private var canvasRenderer: CanvasFrame.Renderer?
    private var lastCanvas: (source: Photo.RenderID, revision: Int, edits: Edits, scrubbing: Bool, frame: CanvasFrame)?
    private var paintedRAW: (source: Photo.RenderID, url: URL, stamp: FileStamp)?
    private var paintedFit: PaintedFit?
    var paintedMaskOwner: ObjectIdentifier? { paintedFit.map { ObjectIdentifier($0.owner) } }

    // The brush heads can survive the end of the drag without keeping the
    // Metal working buffers alive during a full-size redraw.
    private final class PaintedFit {
        let source: Photo.RenderID
        let turns: Int
        let width, height: UInt32
        let owner: MaskSet
        let bytes: UInt64

        init(photo: Photo, width: UInt32, height: UInt32, owner: MaskSet, bytes: UInt64) {
            source = photo.renderID
            turns = photo.edits.turns
            (self.width, self.height) = (width, height)
            self.owner = owner
            self.bytes = bytes
            PhotoBudget.detail(from: 0, to: bytes)
        }

        deinit { PhotoBudget.detail(from: bytes, to: 0) }

        func matches(_ photo: Photo) -> Bool {
            guard source == photo.renderID, turns == photo.edits.turns, !photo.edits.cropped,
                  let record = photo.edits.masks, !record.limited, !record.incomplete, let book = record.book else { return false }
            return sg_brush_fit_matches(owner.handle, book.handle)
        }
    }

    private func paintedMask(_ record: MaskRecord, photo: Photo, picture: PicturePreview,
                             guide: () throws -> BrushGuide?) throws -> MaskSet? {
        guard !record.incomplete, !record.limited, let book = record.book else { return nil }
        let set = try MaskSet(record)
        let w = UInt32(picture.width), h = UInt32(picture.height)
        if let paintedFit, paintedFit.matches(photo), paintedFit.width == w, paintedFit.height == h {
            guard sg_brush_borrow_fit(set.handle, paintedFit.owner.handle) else { return nil }
            return set
        }
        paintedFit = nil
        let bytes = sg_brush_fit_bytes(book.handle, w, h)
        guard bytes <= 64 << 20, let source = try guide() else { return nil }
        guard source.withPixels({ sg_brush_bind_fit(set.handle, book.handle, w, h, UInt32(source.width), UInt32(source.height), $0) }) else {
            throw Failure("Could not draw the saved masks.")
        }
        paintedFit = PaintedFit(photo: photo, width: w, height: h, owner: set, bytes: bytes)
        return set
    }

    // A visible surface checks the stamp and withdraws the frame if it
    // changed. Other callers check the drive before using the cached input.
    private func paintedRAWStamp(_ photo: Photo, onScreen: Bool) async throws -> FileStamp? {
        let checked = paintedRAW.flatMap { $0.source == photo.renderID && $0.url == photo.url ? $0.stamp : nil }
        if onScreen, let checked { return checked }
        guard let stamp = try await photo.askStamp() else { return nil }
        if checked == stamp { return stamp }
        _ = try await engine.read(photo, stamp: stamp)
        guard let current = try await stamp.recheckOriginal(photo.url, digest: photo.digest) else { throw Failure.changedOriginal }
        try Task.checkCancellation()
        paintedRAW = (photo.renderID, photo.url, current)
        return current
    }

    // Grid can reuse the finished Fit texture without keeping the buffers
    // used to recompute it on every slider change.
    package func returnToGrid() async {
        PhotoBudget.returnToGrid(self)
        stopBrushDrag()
        await engine.retainOnly(nil)
        guard !Task.isCancelled else { return }
        discardFocus()
        livePicture = nil
        paintedFit = nil
        paintedRAW = nil
        activePicture = nil
        previousPicture = nil
        activePreview = nil
        context.clearCaches()
    }

    // The visible canvas and detail tile own their pixels. A later pan
    // can read the native samples again after a large export.
    func releaseNativeSamples() async {
        stopBrushDrag()
        paintedFit = nil
        paintedRAW = nil
        activePicture?.original = nil
        await engine.releaseNativeSamples()
        context.clearCaches()
    }

    func releasePaintedFit() {
        if let paintedFit {
            if activePicture?.digest == paintedFit.source.digest { activePicture?.original = nil }
            self.paintedFit = nil
            livePicture = nil
            context.clearCaches()
        }
        paintedRAW = nil
    }

    package func trimCaches(keeping photo: Photo?) async {
        stopBrushDrag()
        paintedFit = nil
        paintedRAW = nil
        frames.withLock { cache in
            cache = cache.mapValues { frames in
                frames.filter { $0.source.digest == photo?.digest && $0.edits == photo?.edits }
            }
        }
        if lastCanvas?.source != photo?.renderID { lastCanvas = nil }
        if activePicture?.digest != photo?.digest { activePicture = nil }
        previousPicture = nil
        activePreview = nil
        listing = nil
        savedPictures.removeAll()
        context.clearCaches()
        await engine.trimCaches(keeping: photo)
    }

    package func canvas(_ photo: Photo, revision: Int, scrubbing: Bool = false) async throws -> CanvasFrame {
        try await canvas(photo, revision: revision, scrubbing: scrubbing, onScreen: false).0
    }

    // Only a surface can withdraw a provisional frame when the drive answers.
    package func canvas(_ photo: Photo, revision: Int, scrubbing: Bool, onScreen: Bool) async throws -> (CanvasFrame, FileStamp?) {
        // Add assigns a temporary identity until the original has been checked.
        let photo = photo.needsDetails ? try await admitReference(photo, priority: .screen).restoringChanges(from: photo) : photo
        if let reason = photo.edits.masks?.brushFailure { throw Failure(reason) }
        return try await withCanvas(photo, interactive: scrubbing) {
            try await drawCanvas(photo, revision: revision, scrubbing: scrubbing, onScreen: onScreen)
        }
    }

    private func drawCanvas(_ photo: Photo, revision: Int, scrubbing: Bool, onScreen: Bool) async throws -> (CanvasFrame, FileStamp?) {
        let masks = photo.edits.masks
        if paintedFit?.matches(photo) == false { paintedFit = nil }
        if paintedRAW?.source != photo.renderID { paintedRAW = nil }
        // While dragging, read native coverage over the Fit picture.
        // The settled photo and export apply the limit before reduction.
        updateBrushDrag()
        let quickLimit = scrubbing && masks?.limited == true && masks?.book == nil && brushDrag == photo.digest
        let guide = quickLimit ? try await savedGuide(photo) : nil
        if let guide, brushDrag == photo.digest { dragGuide = guide }
        let native = masks?.needsOriginal == true && guide == nil
        // The ordinary Metal Fit picture can apply the current adjustments
        // while the exact native draw is reserved for the end of the drag.
        let usePaint = native && scrubbing && brushDrag == photo.digest &&
            (photo.isJPEG || photo.isRaw && photo.edits.masksNoise == 0) &&
            !photo.edits.cropped && masks?.book != nil && masks?.limited == false && masks?.incomplete == false
        // Coalesce cold requests with preparation for the inspector. The
        // actor stays available for thumbnails while the original loads.
        var away = false
        if photo.isRaw, !hasEngineFrame(photo) {
            switch try await engine.prepare(photo, imaging: self, moving: scrubbing) {
            case .failed(let reason) where photo.rendering?.earlier == nil: throw Failure(reason)
            case .offline: away = true
            default: break
            }
        }
        let rawStamp = usePaint && photo.isRaw && !away ? try await paintedRAWStamp(photo, onScreen: onScreen) : nil
        let quickPaint = usePaint && (!photo.isRaw || rawStamp != nil)
        try Task.checkCancellation()
        func current() -> CanvasFrame? {
            if usePaint && photo.isRaw && rawStamp == nil { return nil }
            guard let lastCanvas, lastCanvas.source == photo.renderID,
                  lastCanvas.revision == revision, lastCanvas.edits == photo.edits else { return nil }
            // A mask limit can change quality on release. An unmasked
            // render already has the final pixels for these edits.
            if lastCanvas.scrubbing != scrubbing, masks != nil || lastCanvas.frame.source != .rendered { return nil }
            return lastCanvas.frame
        }
        var held = onScreen && !photo.isRaw ? heldPicture(photo) : nil
        if let frame = current() { return (frame, rawStamp ?? held?.stamp) }
        let painted = native && photo.isRaw ? try await engine.paintedSource(photo, imaging: self) : nil
        let source: CIImage?
        if let held, !quickPaint || held.original != nil { source = held.frame }
        else {
            source = (native && !quickPaint) || photo.isRaw ? nil : try await picturePreview(photo, retainingOriginal: quickPaint)
            if quickPaint && !photo.isRaw { held = heldPicture(photo) }
        }
        // Fit and Navigator can both be waiting for the same original.
        try Task.checkCancellation()
        if let frame = current() { return (frame, rawStamp ?? held?.stamp) }
        let renderer = try canvasRenderer ?? CanvasFrame.Renderer()
        canvasRenderer = renderer
        // A drag can run for many frames without yielding the thread.
        // Drain temporary textures before starting the next frame.
        let live = try autoreleasepool { () throws -> CanvasFrame? in
            var limits: MaskSet?
            var shown = Preview.Source.rendered
            if native && !quickPaint {
                livePicture = nil
                return nil
            } else if photo.isRaw {
                if let guide, let masks { limits = try guide.prepared(masks) }
                var camera = engine.frame(photo, masks: limits)
                if camera == nil, away, let standIn = try engine.standIn(photo) { (camera, shown) = (standIn.frame, standIn.source) }
                if let camera {
                    if livePicture?.camera !== camera {
                        livePicture = nil
                        livePicture = try PicturePreview(camera)
                    }
                } else {
                    livePicture = nil
                }
            } else if let source {
                if livePicture?.source !== source || livePicture?.repairs != photo.edits.repairs {
                    livePicture = nil
                    let width = Int(source.extent.width), height = Int(source.extent.height), edge = max(photo.width, photo.height)
                    var samples = try proPhoto(source, width, height)
                    try photo.edits.repairs?.apply(to: &samples, width: width, height: height, nativeEdge: edge)
                    livePicture = try PicturePreview(source, samples: samples, nativeEdge: edge, repairs: photo.edits.repairs)
                }
            } else {
                livePicture = nil
            }
            if let livePicture, livePicture.opaque {
                let prepared = try masks.flatMap { record -> MaskSet? in
                    if let guide { return try limits ?? guide.prepared(record) }
                    if quickPaint {
                        return try paintedMask(record, photo: photo, picture: livePicture) {
                            if !record.needsGuide { return BrushGuide(width: livePicture.width, height: livePicture.height, rgba: nil) }
                            if let activeGuide, activeGuide.matches(photo) { return activeGuide }
                            if photo.isRaw {
                                guard let painted else { return nil }
                                return try brushGuide(painted.width, painted.height, guided: true) { try painted.brushImage() }
                            }
                            guard let original = held?.original else { return nil }
                            return try brushGuide(Int(original.extent.width), Int(original.extent.height), guided: true) { original }
                        }
                    }
                    guard let book = record.book else { return nil }
                    let set = try MaskSet(record)
                    try BrushGuide(width: livePicture.width, height: livePicture.height, rgba: nil).bind(set.handle, book: book)
                    return set
                }
                if quickPaint, prepared == nil {
                    self.livePicture = nil
                    return nil
                }
                let image = try livePicture.render(photo.edits, edge: 2048, device: renderer.queue.device, prepared: prepared)
                unreadable.withLock { _ = $0.remove(photo.id) }
                return try CanvasFrame(renderer: renderer, context: context, image: image, source: shown, nativeSize: nativeSize(photo))
            }
            return nil
        }
        let frame: CanvasFrame
        if let live { frame = live }
        else if let input = native ? held?.original : held?.frame {
            // Keep the same full-size mask and transparency stages as a checked read.
            let image = try develop(input, edits: photo.edits, edge: 2048, nativeEdge: native ? 0 : max(photo.width, photo.height))
            let finished = try !native && photo.mayHaveAlpha ? Self.onWhite(image) : image
            frame = try CanvasFrame(renderer: renderer, context: context, image: CIImage(cgImage: finished), nativeSize: nativeSize(photo))
        } else {
            // Saved proxies and transparent pixels need their export stages.
            let picture = try await load(photo, edge: 2048, original: false, geometryOnly: false, prepared: nil, painted: painted)
            if let frame = current() { return (frame, rawStamp ?? held?.stamp) }
            let size = picture.nativeSize ?? (native || livePicture != nil ? nativeSize(photo) : nil)
            frame = try autoreleasepool {
                try CanvasFrame(renderer: renderer, context: context, image: CIImage(cgImage: picture.image),
                                source: picture.source, nativeSize: size)
            }
        }
        try Task.checkCancellation()
        lastCanvas = (photo.renderID, revision, photo.edits, scrubbing, frame)
        return (frame, rawStamp ?? held?.stamp)
    }

    let context: CIContext
    package let previews: URL
    let saved: SavedPreviews
    package nonisolated let engine: EngineQueue
    // Bytes of memory in this Mac. Tests make it small.
    package nonisolated let memory: UInt64
    // Measured at the peak of a full-size export with every control set.
    package static let bytesPerPixel = 64.0
    // The JPEG, HEIC, PNG or TIFF in Develop, in its own colour space.
    private struct HeldPicture {
        let digest: String
        var stamp: FileStamp
        let url: URL
        let frame: CIImage
        var original: CIImage?
        let orientation: Int?
        var verified = false
        let id = UUID()
    }
    private var activePicture: HeldPicture?
    // A step away and back needs the reduced picture, never a second full original.
    private var previousPicture: HeldPicture?
    private var activePreview: (file: URL, frame: CGImage)?

    /// What the film tiles of a photo start from. All fourteen share it, so the photo is reduced only once.
    private struct TileSource {
        weak var full: AnyObject?
        let edge: Int, small: AnyObject
    }
    private var tileSource: TileSource?

    private func tileSource<Picture: AnyObject>(_ full: Picture, _ size: CGSize, _ photo: Photo, _ reduce: (Int) throws -> Picture) throws -> Picture {
        // What the crop leaves fills the widest tile, 65 × 43 points, at two pixels a point. Dehaze measures
        // the haze in the picture it gets. In one that small it would change the colour more than a film does.
        let shown = Self.outputSize(photo, native: size) ?? size
        let hazy = photo.edits.basic?.dehaze ?? 0 != 0 || photo.edits.masks?.json.contains("\"dehaze\"") == true
        let edge = hazy ? 512 : min(512, Int((max(size.width, size.height) * max(130 / max(1, shown.width), 87 / max(1, shown.height))).rounded(.up)))
        if let last = tileSource, last.full === full, last.edge == edge, let small = last.small as? Picture { return small }
        let small = try reduce(edge)
        tileSource = TileSource(full: full, edge: edge, small: small)
        return small
    }
    private var listing: [String: [String]]?
    private nonisolated let unreadable: OSAllocatedUnfairLock<Set<Photo.ID>>
    var additions = [String: Photo]()
    var readingReferences = [String: [UUID: CheckedContinuation<Void, Never>]]()
    private var savedPictures = [String: Data]()

    // Before import stored signatures, a saved preview was all we had.
    func savedPicture(_ photo: Photo) async -> Data? {
        if let found = savedPictures[photo.digest] { return found }
        guard let image = try? await preview(photo, edge: 512, original: true),
              let picture = Picture(image) else { return nil }
        let signature = picture.signature
        savedPictures[photo.digest] = signature
        return signature
    }
    // Share finished pixels across SwiftUI views, including when zoom or a
    // workspace switch recreates the view. Never hold the lock during rendering.
    private struct Frame: Sendable {
        let source: PreviewKey
        let edits: Edits
        let preview: Preview
    }
    private enum Size: Hashable { case display(Int), fit, native }
    private nonisolated let frames: OSAllocatedUnfairLock<[Size: [Frame]]>
    package static let raw = ["dng", "cr3", "cr2", "nef", "arw", "raf", "orf", "rw2", "pef"]
    static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

    // Tests stand in for another running flowstate through alone.
    package init(previews: URL, memory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                 alone: @escaping @Sendable () -> Bool = SavedPreviews.alone) {
        self.init(previews: previews, memory: memory, saved: SavedPreviews(folder: previews, alone: alone), sharing: nil)
    }

    // Keep the first tiles serial while the Metal library starts.
    private lazy var thumbnails = previewReader()
    private var tileReaders = [Imaging]()
    private var nextReader = 0

    package nonisolated func previewReader() -> Imaging {
        Imaging(previews: previews, memory: memory, saved: saved, sharing: self)
    }

    // Count requests only to choose a reader. PhotoBudget owns admission.
    private var drawingThumbnails = 0

    // Claim a tile only after admission decides its quality. Never hold a
    // second reservation while the first reader can be asleep on a drive.
    private struct Tile: Hashable {
        let id: Photo.ID
        let key: PreviewKey
        let revision: Int
        let refine: Bool
        let fit: Bool
    }

    private var drawing = [Tile: [UUID: CheckedContinuation<Preview?, Never>]]()

    // For checks. A queued reader has not yet joined the draw.
    var tileWaiters: Int { drawing.values.reduce(0) { $0 + $1.count } }

    private func cancel(_ waiter: UUID, for tile: Tile) {
        drawing[tile]?.removeValue(forKey: waiter)?.resume(returning: nil)
    }

    func drawTile(_ photo: Photo, key: PreviewKey?, revision: Int, deadline: ContinuousClock.Instant? = nil, fit: Bool = false,
                  _ draw: (Bool) async throws -> Preview?) async throws -> Preview? {
        while true {
            let release = await startPhoto(photo, .grid, bytesPerPixel: fit ? 48 : 32)
            let refine = deadline.map { $0 <= .now } ?? false
            guard photo.isRaw, let key else {
                defer { release() }
                try Task.checkCancellation()
                return try await release.hold { try await draw(refine) }
            }
            let tile = Tile(id: photo.id, key: key, revision: revision, refine: refine, fit: fit)
            if drawing[tile] != nil {
                release()
                let id = UUID()
                let result: Preview? = await withTaskCancellationHandler {
                    await withCheckedContinuation { waiter in
                        guard drawing[tile] != nil else { waiter.resume(returning: nil); return }
                        drawing[tile]?[id] = waiter
                    }
                } onCancel: {
                    Task { await self.cancel(id, for: tile) }
                }
                try Task.checkCancellation()
                if let result { return result }
                // A cancelled producer owns no work on behalf of its peers.
                continue
            }
            defer { release() }
            try Task.checkCancellation()
            if let cached = cachedThumbnail(photo), cached.settled { return cached }
            drawing[tile] = [:]
            var result: Preview?
            defer { drawing.removeValue(forKey: tile)?.values.forEach { $0.resume(returning: result) } }
            let preview = try await release.hold { try await draw(refine) }
            if preview?.source == .rendered {
                result = preview
                if result?.finish == .drawn { result?.finish = .memory }
            }
            return preview
        }
    }

    package func thumbnail(_ photo: Photo, revision: Int = 0, settle: ContinuousClock.Instant? = nil) async throws -> Preview {
        let photo = photo.needsDetails ? try await admitReference(photo, priority: .grid).restoringChanges(from: photo) : photo
        let key = try requestTile(photo)
        if let preview = try await readyThumbnail(photo) {
            keepTile(preview, for: photo, key: key)
            return preview
        }
        let queued = drawingThumbnails >= EngineQueue.limit
        drawingThumbnails += 1
        defer {
            drawingThumbnails -= 1
            if drawingThumbnails == 0 {
                tileReaders.removeAll()
                nextReader = 0
            }
        }
        // Give the first visible tiles a quick picture. Count only time
        // spent waiting for a place, never time spent decoding the photo.
        guard let preview = try await drawTile(photo, key: key, revision: revision, deadline: settle, { refine in
            try await self.drawThumbnail(photo, queued: queued, refine: refine)
        }) else { throw Failure("Could not draw the preview.") }
        keepTile(preview, for: photo, key: key)
        return preview
    }

    private func drawThumbnail(_ photo: Photo, queued: Bool, refine: Bool) async throws -> Preview {
        let reader: Imaging
        // Once the first tiles have had their turn, overlap RAW proxy
        // encoding and resizing using the same readers as JPEGs.
        let parallel = photo.isRaw ? queued && memory >= 24 << 30 && sg_metal_ready()
                                   : ["jpg", "jpeg"].contains(photo.url.pathExtension.lowercased())
        if parallel {
            if tileReaders.count < 3 { tileReaders.append(previewReader()) }
            reader = tileReaders[nextReader]
            nextReader = (nextReader + 1) % 3
        } else {
            reader = thumbnails
        }
        return try await reader.loadThumbnail(photo, refine: refine)
    }

    // Register before either view waits. A late draw must not displace a newer edit.
    func requestTile(_ photo: Photo) throws -> PreviewKey? {
        try Task.checkCancellation()
        let key = photo.hasEdits && !photo.needsDetails && !photo.pendingBalance ? try gridKey(photo) : nil
        saved.request(file(key), for: photo.id)
        return key
    }

    func keepTile(_ preview: Preview, for photo: Photo, key: PreviewKey?) {
        guard preview.settled, let url = file(key) else { return }
        saved.keep(preview, at: url, for: photo) { [self] in try gridJPEG($0) }
    }

    // Fine coloured detail in a small tile needs full colour resolution.
    private nonisolated func gridJPEG(_ image: CGImage) throws -> Data {
        var options = ExportOptions()
        options.quality = 0.94
        return try exportJPEG(image, options: options)
    }

    // For checks.
    @concurrent package nonisolated func tilesSaved() async {
        await withCheckedContinuation { done in saved.writing.notify(queue: .global()) { done.resume() } }
    }

    // The finished picture takes the place of the quick one in memory.
    nonisolated func settle(_ tile: Preview, for photo: Photo) -> Preview {
        var tile = tile
        tile.jpeg = OSAllocatedUnfairLock(initialState: nil)
        tile.finish = .memory
        remember(Frame(source: neutralKey(photo, lens: photo.edits.lens), edits: photo.edits, preview: tile), at: .display(640), limit: 24)
        tile.finish = .drawn
        return tile
    }

    // Try reads saved pictures but never writes one. Nil if this needs the original.
    @concurrent package nonisolated func trialPreview(_ photo: Photo, draft: @MainActor @Sendable (Preview) -> Void = { _ in }) async throws -> Preview? {
        if let exact = try await savedThumbnail(photo) { return exact }
        if let url = try await loupeFile(photo), let image = Self.read(url, edge: 640) { return Preview(image) }
        // Grid draws a brush or a Subject from the original too. A saved RAW lacks the highlights a mask can bring back.
        guard photo.edits.masks?.needsPlane != true, !photo.mayHaveAlpha else { return nil }
        // The RAW settings already in a saved picture have to match.
        let saved = photo.isRaw ? await availableProxy(photo) : file(neutralKey(photo, lens: photo.edits.lens))
        guard let saved, let proxy = Self.read(saved, edge: photo.edits.needsDetail ? 2048 : 640) else { return nil }
        if photo.isRaw {
            let image = try developProxy(proxy, photo: photo, edge: 640, geometryOnly: false)
            // A finished JPEG has already lost the highlights. Never remember it as the preset's result.
            if photo.edits.masks?.changesExposure() == true {
                try Task.checkCancellation()
                await draft(Preview(image))
                return nil
            }
            return Preview(image)
        }
        return Preview(try develop(CIImage(cgImage: proxy), edits: photo.edits, edge: 640, nativeEdge: max(photo.width, photo.height)))
    }

    // Only the grid may say which picture a photo shows. The one it replaces is deleted.
    @concurrent package nonisolated func savedThumbnail(_ photo: Photo) async throws -> Preview? {
        try Task.checkCancellation()
        if let cached = cachedThumbnail(photo) { return cached }
        return try await savedGrid(photo).map { Preview($0) }
    }

    private nonisolated func savedGrid(_ photo: Photo) async throws -> CGImage? {
        try await savedFile(gridKey(photo), of: photo).flatMap { Self.read($0, edge: 640) }
    }

    /// A RAW original reduced for grid tiles. It holds every photograph setting open, unlike a saved picture.
    package struct TrialOriginal: Sendable {
        fileprivate let frame: EngineFrame
        fileprivate let digest: String

        /// Colour noise reduction is the one setting that needs the original again.
        package func suits(_ photo: Photo) -> Bool { digest == photo.digest && frame.colour == photo.edits.rawColour }
    }

    /// A brush follows the whole original.
    package static func canReduce(_ photo: Photo) -> Bool { photo.isRaw && photo.edits.masks?.needsOriginal != true }

    private nonisolated func tileOriginal(_ photo: Photo) async throws -> EngineFrame {
        var plain = photo.edits
        plain.repairs = nil
        return try EngineFrame(await engine.read(photo)).quickPreview(plain, edge: 1024)
    }

    @concurrent package nonisolated func openTrial(_ photo: Photo) async throws -> TrialOriginal {
        try await withPhoto(photo, .grid) {
            try Task.checkCancellation()
            return TrialOriginal(frame: try await tileOriginal(photo), digest: photo.digest)
        }
    }

    @concurrent package nonisolated func trialRender(_ photo: Photo, from original: TrialOriginal) async throws -> Preview {
        Preview(try develop(original.frame.repaired(photo.edits.repairs), edits: photo.edits, edge: 640))
    }

    /// Everything else needs the whole original.
    @concurrent package nonisolated func trialRender(_ photo: Photo) async throws -> Preview {
        try await withPhoto(photo, .grid, bytesPerPixel: 64) {
            try Task.checkCancellation()
            let image = try await exportFrame(photo, edge: 640, format: .RGBA8).image
            return Preview(try photo.mayHaveAlpha ? Self.onWhite(image) : image)
        }
    }

    // A Grid stop requests several independent small JPEGs. Only a miss
    // needs the serial renderer, which may have to open the original.
    @concurrent private nonisolated func readyThumbnail(_ photo: Photo) async throws -> Preview? {
        try Task.checkCancellation()
        if !photo.pendingBalance, engineFailure(photo) == nil, let preview = try await gridPreview(photo) {
            unreadable.withLock { _ = $0.remove(photo.id) }
            return preview
        }
        return nil
    }

    private func loadThumbnail(_ photo: Photo, refine: Bool) async throws -> Preview {
        try Task.checkCancellation()
        // Keep the reduction until the proxy is drawn. The next tiles can
        // evict it from the shared cache while this reader is busy.
        var prepared = photo.isRaw ? engine.frame(photo) : nil
        var tile: CGImage?
        // A cold edit can reach the filmstrip and the canvas together. Share
        // their reduction without evicting a different photo's native detail.
        // A RAW drawn before is drawn again rather than showing the camera's picture.
        if photo.isRaw, prepared == nil,
           try photo.hasEdits || !Self.exists(file(Self.key(photo, "embedded"))) ||
               Self.exists(previousRAWFile(Self.engineKey(photo))),
           !Self.exists(engineProxy(photo)) {
            (prepared, tile) = try await engine.prepareThumbnail(photo, imaging: self, refine: refine)
        }
        // Keep the usual saved picture when the drive goes away.
        let preview = try await load(photo, edge: 640, prepared: prepared)
        guard preview.source == .rendered else { return preview }
        if let tile { return settle(Preview(tile), for: photo) }
        // A second view can supply a finished picture while this one waits.
        if preview.settled { return preview }
        // Only a picture with exactly these edits stays in memory.
        guard !needsFit(photo, prepared: prepared), cachedThumbnail(photo) != nil else { return preview }
        return settle(preview, for: photo)
    }

    private nonisolated func gridPreview(_ photo: Photo) async throws -> Preview? {
        if let preview = cachedThumbnail(photo) {
            // A virtual copy can take the picture from memory. It needs the file too.
            if saved.drew(photo.digest), let file = await availableProxy(photo), Self.exists(file) { show(file, for: photo) }
            return preview
        }
        let key = try gridKey(photo)
        guard let url = await savedFile(key, of: photo), let data = try? Data(contentsOf: url),
              let source = Self.previewSource(data), let image = Self.thumbnail(source, edge: 640) else { return nil }
        try Task.checkCancellation()
        // The earlier picture of an offline RAW is drawn again once its original is back.
        guard url == file(key) else { return Preview(image, source: .outdated) }
        var preview = Preview(image)
        // Without edits, a noisy RAW can have a quicker picture here.
        if photo.hasEdits {
            preview.finish = .saved
            preview.jpeg = OSAllocatedUnfairLock(initialState: data)
        }
        remember(Frame(source: neutralKey(photo, lens: photo.edits.lens), edits: photo.edits, preview: preview), at: .display(640), limit: 24)
        return preview
    }

    private init(previews: URL, memory: UInt64, saved: SavedPreviews, sharing viewer: Imaging?) {
        self.saved = saved
        exportRender = nil
        engine = viewer?.engine ?? EngineQueue(previews: previews)
        frames = viewer?.frames ?? OSAllocatedUnfairLock(initialState: [:])
        unreadable = viewer?.unreadable ?? OSAllocatedUnfairLock(initialState: [])
        self.previews = previews
        self.memory = memory
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            context = CIContext(options: [.cacheIntermediates: false])
        }
    }

    init(sharingContextWith worker: Imaging, guide: BrushGuide? = nil, render: ExportRender? = nil) {
        exportRender = render
        activeGuide = guide
        engine = EngineQueue(previews: worker.previews)
        frames = OSAllocatedUnfairLock(initialState: [:])
        unreadable = OSAllocatedUnfairLock(initialState: [])
        context = worker.context
        previews = worker.previews
        saved = worker.saved
        memory = worker.memory
    }

    package static func key(_ photo: Photo, _ picture: String) -> PreviewKey {
        let decoder: String
        if photo.isRaw {
            decoder = picture == "embedded" || photo.renderingVersion < 4 ? "raw" : photo.rawDecoder
        } else {
            decoder = picture == "embedded" ? "image" : "linear"
        }
        return PreviewKey(digest: photo.digest, version: photo.renderingVersion, decoder: decoder, picture: picture)
    }

    // The picture every preview starts from: this photo's version without edits.
    nonisolated func neutralKey(_ photo: Photo, lens: Bool) -> PreviewKey { Self.key(photo, lens ? "1" : "0") }

    nonisolated func file(_ key: PreviewKey?) -> URL? { key?.file.map { previews.appending(path: $0) } }

    static func exists(_ url: URL?) -> Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    nonisolated func previousRAWFile(_ key: PreviewKey?, forDisplay: Bool = false) -> URL? {
        guard let key, key.decoder == "raw2" || key.decoder == "raw3" else { return nil }
        if key.decoder == "raw3" {
            if forDisplay && !key.edited { return nil }
            let prior = file(PreviewKey(digest: key.digest, version: key.version, decoder: "raw2", picture: key.picture))
            if Self.exists(prior) { return prior }
        }
        return file(PreviewKey(digest: key.digest, version: key.version, decoder: "raw", picture: key.picture))
    }

    package nonisolated func originalIsAway(_ photo: Photo) async -> Bool { (try? await photo.askStamp())?.placeholder ?? true }

    private nonisolated func cannotDraw(_ photo: Photo) async -> Bool {
        if engineFailure(photo) != nil { return true }
        return await originalIsAway(photo)
    }

    // An original that is offline or can't be read keeps the picture it had.
    nonisolated func savedFile(_ key: PreviewKey?, of photo: Photo) async -> URL? {
        guard let key else { return nil }
        let url = file(key)
        guard !Self.exists(url), let earlier = previousRAWFile(key, forDisplay: true), Self.exists(earlier), await cannotDraw(photo) else { return url }
        return earlier
    }

    // The edit names the brush strokes but their data lives in the project.
    // A damaged copy must never share a finished picture with an intact one.
    private nonisolated func finishedKey(_ photo: Photo, grid: Bool = false) throws -> PreviewKey? {
        guard photo.edits.masks?.incomplete != true else { return nil }
        return Self.key(photo, try (grid ? "grid_" : "") + PreviewKey.picture(photo.edits))
    }

    private nonisolated func loupeKey(_ photo: Photo) throws -> PreviewKey? {
        if photo.hasEdits { return try finishedKey(photo) }
        return photo.isRaw ? try Self.engineKey(photo) : neutralKey(photo, lens: true)
    }

    private nonisolated func loupeFile(_ photo: Photo) async throws -> URL? { try await savedFile(loupeKey(photo), of: photo) }

    // The camera thumbnail remains available until this exact picture is ready.
    // The rendering version identifies the defaults. Other edits need their own key.
    nonisolated func gridKey(_ photo: Photo) throws -> PreviewKey? {
        !photo.hasEdits ? Self.key(photo, "grid") : try finishedKey(photo, grid: true)
    }

    package func savePreview(_ image: CGImage, for photo: Photo, to url: URL) throws {
        try saved.write(jpeg(image, quality: 0.94), to: url)
        // Losing a thumbnail must never fail an import or lose a usable preview.
        _ = try? saveThumbnail(image, for: photo)
    }

    func saveThumbnail(_ image: CGImage, for photo: Photo) throws -> Data? {
        guard let url = try file(gridKey(photo)) else { return nil }
        let small = try gridImage(image)
        let data = try gridJPEG(small)
        try saved.write(data, to: url)
        return data
    }

    // Only renew older thumbnails when the photographer opens the picture.
    // A picture from an earlier RAW decoder never takes the new name. The grid
    // draws a new one, except for a noisy photo's Loupe preview.
    package func renewThumbnail(_ photo: Photo) async throws {
        if photo.isRaw, !photo.needsDetails, try Self.exists(previousRAWFile(loupeKey(photo))) { try await saveLoupe(photo) }
        guard !photo.needsDetails, !photo.pendingBalance, let grid = try file(gridKey(photo)),
              !FileManager.default.fileExists(atPath: grid.path),
              let url = try file(loupeKey(photo)), let image = Self.read(url, edge: 2048) else { return }
        _ = try saveThumbnail(image, for: photo)
    }

    /// A camera thumbnail proves nothing about the compressed pixels. Returns why they can’t be read, or nil once they
    /// have been. Anything that says nothing about them is thrown: a missing or replaced file, or Metal.
    @concurrent package nonisolated func checkCopiedRAW(_ photo: Photo) async throws -> String? {
        let bytes = try await engine.read(photo)
        let frame: EngineFrame
        do { frame = try EngineFrame.forImport(bytes, start: photo.initialEdits) }
        catch let error where error is CancellationError || error is Unfinished { throw error }
        catch {
            knownUnreadable(photo, error.localizedDescription)
            return error.localizedDescription
        }
        engine.recordFailure(nil, for: photo)
        // Import saves this picture without any edits, because crop, tone and colour come on top of it.
        var photo = photo
        photo.edits = photo.initialEdits
        // The grid can draw it later, too, so a full disk is no reason to read the RAW again.
        if let url = try? file(Self.engineKey(photo)), !Self.exists(url), let loupe = try? frame.forLoupe(photo.edits) {
            try Task.checkCancellation()
            if let image = try? develop(loupe, edits: photo.edits, edge: 2048) { try? await savePreview(image, for: photo, to: url) }
        }
        try Task.checkCancellation()
        return nil
    }

    /// Show why instead of the camera’s picture, before anybody opens the photo.
    package nonisolated func knownUnreadable(_ photo: Photo, _ reason: String) { engine.recordFailure(reason, for: photo) }

    // Add can publish the project and its thumbnails before making the
    // same profile previews as Copy. Never write edits under a neutral key.
    package func saveLoupe(_ photo: Photo) async throws {
        try await withPhoto(photo, .preview) { try await saveAdmittedLoupe(photo) }
    }

    package func saveAdmittedLoupe(_ photo: Photo) async throws {
        guard !photo.needsDetails, !photo.pendingBalance, let url = try await loupeFile(photo),
              !FileManager.default.fileExists(atPath: url.path),
              let stamp = try? await photo.askStamp(), !stamp.placeholder else { return }
        try Task.checkCancellation()
        if photo.needsCropFit || (!photo.isRaw && photo.hasEdits) { return try await keepPreview(photo) }
        do {
            let image: CGImage
            if photo.isRaw {
                let data = try await engine.read(photo)
                let frame = try EngineFrame(data).forLoupe(photo.edits, .init(data: data, imaging: self))
                image = try develop(frame, edits: photo.edits, edge: 2048)
                engine.reductions.write(frame, for: photo, stamp: stamp)
            } else {
                image = try await reducedOriginal(photo)
                guard try await FileStamp.requireOriginal(photo.url) == stamp else { throw Failure.changedOriginal }
            }
            try Task.checkCancellation()
            try savePreview(image, for: photo, to: url)
        }
    }

    package nonisolated func loupePreview(_ photo: Photo, native: Bool) -> Preview? {
        if !native, let exact = cachedPreview(photo, edge: 2048) { return Preview(exact) }
        let key = Self.key(photo, "loupe")
        return frames.withLock { cache in
            let size: Size = native ? .native : .fit
            guard let index = cache[size]?.lastIndex(where: { $0.source == key && $0.edits == photo.edits }),
                  let frame = cache[size]?.remove(at: index) else { return nil }
            // A direction change must not evict the next photo on the way back.
            cache[size]?.append(frame)
            return frame.preview
        }
    }

    package nonisolated func discardLoupe(_ photo: Photo) {
        let key = Self.key(photo, "loupe")
        frames.withLock { cache in
            cache[.fit]?.removeAll { $0.source == key && $0.edits == photo.edits }
        }
    }

    package nonisolated func discardFocus(except photo: Photo? = nil) {
        frames.withLock { cache in
            guard let photo else { cache[.native] = nil; return }
            let key = Self.key(photo, "loupe")
            cache[.native]?.removeAll { $0.source != key || $0.edits != photo.edits }
        }
    }

    // At 100% a saved rendering can stand in for the original, but a
    // camera preview at Fit cannot show focus.
    @concurrent package nonisolated func savedLoupe(_ photo: Photo) async -> Preview? {
        guard !photo.needsDetails, !Task.isCancelled else { return nil }
        if let cached = loupePreview(photo, native: false) { return cached }
        guard let url = try? await loupeFile(photo), let image = autoreleasepool(invoking: { Self.read(url, edge: 2048) }),
              !Task.isCancelled else { return nil }
        let preview = Preview(image)
        remember(Frame(source: Self.key(photo, "loupe"), edits: photo.edits, preview: preview), at: .fit, limit: 6)
        return preview
    }

    package nonisolated var focusAhead: Int { memory >= 16 << 30 ? 2 : 1 }

    @concurrent package nonisolated func prepareLoupe(_ photo: Photo, native: Bool, visible: Bool = true) async {
        guard !photo.needsDetails, !Task.isCancelled else { return }
        if native {
            if loupePreview(photo, native: true) != nil { return }
        } else if await savedLoupe(photo) != nil { return }
        let key = Self.key(photo, "loupe")
        guard photo.canPreviewInLoupe, native || photo.isRaw, !Task.isCancelled,
              photo.width > 0, photo.height > 0, Double(photo.width) * Double(photo.height) * 24 < Double(memory) / 3,
              !native || Double(photo.width) * Double(photo.height) * 4 <= 260_000_000 else { return }
        await withPhoto(photo, visible ? .screen : .preview, bytesPerPixel: 24) {
            // Only speculative native reads may overlap. The screen still
            // goes first, and every neighbour holds its own reservation.
            let overlap = native && !visible && focusAhead > 1
            guard let image = await Self.focusImage(photo, native: native, engine: engine, on: overlap ? nil : engine) else { return }
            let frame = Frame(source: key, edits: photo.edits, preview: Preview(image, source: photo.isRaw ? .camera : .rendered))
            remember(frame, at: native ? .native : .fit, limit: native ? 1 + focusAhead : 6)
        }
    }

    private static func focusImage(_ photo: Photo, native: Bool, engine: EngineQueue, on queue: isolated EngineQueue?) async -> CGImage? {
        let edge = max(photo.width, photo.height)
        guard !Task.isCancelled, let stamp = try? await photo.askStamp(), !stamp.placeholder,
              let data = try? await originalBytes(photo, limit: originalLimit(photo.url)), !Task.isCancelled else { return nil }
        // Decode the same immutable bytes while checking the whole file.
        // Never publish a preview until both the digest and stamp match.
        async let verified: Void = engine.verify(photo, data)
        let picture = autoreleasepool { loupeJPEG(photo, data: data, edge: native ? edge : 2048) }
        guard (try? await verified) != nil, let image = picture,
              !Task.isCancelled, (try? await photo.askStamp()) == stamp else { return nil }
        // A small or digitally cropped preview cannot prove focus at 100%.
        if native && (max(image.width, image.height) != edge ||
                      min(image.width, image.height) != min(photo.width, photo.height)) { return nil }
        return image
    }

    private static func loupeJPEG(_ photo: Photo, data: Data, edge: Int) -> CGImage? {
        var start = 0
        let length = photo.isRaw ? data.withUnsafeBytes {
            sg_camera_preview($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &start)
        } : 0
        guard length >= 0 else { return nil }
        let bytes = length == 0 ? data : data.subdata(in: start..<(start + length))
        let jpeg = !photo.isRaw || length > 0
        // Without the extension hint ImageIO reads NEF and ARW bytes as plain TIFFs.
        guard let source = CGImageSourceCreateWithData(bytes as CFData, jpeg ? nil : referenceOptions(photo.url)),
              !jpeg || CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString else { return nil }
        // ImageIO can retain a full-size thumbnail after release. Use a
        // fresh source for upright JPEGs. Querying metadata on that source
        // first can defer decoding until the main thread draws it.
        if jpeg, edge == max(photo.width, photo.height),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
           properties[kCGImagePropertyPixelWidth] as? Int == photo.width,
           properties[kCGImagePropertyPixelHeight] as? Int == photo.height,
           let full = CGImageSourceCreateWithData(bytes as CFData, nil), !Task.isCancelled {
            let image = CGImageSourceCreateImageAtIndex(full, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            return CGImageSourceGetStatusAtIndex(full, 0) == .statusComplete ? image : nil
        }
        guard !Task.isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: jpeg,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private nonisolated func remember(_ frame: Frame, at size: Size, limit: Int) {
        frames.withLock { cache in
            var entries = cache[size] ?? []
            entries.removeAll { $0.source == frame.source && $0.edits == frame.edits }
            entries.append(frame)
            if entries.count > limit { entries.removeFirst() }
            cache[size] = entries
        }
    }

    // ImageIO can return a thumbnail from half a JPEG. Our own encoder
    // always ends a saved picture with the JPEG end marker.
    static func previewSource(_ data: Data) -> CGImageSource? {
        guard data.suffix(2).elementsEqual([0xff, 0xd9]) else { return nil }
        return CGImageSourceCreateWithData(data as CFData, nil)
    }

    package static func read(_ url: URL, edge: Int) -> CGImage? {
        guard let data = try? Data(contentsOf: url), let source = previewSource(data) else { return nil }
        return thumbnail(source, edge: edge)
    }

    // Only for finding older pictures. This build never writes any, so listing a
    // large folder once is enough. A file replaced since then only fails to open.
    private func savedFiles(_ digest: String) -> [String] {
        if listing == nil {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: previews.path)) ?? []
            listing = Dictionary(grouping: names) { String($0.prefix { $0 != "-" }) }
        }
        return listing?[digest] ?? []
    }

    // The closest saved picture when the right one is missing. The newest
    // version comes first, then the latest file.
    private func older(_ key: PreviewKey, edge: Int, profile: String? = nil) -> CGImage? {
        let found = savedFiles(key.digest).compactMap { name -> (version: Int, date: Date, url: URL)? in
            guard let version = key.version(ofOlder: name, profile: profile) else { return nil }
            let url = previews.appending(path: name)
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (version, date ?? .distantPast, url)
        }
        return found.sorted { ($0.version, $0.date) > ($1.version, $1.date) }.lazy
            .compactMap { Self.read($0.url, edge: edge) }.first
    }

    static func thumbnail(_ source: CGImageSource, edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary)
    }

    // A separate embedded thumbnail can survive a truncated main scan.
    // Validate that scan at one eighth size. Develop keeps full pixels.
    static func checkedJPEG(_ source: CGImageSource, subsample: Int) throws -> CGImage {
        // Request the small scan lazily. Reading its pixels here lets
        // several Grid readers decode at once. Check status only afterwards.
        let options = [kCGImageSourceShouldCacheImmediately: subsample == 1,
                       kCGImageSourceSubsampleFactor: subsample] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              subsample == 1 || image.dataProvider?.data != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw Failure("The JPEG is damaged or incomplete.")
        }
        return image
    }

    nonisolated func decodePicture(_ photo: Photo) async throws -> CIImage {
        let data = try await engine.read(photo, limit: Int(memory / 4))
        return try decodedPicture(photo.url, data: data, readOrientation: false).image
    }

    nonisolated func decodedPicture(_ url: URL, data: Data, readOrientation: Bool) throws -> (image: CIImage, orientation: Int?) {
        let failed = Failure("Cannot decode \(url.lastPathComponent) on this Mac.")
        guard !Self.raw.contains(url.pathExtension.lowercased()),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw failed }
        try Task.checkCancellation()
        if CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString {
            // Reading properties on the decoding source can make ImageIO
            // report a truncated full-size scan as complete.
            guard let header = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(header, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw failed }
            try Self.checkMemory(width, height, memory: memory)
            let image = try Self.checkedJPEG(source, subsample: 1)
            let orientation = properties[kCGImagePropertyOrientation] as? Int32 ?? 1
            return (CIImage(cgImage: image).oriented(forExifOrientation: orientation), Int(orientation))
        }
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { throw failed }
        return (image, readOrientation ? Photo.orientation(source) : nil)
    }

    private static let reduction = Result {
        guard let ptr = sg_metal_library(),
              let library = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? MTLLibrary,
              let function = library.makeFunction(name: "pictureReduce") else { throw Failure("Could not resize the photo.") }
        return try library.device.makeComputePipelineState(function: function)
    }

    private func reducePicture(_ image: CIImage, space: CGColorSpace, output: UnsafeMutableBufferPointer<UInt16>,
                               width: Int, height: Int) throws {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        let rows = max(1, (768 * 1024 / w) * height / h)
        let band = min(h, (rows * h + height - 1) / height + 3)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: w, height: band, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let pipeline = try Self.reduction.get(), device = pipeline.device
        let failure = Failure("Could not resize the photo.")
        // A 2048-pixel edge at eight bytes per pixel makes a whole number of pages.
        guard let queue = device.makeCommandQueue(), let texture = device.makeTexture(descriptor: descriptor),
              let address = output.baseAddress,
              let target = device.makeBuffer(bytesNoCopy: address, length: output.count * 2,
                                             options: .storageModeShared, deallocator: nil) else { throw failure }
        var size = SIMD4(UInt32(w), UInt32(h), UInt32(width), UInt32(height))
        guard let command = queue.makeCommandBuffer() else { throw failure }
        for y in stride(from: 0, to: height, by: rows) {
            try Task.checkCancellation()
            let end = min(y + rows, height)
            let first = max(0, y * h / height - 1), last = min(h, end * h / height + 2)
            let box = CGRect(x: image.extent.minX, y: image.extent.maxY - CGFloat(last), width: CGFloat(w), height: CGFloat(last - first))
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: command)
            destination.colorSpace = space
            destination.isFlipped = true
            _ = try context.startTask(toRender: image, from: box, to: destination, at: CGPoint(x: 0, y: band - (last - first)))
            guard let encoder = command.makeComputeCommandEncoder() else { throw failure }
            var origin = SIMD2(UInt32(first), UInt32(y))
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(texture, index: 0)
            encoder.setBuffer(target, offset: 0, index: 0)
            encoder.setBytes(&size, length: 16, index: 1)
            encoder.setBytes(&origin, length: 8, index: 2)
            encoder.dispatchThreads(MTLSizeMake(width, end - y, 1), threadsPerThreadgroup: MTLSizeMake(32, 8, 1))
            encoder.endEncoding()
        }
        try Task.checkCancellation()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw failure }
    }

    func reducedPicture(_ image: CIImage, edge: Int) throws -> CIImage {
        guard max(image.extent.width, image.extent.height) > CGFloat(edge) else { return image }
        guard let space = Self.proPhotoSpace() else { throw Failure("Could not read the image.") }
        let w = Int(image.extent.width), h = Int(image.extent.height)
        try Self.checkMemory(w, h, memory: memory)
        // Convert just the rows that contribute to each band. Core Image
        // measures from the bottom, the picture and its samples from the top.
        struct Input {
            let context: CIContext
            let image: CIImage
            let space: CGColorSpace
        }
        let input = Input(context: context, image: image, space: space)
        let reduced = try Edits().withEngineSettings(edge: edge, geometryOnly: true) { settings in
            try Self.engineImage(w, h, settings, alpha: true) { output, width, height in
                // Core Image may reuse the upload of a three-channel RGB16
                // band before Metal has read it. Keep those reads synchronous.
                let depth = image.properties[kCGImagePropertyDepth as String] as? Int ?? 8
                let alpha = image.properties[kCGImagePropertyHasAlpha as String] as? Bool ?? false
                if (depth < 16 || alpha), max(w, h) <= 16384, MTLCreateSystemDefaultDevice() != nil {
                    try autoreleasepool {
                        try reducePicture(image, space: space, output: output, width: width, height: height)
                    }
                    return 0
                }
                return withUnsafePointer(to: input) { pointer in
                    sg_rgb_reduce(pointer, { opaque, first, rows, pixels in
                        guard !Task.isCancelled, let opaque, let pixels else { return false }
                        let source = opaque.assumingMemoryBound(to: Input.self).pointee
                        var box = source.image.extent
                        box.origin.y = box.maxY - CGFloat(first + rows)
                        box.size.height = CGFloat(rows)
                        source.context.render(source.image, toBitmap: pixels, rowBytes: Int(box.width) * 8,
                                              bounds: box, format: .RGBA16, colorSpace: source.space)
                        return true
                    }, w, h, output.baseAddress, width, height)
                }
            }
        }
        return CIImage(cgImage: reduced)
    }

    func reducedOriginal(_ photo: Photo) async throws -> CGImage {
        try savedPicture(reducedPicture(await decodePicture(photo), edge: 2048))
    }

    func savedPicture(_ decoded: CIImage) throws -> CGImage {
        try Task.checkCancellation()
        guard let image = context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: Self.rgb) else {
            throw Failure("Could not create the image.")
        }
        return image
    }

    private func heldPicture(_ photo: Photo) -> HeldPicture? {
        guard engine.readFailure(photo) == nil else { return nil }
        if let activePicture, activePicture.verified, activePicture.digest == photo.digest, activePicture.url == photo.url { return activePicture }
        if let previousPicture, previousPicture.verified, previousPicture.digest == photo.digest, previousPicture.url == photo.url { return previousPicture }
        return nil
    }

    package func stillCurrent(_ photo: Photo, stamp: FileStamp) async throws -> Bool {
        guard try await photo.askStamp() != stamp else { return true }
        // Re-enter the ordinary checked path, including offline previews and metadata-only changes.
        if paintedRAW?.source == photo.renderID, paintedRAW?.stamp == stamp {
            livePicture = nil
            paintedFit = nil
            paintedRAW = nil
        }
        if activePicture?.url == photo.url, activePicture?.stamp == stamp {
            if livePicture?.source === activePicture?.frame { livePicture = nil }
            if paintedFit?.source == photo.renderID { paintedFit = nil }
            activePicture = nil
        }
        if previousPicture?.url == photo.url, previousPicture?.stamp == stamp { previousPicture = nil }
        if lastCanvas?.source == photo.renderID { lastCanvas = nil }
        return false
    }

    func picturePreview(_ photo: Photo, retainingOriginal: Bool = false,
                        recheck: @Sendable (FileStamp, Photo) async throws -> FileStamp? = {
                            try await $0.recheckOriginal($1.url, digest: $1.digest)
                        }) async throws -> CIImage? {
        guard let stamp = try await photo.askStamp() else { return nil }
        func active() -> HeldPicture? {
            activePicture.flatMap { $0.digest == photo.digest && $0.stamp == stamp && $0.url == photo.url ? $0 : nil }
        }
        if let ready = active() {
            if !retainingOriginal || ready.original != nil {
                if ready.verified { return ready.frame }
                return try await finishPicture(ready, photo: photo, recheck: recheck)
            }
        } else {
            if let activePicture, activePicture.url != photo.url, activePicture.verified {
                previousPicture = activePicture
                previousPicture?.original = nil
            }
            activePicture = nil
        }
        let data = try await engine.read(photo, limit: Int(memory / 4))
        // Fit and the histogram can both be waiting for the same original.
        // A drag after export may also need to restore its full-size image.
        let ready = active()
        if let ready, !retainingOriginal || ready.original != nil {
            return try await finishPicture(ready, photo: photo, recheck: recheck)
        }
        let (original, orientation) = try decodedPicture(photo.url, data: data, readOrientation: photo.exifOrientation == nil)
        let frame = try ready?.frame ?? reducedPicture(original, edge: 2048)
        let picture = HeldPicture(digest: photo.digest, stamp: stamp, url: photo.url, frame: frame,
                                  original: original, orientation: orientation)
        activePicture = picture
        return try await finishPicture(picture, photo: photo, recheck: recheck)
    }

    private func finishPicture(_ picture: HeldPicture, photo: Photo,
                               recheck: @Sendable (FileStamp, Photo) async throws -> FileStamp?) async throws -> CIImage {
        do {
            guard let current = try await recheck(picture.stamp, photo) else { throw Failure.changedOriginal }
            try Task.checkCancellation()
            if activePicture?.id == picture.id {
                activePicture?.stamp = current
                if activePicture?.verified == true { return picture.frame }
                activePicture?.verified = true
            }
        } catch is CancellationError {
            // A waiting view can finish verifying and saving this decode.
            throw CancellationError()
        } catch {
            if activePicture?.id == picture.id { activePicture = nil }
            throw error
        }
        photo.verifiedOrientation(picture.orientation)?.publish()
        if picture.original !== picture.frame, let saved = file(neutralKey(photo, lens: true)),
           !FileManager.default.fileExists(atPath: saved.path) {
            var base = photo
            base.edits = photo.initialEdits
            try? savePreview(savedPicture(picture.frame), for: base, to: saved)
        }
        return picture.frame
    }

    func activeOriginal(_ photo: Photo) async -> CIImage? {
        let stamp = try? await photo.askStamp()
        guard let activePicture, activePicture.verified, activePicture.digest == photo.digest,
              activePicture.url == photo.url, activePicture.stamp == stamp else { return nil }
        return activePicture.original
    }

    // Composite after the edits, in the same sRGB space as JPEG delivery.
    static func onWhite(_ image: CGImage, maxEdge: Int? = nil) throws -> CGImage {
        let edge = max(image.width, image.height)
        let scale = min(edge, maxEdge ?? edge)
        let width = max(1, image.width * scale / edge), height = max(1, image.height * scale / edge)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let canvas = CGContext(data: nil, width: width, height: height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("Cannot draw the preview.") }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(bounds)
        canvas.draw(image, in: bounds)
        guard let result = canvas.makeImage() else { throw Failure("Cannot draw the preview.") }
        return result
    }

    // A picture as its JPEG shows it, on the same background.
    package func flattened(_ image: CGImage) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(try jpeg(image, quality: 1) as CFData, nil),
              let flat = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("Cannot write the image.") }
        return flat
    }

    nonisolated func jpeg(_ image: CGImage, quality: Double, metadata: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure("Cannot write the image.")
        }
        // Encode rendered pixels only. Never pass through source EXIF or Develop XMP.
        var properties = metadata
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure("Cannot save the image.") }
        if metadata[kCGImagePropertyIPTCDictionary] != nil {
            data.length = sg_jpeg_trim_iptc(data.mutableBytes.assumingMemoryBound(to: UInt8.self), data.length)
        }
        return data as Data
    }

    // Develop supplies tightly packed ProPhoto16. The encoder and Find
    // Original share the converted pages, including at maximum JPEG quality.
    static func exportRGB(_ source: CGImage, tiff: ExportSpace?) throws -> CGImage {
        if tiff == .proPhoto { return source }
        let w = source.width, h = source.height, depth = tiff == nil ? 8 : 16
        let stride = w * (tiff == nil ? 4 : 8)
        let layout = tiff == nil ? CGImageAlphaInfo.noneSkipLast.rawValue
            : CGBitmapInfo.byteOrder16Little.rawValue | source.alphaInfo.rawValue
        guard let space = tiff == .displayP3 ? CGColorSpace(name: CGColorSpace.displayP3) : rgb,
              let input = source.dataProvider?.data, CFDataGetLength(input) == w * h * 8,
              let src = CFDataGetBytePtr(input),
              let pages = withExtendedLifetime(input, { sg_export_rgb(src, w * h, tiff != nil, tiff == .displayP3) })
        else { throw Failure("Cannot prepare the image.") }
        let pixels = Data(bytesNoCopy: pages, count: h * stride, deallocator: .custom { sg_pages_release($0, $1) })
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: depth, bitsPerPixel: depth * 4, bytesPerRow: stride,
                                  space: space, bitmapInfo: .init(rawValue: layout), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw Failure("Cannot prepare the image.") }
        return image
    }

    nonisolated func exportJPEG(_ image: CGImage, options: ExportOptions, metadata: [CFString: Any] = [:]) throws -> Data {
        let width = image.width, height = image.height
        guard width <= 65500, height <= 65500 else { throw Failure("JPEG dimensions cannot exceed 65,500 pixels.") }
        var search = sg_jpeg_search()
        var quality = sg_jpeg_begin(&search, options.quality)
        let limit = options.maxJPEGBytes ?? Int.max
        guard limit > 0, quality > 0 else { throw Failure("Invalid JPEG size or quality.") }
        // Keep the full-quality export unchanged, including with a generous limit.
        if quality == 1 {
            let full = try autoreleasepool { try jpeg(image, quality: 1, metadata: metadata) }
            if full.count <= limit { return full }
            quality = sg_jpeg_next(&search, false)
        }
        guard let header = image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)),
              image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              image.bitmapInfo.intersection(.byteOrderMask) != .byteOrder32Little,
              [.noneSkipLast, .premultipliedLast, .last].contains(image.alphaInfo),
              let bytes = image.dataProvider?.data, CFDataGetLength(bytes) / height >= image.bytesPerRow,
              let pixels = CFDataGetBytePtr(bytes) else { throw Failure("Cannot read the image.") }
        defer { withExtendedLifetime(bytes) {} }
        let sample = try jpeg(header, quality: 1, metadata: metadata)
        var best: Data?
        while quality > 0 {
            try Task.checkCancellation()
            var length = 0
            let pointer = sample.withUnsafeBytes {
                sg_jpeg_encode(pixels, width, height, image.bytesPerRow, quality,
                               $0.bindMemory(to: UInt8.self).baseAddress, $0.count, limit, &length)
            }
            if let pointer {
                best = Data(bytesNoCopy: pointer, count: length, deallocator: .custom {
                    sg_bytes_free($0.assumingMemoryBound(to: UInt8.self), $1)
                })
            } else if length <= limit {
                throw Failure("Cannot save the JPEG.")
            }
            quality = sg_jpeg_next(&search, length <= limit)
        }
        guard let best else {
            throw Failure("JPEG exceeds the file size limit. Increase the limit or reduce the long edge.")
        }
        return best
    }

    // Provisional pixels never satisfy a request for the developed picture.
    package nonisolated func cachedPreview(_ photo: Photo, edge: Int, original: Bool = false) -> CGImage? {
        cachedFrame(photo, edge: edge, original: original)?.image
    }

    /// With what a flag on it needs to know, so that no view has to read its pixels.
    package nonisolated func cachedThumbnail(_ photo: Photo) -> Preview? {
        cachedFrame(photo, edge: 640)
    }

    private nonisolated func cachedFrame(_ photo: Photo, edge: Int, original: Bool = false) -> Preview? {
        var photo = photo
        if original { photo.edits = photo.initialEdits }
        let edits = photo.edits, source = neutralKey(photo, lens: edits.lens)
        return frames.withLock { cache in
            cache[.display(edge)]?.last { $0.source == source && $0.edits == edits }?.preview
        }
    }

    // Only use a saved picture with this profile and RAW settings. Never
    // launch a second decode or cache this as the final Develop picture.
    @concurrent package nonisolated func openingPreview(_ photo: Photo) async throws -> (image: CGImage, size: CGSize)? {
        try Task.checkCancellation()
        guard photo.edits.masks?.needsPlane != true, !photo.needsDetails, !photo.pendingBalance, !hasEngineFrame(photo),
              engineFailure(photo) == nil else { return nil }
        let complete = photo.edits == (photo.isRaw ? Self.baked(photo.edits) : Edits())
        let edge = complete || photo.edits.needsDetail ? 2048 : 640
        let proxy: CGImage
        if photo.isRaw {
            guard let url = await availableProxy(photo), let saved = Self.read(url, edge: edge) else { return nil }
            proxy = saved
        } else {
            // Add may have only the embedded picture. Read that file, never
            // decode a large JPEG a second time for a temporary thumbnail.
            let neutral = file(neutralKey(photo, lens: true)).flatMap { Self.read($0, edge: edge) }
            guard let saved = neutral ?? file(Self.key(photo, "embedded")).flatMap({ Self.read($0, edge: edge) }) else { return nil }
            proxy = saved
        }
        let input = CGSize(width: proxy.width, height: proxy.height)
        guard let size = Self.outputSize(photo, preview: input) else { return nil }
        if complete { return (proxy, size) }
        if let url = try await savedFile(finishedKey(photo), of: photo), let saved = Self.read(url, edge: 2048) {
            return (saved, size)
        }
        if photo.mayHaveAlpha { return nil }
        if !photo.isRaw {
            return (try develop(CIImage(cgImage: proxy), edits: photo.edits, edge: 640,
                                nativeEdge: max(photo.width, photo.height)), size)
        }
        return (try developProxy(proxy, photo: photo, edge: 640, geometryOnly: false), size)
    }

    package struct Preview: Sendable {
        package enum Source: Sendable { case rendered, camera, outdated, offline, approximateNoise, earlierNoise }
        package let image: CGImage
        package let source: Source
        enum Finish { case quick, drawn, memory, saved }
        fileprivate(set) var finish = Finish.quick
        // The drawing view and its copies share one encoding, even before the save runs.
        fileprivate(set) var jpeg: OSAllocatedUnfairLock<Data?>?
        package var settled: Bool { finish != .quick }
        fileprivate var nativeSize: CGSize?
        /// Only for the filmstrip and Grid, where a flag lies on the photo.
        package let tones: PhotoTones?
        package var outdated: Bool { source == .outdated }

        package init(_ image: CGImage, source: Source = .rendered) {
            self.image = image
            self.source = source
            tones = max(image.width, image.height) <= 640 ? PhotoTones(image) : nil
        }
    }

    package func preview(_ photo: Photo, edge: Int, original: Bool = false, geometryOnly: Bool = false) async throws -> CGImage {
        try await load(photo, edge: edge, original: original, geometryOnly: geometryOnly).image
    }

    package func keepPreview(_ photo: Photo) async throws {
        guard let file = try file(finishedKey(photo)) else { return }
        let image: CGImage
        if photo.needsCropFit, let fit = try await engine.fit(photo, keep: false, imaging: self, picture: activeOriginal(photo)) {
            image = try context.convert(fit, format: .RGBA8, space: Self.rgb)
        } else {
            image = try await load(photo, edge: 2048).image
            // Offline approximations never enter the display cache.
            guard cachedPreview(photo, edge: 2048) != nil else { throw Failure("Reconnect the original of \(photo.name) first.") }
        }
        try savePreview(image, for: photo, to: file)
    }

    // The saved picture with these exact edits. Only for an original that can't be read.
    private func finishedPreview(_ photo: Photo, edge: Int) async throws -> Preview? {
        guard let key = try finishedKey(photo) else { return nil }
        if let url = await savedFile(key, of: photo), let image = Self.read(url, edge: edge) {
            return Preview(image, source: url == file(key) ? .rendered : .outdated)
        }
        // The grid of a noisy RAW may have saved nothing else.
        if edge == 640, await cannotDraw(photo), let grid = try gridKey(photo), let image = older(grid, edge: edge) { return Preview(image, source: .outdated) }
        return older(key, edge: edge).map { Preview($0, source: .outdated) }
    }

    // Earlier RAW imports were saved by lens correction, or by their
    // white balance and B&W mix. Never borrow another copy’s finished edits.
    // These pictures have no turns or crop, so the photo's own are applied to them.
    private func previousRAW(_ photo: Photo, edge: Int, original: Bool, geometryOnly: Bool) async throws -> CGImage? {
        guard let rendering = photo.rendering, let latest = rendering.earlier else { return nil }
        // A brush needs the original.
        let geometryOnly = geometryOnly || photo.edits.masks?.needsPlane == true
        let proxyEdge = photo.edits.needsDetail ? 2048 : edge
        var prior = photo
        func proxy(_ edits: Edits) -> CGImage? {
            prior.edits = edits
            // A photo can miss several updates while its drive is away.
            return rendering.previous.lazy.filter { $0.version >= 3 }.compactMap {
                prior.rendering?.version = $0.version
                return self.engineProxy(prior).flatMap { Self.read($0, edge: proxyEdge) }
            }.first
        }
        if let image = proxy(photo.edits) { return try developProxy(image, photo: photo, edge: edge, geometryOnly: geometryOnly) }
        // Import saved the As Shot picture even if this copy was edited later.
        if let image = proxy(photo.initialEdits) ?? proxy(Edits()) {
            return try developUnedited(image, photo: photo, edge: edge, geometryOnly: geometryOnly)
        }
        if latest.version >= 3 {
            prior.rendering?.version = latest.version
            prior.edits = Edits()
            if photo.edits != Edits(), let saved = try await finishedPreview(prior, edge: edge) {
                return try developUnedited(saved.image, photo: photo, edge: edge, geometryOnly: geometryOnly)
            }
            // Paste can change the settings before the audit finds the original offline.
            if !original, latest.edits != photo.edits {
                prior.edits = latest.edits
                if let saved = try await finishedPreview(prior, edge: edge) { return saved.image }
            }
        }
        guard let previous = rendering.previous.first(where: { $0.version < 3 }) else { return nil }
        let pictures = previous.edits.lens ? ["1", "edge-1", "optics", "zr-2"] : ["0", "edge-0", "q3-0", "1", "edge-1", "optics", "zr-2"]
        if !previous.relativeBalance, let profile = previous.profile,
           let image = older(Self.key(photo, Self.balanceKey(Self.baked(previous.edits))), edge: proxyEdge, profile: profile) {
            return try developProxy(image, photo: photo, edge: edge, geometryOnly: geometryOnly)
        }
        guard let image = pictures.lazy.compactMap({ self.older(Self.key(photo, $0), edge: proxyEdge) }).first else { return nil }
        return try developUnedited(image, photo: photo, edge: edge, geometryOnly: geometryOnly)
    }

    // An offline stand-in cannot recover the original's highlights.
    private nonisolated func developUnedited(_ proxy: CGImage, photo: Photo, edge: Int, geometryOnly: Bool) throws -> CGImage {
        var remaining = photo.edits
        remaining.exposure = 0
        remaining.basic?.whites = 0
        remaining.finishing?.chroma = 0
        remaining.warmth = 0
        remaining.tint = nil
        return try develop(CIImage(cgImage: proxy), edits: remaining, edge: edge,
                           nativeEdge: max(photo.width, photo.height), geometryOnly: geometryOnly)
    }

    package nonisolated func canEdit(_ photo: Photo, issue: OriginalIssue?) -> Bool {
        // Until the audit reports a problem, an upgraded RAW can take project
        // edits without waiting for its original or its first thumbnail.
        if photo.isRaw, photo.rendering?.earlier != nil, issue != nil { return false }
        return issue != .changed && engine.readFailure(photo) == nil && engineFailure(photo) == nil && !photo.pendingBalance &&
            !unreadable.withLock { $0.contains(photo.id) }
    }

    package func load(_ photo: Photo, edge: Int, original: Bool = false, geometryOnly: Bool = false) async throws -> Preview {
        try await load(photo, edge: edge, original: original, geometryOnly: geometryOnly, prepared: nil)
    }

    private func load(_ photo: Photo, edge: Int, original: Bool = false, geometryOnly: Bool = false, prepared: EngineFrame?, painted: EngineFrame? = nil) async throws -> Preview {
        do {
            let result = try await renderPreview(photo, edge: edge, original: original, geometryOnly: geometryOnly, prepared: prepared, painted: painted)
            unreadable.withLock { _ = $0.remove(photo.id) }
            return result
        } catch {
            if !(error is CancellationError) && !Task.isCancelled {
                // The stamp already owns this failure. A successful retry must clear it in one place.
                if !(error is Unfinished), engine.readFailure(photo) == nil { unreadable.withLock { _ = $0.insert(photo.id) } }
                // The new decoder can refuse an online original the old app could read, and
                // a brush on a JPEG needs an original that may be away.
                // Keep its last picture for browsing only, never for editing or export.
                if !geometryOnly, await (photo.isRaw ? true : originalIsAway(photo)) {
                    var requested = photo
                    if original { requested.edits = requested.initialEdits }
                    if let saved = try? await finishedPreview(requested, edge: edge) { return Preview(saved.image, source: .outdated) }
                    if edge == 2048, !requested.isRaw, requested.edits.masks?.book != nil {
                        if let tile = try? await savedGrid(requested) { return Preview(tile, source: .offline) }
                        throw Failure("No saved preview with these brush strokes. Reconnect the original to see them.")
                    }
                    if let saved = try? await previousRAW(requested, edge: edge, original: original, geometryOnly: false) {
                        return Preview(saved, source: .outdated)
                    }
                }
                // Add may have saved only the embedded thumbnail. It cannot
                // stand in for edited pixels, metering or a failed online decode.
                // The one from before an update comes last, after every picture flowstate drew.
                let camera = Self.key(photo, "embedded")
                if !geometryOnly, original || !photo.hasEdits, edge == 2048 || edge == 640 || edge == 512,
                   engineFailure(photo) == nil, (try? await photo.askStamp())?.placeholder ?? true,
                   let image = file(camera).flatMap({ Self.read($0, edge: edge) }) ?? older(camera, edge: edge) {
                    return Preview(image, source: edge != 640 ? .offline : photo.isRaw ? .camera : .rendered)
                }
            }
            throw error
        }
    }

    // Bind on the untouched original, even when the display frame has
    // already had noise reduction or repairs applied.
    private func brushPreview(_ photo: Photo, record: MaskRecord, painted: EngineFrame?) async throws -> CGImage {
        let edits = photo.edits
        if let reason = record.brushFailure { throw Failure(reason) }
        let guide = activeGuide.flatMap { $0.matches(photo) ? $0 : nil }
        var painted = painted
        if let input = brushInput, input.frame.suits(edits) {
            if input.record.book === record.book, input.record == record {
                _ = try await engine.read(photo)
                return try develop(input.frame, edits: edits, edge: 2048, prepared: input.masks)
            }
            // A mask slider changes the masks, not the prepared RAW.
            // Never rebuild a guide from filtered or repaired pixels.
            if !record.needsGuide || guide != nil { painted = input.frame }
        }
        brushInput = nil
        let frame: EngineFrame
        let masks: MaskSet?
        if let painted {
            _ = try await engine.read(photo)
            try checkMemory(painted.width, painted.height)
            frame = painted
            if record.needsGuide, let guide {
                masks = try guide.prepared(record)
            } else { masks = try brushMasks(edits, on: painted) }
        } else {
            let input = try EngineFrame.forExport(await engine.read(photo), edits: edits, imaging: self)
            frame = try input.0.repaired(edits.repairs)
            masks = input.1
        }
        let image = try develop(frame, edits: edits, edge: 2048, prepared: masks)
        if let masks, brushDrag == photo.digest, frame.width * frame.height <= 65_000_000 {
            brushInput = (frame, record, masks)
        }
        return image
    }

    private func renderPreview(_ photo: Photo, edge: Int, original: Bool, geometryOnly: Bool, prepared: EngineFrame?, painted: EngineFrame?) async throws -> Preview {
        try Task.checkCancellation()
        var photo = photo
        if original { photo.edits = photo.initialEdits }
        if photo.needsDetails { photo = try await reference(photo).restoringChanges(from: photo) }
        // Reserve space for the filmstrip and two recent Navigator and Develop
        // frames each. Metering and arbitrary sizes never enter the display cache.
        let display = !geometryOnly && (edge == 640 || edge == 512 || edge == 2048)
        if let reason = engineFailure(photo) ?? engine.readFailure(photo) { throw Failure(reason) }
        if photo.pendingBalance {
            if let frame = prepared ?? engine.frame(photo) {
                photo.resolveBalance(frame.asShotWhite)
            } else if let stamp = try? await photo.askStamp(), !stamp.placeholder {
                let frame = try EngineFrame(await engine.read(photo)).quickPreview(photo.edits)
                photo.resolveBalance(frame.asShotWhite)
                return Preview(try develop(frame, edits: photo.edits, edge: edge, geometryOnly: geometryOnly))
            }
        }
        if display, edge == 640, !photo.pendingBalance {
            if let preview = try await gridPreview(photo) { return preview }
        } else if display, let preview = cachedFrame(photo, edge: edge) {
            return preview
        }
        // Add saves a quick thumbnail. A prepared RAW or its saved rendering
        // takes precedence, including after the prepared frame is evicted.
        if edge == 640, !geometryOnly, !photo.hasEdits,
           (!photo.isRaw || !showsProfile(photo)),
           let url = file(Self.key(photo, "embedded")), let image = Self.read(url, edge: edge) {
            return Preview(image, source: photo.isRaw ? .camera : .rendered)
        }
        // Keep the returned image and active frame, release temporary filter graphs per edit.
        let source = neutralKey(photo, lens: photo.edits.lens)
        var cacheable = display && source.file != nil
        var outdated = false
        var nativeSize: CGSize?
        func draw() async throws -> CGImage {
            // Filmstrip and grid keep using small cached proxies. Develop,
            // Navigator and the histogram share the original's RAW settings.
            // Switching to the JPEG at exactly zero EV causes a visible jump.
            let edits = photo.edits
            // A brush is rasterised on the original, including its guide.
            // Reduce after applying edits, never paint on a JPEG proxy.
            // Only the film tiles ask for 256. At their size the picture in memory
            // is enough, and fourteen of them would develop the original each time.
            if let record = edits.masks, record.needsPlane, !geometryOnly, edge != 256 {
                if photo.isRaw, edge == 2048, brushDrag == photo.digest, record.needsOriginal {
                    return try await brushPreview(photo, record: record, painted: painted)
                }
                if let painted {
                    // As for export, verify the bytes even on a native hit.
                    _ = try await engine.read(photo)
                    // Fit and Navigator can finish the same read together.
                    // Only the first one needs to develop the original.
                    if let image = cachedPreview(photo, edge: edge) { return image }
                    let guide = record.limited && activeGuide?.matches(photo) == true ? activeGuide : nil
                    return try develop(painted, edits: edits, edge: edge, prepared: guide?.prepared(record))
                }
                // A limited gradient or brush bypasses picturePreview. Keep the
                // oriented size with Fit, including when a reader gets there first.
                let rendered = try await exportFrame(photo, edge: edge, format: .RGBA8, guide: activeGuide)
                if edge == 2048 { nativeSize = Self.outputSize(photo, native: rendered.originalSize) }
                return rendered.image
            }
            if photo.isRaw {
                // Grid after Apply needs the same RAW adjustments as Try, even with a saved default.
                if edge == 640, !geometryOnly, let masks = edits.masks, masks.changesExposure() || edits.masksNoise != 0 {
                    if let frame = prepared ?? engine.frame(photo) { return try develop(frame, edits: edits, edge: edge) }
                    if let stamp = try? await photo.askStamp(), !stamp.placeholder {
                        return try develop(await tileOriginal(photo).repaired(edits.repairs), edits: edits, edge: edge)
                    }
                    cacheable = false
                    outdated = true
                }
                if photo.needsRawPreview(edge: edge), let frame = prepared ?? engine.frame(photo) {
                    let size = CGSize(width: frame.width, height: frame.height)
                    let source = edge == 256 ? try tileSource(frame, size, photo) { try frame.reduced(edge: $0) } : frame
                    return try develop(source, edits: edits, edge: edge, geometryOnly: geometryOnly)
                }
                if photo.needsRawPreview(edge: edge) { cacheable = false }
                // As in the grid, an earlier picture only stands in while the original is away.
                let key = try Self.engineKey(photo)
                if await savedFile(key, of: photo) != file(key) { cacheable = false }
                if !photo.pendingBalance,
                   let image = try await engineProxyPreview(photo, edge: edge, geometryOnly: geometryOnly, prepared: prepared) { return image }
                // A proxy with a different white or mix can only stand in until preparation finishes.
                cacheable = false
                if !geometryOnly, let saved = try await finishedPreview(photo, edge: edge) {
                    outdated = saved.outdated
                    return saved.image
                }
                // Loupe doesn't keep the grid's picture of a noisy RAW, but it is
                // the closest stand-in with these RAW settings.
                if let proxy = await availableProxy(photo).flatMap({ Self.read($0, edge: 2048) }) {
                    outdated = true
                    return try developProxy(proxy, photo: photo, edge: edge, geometryOnly: geometryOnly)
                }
                if ((try? await photo.askStamp())?.placeholder ?? true), let image = try await previousRAW(photo, edge: edge, original: original,
                                                                                                geometryOnly: geometryOnly) {
                    outdated = true
                    return image
                }
                var base = photo
                base.edits = photo.initialEdits
                if let file = await availableProxy(base), let proxy = Self.read(file, edge: 2048) {
                    outdated = true
                    return try developUnedited(proxy, photo: photo, edge: edge, geometryOnly: geometryOnly)
                }
                let data = try await engine.read(photo)
                let frame = try EngineFrame(data).preview(photo.edits, .init(data: data, imaging: self))
                return try develop(frame, edits: edits, edge: edge, geometryOnly: geometryOnly)
            }
            if edge == 2048 || edge == 512 || edge == 256 || (edge == 640 && photo.mayHaveAlpha && edits != Edits()) {
                if var picture = try await picturePreview(photo) {
                    if edge == 256 { picture = try tileSource(picture, picture.extent.size, photo) { try reducedPicture(picture, edge: $0) } }
                    let frame = try develop(picture, edits: edits, edge: edge, nativeEdge: max(photo.width, photo.height),
                                            geometryOnly: geometryOnly)
                    return try photo.mayHaveAlpha ? Self.onWhite(frame) : frame
                }
                cacheable = false
                // The neutral JPEG has already put white behind transparent
                // pixels. A second exposure adjustment would turn it grey.
                if photo.mayHaveAlpha, edits != Edits(), !geometryOnly {
                    if let saved = try await finishedPreview(photo, edge: edge) {
                        outdated = saved.outdated
                        return saved.image
                    }
                    outdated = true
                }
            }
            return try await makePreview(photo, edits: edits, edge: edge, geometryOnly: geometryOnly || outdated,
                                   cacheable: &cacheable, outdated: &outdated)
        }
        try Task.checkCancellation()
        let image = try await draw()
        try Task.checkCancellation()
        var preview = Preview(image, source: outdated ? .outdated : .rendered)
        preview.nativeSize = nativeSize
        if cacheable {
            let frame = Frame(source: source, edits: photo.edits, preview: preview)
            remember(frame, at: .display(edge), limit: edge == 640 ? 24 : 2)
        }
        return preview
    }

    private func makeProxy(_ photo: Photo, lens: Bool, edge: Int, stamp: FileStamp) async throws -> CGImage {
        // A reinserted card can reuse the path. Never cache its frame under another original's digest.
        let frame = try await reducedOriginal(photo)
        try Task.checkCancellation()
        // Apply edits to the same thumbnail on the first request and after a cache hit.
        guard let data = try? jpeg(frame, quality: 0.94),
              let proxy = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = Self.thumbnail(proxy, edge: edge) else { return frame }
        let key = neutralKey(photo, lens: lens)
        // The file can be swapped after it was hashed.
        guard try await stamp.recheckOriginal(photo.url, digest: photo.digest) != nil else { throw Failure.changedOriginal }
        guard let file = file(key), (try? data.write(to: file, options: .atomic)) != nil else { return thumbnail }
        return thumbnail
    }

    private func makePreview(_ photo: Photo, edits: Edits, edge: Int, geometryOnly: Bool,
                             cacheable: inout Bool, outdated: inout Bool) async throws -> CGImage {
        // Crop and add grain before reducing the proxy to the grid or filmstrip size.
        let proxyEdge = edits.needsDetail ? 2048 : edge
        let neutral = neutralKey(photo, lens: edits.lens), file = file(neutral)
        let source: CGImage
        // Keep one decoded Develop frame for slider changes. Grid thumbnails never evict it.
        if proxyEdge == 2048, let activePreview, activePreview.file == file {
            source = activePreview.frame
        } else if let file, let frame = Self.read(file, edge: proxyEdge) {
            if edge == 2048 { activePreview = (file, frame) }
            source = frame
        } else if let stamp = try? await photo.askStamp(), !stamp.placeholder {
            do { source = try await makeProxy(photo, lens: edits.lens, edge: proxyEdge, stamp: stamp) }
            catch {
                // The original changed, is unreadable or macOS no longer supports it.
                // Its older picture is still this photograph, unlike a stand-in.
                guard !(error is CancellationError), !Task.isCancelled,
                      let proxy = older(neutral, edge: proxyEdge) else { throw error }
                (source, outdated, cacheable) = (proxy, true, false)
            }
        } else {
            // A corrupt proxy is a cache miss too. Only use older
            // proxies while disconnected, and never keep them after reconnect.
            if !geometryOnly, let saved = try await finishedPreview(photo, edge: edge) {
                (outdated, cacheable) = (saved.outdated, false)
                return saved.image
            }
            guard let proxy = older(neutral, edge: proxyEdge) else {
                throw Failure("Original and preview are unavailable.")
            }
            (source, cacheable, outdated) = (proxy, false, true)
        }
        try Task.checkCancellation()
        let native = max(photo.width, photo.height)
        return try develop(CIImage(cgImage: source), edits: edits, edge: edge, nativeEdge: native, geometryOnly: geometryOnly)
    }

    struct FinishedOriginal: Sendable {
        let data: Data
        let image: CIImage
        let orientation: Int?
    }

    nonisolated(nonsending) func readFinished(_ photo: Photo) async throws -> FinishedOriginal {
        let data = try await engine.read(photo, limit: Int(memory / 4))
        let (image, orientation) = try decodedPicture(photo.url, data: data, readOrientation: photo.exifOrientation == nil)
        return FinishedOriginal(data: data, image: image, orientation: orientation)
    }

    nonisolated(nonsending) func exportFrame(_ photo: Photo, edge: Int, format: CIFormat, outputSpace: CGColorSpace = Imaging.rgb,
                                 includeCredit: Bool? = nil, guide: BrushGuide? = nil,
                                 finished: ExportOriginal? = nil) async throws -> (image: CGImage, metadata: [CFString: Any], estimatedColour: Bool?, originalSize: CGSize, whiteBalance: WhiteBalance?) {
        try Task.checkCancellation()
        if let reason = photo.edits.masks?.brushFailure { throw Failure(reason) }
        if photo.isRaw {
            let data = try await engine.read(photo)
            let ((frame, masks), metadata) = try autoreleasepool {
                let metadata = includeCredit.map { photo.deliveryProperties(includeCredit: $0, raw: data) } ?? [:]
                let prepared: MaskSet?
                if let record = photo.edits.masks, record.limited, let guide, guide.matches(photo) {
                    prepared = try guide.prepared(record)
                } else { prepared = nil }
                return (try EngineFrame.forExport(data, edits: photo.edits, imaging: self, prepared: prepared), metadata)
            }
            try Task.checkCancellation()
            let image: CGImage
            if let exportRender, masks == nil {
                image = try await exportRender.image(frame, edits: photo.edits, edge: edge)
            } else {
                image = try frame.repaired(photo.edits.repairs).image(photo.edits, edge: edge, geometryOnly: false, prepared: masks)
            }
            try Task.checkCancellation()
            return (try context.convert(image, format: format, space: outputSpace), metadata, frame.estimatedColour,
                    frame.originalSize, frame.exportWhite(photo.edits))
        }
        let scoped = ScopedOriginal.current
        let stamp: FileStamp
        if let scoped {
            try scoped.require(photo.url)
            stamp = scoped.stamp
        } else { stamp = try await FileStamp.requireOriginal(photo.url) }
        let opened = if let finished { try await finished.openFinished(photo, imaging: self, stamp: stamp) }
                     else { try await readFinished(photo) }
        let image = try develop(opened.image, edits: photo.edits, edge: edge, nativeEdge: 0, format: format, outputSpace: outputSpace)
        let metadata = includeCredit.map { photo.deliveryProperties(includeCredit: $0, raw: opened.data) } ?? [:]
        if let scoped { try scoped.require(photo.url) }
        else if try await stamp.recheckOriginal(photo.url, digest: photo.digest) == nil { throw Failure.changedOriginal }
        photo.verifiedOrientation(opened.orientation)?.publish()
        return (image, metadata, nil, opened.image.extent.size, nil)
    }

    // Use the reference only for its embedded output profile. Keep the original
    // filter graph until the final RGB16 conversion, including out-of-sRGB colours.
    private static func referenceSpace(_ url: URL) throws -> CGColorSpace {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == UTType.tiff.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyProfileName] != nil,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              let space = image.colorSpace, space.model == .rgb, space.supportsOutput else {
            throw Failure("Expected a TIFF with an embedded RGB profile.")
        }
        return space
    }

    @discardableResult
    package func writeComparisonTIFF(_ photo: Photo, to destination: URL,
                                     proPhotoReference: URL? = nil) async throws -> Bool? {
        do {
            let space = try proPhotoReference.map(Self.referenceSpace) ?? Self.rgb
            let result = try await exportFrame(photo, edge: 0, format: .RGBA16, outputSpace: space)
            try writeRenderedTIFF(result.image, to: destination)
            return result.estimatedColour
        }
    }

    nonisolated func exportTIFF(_ image: CGImage, metadata: [CFString: Any] = [:]) throws -> Data {
        // ImageIO buffers a whole TIFF when writing to a consumer. Give it the
        // publisher's buffer directly, with room for metadata and space to grow.
        guard let data = NSMutableData(capacity: image.bytesPerRow * image.height + (1 << 20)),
              let writer = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else {
            throw Failure("Cannot write the image.")
        }
        CGImageDestinationAddImage(writer, image, metadata as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Failure("Cannot save the image.") }
        return Data(bytesNoCopy: data.mutableBytes, count: data.length,
                    deallocator: .custom { [data] _, _ in withExtendedLifetime(data) {} })
    }

    package func writeRenderedTIFF(_ image: CGImage, to destination: URL) throws {
        let data = try exportTIFF(image)
        try Self.publish(data, to: destination)
    }

    package func renderedJPEG(_ image: CGImage, options: ExportOptions) throws -> Data {
        try Task.checkCancellation()
        return try exportJPEG(Self.onWhite(image), options: options)
    }

    package func writeRenderedJPEG(_ image: CGImage, to destination: URL, options: ExportOptions) throws {
        let data = try renderedJPEG(image, options: options)
        try Self.publish(data, to: destination)
    }
}

extension Imaging {
    // Resolve orientation while this photo owns the preview. The next
    // candidate may replace activePicture before the canvas sees the result.
    package func nativeSize(_ photo: Photo) -> CGSize? {
        if photo.isRaw {
            guard let camera = engine.frame(photo.digest) else { return nil }
            return Self.outputSize(photo, native: camera.originalSize)
        }
        guard let picture = heldPicture(photo) else { return nil }
        return Self.outputSize(photo, preview: picture.frame.extent.size)
    }

    private static func outputSize(_ photo: Photo, preview: CGSize) -> CGSize? {
        let turned = (preview.width > preview.height) != (photo.width > photo.height)
        let size = turned ? CGSize(width: photo.height, height: photo.width) : CGSize(width: photo.width, height: photo.height)
        return outputSize(photo, native: size)
    }

    package static func outputSize(_ photo: Photo, native size: CGSize, edge: Int = 0) -> CGSize? {
        return try? photo.edits.withEngineSettings(edge: edge, geometryOnly: true) { edits in
            var settings = edits.pointee, w = 0, h = 0
            // With grain, a tight crop grows to the long edge asked for.
            settings.grain = edge > 0 && photo.edits.hasGrain ? 1 : 0
            guard sg_develop_size(Int(size.width), Int(size.height), &settings, &w, &h) == 0 else { return nil }
            return CGSize(width: w, height: h)
        }
    }

    private func checkDetailMemory(_ photo: Photo, rect: CGRect) throws {
        // Budget for the decoded original, global guides and filter scratch.
        let pixels = Double(photo.width) * Double(photo.height)
        let needed = pixels * 48 + rect.width * rect.height * 80
        guard needed <= Double(memory) * 0.60 else { throw Failure("Not enough memory for this view.") }
    }

    package func prepareOriginal(_ photo: Photo, rect: CGRect) async throws {
        guard let size = engine.ready(photo)?.originalSize, size.width * size.height <= 65_000_000 else { return }
        try await withPhoto(photo, .screen) {
            try Task.checkCancellation()
            try checkDetailMemory(photo, rect: rect)
            try await engine.prepareOriginal(photo, imaging: self)
        }
    }

    package func nativeImage(_ photo: Photo, rect: CGRect, pan: Bool = false) async throws -> CGImage? {
        try await withCanvas(photo, bytesPerPixel: 48) {
            try await readNative(photo, rect: rect, pan: pan)
        }
    }

    private func readNative(_ photo: Photo, rect: CGRect, pan: Bool) async throws -> CGImage? {
        try checkDetailMemory(photo, rect: rect)
        let image = try await engine.region(photo, rect: rect, imaging: self, panning: pan)
        try Task.checkCancellation()
        return image
    }

    // Give back the neighbour’s full decode when the small region is ready.
    // Its queue shares the colour context without evicting the active photo.
    package func nextDetail(_ photo: Photo, rect: @Sendable (CGSize) -> CGRect) async throws -> CGImage? {
        let next = Imaging(sharingContextWith: self)
        return try await next.withPhoto(photo, .preview, bytesPerPixel: 48) {
            try await PhotoBudget.$spare.withValue(true) {
                try PhotoBudget.checkReader()
                try checkDetailMemory(photo, rect: .zero)
                if photo.isRaw { _ = try await next.engine.prepare(photo, imaging: next) }
                else { _ = try await next.picturePreview(photo) }
                try PhotoBudget.checkReader()
                guard let size = await next.nativeSize(photo) else { return nil }
                return try await next.readDetail(photo, rect: rect(size), pan: false)
            }
        }
    }

    package func dragDetailImage(_ photo: Photo, rect: @Sendable (CGSize) -> CGRect) async throws -> CGImage? {
        guard let base = lastCanvas, base.source == photo.renderID,
              let size = nativeSize(photo) else { return nil }
        try Task.checkCancellation()
        return try await engine.dragDetail(photo, rect: rect(size), over: base.frame)?.image()
    }

    // At 100% the slider guides build a whole linear photo.
    // On smaller Macs share the queue with full-size exports.
    package nonisolated func prepareDetailDrag(_ photo: Photo, rect: CGRect, scene: Bool) async {
        let turn = scene && memory < 16 << 30 ? await startPhoto(photo, .preview) : nil
        defer { turn?() }
        await engine.prepareGuides(photo, rect: rect, scene: scene)
    }

    package func detailImage(_ photo: Photo, rect: CGRect, pan: Bool = false) async throws -> CGImage? {
        try await withCanvas(photo, bytesPerPixel: 48) {
            try await readDetail(photo, rect: rect, pan: pan)
        }
    }

    private func readDetail(_ photo: Photo, rect: CGRect, pan: Bool) async throws -> CGImage? {
        guard let image = try await readNative(photo, rect: rect, pan: pan) else { return nil }
        if photo.mayHaveAlpha { return try Self.onWhite(context.convert(image, format: .RGBA8, space: Self.rgb)) }
        // A cropped mask render shares the whole photo's storage. Keep only
        // the patch when the close-up holds two slider positions.
        guard !pan, photo.edits.masks?.needsPlane == true else { return image }
        guard let space = image.colorSpace,
              let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
                                     bytesPerRow: 0, space: space, bitmapInfo: image.bitmapInfo.rawValue) else {
            throw Failure("Could not draw the preview.")
        }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bitmap.makeImage()
    }

    package func detail(_ photo: Photo, rect: CGRect, pan: Bool = false) async throws -> CanvasFrame? {
        guard let displayed = try await detailImage(photo, rect: rect, pan: pan) else { return nil }
        let renderer = try canvasRenderer ?? CanvasFrame.Renderer()
        canvasRenderer = renderer
        return try CanvasFrame(renderer: renderer, context: context, image: CIImage(cgImage: displayed))
    }
}
