import Grain
import Metal
import os
import SwiftUI

struct PhotoCanvas: NSViewRepresentable {
    let engine: Imaging
    var picture: Photo
    let revision: Int
    let clipping: Bool
    let main: Bool
    let developing: Bool
    var scrubbing: Bool
    let previewing: Bool
    let covered: Bool
    /// The crop tool draws the photo itself.
    let hidden: Bool
    let viewport: CGRect
    /// The photo's size, or nil until its first picture tells.
    let canvas: CGSize?
    let zoom: Int
    var live: CanvasFrame?
    var canPan = false
    var editing = false
    var panning: Bool { canPan && !scrubbing && !editing }
    weak var library: Library?
    let prepared: (PhotoSurface.Picture, CGSize?) -> Void
    let changed: (Result<(PhotoSurface.Picture, CGRect?), Error>) -> Void

    // Reveal Fit on presentation when we can blend in finer detail.
    // Crops can change size and the clipping marks do not blend.
    var holdForRefinement: Bool {
        covered && (picture.edits.cropped || clipping || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    // One strip beyond the tile still contains enlarged preview pixels.
    static func sharpArea(_ viewport: CGRect, tile: CGRect?) -> CGRect? {
        tile?.contains(viewport) == true ? viewport : nil
    }
    #if TIMING
    var input = WindowTiming.input
    #endif

    func makeNSView(context: Context) -> PhotoSurface { PhotoSurface() }
    func updateNSView(_ view: PhotoSurface, context: Context) {
        if main, developing { library?.developSurface = view }
        view.request(self)
    }
    static func dismantleNSView(_ view: PhotoSurface, coordinator: ()) { view.stop() }
}

package final class PhotoSurface: NSView {
    private let surface = CAMetalLayer()
    // A callback can outlive the view update that created it. Carry the edits
    // and generation that made these pixels all the way to presentation.
    struct Picture {
        let frame: CanvasFrame
        let request: PhotoCanvas
        let generation: Int
        let settled: Bool
    }
    private typealias Tile = (frame: CanvasFrame, rect: CGRect, edits: Edits, exact: Bool)
    private(set) var ready: Picture?
    private var saved: (picture: Picture, tile: Tile?)?
    // Offscreen checks exercise the same viewport and sampler as a drawable.
    package func captureTexture() throws -> MTLTexture? {
        guard let ready else { return nil }
        guard let view, view.zoom != 0 else { return ready.frame.texture }
        guard let detail, detail.edits == ready.request.picture.edits, PhotoCanvas.sharpArea(view.viewport, tile: detail.rect) != nil else { return nil }
        let pixels = convertToBacking(bounds)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Int(pixels.width.rounded()), height: Int(pixels.height.rounded()), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let texture = ready.frame.texture.device.makeTexture(descriptor: descriptor),
              let command = draw(ready.frame, to: texture) else { throw Failure("Could not capture the photo.") }
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw Failure("Could not draw the photo.") }
        return texture
    }
    private var view: PhotoCanvas?
    private var detail: Tile?
    private var requested: (rect: CGRect, edits: Edits)?
    private var opening: Task<Void, Error>?
    private var warming: Task<Void, Never>?
    private var refining: Task<Void, Never>?
    private let generation = OSAllocatedUnfairLock(initialState: 0)
    private var submission = 0
    private var presented = 0
    private var awaitingPresentation: Int?
    private var retries = 0
    private var clipping = false
    private var live: CanvasFrame?
    private var edits: Edits?
    private struct Rendered: Sendable {
        let frame: CanvasFrame
        var stamp: FileStamp?
        var tile: CanvasFrame?
    }
    private typealias Completion = @MainActor @Sendable () -> Void
    private typealias Draw = @Sendable () async -> Completion
    private var pending: AsyncStream<Draw>.Continuation?
    private var latest = 0
    private(set) var settlingFit = false
    private var fadingFit: CanvasFrame?
    private var detailOpacity: Float = 1
    private var rendering: Task<Void, Never>?
    var drawing: Edits? { rendering == nil ? nil : edits }
    private var checking: Task<Void, Never>?
    #if TIMING
    private var answer: WindowTiming.Update?
    #endif

    package override init(frame: NSRect) {
        super.init(frame: frame)
        surface.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        surface.pixelFormat = .bgra8Unorm
        surface.isOpaque = false
        layer = surface
        wantsLayer = true
    }

    package required init?(coder: NSCoder) { nil }
    package override var isFlipped: Bool { true }
    package override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func stop() {
        generation.withLock { $0 += 1 }
        ready = nil
        checking?.cancel()
        checking = nil
        saved = nil
        opening?.cancel()
        warming?.cancel()
        cancelDrawing()
        cancelRefinement()
        if let view, view.canPan { Task { await view.engine.engine.endPan() } }
        view = nil
        detail = nil
    }

    // Start Fit from the pointer event. SwiftUI will supply any geometry
    // changes later, and request sees the same edits already in flight.
    func stage(_ photo: Photo?, in library: Library) {
        guard var next = view, next.library === library, next.main, next.developing, next.zoom == 0 else { return }
        guard let photo else {
            if next.scrubbing {
                edits = nil
                generation.withLock { $0 += 1 }
                cancelDrawing()
            }
            return
        }
        guard !next.hidden, !next.previewing, next.live == nil, next.picture.renderID == photo.renderID,
              next.revision == library.revision(for: photo), library.current == photo.id,
              !library.closed, !library.originalOffline, !library.cropTool, library.heldPanel == nil,
              !library.before || library.compare else { return }
        next.picture = photo
        next.scrubbing = true
        #if TIMING
        next.input = WindowTiming.input
        #endif
        request(next)
    }

    // One request in flight. Keep only the newest edit while it renders.
    // Keep the surface showing its last frame when an original check requests fresh pixels.
    func request(_ request: PhotoCanvas) {
        let samePhoto = view?.picture.renderID == request.picture.renderID
        let refresh = view?.revision != request.revision
        let leaving = view?.previewing == true && !request.previewing
        // Releasing the pointer changes the requested quality even when
        // the last drag already drew these exact edits.
        let released = view?.scrubbing == true && !request.scrubbing
        let starting = view?.scrubbing == false && request.scrubbing
        if request.previewing, view?.previewing != true, let ready { saved = (ready, detail) }
        if refresh { detail = nil }
        let changed = refresh || clipping != request.clipping || view?.live !== request.live || view?.viewport != request.viewport ||
            view?.canvas != request.canvas || view?.zoom != request.zoom || view?.scrubbing != request.scrubbing ||
            view?.hidden != request.hidden || view?.panning != request.panning ||
            view?.editing != request.editing || view?.developing != request.developing || view?.previewing != request.previewing
        #if TIMING
        if request.main, request.zoom > 0, view?.viewport != request.viewport, edits == request.picture.edits {
            answer = WindowTiming.Update(area: .canvas, photo: request.picture.id.value, input: WindowTiming.input,
                                         requested: CACurrentMediaTime(), complete: true)
        }
        #endif
        if changed || edits != request.picture.edits {
            retries = 0
            warming?.cancel()
            if request.main, request.picture.isRaw, request.zoom > 0, !request.scrubbing, !request.previewing, !request.viewport.isEmpty {
                warming = Task(priority: .utility) { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    await self?.refining?.value
                    guard !Task.isCancelled else { return }
                    await request.engine.prepareDetailDrag(request.picture, rect: request.viewport, scene: request.zoom == 1)
                }
            }
        }
        // A Fit drag can still use the original being prepared for zoom.
        // Match the edits baked into EngineFrame before keeping that work.
        if opening != nil, refresh || !request.developing || request.zoom == 0 && (
            view?.zoom != 0 || request.hidden || view?.picture.renderID != request.picture.renderID ||
            edits?.cameraNoise != request.picture.edits.cameraNoise || edits?.repairs != request.picture.edits.repairs
        ) {
            opening?.cancel()
            opening = nil
        }
        if let view, view.canPan, !request.canPan {
            cancelRefinement()
            Task { await view.engine.engine.endPan() }
        } else if let view, view.panning, !request.panning {
            cancelRefinement()
            Task { await view.engine.engine.invalidatePan() }
        }
        // A revision or layout update can replace the release request. Keep
        // the main Fit urgent for this edit, including one entered by key.
        settlingFit = samePhoto && request.main && request.zoom == 0 && !request.scrubbing && !request.previewing &&
            (settlingFit || released || leaving || edits != request.picture.edits)
        view = request
        clipping = request.clipping
        guard refresh || leaving || released || starting || edits != request.picture.edits else {
            if changed { refine(); redraw() }
            return
        }
        // An Undo, paste or reset supersedes even work already on the GPU.
        // During a drag keep feeding the display between pointer samples.
        cancelRefinement()
        edits = request.picture.edits
        if refresh || !request.scrubbing || leaving || starting { generation.withLock { $0 += 1 } }
        if leaving {
            // Moving away must not wait behind a slow preset, even at 100%.
            defer { saved = nil }
            if let saved, !saved.picture.request.scrubbing, saved.picture.request.revision == request.revision,
               saved.picture.request.picture.edits == edits {
                cancelDrawing()
                let restored = Picture(frame: saved.picture.frame, request: request,
                                       generation: generation.withLock { $0 }, settled: saved.picture.settled)
                ready = restored
                detail = saved.tile
                // A preset may have changed the crop. Restore the layout
                // outside SwiftUI's update, as for a newly rendered picture.
                let frame = restored.frame
                Task { [weak self] in
                    guard let self, ready?.generation == restored.generation, ready?.frame === frame,
                          view?.previewing == false else { return }
                    request.prepared(restored, request.picture.needsDetails ? nil : frame.nativeSize)
                }
                refine()
                redraw()
                return
            }
        }
        if !request.scrubbing && !request.previewing {
            // Keep the last matching tile until the padded section arrives.
            if detail?.edits != request.picture.edits { detail = nil }
            if !refresh && !released { ready = nil }
        }
        if starting {
            // A native draw checks cancellation between stages. Never
            // queue a fresh drag behind the previous release.
            cancelDrawing()
        }
        enqueue(request, settling: (leaving || released) && detail == nil)
    }

    private func cancelDrawing() {
        pending?.finish()
        pending = nil
        rendering?.cancel()
        rendering = nil
    }

    // One draw in flight, one replaceable request. The next draw can start
    // even while the main thread is laying out the last frame's controls.
    private func startDrawing() {
        let (draws, input) = AsyncStream<Draw>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pending = input
        rendering = Task.detached(priority: .userInitiated) {
            // Do not queue textures behind a busy main thread either.
            let delivery = OSAllocatedUnfairLock<Completion?>(initialState: nil)
            for await draw in draws {
                guard !Task.isCancelled else { return }
                let completed = await draw()
                guard !Task.isCancelled else { return }
                let first = delivery.withLock { slot in
                    let empty = slot == nil
                    slot = completed
                    return empty
                }
                if first {
                    DispatchQueue.main.async {
                        let show = delivery.withLock { slot in
                            defer { slot = nil }
                            return slot
                        }
                        show?()
                    }
                }
            }
        }
    }

    private func enqueue(_ next: PhotoCanvas, settling: Bool) {
        if pending == nil { startDrawing() }
        latest += 1
        let number = latest
        let batch = generation.withLock { $0 }
        #if TIMING
        let start = CACurrentMediaTime()
        #endif
        let finish: @MainActor @Sendable (Result<Rendered, Error>) -> Void = { [self] result in
            #if TIMING
            if next.main { WindowTiming.waited(.canvas, start, CACurrentMediaTime()) }
            #endif
            guard generation.withLock({ $0 == batch }) else { return }
            if number == latest {
                pending?.finish()
                pending = nil
                rendering = nil
            }
            do {
                let rendered = try result.get(), frame = rendered.frame
                // A first drag may have changed the thumbnail during
                // decode. Don't flash the unedited RAW over that change.
                if ready == nil, !next.scrubbing, pending != nil { return }
                #if TIMING
                if next.main {
                    answer = WindowTiming.Update(area: .canvas, photo: next.picture.id.value, input: next.input,
                                                 requested: start, complete: true)
                }
                #endif
                if let stamp = rendered.stamp, checking == nil {
                    checking = Task { [weak self] in
                        let current = try? await next.engine.stillCurrent(next.picture, stamp: stamp)
                        guard let self, !Task.isCancelled else { return }
                        checking = nil
                        guard current == false, let view, view.picture.renderID == next.picture.renderID else { return }
                        stop()
                        self.request(view)
                    }
                }
                let picture = Picture(frame: frame, request: next, generation: batch, settled: false)
                ready = picture
                if let tile = rendered.tile {
                    detail = (tile, next.viewport, next.picture.edits, false)
                } else {
                    next.prepared(picture, next.picture.needsDetails ? nil : frame.nativeSize)
                    refine(settling: settling)
                    if surface.device == nil { surface.device = frame.texture.device }
                }
                redraw()
            } catch {
                if pending == nil { next.changed(.failure(error)) }
            }
        }
        let engine = next.engine, photo = next.picture, revision = next.revision, scrubbing = next.scrubbing
        pending?.yield {
            do {
                if next.zoom > 0, let detail = try await self.drawDetail(next) {
                    return { finish(.success(detail)) }
                }
                try Task.checkCancellation()
                let (frame, stamp) = try await engine.canvas(photo, revision: revision, scrubbing: scrubbing, onScreen: true)
                return { finish(.success(Rendered(frame: frame, stamp: stamp))) }
            } catch {
                return { finish(.failure(error)) }
            }
        }
    }

    private func drawDetail(_ next: PhotoCanvas) async throws -> Rendered? {
        // Reuse the slider path while the preview fits the same
        // viewport. A new crop needs its own dimensions first.
        let native = next.previewing ? await next.engine.nativeSize(next.picture) : nil
        if next.scrubbing || native != nil && native == next.canvas, opening == nil, let base = ready, base.request.revision == next.revision,
           let live = try await next.engine.engine.dragDetail(next.picture, rect: next.viewport, over: base.frame) {
            return Rendered(frame: base.frame, tile: live)
        }
        return nil
    }

    private func cancelRefinement() {
        refining?.cancel()
        refining = nil
        fadingFit = nil
        detailOpacity = 1
        requested = nil
    }

    // Wait only at Fit. A zoom before the delay gets the usual foreground
    // read. A zoom during decoding joins that read through opening.
    private func prepareZoom(_ view: PhotoCanvas) {
        let photo = view.picture
        guard view.main, view.developing, !view.hidden, !view.editing, photo.isRaw,
              !photo.needsDetails, photo.edits.masks == nil, opening == nil else { return }
        warming?.cancel()
        warming = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            let mac = ProcessInfo.processInfo
            guard !mac.isLowPowerModeEnabled, mac.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
            let release = await view.engine.startPhoto(photo, .preview)
            guard let self, !Task.isCancelled else { release(); return }
            opening = Task(priority: .medium) { [weak self] in
                defer { release() }
                await release.hold { await view.engine.engine.prepareZoom(photo) }
                if !Task.isCancelled { self?.opening = nil }
            }
        }
    }

