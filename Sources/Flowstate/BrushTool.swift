import Grain
import SwiftUI

// Only this actor touches mutable coverage. The main thread batches pointer
// samples while a frame is drawing, without dropping points along the stroke.
private actor Painter {
    let brush: BrushSession

    init(_ engine: Imaging, _ photo: Photo, _ target: BrushTarget, guide: BrushGuide?, follow: Bool) async throws {
        brush = try await engine.brush(photo, target: target, guide: guide, followEdges: follow)
    }

    func draw(_ points: [CGPoint?], size: CGSize, start: BrushTip?, erase: Bool,
              edge: Int, adjusted: Bool, colour: [Float]?) throws -> (CanvasFrame?, CGImage?, BrushGuide?) {
        if let start { try brush.down(start, erase: erase, previewEdge: adjusted ? edge : nil) }
        for point in points { try brush.input(point, in: size) }
        let image = adjusted ? try brush.preview(edge: edge) : nil
        return (image, colour.flatMap { brush.overlay(edge: 768, colour: $0) }, brush.edgeGuide)
    }

    func finish(_ points: [CGPoint?], size: CGSize, start: BrushTip?, erase: Bool) throws {
        if let start { try brush.down(start, erase: erase) }
        for point in points { try brush.input(point, in: size) }
        _ = try brush.lift()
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
        var points = [CGPoint?]()
        var start: BrushTip?
        let erase: Bool
        let size: CGSize
        let recorder: BrushSession
        init(_ recorder: BrushSession, tip: BrushTip, erase: Bool, size: CGSize) {
            self.recorder = recorder
            start = tip
            self.erase = erase
            self.size = size
        }
    }
    private var stroke: Stroke?
    @ObservationIgnored private var source: Photo?
    @ObservationIgnored private var guided = false
    @ObservationIgnored private var painter: Task<Painter, Error>?
    @ObservationIgnored private var drawingTask: Task<Void, Never>?

    func arm(_ target: BrushTarget?, in session: MaskSession) {
        discard()
        self.target = target
        if let target, let photo = session.photo, let engine = session.host?.viewer {
            source = photo
            guided = follow
            painter = Task { [guide = session.guide, follow] in
                try await Painter(engine, photo, target, guide: guide, follow: follow)
            }
        }
    }

    // Start preparing on the toggle. A stroke already down keeps its own tip.
    func prepareEdges(in session: MaskSession) {
        if follow, !guided, !drawing, let target { arm(target, in: session) }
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
        if drawing, let source, let photo = session.photo, source.id == photo.id, source.digest == photo.digest { return }
        discard()
        guard case let .paint(mask, part) = target,
              session.selectedIndex == mask, session.selectedPartIndex == part,
              session.selected?.parts[safe: part]?.brush == true else { return close() }
    }

    func begin(_ point: CGPoint, in size: CGSize, erase: Bool, session: MaskSession) -> Bool {
        guard let target, !drawing, !session.newer, session.frame != nil else { return false }
        if erase { guard case .paint = target else { return false } }
        if !matches(session.photo) || follow && !guided { arm(target, in: session) }
        guard painter != nil, let source, let frame = session.host?.repairSize(source) else { return false }
        do {
            let recorder = try BrushSession(recording: source, width: frame.width,
                                            height: frame.height, target: target)
            try recorder.down(tip, erase: erase)
            stroke = Stroke(recorder, tip: tip, erase: erase, size: size)
            move(point, session: session)
            return drawing
        } catch {
            session.host?.status = error.localizedDescription
            return false
        }
    }

    // Commit the path now, even if its first preview is still being decoded.
    // The preview actor can then catch up and reuse its canvas for the next stroke.
    func finish(in session: MaskSession) {
        guard let stroke, let painter else { return }
        self.stroke = nil
        drawingTask = nil
        overlay = nil
        frame = nil
        do {
            let recorder = stroke.recorder
            let photo = try recorder.lift()
            if let current = session.photo, current.id == photo.id, current.digest == photo.digest, photo.edits != source?.edits {
                var merged = current
                merged.edits.masks = MaskSet.merging(current.edits.masks, from: source?.edits.masks, to: photo.edits.masks)
                session.saveStroke(merged, mask: recorder.mask, part: recorder.part)
                source = photo
                guard matches(session.photo) else { discard(); return }
                target = .paint(recorder.mask, recorder.part)
            }
            self.painter = Task { [points = stroke.points, size = stroke.size, start = stroke.start, erase = stroke.erase] in
                let worker = try await painter.value
                try Task.checkCancellation()
                try await worker.finish(points, size: size, start: start, erase: erase)
                return worker
            }
        } catch {
            discard()
            session.host?.status = error.localizedDescription
        }
    }

    /// A gap in the path is recorded by both the preview and the saved stroke.
    func move(_ point: CGPoint?, session: MaskSession) {
        guard let stroke, let painter else { return }
        do { try stroke.recorder.input(point, in: stroke.size) }
        catch {
            discard()
            session.host?.status = error.localizedDescription
            return
        }
        stroke.points.append(point)
        guard drawingTask == nil else { return }
        drawingTask = Task { [weak session] in
            defer { if self.stroke === stroke { drawingTask = nil } }
            guard let session, let viewer = session.host?.viewer, let source else { return }
            do {
                let worker = try await painter.value
                while self.stroke === stroke, !stroke.points.isEmpty {
                    let points = stroke.points, start = stroke.start
                    stroke.points = []
                    stroke.start = nil
                    let adjusted = session.selected.map { $0.enabled && $0.amount != 0 && $0.values.contains { $0 != 0 } } ?? false
                    let result = try await viewer.withCanvas(source) {
                        try await worker.draw(points, size: stroke.size, start: start, erase: stroke.erase,
                            edge: session.host?.brushEdge ?? 2048, adjusted: adjusted && !session.newBrush,
                            colour: session.overlayShown ? session.colour.rgb + [0.5] : nil)
                    }
                    guard self.stroke === stroke else { return }
                    (frame, overlay, session.guide) = result
                }
            } catch {
                guard self.stroke === stroke else { return }
                session.host?.status = error.localizedDescription
            }
        }
    }
}
