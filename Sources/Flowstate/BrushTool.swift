import Grain
import SwiftUI

// Only this actor touches mutable coverage. The main thread batches pointer
// samples while a frame is drawing, without dropping points along the stroke.
private actor Painter {
    let brush: BrushSession

    init(_ engine: Imaging, _ photo: Photo, _ target: BrushTarget) async throws {
        brush = try await engine.brush(photo, target: target)
    }

    func draw(_ points: [CGPoint], size: CGSize, start: BrushTip?, erase: Bool,
              edge: Int, adjusted: Bool, colour: [Float]?) throws -> (CanvasFrame?, CGImage?, BrushGuide) {
        if let start { try brush.down(start, erase: erase) }
        for point in points { try brush.input(point, in: size) }
        let image = adjusted ? try brush.preview(edge: edge) : nil
        return (image, colour.flatMap { brush.overlay(edge: 768, colour: $0) }, brush.guide)
    }

    func lift() throws -> (Photo, Int, Int) {
        (try brush.lift(), brush.mask, brush.part)
    }
}

@MainActor @Observable
final class BrushTool {
    var size = 12.0
    var feather = 50.0
    var flow = 100.0
    var follow = false
    var tip: BrushTip {
        BrushTip(radius: Float(size / 1000), feather: Float(feather / 100), flow: Float(flow / 100), followEdges: follow)
    }

    private(set) var target: BrushTarget?
    private(set) var frame: CanvasFrame?
    private(set) var overlay: CGImage?
    var armed: Bool { target != nil }
    var drawing: Bool { stroke != nil }
    var adding: MaskCombine? {
        if case let .append(_, mode) = target { return mode }
        return nil
    }

    private final class Stroke {
        var points = [CGPoint]()
        var start: BrushTip?
        let erase: Bool
        let size: CGSize
        var released = false
        init(_ tip: BrushTip, erase: Bool, size: CGSize) {
            start = tip
            self.erase = erase
            self.size = size
        }
    }
    private var stroke: Stroke?
    @ObservationIgnored private var source: Photo?
    @ObservationIgnored private var painter: Task<Painter, Error>?
    @ObservationIgnored private var drawingTask: Task<Void, Never>?

    func arm(_ target: BrushTarget?, in session: MaskSession) {
        discard()
        self.target = target
        if let target, let photo = session.photo, let engine = session.host?.viewer {
            source = photo
            painter = Task { try await Painter(engine, photo, target) }
        }
    }

    func discard() {
        drawingTask?.cancel()
        painter?.cancel()
        painter = nil
        drawingTask = nil
        stroke = nil
        source = nil
        frame = nil
        overlay = nil
    }

    func close() {
        discard()
        target = nil
    }

    private func matches(_ photo: Photo?) -> Bool {
        guard let source, let photo else { return false }
        return photo.id == source.id && photo.digest == source.digest && photo.url == source.url && photo.edits == source.edits
    }

    func photoChanged(in session: MaskSession) {
        guard armed, !matches(session.photo) else { return }
        discard()
        guard case let .paint(mask, part) = target,
              session.selectedIndex == mask, session.selectedPartIndex == part,
              session.selected?.parts[safe: part]?.brush == true else { return close() }
    }

    func begin(_ point: CGPoint, in size: CGSize, erase: Bool, session: MaskSession) -> Bool {
        guard let target, !drawing, !session.newer, session.frame != nil else { return false }
        if erase { guard case .paint = target else { return false } }
        if !matches(session.photo) { arm(target, in: session) }
        guard painter != nil else { return false }
        stroke = Stroke(tip, erase: erase, size: size)
        move(point, session: session)
        return true
    }

    func move(_ point: CGPoint?, session: MaskSession) {
        guard let stroke, !stroke.released, let painter else { return }
        if let point { stroke.points.append(point) } else { stroke.released = true }
        guard drawingTask == nil else { return }
        drawingTask = Task { [weak session] in
            guard let session, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { drawingTask = nil } }
            do {
                let worker = try await painter.value
                while !Task.isCancelled, matches(session.photo) {
                    if !stroke.points.isEmpty {
                        let points = stroke.points, start = stroke.start
                        stroke.points = []
                        stroke.start = nil
                        let adjusted = session.selected.map { $0.enabled && $0.amount != 0 && $0.values.contains { $0 != 0 } } ?? false
                        let result = try await worker.draw(points, size: stroke.size, start: start, erase: stroke.erase,
                            edge: session.host?.brushEdge ?? 2048, adjusted: adjusted && !session.newBrush,
                            colour: session.overlayShown ? session.colour.rgb + [0.5] : nil)
                        guard !Task.isCancelled, matches(session.photo) else { break }
                        (frame, overlay, session.guide) = result
                        continue
                    }
                    guard stroke.released else { return }
                    let (photo, mask, part) = try await worker.lift()
                    guard !Task.isCancelled, matches(session.photo) else { break }
                    if photo.edits != source?.edits {
                        session.saveStroke(photo, mask: mask, part: part)
                        source = photo
                        guard matches(session.photo) else { break }
                        target = .paint(mask, part)
                    }
                    self.stroke = nil
                    overlay = nil
                    frame = nil
                    return
                }
                if !Task.isCancelled { discard() }
            } catch {
                guard !Task.isCancelled else { return }
                discard()
                session.host?.status = error.localizedDescription
            }
        }
    }
}
