import CoreImage
import Foundation
import GrainZig
import ImageIO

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

    /// A photo's light: a small copy, one for every partner, or every pixel of the
    /// original. That can go offline until the merge reads it again.
    package final class Light: @unchecked Sendable {
        package let photo: Photo
        /// Of the original, with the photographer's quarter turns.
        package let size: CGSize
        fileprivate let handle: OpaquePointer
        /// As long as the copy that Develop saves
        package static let edge = 2048

        /// Every pixel without an `edge`.
        init(_ photo: Photo, _ frame: EngineFrame, edge: Int = 0) throws {
            var light: OpaquePointer?
            let full = frame.originalSize
            guard sg_light_create(frame.handle, Int(full.width), Int(full.height), edge, Int32(photo.edits.turns), &light) == 0, let light else { throw Failure("Could not read \(photo.name).") }
            var pixels = [0, 0]
            sg_light_size(light, &pixels)
            (self.photo, handle, size) = (photo, light, CGSize(width: pixels[0], height: pixels[1]))
        }

        private init(_ photo: Photo, _ size: CGSize, _ handle: OpaquePointer) { (self.photo, self.size, self.handle) = (photo, size, handle) }

        func small() throws -> Light {
            var light: OpaquePointer?
            guard sg_light_smaller(handle, Self.edge, &light) == 0, let light else { throw Failure("Could not read \(photo.name).") }
            return Light(photo, size, light)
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

    /// Why this Mac couldn't open the finished file, which is as large as the frame.
    package static func refusal(_ frame: CGSize, _ kind: Kind, memory: UInt64) -> String? {
        if min(frame.width, frame.height) < 2 { return "The photo that gives the frame is too small." }
        return MergedFile.tooLarge(frame, memory: memory).map { "This \(kind.rawValue.lowercased()) would have \($0) Choose a smaller photo for the frame." }
    }

    /// The result as Develop shows it, at most this long. The small copies are enough
    /// while something moves. From every pixel of both photos it's the finished file.
    @concurrent package func picture(edge: Int, from originals: [Light]? = nil) async throws -> CGImage {
        let scale = min(1, Double(edge) / Double(max(first.size.width, first.size.height)))
        let width = max(1, Int((first.size.width * scale).rounded())), height = max(1, Int((first.size.height * scale).rounded()))
        var mix = mix()
        let lights = originals ?? [first, second]
        guard let frame = sg_double_preview(lights[0].handle, lights[1].handle, &mix, width, height, { Task.isCancelled }) else {
            try Task.checkCancellation()
            throw Failure("Could not draw this double exposure.")
        }
        return try EngineFrame(joined: frame, width: width, height: height, original: first.size).image(.rawDefaults, edge: 0, geometryOnly: false)
    }

    /// How one was made, as its file and the project say it.
    package struct Recipe: Codable, Equatable, Sendable {
        struct Part: Codable, Equatable, Sendable { let sha256, name: String, turns: Int }
        let amount, x, y, size: Double
        let sandwich: Bool
        let photos: [Part]

        package var kind: Kind { sandwich ? .sandwich : .double }
        /// Without what 0.55 loses on its way to 55.
        package var share: Double { (amount * 1e9).rounded() / 1e7 }
        package var place: Place { Place(x: x, y: y, size: size) }

        /// Its two photos the way up that they had, the frame's first.
        package func find(in project: [Photo]) throws -> [Photo] {
            var found = try photos.map { part in
                let all = project.filter { $0.digest == part.sha256 || $0.dngDigest == part.sha256 }
                guard var photo = all.first(where: { $0.virtualCopy == nil }) ?? all.first else {
                    if project.contains(where: { $0.recipe != nil && $0.name == part.name }) { throw Failure("\(part.name) has changed since. Merge the two photos again.") }
                    throw Failure("\(part.name) isn’t in this project any more. Add it again to change this \(sandwich ? "sandwich" : "double exposure").")
                }
                photo.edits = photo.initialEdits
                photo.edits.turns = part.turns
                return photo
            }
            // A photo over its own virtual copy. They need two names here.
            if found.count == 2, found[0].id == found[1].id { found[1] = found[1].copyVersion() }
            guard found.count == 2 else { throw Failure("Could not read how this double exposure was made.") }
            return found
        }
    }

    /// Both names, the frame's first. Together they still have to fit a file name.
    var stem: String { Self.stem(photos.map(\.name)) }

    private static func stem(_ photos: [String]) -> String {
        var names = photos.map { ($0 as NSString).deletingPathExtension }
        while names[0].utf8.count + names[1].utf8.count > 230 { names[names[0].utf8.count < names[1].utf8.count ? 1 : 0].removeLast() }
        return names.joined(separator: "-")
    }

    /// The name of a double exposure without the number that Update gave it. Its own name can end in one too.
    static func stem(of photo: Photo) -> String {
        let name = photo.url.deletingPathExtension().lastPathComponent, parts = photo.recipe?.photos.map(\.name) ?? []
        return ([photo.written?.stem] + [parts, parts.reversed()].map { $0.isEmpty ? nil : stem($0) }).compactMap(\.self).first { stem in
            name == stem || name.hasPrefix(stem + "-") && name.dropFirst(stem.count + 1).allSatisfy(\.isNumber)
        } ?? name
    }
}

/// A double exposure on its way into a file.
private final class Exposing {
    private var handle: OpaquePointer?
    /// Once it's finished, whether the drive gives back what was written.
    var intact: Bool { handle.map { sg_double_intact($0) } ?? false }
    let double: DoubleExposure
    init(_ double: DoubleExposure) { self.double = double }
    deinit { sg_double_release(handle) }

    func add(_ frame: EngineFrame, at index: Int, original: Data, to fd: Int32) throws {
        let photos = double.photos
        try original.withUnsafeBytes {
            let bytes = $0.bindMemory(to: UInt8.self), name = photos[index].name
            if index == 1 {
                return try MergedFile.check(sg_double_finish(handle, bytes.baseAddress, bytes.count, frame.handle) { Task.isCancelled }, name)
            }
            var mix = double.mix()
            // Another app may change what a DNG says without touching its picture.
            try (photos[0].dngDigest ?? photos[0].digest).withCString { one in try (photos[1].dngDigest ?? photos[1].digest).withCString { two in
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
    /// Every pixel of the original, and a small copy made from them.
    @concurrent package nonisolated func lights(_ photo: Photo) async throws -> (small: DoubleExposure.Light, whole: DoubleExposure.Light) {
        // Both photos and the one that Develop keeps for its zoom are too much for a small Mac, as in an export.
        if memory < 16 << 30 { await releaseNativeSamples() }
        let whole = try await original(photo) { try DoubleExposure.Light(photo, $0) }
        return (try whole.small(), whole)
    }

    /// A small copy. The one that Develop keeps is enough, if there is one, though it
    /// has mixed burnt pixels with others, which shows around lamps.
    @concurrent package nonisolated func light(_ photo: Photo) async throws -> DoubleExposure.Light {
        if photo.isRaw {
            // Its edits don't count, not even its own colour noise setting.
            var plain = photo
            plain.edits = photo.initialEdits
            let saved = try? await withPhoto(photo, .importing, bytesPerPixel: 8) { [plain] () -> DoubleExposure.Light? in
                guard let stamp = try await EngineQueue.stamp(photo), let frame = engine.reductions.read(plain, stamp: stamp) else { return nil }
                return try DoubleExposure.Light(photo, frame.isProcessed ? developed(frame) : frame, edge: DoubleExposure.Light.edge)
            }
            try Task.checkCancellation()
            if let saved { return saved }
        }
        return try await original(photo) { try DoubleExposure.Light(photo, $0, edge: DoubleExposure.Light.edge) }
    }

    private nonisolated func original(_ photo: Photo, _ read: @Sendable (EngineFrame) throws -> DoubleExposure.Light) async throws -> DoubleExposure.Light {
        do {
            return try await withPhoto(photo, .importing) {
                try Task.checkCancellation()
                let frame = try exposed(photo, await engine.read(photo, limit: photo.isRaw ? nil : Int(memory / 4)))
                try Task.checkCancellation()
                return try read(frame)
            }
        } catch {
            try await Self.findOriginals([photo])
            throw error
        }
    }

    /// What the engine turns into light: a RAW's camera values, or the finished
    /// picture of any other photo.
    private nonisolated func exposed(_ photo: Photo, _ original: Data) throws -> EngineFrame {
        guard photo.isRaw else { return try EngineFrame(picture: decodedPicture(photo.url, data: original, readOrientation: false).image, imaging: self) }
        let frame = try EngineFrame(original, memory: memory)
        // Each photo's noise is its own. The mixture couldn't tell which is where.
        try frame.filterInPlace(photo.initialEdits.rawColour)
        return frame.isProcessed ? try developed(frame) : frame
    }

    // An iPhone has joined and brightened a ProRAW area by area, so its camera
    // values say little about the light. The picture made from them does.
    private nonisolated func developed(_ frame: EngineFrame) throws -> EngineFrame {
        try EngineFrame(picture: CIImage(cgImage: frame.image(.rawDefaults, edge: 0, geometryOnly: false)), original: frame.originalSize, imaging: self)
    }

    /// What a photo says about its shot in the form that a RAW has it: a TIFF, here
    /// of a single pixel.
    private nonisolated func shotData(_ photo: Photo, _ original: Data) throws -> Data {
        guard !photo.isRaw, let source = CGImageSourceCreateWithData(original as CFData, nil),
              let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixel = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: Self.rgb,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage() else { return original }
        var fields = tags.filter { [kCGImagePropertyTIFFDictionary, kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary].contains($0.key) }
        let time = photo.deliveryTime(raw: original) ?? [:]
        fields[kCGImagePropertyExifDictionary] = (fields[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]).merging(time) { $1 }
        return try exportTIFF(pixel, metadata: fields)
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

    /// Reads one original at a time and saves the double exposure next to `old`, which it takes over from, or else
    /// next to the photo that gives the frame. `naming` gets its checksum just before it has a name.
    @concurrent package nonisolated func merge(_ double: DoubleExposure, over old: Photo? = nil, avoiding taken: Set<PathKey>,
                                               naming: @Sendable (String) async throws -> Void = { _ in }) async throws -> PublishedFile {
        let exposing = Exposing(double)
        return try await saveMerged(double.photos, as: old.map(DoubleExposure.stem(of:)) ?? double.stem, beside: old, avoiding: taken, open: exposed) { index, frame, original, fd in
            try exposing.add(frame, at: index, original: shotData(double.photos[index], original), to: fd)
        } naming: { digest in
            guard exposing.intact else { throw Failure("The new file can’t be read back. Nothing has changed.") }
            try await naming(digest)
        }
    }

    /// Update has moved a photo on to a new file. Moves the one it had to the Trash, unless it isn't exactly what this
    /// project wrote, or something else may lead to it.
    @concurrent package nonisolated func clear(_ old: Photo, in project: [Photo]) async -> PublishedFile.Place {
        let url = old.url
        var info = stat()
        guard lstat(url.path, &info) == 0 || errno != ENOENT else { return .gone }
        do {
            guard old.written?.digest == old.digest, info.st_nlink == 1 else { return .left }
            let stamp = try await FileStamp.requireOriginal(url)
            // Reading it refuses a link anywhere on its path.
            guard try await stamp.originalDigest(url) == old.digest,
                  try await !Self.originals(project.map(\.url.path), beside: url).refreshed(protecting: stamp.identity).names.contains(OriginalFiles.fold(url.lastPathComponent)),
                  try FileStamp(url) == stamp, lstat(url.path, &info) == 0, info.st_nlink == 1 else { return .left }
            // Only once the new one is sure to be there after a power cut.
            try withExtendedLifetime(DestinationDirectory(url.deletingLastPathComponent())) { try Self.flush($0.fileDescriptor) }
            try Self.moveToTrash(url)
        } catch { return .left }
        if !project.contains(where: { $0.digest == old.digest }) { saved.forget(old.digest) }
        return .trashed
    }

    // A folder that isn't there can't lead to this file.
    private static func originals(_ paths: [String], beside url: URL) async throws -> OriginalFiles {
        var known = [String: Bool]()
        let found = paths.filter { path in
            let folder = (path as NSString).deletingLastPathComponent
            if let known = known[folder] { return known }
            var info = stat()
            let gone = stat(folder, &info) != 0 && [ENOENT, ENOTDIR].contains(errno)
            known[folder] = !gone
            return !gone
        }
        return try await OriginalFiles(in: url.deletingLastPathComponent()).checking(found, replacing: true)
    }
}
