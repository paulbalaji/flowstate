import AppKit
import Grain
import SwiftUI

extension Library {
    var canDouble: Bool { canPanorama }

    /// The current photo gives the frame, the next one selected lies over it.
    func beginDouble() {
        guard canDouble else { return }
        sheet = .double
        let photos = sheetSelection
        guard let frame = photos.first(where: { $0.id == sheetSource?.id }) ?? photos.first,
              let second = photos.first(where: { $0.id != frame.id }) else { return sheet = nil }
        double = DoubleSession(library: self, photos: photos, frame: frame, second: second)
    }

    /// For the menu, by its kind. Nil for any other photo.
    func editTitle(_ photo: Photo?) -> String? { photo?.recipe.map { "Edit \($0.kind.rawValue)…" } }

    /// The window again as it was when this photo was made.
    func editDouble(_ photo: Photo) {
        guard canStack, let recipe = photo.recipe else { return }
        do {
            let parts = try recipe.find(in: photos)
            sheet = .double
            double = DoubleSession(library: self, photos: parts, frame: parts[0], second: parts[1], editing: photo)
        } catch { self.error = error.localizedDescription }
    }
}

/// What the double exposure window shows, from opening it to Merge or Cancel.
@MainActor @Observable final class DoubleSession {
    typealias Place = DoubleExposure.Place
    static let start = 70.0
    /// The slider's value is the second photo's share, so the first is on the left.
    static let scale = SliderScale(10...90, digits: 0, neutral: 100 - start)

    @ObservationIgnored private weak var library: Library?
    /// The photo that Update writes again. Nil for a new one.
    let editing: Photo?
    /// In Library order. Swap trades places, so both photos step on from where they lie.
    private(set) var photos: [Photo]
    private(set) var frame: Photo
    private(set) var second: Photo
    var kind = DoubleExposure.Kind.double { didSet { if kind != oldValue { redraw() } } }
    /// How much the first photo counts, in percent.
    private(set) var share = start
    /// What the window shows, and where the second photo's edge is in it, in frames.
    private(set) var shown: (image: CGImage, edge: CGRect, photos: [Photo.ID])?
    /// It shows the finished file, drawn from every pixel of both originals.
    private(set) var finished = false
    private var failure = ""
    /// Under the pointer the second photo's edge shows for a moment.
    private(set) var outlined = false
    private(set) var held = false
    /// Every pair keeps its place until the window closes.
    private var places = [[Photo.ID]: Place]()
    /// A small copy of every photo that was shown, and all pixels of the two in the picture.
    private var lights = [Photo.ID: DoubleExposure.Light]()
    @ObservationIgnored private(set) var originals = [Photo.ID: DoubleExposure.Light]()
    /// As many copies as memory should hold, the last used first.
    @ObservationIgnored private var recent = [Photo.ID]()
    @ObservationIgnored private var before: (share: Double, place: Place)?
    @ObservationIgnored private var slider = SliderScale.Drag()
    @ObservationIgnored private var fading: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var finishing: Task<Void, Never>?
    @ObservationIgnored private var drawing: Task<Void, Never>?
    @ObservationIgnored private var stale = false
    /// The longest side of the picture in pixels.
    @ObservationIgnored var edge = 0 { didSet { if edge != oldValue { redraw() } } }

    init(library: Library, photos: [Photo], frame: Photo, second: Photo, editing: Photo? = nil) {
        (self.library, self.photos, self.frame, self.second, self.editing) = (library, photos, frame, second, editing)
        if let recipe = editing?.recipe { (kind, share, places) = (recipe.kind, recipe.share, [[frame.id, second.id]: recipe.place]) }
        load()
    }

    var partners: [Photo] { photos.filter { $0.id != frame.id } }
    private(set) var place: Place {
        get { places[[frame.id, second.id]] ?? Place() }
        set { places[[frame.id, second.id]] = newValue }
    }

    /// Why there is no picture, or nothing that Merge could save.
    var problem: String {
        guard failure.isEmpty, frame.width > 0 || lights[frame.id] != nil, let memory = library?.viewer.memory else { return failure }
        return DoubleExposure.refusal(size(frame), kind, memory: memory) ?? ""
    }

    /// Merge waits for the picture of these two. The last pair's stays for a moment.
    var ready: Bool { problem.isEmpty && shown?.photos == [frame.id, second.id] }

    /// Nil until both photos' light is there.
    var exposure: DoubleExposure? {
        guard let one = lights[frame.id], let two = lights[second.id] else { return nil }
        return DoubleExposure(one, two, kind: kind, amount: share / 100, place: place)
    }

