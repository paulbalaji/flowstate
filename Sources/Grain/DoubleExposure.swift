import CoreGraphics
import Foundation
import GrainZig

/// Two photos on one frame. The first gives the frame, the second lies over it.
package struct DoubleExposure: Sendable {
    /// Two exposures on one frame, or two negatives in one enlarger.
    package enum Kind: String, CaseIterable, Sendable { case double = "Double Exposure", sandwich = "Sandwich" }

    /// Where the second photo lies: its middle from the middle of the frame, in
    /// frames, and its size, where 1 just fills the frame.
    package struct Place: Equatable, Sendable {
        package var x = 0.0, y = 0.0, size = 1.0
        package init(x: Double = 0, y: Double = 0, size: Double = 1) { (self.x, self.y, self.size) = (x, y, size) }
        package var fills: Bool { self == Place() }

        fileprivate init(_ place: sg_double_place) { (x, y, size) = (place.x, place.y, place.size) }
        fileprivate var native: sg_double_place { sg_double_place(x: x, y: y, size: size) }

        /// By a part of the frame. Edges catch at the frame, which is `picture` points large.
        package func moved(_ by: CGSize, extent: CGSize, picture: CGSize) -> Place {
            Place(sg_double_move(native, by.width, by.height, [extent.width, extent.height], [picture.width, picture.height]))
        }
        /// Around a point, in frames from the middle.
        package func scaled(_ factor: Double, around point: CGPoint) -> Place { Place(sg_double_zoom(native, factor, point.x, point.y)) }
    }

    /// A photo's light, small enough to keep one for every partner. The original
    /// can go offline until the merge reads it again.
    package final class Light: @unchecked Sendable {
        package let photo: Photo
        /// Of the original, with the photographer's quarter turns.
        package let size: CGSize
        /// The longest side this copy may have.
        package let edge: Int
        /// Made from every pixel of the original. The small copy that Develop
        /// keeps has mixed burnt pixels with others, which shows around lamps.
        package let whole: Bool
        fileprivate let handle: OpaquePointer
        // As much as Develop saves, and enough for a photo that lies enlarged
        package static let edge = 2048, sharp = 4096

        init(_ photo: Photo, _ frame: EngineFrame, edge: Int, whole: Bool) throws {
            var light: OpaquePointer?
            let full = frame.originalSize
            let status = sg_light_create(frame.handle, Int(full.width), Int(full.height), edge, Int32(photo.edits.turns), &light)
            if status == SG_PANORAMA_PROCESSED {
                throw Failure("\(photo.name) is a ProRAW photo. The iPhone has already joined and brightened it area by area. Choose other RAW photos.")
            }
            guard status == 0, let light else { throw Failure("Could not read \(photo.name).") }
            var pixels = [0, 0]
            sg_light_size(light, &pixels)
            (self.photo, handle, size) = (photo, light, CGSize(width: pixels[0], height: pixels[1]))
            (self.edge, self.whole) = (edge, whole)
        }

        deinit { sg_light_release(handle) }
    }

    package let first, second: Light
    package let kind: Kind
    /// How much the first photo counts, 0 to 1. The second has the rest.
    package let amount: Double
    package let place: Place

    package init(_ first: Light, _ second: Light, kind: Kind, amount: Double, place: Place) {
        (self.first, self.second, self.kind, self.amount, self.place) = (first, second, kind, amount, place)
    }

    package var photos: [Photo] { [first.photo, second.photo] }
    /// With the light that a sandwich starts with, so this takes a moment.
    fileprivate func mix() -> sg_double_mix {
        var mix = sg_double_mix(amount: amount, place: place.native, sandwich: kind == .sandwich, lift: 0)
        if mix.sandwich { mix.lift = sg_double_lift(first.handle, second.handle, &mix) }
        return mix
    }

    /// How large the second photo is, in frames.
    package static func extent(_ second: CGSize, over frame: CGSize, size: Double) -> CGSize {
        let wide = second.width * frame.height / (second.height * frame.width)
        return CGSize(width: max(1, wide) * size, height: max(1, 1 / wide) * size)
    }

    /// A slider value that is close to where it rests becomes that.
    package static func rest(_ value: Double) -> Double { sg_double_rest(value) }

    /// The window for a frame of this size. `beside` is the longer side next to the
    /// slider, a small photo and what stands at the edge.
    package static func layout(_ window: CGSize, frame: CGSize, beside: Double, partners: Bool) -> sg_double_sheet {
        sg_double_layout(window.width, window.height, frame.width / frame.height, beside, partners)
    }

    /// The result as Develop shows it, at most this long.
    @concurrent package func picture(edge: Int) async throws -> CGImage {
        let scale = min(1, Double(edge) / Double(max(first.size.width, first.size.height)))
        let width = max(1, Int((first.size.width * scale).rounded())), height = max(1, Int((first.size.height * scale).rounded()))
        var mix = mix()
        guard let frame = sg_double_preview(first.handle, second.handle, &mix, width, height) else { throw Failure("Could not draw this double exposure.") }
        return try EngineFrame(joined: frame, width: width, height: height, original: first.size).image(.rawDefaults, edge: 0, geometryOnly: false)
    }

    /// Both names, the frame's first. Together they still have to fit a file name.
    var stem: String {
        var names = photos.map { $0.url.deletingPathExtension().lastPathComponent }
        while names[0].utf8.count + names[1].utf8.count > 230 { names[names[0].utf8.count < names[1].utf8.count ? 1 : 0].removeLast() }
        return names.joined(separator: "-")
    }
}