    /// The last frame has everything asked for so far, in full quality.
    private var drawn: Bool {
        guard let view, !view.scrubbing, let ready, !ready.request.scrubbing else { return false }
        return ready.request.revision == view.revision && ready.request.picture.edits == view.picture.edits
    }

    /// Nothing is left to draw for this photo, neither at Fit nor close up.
    func rests(on photo: Photo) -> Bool {
        guard let view, drawn, view.picture.renderID == photo.renderID else { return false }
        return view.zoom == 0 ? refining == nil : requested == nil
    }

    private func refine(settling: Bool = false) {
        guard let view, let canvas = view.canvas, let ready, drawn else {
            cancelRefinement()
            detail = nil
            return
        }
        if view.zoom == 0 {
            cancelRefinement()
            detail = nil
            guard view.live == nil, !view.previewing, ready.frame.source == .rendered else { return }
            guard view.engine.needsFit(view.picture, canvas: true) else {
                prepareZoom(view)
                return
            }
            guard !ready.settled, !view.picture.isRaw || view.engine.hasEngineFrame(view.picture) else { return }
            let afterEdit = view.main ? settlingFit : settling
            refining = Task(priority: view.main ? .userInitiated : .utility) { [weak self] in
                do {
                    // Let navigation pass and give the main picture priority.
                    if !afterEdit || !view.main { try await Task.sleep(for: .milliseconds(view.main ? 120 : 600)) }
                    let frame = try await view.engine.settledCanvas(view.picture, over: ready.frame, main: view.main)
                    guard let self, !Task.isCancelled else { return }
                    // The opening image fades out on presentation. Only blend
                    // here when the reduced frame was itself on screen.
                    if let frame, !afterEdit, self.view?.holdForRefinement != true {
                        fadingFit = frame
                        try await blend()
                        fadingFit = nil
                    }
                    refining = nil
                    let settled = Picture(frame: frame ?? ready.frame, request: view, generation: ready.generation, settled: true)
                    self.ready = settled
                    if let frame { view.prepared(settled, view.picture.needsDetails ? nil : frame.nativeSize) }
                    redraw()
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    refining = nil
                    view.changed(.failure(error))
                }
            }
            return
        }
        // The new crop can be smaller than the old viewport.
        if let native = ready.frame.nativeSize, native != canvas { return }
        let photo = view.picture
        let bounds = CGRect(origin: .zero, size: canvas)
        let pixels = view.viewport
        if let requested, requested.edits == photo.edits, requested.rect.contains(pixels) { return }
        // A reversal can return to the current section before the next one arrives.
        cancelRefinement()
        // Start the next section while the current margin still covers
        // the viewport. Keep drawing it over Fit until the replacement lands.
        if view.previewing, let detail, detail.edits == photo.edits, detail.rect.contains(pixels) { return }
        let ahead = pixels.insetBy(dx: -64, dy: -64).intersection(bounds)
        if let detail, detail.exact, detail.edits == photo.edits, detail.rect.contains(ahead) { return }
        let rect = pixels.insetBy(dx: -160, dy: -160).intersection(bounds)
        requested = (rect, photo.edits)
        // On returning from Grid only Fit is resident. A drag can draw
        // from it immediately while the original opens on the detail queue.
        if view.developing, photo.isRaw, opening == nil, detail == nil, view.engine.hasEngineFrame(photo) {
            opening = Task(priority: .userInitiated) { [weak self] in
                defer { if !Task.isCancelled { self?.opening = nil } }
                try await view.engine.prepareOriginal(photo, rect: rect)
            }
        }
        let loading = opening
        refining = Task(priority: .userInitiated) { [weak self] in
            do {
                try await loading?.value
                try Task.checkCancellation()
                let frame = try await view.engine.detail(photo, rect: rect, pan: view.panning)
                guard let self, !Task.isCancelled else { return }
                requested = nil
                guard let frame else {
                    // A transparent pixel may only survive at full resolution.
                    detail = nil
                    view.prepared(ready, nil)
                    return
                }
                detail = (frame, rect, photo.edits, true)
                // Only blend a Fit drag into native detail. Pans and
                // replacement of a live native frame stay immediate.
                if settling { try await blend() }
                redraw()
            } catch {
                guard let self, !Task.isCancelled else { return }
                requested = nil
                view.changed(.failure(error))
            }
        }
    }