    func size(_ photo: Photo) -> CGSize {
        if let light = lights[photo.id] { return light.size }
        let upright = photo.uprightSize, size = CGSize(width: max(1, upright.width), height: max(1, upright.height))
        return photo.edits.turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    /// The second photo's size, in frames.
    var extent: CGSize { DoubleExposure.extent(size(second), over: size(frame), size: place.size) }

    // MARK: What a person does

    func choose(_ photo: Photo) {
        guard photo.id != second.id, photo.id != frame.id else { return }
        second = photo
        load()
    }

    func step(_ by: Int) {
        let row = partners
        guard let at = row.firstIndex(where: { $0.id == second.id }), row.indices.contains(at + by) else { return }
        choose(row[at + by])
    }

    /// The other photo gives the frame. The amount stays with the place.
    func swap() {
        if let one = photos.firstIndex(where: { $0.id == frame.id }), let two = photos.firstIndex(where: { $0.id == second.id }) { photos.swapAt(one, two) }
        (frame, second) = (second, frame)
        load()
    }

    func fill() {
        place = Place()
        redraw()
    }

    func slide(_ press: Press, width: Double) {
        if press.first { begin() }
        guard let value = Self.scale.update(&slider, value: 100 - share, startX: press.start.x, x: press.point.x, width: width, fine: press.fine) else { return }
        setShare(value)
    }

    func setShare(_ value: Double) {
        let next = 100 - DoubleExposure.rest(value)
        guard next != share else { return }
        share = next
        redraw()
    }

    func move(_ press: Press, picture: CGSize) {
        if press.first { begin() }
        guard let before, outlined || hypot(press.translation.width, press.translation.height) >= 3 else { return }
        fading?.cancel()
        outlined = true
        let next = before.place.moved(CGSize(width: press.translation.width / picture.width, height: press.translation.height / picture.height), extent: extent, picture: picture)
        guard next != place else { return }
        place = next
        redraw()
    }

    /// Around the pointer, from the middle of the frame.
    func zoom(_ factor: Double, around point: CGPoint) {
        guard !held else { return }
        place = place.scaled(factor, around: point)
        fading?.cancel()
        outlined = true
        fading = Task { [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return }
            self?.outlined = false
        }
        redraw()
    }

    private func begin() {
        before = (share, place)
        held = true
        fading?.cancel()
        outlined = false
    }

    /// After every drag, also one that was taken back.
    func release() {
        slider = SliderScale.Drag()
        (before, held, outlined) = (nil, false, false)
    }

    /// Escape during a drag. The button is still down.
    private func takeBack() {
        guard let before else { return }
        (share, place) = before
        self.before = nil
        outlined = false
        redraw()
    }

    /// Keys rest while a drag lasts, all but Escape. True if the key ends here.
    func key(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        if held {
            if event.keyCode == 53, before != nil {
                takeBack()
                library?.cancelSlider(holdingKeys: true)
            }
            return true
        }
        switch event.keyCode {
        case 123: step(-1)
        case 124: step(1)
        default:
            guard event.charactersIgnoringModifiers?.lowercased() == "x" else { return false }
            if !event.isARepeat { swap() }
        }
        return true
    }

    // MARK: Its picture

    // The last picture stays for a moment, so that stepping through photos doesn't flicker.
    private func load() {
        loading?.cancel()
        finishing?.cancel()
        failure = ""
        let pair = [frame, second]
        originals = originals.filter { id, _ in pair.contains { $0.id == id } }
        recent = pair.map(\.id) + recent.filter { id in !pair.contains { $0.id == id } }
        for id in recent.dropFirst(8) { lights[id] = nil }
        recent = Array(recent.prefix(8))
        let missing = pair.filter { lights[$0.id] == nil }
        guard !missing.isEmpty else { return redraw() }
        guard let viewer = library?.viewer else { return }
        loading = Task { [weak self] in
            let blank = Task { [weak self] in
                guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
                self?.shown = nil
            }
            defer { blank.cancel() }
            do {
                try await withThrowingTaskGroup(of: DoubleExposure.Light.self) { group in
                    for photo in missing { group.addTask { try await viewer.light(photo) } }
                    for try await light in group { self?.lights[light.photo.id] = light }
                }
                guard !Task.isCancelled else { return }
                self?.redraw()
            } catch {
                guard !Task.isCancelled, let self else { return }
                (shown, failure) = (nil, error.localizedDescription)
            }
        }
    }

    // One picture at a time, and always the latest next.
    private func redraw() {
        (stale, finished) = (true, false)
        finishing?.cancel()
        guard drawing == nil, exposure != nil, edge > 0 else { return }
        drawing = Task { [weak self] in
            while let self, stale, let exposure, edge > 0 {
                stale = false
                await draw(exposure, from: nil)
            }
            self?.drawing = nil
            self?.finish()
        }
    }

    private func draw(_ exposure: DoubleExposure, from originals: [DoubleExposure.Light]?) async {
        let place = place, extent = extent
        do {
            let image = try await exposure.picture(edge: min(edge, DoubleExposure.Light.edge), from: originals)
            try Task.checkCancellation()
            shown = (image, CGRect(x: 0.5 + place.x - extent.width / 2, y: 0.5 + place.y - extent.height / 2, width: extent.width, height: extent.height), exposure.photos.map(\.id))
            (failure, finished) = ("", originals != nil)
        } catch {
            if !Task.isCancelled, originals == nil { (shown, failure) = (nil, error.localizedDescription) }
        }
    }

    // Once nothing moves, the picture comes from the originals, as the file will. They
    // stay until another photo takes their place. Without them it stays as it is.
    private func finish() {
        guard let viewer = library?.viewer, exposure != nil, edge > 0 else { return }
        finishing = Task { [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil, let pair = self.map({ [$0.frame, $0.second] }) else { return }
            for photo in pair where self?.originals[photo.id] == nil {
                guard let light = try? await viewer.lights(photo), !Task.isCancelled, let self else { return }
                (lights[photo.id], originals[photo.id]) = (light.small, light.whole)
            }
            guard let self, let exposure else { return }
            await draw(exposure, from: pair.compactMap { originals[$0.id] })
        }
    }

    func close() {
        for task in [fading, loading, finishing] { task?.cancel() }
        (lights, originals) = ([:], [:])
    }
}
