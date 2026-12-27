import Grain
import Metal
import SwiftUI

struct PhotoCanvas: NSViewRepresentable {
    let engine: Imaging
    let picture: Photo
    let revision: Int
    let clipping: Bool
    let main: Bool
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
    package private(set) var frameToDraw: CanvasFrame?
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
        rendering?.cancel()
        pending = nil
    }

    // One request in flight. Keep only the newest edit while it renders.
    // SwiftUI replaces this view when the source or revision changes.
    func request(_ request: PhotoCanvas) {
        if clipping != request.clipping {
            clipping = request.clipping
            redraw()
        }
        guard edits != request.picture.edits else { return }
        edits = request.picture.edits
        pending = request
        guard rendering == nil else { return }
        rendering = Task(priority: .userInitiated) {
            defer { rendering = nil }
            while let next = pending, !Task.isCancelled {
                pending = nil
                #if TIMING
                let start = CACurrentMediaTime()
                defer { if next.main { WindowTiming.waited(.canvas, start, CACurrentMediaTime()) } }
                #endif
                do {
                    let frame = try await next.engine.canvas(next.picture, revision: next.revision)
                    try Task.checkCancellation()
                    #if TIMING
                    if next.main {
                        answer = WindowTiming.Update(area: .canvas, photo: next.picture.id, input: next.input,
                                                     requested: start, complete: true)
                    }
                    #endif
                    frameToDraw = frame
                    next.changed(.success(frame))
                    if surface.device == nil { surface.device = frame.texture.device }
                    redraw()
                } catch {
                    if !Task.isCancelled && pending == nil { next.changed(.failure(error)) }
                }
            }
        }
    }

    package override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); redraw() }
    package override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); redraw() }
    package override func setFrameSize(_ newSize: NSSize) {
        if frame.size == newSize { return }
        super.setFrameSize(newSize)
        redraw()
    }

    private func redraw() {
        guard let frame = frameToDraw, window != nil, !bounds.isEmpty else { return }
        let size = convertToBacking(bounds).size
        // Pan moves this layer in the scroll view. Cap its backing at the
        // source resolution even at 2× on a Retina display. No edit or new
        // drawable is needed for a scroll offset change.
        let pixels = CGSize(width: min(CGFloat(frame.width), max(1, size.width.rounded())),
                            height: min(CGFloat(frame.height), max(1, size.height.rounded())))
        if surface.drawableSize != pixels { surface.drawableSize = pixels }
        guard let drawable = surface.nextDrawable(),
              let command = frame.draw(to: drawable.texture, clipping: clipping) else { return }
        #if TIMING
        if let answer {
            WindowTiming.submitted(answer, drawable)
            self.answer = nil
        }
        #endif
        command.present(drawable)
        command.commit()
    }
}
