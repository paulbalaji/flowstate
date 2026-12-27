import Grain
import Metal
import os
import SwiftUI

struct PhotoCanvas: NSViewRepresentable {
    let engine: Imaging
    let picture: Photo
    let revision: Int
    let clipping: Bool
    let main: Bool
    let scrubbing: Bool
    let prepared: (CGSize) -> Void
    let changed: (Result<CanvasFrame, Error>) -> Void
    #if TIMING
    let input = WindowTiming.input
    #endif

    func makeNSView(context: Context) -> PhotoSurface { PhotoSurface() }
    func updateNSView(_ view: PhotoSurface, context: Context) { view.request(self) }
    static func dismantleNSView(_ view: PhotoSurface, coordinator: ()) { view.stop() }
}

package final class PhotoSurface: NSView {
    private let surface = CAMetalLayer()
    private var ready: (frame: CanvasFrame, request: PhotoCanvas)?
    package var frameToDraw: CanvasFrame? { ready?.frame }
    private let generation = OSAllocatedUnfairLock(initialState: 0)
    private var submission = 0
    private var presented = 0
    private var clipping = false
    private var edits: Edits?
    private var pending: PhotoCanvas?
    private var rendering: Task<Void, Never>?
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
        rendering?.cancel()
        pending = nil
    }

    // One request in flight. Keep only the newest edit while it renders.
    // SwiftUI replaces this view when the source or revision changes.
    func request(_ request: PhotoCanvas) {
        let changed = clipping != request.clipping
        clipping = request.clipping
        guard edits != request.picture.edits else {
            if changed { redraw() }
            return
        }
        // An Undo, paste or reset supersedes even work already on the GPU.
        // During a drag keep feeding the display between pointer samples.
        if !request.scrubbing {
            generation.withLock { $0 += 1 }
            ready = nil
        }
        edits = request.picture.edits
        pending = request
        guard rendering == nil else { return }
        rendering = Task(priority: .userInitiated) {
            defer { rendering = nil }
            while let next = pending, !Task.isCancelled {
                pending = nil
                let batch = generation.withLock { $0 }
                #if TIMING
                let start = CACurrentMediaTime()
                defer { if next.main { WindowTiming.waited(.canvas, start, CACurrentMediaTime()) } }
                #endif
                do {
                    let frame = try await next.engine.canvas(next.picture, revision: next.revision)
                    try Task.checkCancellation()
                    guard generation.withLock({ $0 == batch }) else { continue }
                    #if TIMING
                    if next.main {
                        answer = WindowTiming.Update(area: .canvas, photo: next.picture.id.value, input: next.input,
                                                     requested: start, complete: true)
                    }
                    #endif
                    ready = (frame, next)
                    next.prepared(CGSize(width: frame.width, height: frame.height))
                    if surface.device == nil { surface.device = frame.texture.device }
                    redraw()
                } catch {
                    if !Task.isCancelled && pending == nil { next.changed(.failure(error)) }
                }
            }
        }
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
    @objc private func visibilityChanged(_ notification: Notification) { redraw() }

    package override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); redraw() }
    package override func setFrameSize(_ newSize: NSSize) {
        if frame.size == newSize { return }
        super.setFrameSize(newSize)
        redraw()
    }

    // Offscreen capture reads the prepared texture directly. There is no
    // display to present a drawable on until the window becomes visible.
    private func redraw() {
        guard let (frame, request) = ready, window?.occlusionState.contains(.visible) == true, !bounds.isEmpty else { return }
        submission += 1
        let draw = submission, batch = generation.withLock { $0 }
        let size = convertToBacking(bounds).size
        // Pan moves this layer in the scroll view. Cap its backing at the
        // source resolution even at 2× on a Retina display. No edit or new
        // drawable is needed for a scroll offset change.
        let pixels = CGSize(width: min(CGFloat(frame.width), max(1, size.width.rounded())),
                            height: min(CGFloat(frame.height), max(1, size.height.rounded())))
        if surface.drawableSize != pixels { surface.drawableSize = pixels }
        guard let drawable = surface.nextDrawable(),
              let command = frame.draw(to: drawable.texture, clipping: clipping) else { retry(draw); return }
        #if TIMING
        if let answer {
            WindowTiming.submitted(answer, drawable)
        }
        #endif
        let shown: @MainActor @Sendable (Bool) -> Void = { [weak self] visible in
            guard let self, generation.withLock({ $0 == batch }), presented < draw else { return }
            guard visible else { retry(draw); return }
            #if TIMING
            if submission == draw { answer = nil }
            #endif
            presented = draw
            request.changed(.success(frame))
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
                DispatchQueue.main.async { self?.retry(draw) }
            }
        }
        command.commit()
    }

    private func retry(_ draw: Int) {
        guard submission == draw, ready != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            guard let self, submission == draw, presented < draw else { return }
            redraw()
        }
    }
}