/// A double exposure on its way into a file.
private final class Exposing {
    private var handle: OpaquePointer?
    let double: DoubleExposure
    init(_ double: DoubleExposure) { self.double = double }
    deinit { sg_double_release(handle) }

    func add(_ frame: EngineFrame, at index: Int, original: Data, to fd: Int32) throws {
        let photos = double.photos
        // Each photo's noise is its own. The mixture couldn't tell which is where.
        try frame.filterInPlace(Edits.rawDefaults.rawColour)
        try original.withUnsafeBytes {
            let bytes = $0.bindMemory(to: UInt8.self), name = photos[index].name
            if index == 1 {
                return try MergedFile.check(sg_double_finish(handle, bytes.baseAddress, bytes.count, frame.handle) { Task.isCancelled }, name)
            }
            var mix = double.mix()
            try photos[0].digest.withCString { one in try photos[1].digest.withCString { two in
                try photos[0].name.withCString { first in try photos[1].name.withCString { second in
                    let named = [sg_double_photo(sha256: one, name: first, turns: Int32(photos[0].edits.turns)),
                                 sg_double_photo(sha256: two, name: second, turns: Int32(photos[1].edits.turns))]
                    try MergedFile.check(sg_double_begin(&mix, named, double.first.handle, double.second.handle, bytes.baseAddress, bytes.count, frame.handle,
                                                         fd, MergedFile.room.withLock { $0 }, { Task.isCancelled }, &handle), name)
                } }
            } }
        }
    }
}

extension Imaging {
    /// From the original for an `edge`. Without one the small copy that Develop
    /// keeps is enough, if there is one.
    @concurrent package nonisolated func light(_ photo: Photo, edge: Int? = nil) async throws -> DoubleExposure.Light {
        guard photo.isRaw else { throw Failure("\(photo.name) isn’t a RAW photo. A double exposure needs RAW photos.") }
        // Its edits don't count, not even its own colour noise setting.
        var plain = photo
        plain.edits = photo.initialEdits
        do {
            let saved = edge != nil ? nil : try await withPhoto(photo, .importing, bytesPerPixel: 8) { [plain] () -> DoubleExposure.Light? in
                guard let stamp = try await EngineQueue.stamp(photo), let frame = engine.reductions.read(plain, stamp: stamp) else { return nil }
                return try DoubleExposure.Light(photo, frame, edge: DoubleExposure.Light.edge, whole: false)
            }
            if let saved { return saved }
            return try await withPhoto(photo, .importing) {
                try Task.checkCancellation()
                let frame = try EngineFrame(await Self.verifiedOriginal(photo))
                try frame.filterInPlace(Edits.rawDefaults.rawColour)
                try Task.checkCancellation()
                return try DoubleExposure.Light(photo, frame, edge: edge ?? DoubleExposure.Light.edge, whole: true)
            }
        } catch {
            try await Self.findOriginals([photo])
            throw error
        }
    }

    /// A small picture without the photo's edits, the way up that it was given.
    @concurrent package nonisolated func unedited(_ photo: Photo, edge: Int) async -> CGImage? {
        guard let image = await smallPicture(photo, edge: edge) else { return nil }
        let turns = photo.edits.turns
        guard turns != 0 else { return image }
        let w = image.width, h = image.height, size = turns % 2 == 0 ? (w, h) : (h, w)
        guard let context = CGContext(data: nil, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: 0, space: Self.rgb,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.translateBy(x: CGFloat(size.0) / 2, y: CGFloat(size.1) / 2)
        context.rotate(by: -CGFloat(turns) * .pi / 2)
        context.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        return context.makeImage()
    }

    /// Reads one original at a time and saves the double exposure next to the
    /// photo that gives the frame.
    @concurrent package nonisolated func merge(_ double: DoubleExposure, avoiding taken: Set<PathKey>) async throws -> URL {
        let exposing = Exposing(double)
        return try await saveMerged(double.photos, as: double.stem, avoiding: taken) { index, frame, original, fd in
            try exposing.add(frame, at: index, original: original, to: fd)
        }
    }
}
