import Grain
import SwiftUI

/// The part of the Crop tool that is not saved: the drag going on, the lock and
/// the straighten line. Library holds the crop itself until Return.
@MainActor @Observable
final class CropSession {
    enum Drag: Equatable { case resize(CropFrame.Edges), move, turn, level }

    @ObservationIgnored private weak var library: Library?
    /// Keep the shape while dragging.
    var locked = true
    /// The next drag draws a line that should be level or upright.
    private(set) var levelling = false
    private(set) var drag: Drag?
    @ObservationIgnored var levelLine: CGSize?
    /// The frame under the pointer or slider. The photo's edits follow on release.
    private var live: CropFrame?
    private var start: CropFrame?
    /// Upright sizes of the photos opened so far.
    private var sizes = [String: CGSize]()

    init(library: Library) { self.library = library }

    // MARK: The frame

    /// The picture on screen settles which way up the photo is, also for files
    /// whose header says something else.
    func learn(_ photo: Photo, shown: CGSize, turns: Int) {
        let upright = turns % 2 == 0 ? shown : CGSize(width: shown.height, height: shown.width)
        guard upright.width > 0, upright.height > 0 else { return }
        var size = CGSize(width: photo.width, height: photo.height)
        if (size.width > size.height) != (upright.width > upright.height) { size = CGSize(width: size.height, height: size.width) }
        // Some decoders trim the edges. Follow the picture then, at the photo's scale.
        if abs(size.width / size.height / (upright.width / upright.height) - 1) > 0.004 {
            let scale = max(size.width, size.height) / max(upright.width, upright.height)
            size = CGSize(width: (upright.width * scale).rounded(), height: (upright.height * scale).rounded())
        }
        if sizes[photo.digest] != size { sizes[photo.digest] = size }
    }

    private var size: CGSize? {
        guard let library, library.cropTool, let photo = library.active else { return nil }
        // Until the picture or the original says which way up it is, there is no frame.
        guard let upright = sizes[photo.digest] ?? (photo.needsOrientation ? nil : photo.uprightSize), upright.width > 0, upright.height > 0 else { return nil }
        return library.cropEdits.turns % 2 == 0 ? upright : CGSize(width: upright.height, height: upright.width)
    }

    /// As it will be saved, without a drag still going on.
    private var saved: CropFrame? { size.map { library?.cropEdits.cropFrame(photo: $0) ?? CropFrame(photo: $0) } }
    var frame: CropFrame? {
        guard let live, live.photo == size else { return saved }
        return live
    }
    /// The photo stays put under a dragged corner and only then moves to the middle.
    var anchor: CGPoint? {
        if case .resize = drag, let start { return start.centre }
        return frame?.centre
    }
    /// The finer grid helps to judge what is level.
    var turning: Bool { drag == .turn || drag == .level || (drag == nil && live != nil) }

    /// Where a turn began, while it lasts.
    var turned: CropFrame? { drag == .turn || drag == nil ? start : nil }

    private func save(_ next: CropFrame?) {
        guard let library, let next, next != saved else { return }
        library.cropEdits.setCrop(next)
    }

    // MARK: Panel

    var shape: CropShape {
        get { frame.map(CropShape.init) ?? .original }
        set {
            // Custom is whatever shape you drag, so let go of the lock.
            locked = newValue != .custom
            save(saved.map(newValue.applied))
        }
    }

    var canSwap: Bool { frame.map { abs($0.size.width - $0.size.height) >= 1 } ?? false }
    func swap() { if drag == nil, canSwap, let saved { save(saved.shaped(1 / saved.ratio)) } }

    /// To the right turns the photo clockwise.
    var angle: Double {
        get { frame.map { EditControl.cropAngle.displayed($0.degrees) } ?? 0 }
        set {
            guard drag == nil, let from = start ?? saved else { return }
            start = from
            live = from.turned(to: EditControl.cropAngle.stored(newValue))
        }
    }

    /// The end of a slider movement or typed value.
    func finish() {
        guard drag == nil else { return }
        let next = live
        (live, start) = (nil, nil)
        save(next)
    }

    func toggleLevel() { if drag == nil { levelling.toggle() } }

    /// The whole photo, level.
    func reset() {
        cancelDrag()
        if let size { save(CropFrame(photo: size)) }
    }

    // MARK: On the photo

    func press(_ next: Drag) {
        cancelDrag()
        guard let saved else { return }
        (drag, start, live) = (next, saved, saved)
    }

    /// Movements in photo pixels since the press. `swept` is the angle around the frame's centre, clockwise.
    func pull(by move: CGSize, swept: Double, shift: Bool, minimum: Double) {
        guard let drag, let start else { return }
        guard start.photo == size else { cancelDrag(); return }
        switch drag {
        case .resize(let edges): live = start.resized(edges, by: move, locked: locked != shift, minimum: minimum)
        case .move: live = start.panned(by: move)
        case .turn: live = start.turned(to: start.degrees - swept)
        case .level: break
        }
    }

    func release() {
        guard let drag, let start else { return }
        let next = drag == .level ? levelLine.map(start.levelled) : live
        if levelLine != nil { levelling = false }
        levelLine = nil
        (self.drag, self.start, live) = (nil, nil, nil)
        save(next)
    }

    /// True when there was something to call off.
    @discardableResult
    func cancelDrag() -> Bool {
        let busy = drag != nil || live != nil
        levelLine = nil
        (drag, start, live) = (nil, nil, nil)
        return busy
    }

    /// Escape first calls off the drag or the line, then the crop.
    func escape() -> Bool {
        if cancelDrag() { return true }
        defer { levelling = false }
        return levelling
    }

    func close() {
        cancelDrag()
        levelling = false
    }
}