    private func blend() async throws {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let start = CACurrentMediaTime()
        repeat {
            detailOpacity = min(1, Float((CACurrentMediaTime() - start) / 0.120))
            if detailOpacity == 1 { return }
            redraw()
            try await Task.sleep(for: .milliseconds(8))
            try Task.checkCancellation()
        } while true
    }

    private func draw(_ frame: CanvasFrame, to target: MTLTexture) -> MTLCommandBuffer? {
        guard let view, view.zoom > 0, let canvas = view.canvas else {
            return frame.draw(to: target, clipping: clipping, detail: fadingFit, detailOpacity: detailOpacity)
        }
        let tile = view.live == nil && detail?.edits == ready?.request.picture.edits ? detail : nil
        return frame.draw(to: target, clipping: clipping, viewport: view.viewport, canvas: canvas,
                          detail: tile?.frame, region: tile?.rect ?? .zero, detailOpacity: detailOpacity)
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let event = NSWindow.didChangeOcclusionStateNotification
        NotificationCenter.default.removeObserver(self, name: event, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)), name: event, object: window)
            redraw()
        }
    }
    @objc private func visibilityChanged(_ notification: Notification) {
        retries = 0
        redraw()
    }

    package override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); redraw() }
    package override func setFrameSize(_ newSize: NSSize) {
        if frame.size == newSize { return }
        super.setFrameSize(newSize)
        redraw()
    }

    // Offscreen capture reads the prepared texture directly. There is no
    // display to present a drawable on until the window becomes visible.
    private func redraw() {
        // macOS drops every frame of a transparent layer.
        // The first picture arrives before the layout knows its size, and would fill a square.
        guard let view, !view.hidden, view.canvas != nil, let ready, window?.occlusionState.contains(.visible) == true, !bounds.isEmpty else { return }
        let frame = ready.frame, request = ready.request
        if view.zoom == 0, view.holdForRefinement, refining != nil { return }
        submission += 1
        let draw = submission, batch = ready.generation
        let size = convertToBacking(bounds).size
        // A zoomed drawable covers the viewport, never the whole original.
        let fit = view.zoom == 0
        // Blend at the incoming resolution. Otherwise the sharper crop
        // stays small until the very last frame of the fade.
        let target = fadingFit ?? frame
        let pixels = CGSize(width: min(fit ? CGFloat(target.width) : .infinity, max(1, size.width.rounded())),
                            height: min(fit ? CGFloat(target.height) : .infinity, max(1, size.height.rounded())))
        if surface.drawableSize != pixels { surface.drawableSize = pixels }
        guard let drawable = surface.nextDrawable(),
              let command = self.draw(view.live ?? frame, to: drawable.texture) else { retry(draw); return }
        #if TIMING
        if let answer {
            WindowTiming.submitted(answer, drawable)
        }
        #endif
        // Record the tile submitted with this drawable. A later task may have
        // finished by the time Metal calls the presentation handler.
        let sharp = view.zoom > 0 && detailOpacity == 1 && detail?.edits == request.picture.edits
            ? PhotoCanvas.sharpArea(view.viewport, tile: detail?.rect) : nil
        let shown: @MainActor @Sendable (Bool) -> Void = { [weak self] visible in
            guard let self, generation.withLock({ $0 == batch }), presented < draw else { return }
            if submission == draw { awaitingPresentation = nil }
            guard visible else { retry(draw); return }
            #if TIMING
            if submission == draw { answer = nil }
            #endif
            if submission == draw { retries = 0 }
            presented = draw
            request.changed(.success((ready, sharp)))
        }
        drawable.addPresentedHandler { @Sendable result in
            let visible = result.presentedTime > 0
            DispatchQueue.main.async { shown(visible) }
        }
        // Present on the Metal callback queue. Waiting for the main run
        // loop here competes with the next drag sample and holds a drawable.
        nonisolated(unsafe) let submitted = drawable
        command.addCompletedHandler { @Sendable [weak self, generation] result in
            if result.status == .completed {
                generation.withLock { if $0 == batch { submitted.present() } }
            } else {
                let error = result.error
                DispatchQueue.main.async {
                    guard generation.withLock({ $0 == batch }) else { return }
                    self?.retry(draw, error: error)
                }
            }
        }
        awaitingPresentation = draw
        command.commit()
        // A dropped drawable normally reports a zero time. If Metal never calls
        // back, the last slider sample has no later draw to take its place.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, submission == draw, awaitingPresentation == draw, generation.withLock({ $0 == batch }),
                  rendering == nil, window?.occlusionState.contains(.visible) == true else { return }
            Logger().notice("No presentation after one second. Retrying the prepared photo.")
            retry(draw)
        }
    }

    private func retry(_ draw: Int, error: Error? = nil) {
        guard submission == draw, presented < draw, ready != nil else { return }
        awaitingPresentation = nil
        let batch = generation.withLock { $0 }
        // macOS drops frames while a display wakes or a window comes back. Keep
        // the finished picture and try again, less often the longer it takes.
        // A rejected command will not improve by resubmitting the same work.
        let pause: Double = retries < 2 ? 0.02 : min(5, 0.05 * Double(1 << min(retries, 8)))
        DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self] in
            guard let self, submission == draw, presented < draw, generation.withLock({ $0 == batch }),
                  let ready, ready.request.picture.edits == edits else { return }
            guard let error else {
                retries += 1
                redraw()
                return
            }
            Logger().error("Presentation failed: \(error.localizedDescription)")
            generation.withLock { $0 += 1 }
            self.ready = nil
            cancelDrawing()
            cancelRefinement()
            ready.request.changed(.failure(Failure("Could not display this photo.")))
        }
    }
}
