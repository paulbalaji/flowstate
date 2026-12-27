import CoreImage
import Foundation
import GrainZig
import ImageIO
import os

// Photos with an Adobe profile and every finished picture render in the Zig
// engine. RAW files with another profile stay on Apple RAW. All calls into the
// prepared engine live in this file.
package enum EngineState: Equatable, Sendable {
    case ready
    case offline
    // Unsupported photos too. They show the reason and never another rendering.
    case failed(String)
}

package struct UnsupportedByEngine: LocalizedError {
    package init() {}
    package var errorDescription: String? { "Adobe profiles aren’t available for this photo yet. Choose another profile to see it." }
}

extension Photo {
    // A hint from the catalogue. The original itself decides when it is prepared.
    package var offersEngine: Bool { isRaw && sg_raw_offered(camera, Int64(cameraSettings.iso ?? 0)) }
}

extension Edits {
    package var profile: Profile {
        get { basic?.profile ?? .standard }
        set {
            var settings = basic ?? BasicEdits()
            settings.profile = newValue
            basic = settings == BasicEdits() ? nil : settings
        }
    }

    // The nearest Apple RAW profile, for the temporary picture until the photo loads.
    package var onAppleRAW: Edits {
        var edits = self
        if profile.usesEngine { edits.profile = profile.isMonochrome ? .mono : .standard }
        edits.white = nil
        return edits
    }
}

// Owns one prepared original. ARC releases it once, after the last render
// that uses it, including on eviction, cancellation and project close.
package final class EngineFrame: @unchecked Sendable {
    private let handle: OpaquePointer
    let width, height: Int
    private let dcp: Data
    private let colour, mono: ProfileFile
    private let asShot: sg_raw_settings

    init(_ raw: Data, lightroom: URL?) throws {
        let name: String? = raw.withUnsafeBytes { bytes in
            sg_raw_profile_name(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count).map { String(cString: $0) }
        }
        guard let name else { throw UnsupportedByEngine() }
        guard let lightroom else { throw Failure("Adobe profiles need Lightroom Classic on this Mac.") }
        colour = try ExportProfile.color.adobe(from: lightroom)
        mono = try ExportProfile.monochrome.adobe(from: lightroom)
        dcp = try ExportProfile.camera(name, from: lightroom)
        try Task.checkCancellation()
        var frame: OpaquePointer?, w = 0, h = 0
        let status = raw.withUnsafeBytes { bytes in
            sg_raw_prepare(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nil, &frame, &w, &h)
        }
        // The header looked right but the layout inside is not one the engine reads.
        if status == 1 { throw UnsupportedByEngine() }
        if status == 5 { throw Failure("Could not develop this RAW. The file may be damaged.") }
        if status == 9 { throw Failure("This photo needs a valid ISO in its EXIF data.") }
        guard status == 0, let frame else { throw Failure("Could not develop this RAW (\(status)).") }
        var settings = sg_raw_settings()
        let white = dcp.withUnsafeBytes { sg_raw_as_shot(frame, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &settings) }
        guard white == 0 else {
            sg_raw_release(frame)
            throw Failure("flowstate can’t use the \(name) camera profile from Lightroom Classic.")
        }
        (handle, width, height, asShot) = (frame, w, h, settings)
    }

    private init(_ source: EngineFrame, handle: OpaquePointer, width: Int, height: Int) {
        (dcp, colour, mono) = (source.dcp, source.colour, source.mono)
        (self.handle, self.width, self.height, asShot) = (handle, width, height, source.asShot)
    }

    deinit { sg_raw_release(handle) }

    // What As Shot means for this photo.
    package var asShotWhite: WhiteBalance { WhiteBalance(asShot.temperature, asShot.tint) }

    // Nil if the values read as this photo's own, so typing them restores As Shot.
    package func stored(_ white: WhiteBalance) -> WhiteBalance? {
        abs(white.temperature - asShot.temperature) < 0.5 && abs(white.tint - asShot.tint) < 0.5 ? nil : white
    }

    // The copy owns its pixels and can outlive the full frame.
    func reduced(edge: Int) throws -> EngineFrame {
        let scale = Double(edge) / Double(max(width, height))
        guard scale < 1 else { return self }
        let w = Int((Double(width) * scale).rounded()), h = Int((Double(height) * scale).rounded())
        var frame: OpaquePointer?
        let status = sg_raw_reduce(handle, w, h, &frame)
        guard status == 0, let frame else { throw Failure("Could not develop this RAW (\(status)).") }
        return EngineFrame(self, handle: frame, width: w, height: h)
    }

    // The whole photo, very small, for Auto.
    func small(edge: Int) throws -> EngineFrame {
        let scale = min(1, Double(edge) / Double(max(width, height)))
        let w = Int((Double(width) * scale).rounded()), h = Int((Double(height) * scale).rounded())
        var frame: OpaquePointer?
        let status = sg_raw_reduce(handle, w, h, &frame)
        guard status == 0, let frame else { throw Failure("Could not measure this photo (\(status)).") }
        return EngineFrame(self, handle: frame, width: w, height: h)
    }

    // Only the square under the eyedropper, from the picture with these edits.
    func area(under point: CGPoint, edits: Edits) throws -> EngineFrame {
        try edits.withEngineSettings(edge: 0, geometryOnly: true) { settings in
            var w = 0, h = 0
            guard sg_develop_size(width, height, settings, &w, &h) == 0 else { throw Failure("Could not apply these settings.") }
            var frame: OpaquePointer?, size = [0, 0]
            let status = sg_raw_meter_area(handle, settings, Imaging.square(point, width: w, height: h), &frame, &size)
            if status == 3 { throw Failure("That area is outside the photo. Choose another one.") }
            guard status == 0, let frame else { throw Failure("Could not measure this photo (\(status)).") }
            return EngineFrame(self, handle: frame, width: size[0], height: size[1])
        }
    }

    // Returns 16-bit ProPhoto RGB with every edit, cropped and resized.
    func image(_ edits: Edits, edge: Int, geometryOnly: Bool) throws -> CGImage {
        let profile = edits.profile.isMonochrome ? mono : colour
        var settings = asShot
        settings.exposure_ev = edits.exposure
        settings.monochrome = profile.monochrome
        settings.cancelled = Imaging.cancelled(width, height)
        if let white = edits.white {
            settings.custom_white = true
            settings.temperature = min(max(white.temperature, 2000), 50_000)
            settings.tint = min(max(white.tint, -150), 150)
        }
        return try edits.withEngineSettings(edge: edge, geometryOnly: geometryOnly) { develop in
            settings.develop = develop
            return try Imaging.engineImage(width, height, develop) { output, w, h in
                let status = dcp.withUnsafeBytes { input in
                    profile.points.withUnsafeBytes { curve in
                        sg_raw_render(handle, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                    output.baseAddress, width, height, output.count * 2, w * 8,
                                    profile.table, profile.table.count,
                                    curve.bindMemory(to: UInt8.self).baseAddress, curve.count, &settings)
                    }
                }
                if status == 4 || status == 8 { throw Failure("flowstate can’t use the \(edits.profile.title) profile from Lightroom Classic.") }
                return status
            }
        }
    }
}

// Preparing takes seconds, so it runs apart from the actor that draws previews
// and one photo at a time. The engine cannot stop part way. A photo that is no
// longer wanted leaves the queue before it reads the original.
package actor EngineQueue {
    private struct Cache {
        var frames = [(digest: String, frame: EngineFrame)]()
        var full: (digest: String, frame: EngineFrame)?
        var failures = [String: String]()
        var unsupported = Set<String>()
    }
    private nonisolated let cache = OSAllocatedUnfairLock(initialState: Cache())
    // Six reduced previews, but at most one full original for export.
    // A 60 MP frame takes about 136 MB reduced and 600 MB at full size.
    package static let limit = 6

    package nonisolated func frame(_ digest: String) -> EngineFrame? {
        cache.withLock { cache in
            guard let index = cache.frames.firstIndex(where: { $0.digest == digest }) else { return nil }
            let entry = cache.frames.remove(at: index)
            cache.frames.append(entry)
            return entry.frame
        }
    }

    nonisolated func fullFrame(_ digest: String) -> EngineFrame? {
        cache.withLock { $0.full?.digest == digest ? $0.full?.frame : nil }
    }

    nonisolated func failure(_ digest: String) -> String? { cache.withLock { $0.failures[digest] } }
    nonisolated func unsupported(_ digest: String) -> Bool { cache.withLock { $0.unsupported.contains(digest) } }

    func prepare(_ photo: Photo, lightroom: URL?) throws -> EngineState {
        try Task.checkCancellation()
        if frame(photo.digest) != nil { return .ready }
        if unsupported(photo.digest), let reason = failure(photo.digest) { return .failed(reason) }
        guard let stamp = try? FileStamp(photo.url), !stamp.placeholder else { return .offline }
        do {
            cache.withLock { $0.full = nil }
            let full = try autoreleasepool {
                try EngineFrame(Imaging.verifiedOriginal(photo, for: "Preview"), lightroom: lightroom)
            }
            let frame = try full.reduced(edge: 2048)
            cache.withLock { cache in
                // A failure stands until another attempt succeeds.
                cache.failures[photo.digest] = nil
                if cache.frames.count == Self.limit { cache.frames.removeFirst() }
                cache.frames.append((photo.digest, frame))
                cache.full = (photo.digest, full)
            }
            return .ready
        } catch is CancellationError { throw CancellationError() }
        catch {
            cache.withLock {
                $0.failures[photo.digest] = error.localizedDescription
                if error is UnsupportedByEngine { $0.unsupported.insert(photo.digest) }
            }
            return .failed(error.localizedDescription)
        }
    }
}

extension Imaging {
    // Saved pictures of the two Adobe profiles belong to the files they came from.
    // Lightroom's version stands for its camera profiles, since a photo names its
    // own only once it has been read.
    static func profiles(_ lightroom: URL?) -> @Sendable (Photo) -> ProfileIdentity? {
        guard let lightroom else { return { _ in nil } }
        let version = try? Data(contentsOf: lightroom.deletingLastPathComponent().appending(path: "Info.plist"))
        let colour = ExportProfile.color.identity(in: lightroom, version: version)
        let monochrome = ExportProfile.monochrome.identity(in: lightroom, version: version)
        return { photo in
            photo.edits.profile.usesEngine ? photo.edits.profile.isMonochrome ? monochrome : colour : nil
        }
    }

    // White balance and B&W Mix need the RAW's colours, so a saved picture has
    // them already. Its name holds their values in tenths.
    private static func baked(_ edits: Edits) -> Edits {
        var saved = Edits()
        saved.profile = edits.profile
        saved.white = edits.white
        if edits.profile.isMonochrome, let mix = edits.colour?.grayMixer {
            var colour = ColourEdits()
            colour.grayMixer = mix
            saved.colour = colour
        }
        return saved
    }

    package nonisolated func engineKey(_ photo: Photo) -> PreviewKey {
        func tenths(_ values: [Double]) -> String { values.map { "_\(Int(($0 * 10).rounded()))" }.joined() }
        let saved = Self.baked(photo.edits)
        let white = saved.white.map { "white" + tenths([$0.temperature, $0.tint]) } ?? "asshot"
        let mix = saved.colour?.grayMixer.map { bands in "_mix" + tenths(ColourEdits.names.map { bands[$0] ?? 0 }) } ?? ""
        return key(photo, white + mix)
    }

    // Nil if the profile is missing.
    package nonisolated func engineProxy(_ photo: Photo) -> URL? { file(engineKey(photo)) }

    package nonisolated func prepareEngine(_ photo: Photo) async throws -> EngineState {
        try await engine.prepare(photo, lightroom: lightroom)
    }

    package nonisolated func hasEngineFrame(_ photo: Photo) -> Bool { engine.frame(photo.digest) != nil }

    // Why nothing can be drawn for this photo.
    package nonisolated func engineFailure(_ photo: Photo) -> String? {
        photo.edits.profile.usesEngine ? engine.failure(photo.digest) : nil
    }

    // Whether to show the Adobe profiles for a photo with an Apple RAW one.
    package nonisolated func offersEngine(_ photo: Photo) -> Bool {
        lightroom != nil && photo.offersEngine && !engine.unsupported(photo.digest)
    }

    // Whether each original can use one, by photo. Offline ones have no answer.
    // An actor method would wait behind the previews.
    package nonisolated func askOriginals(_ photos: [Photo]) async -> [String: Bool] {
        var answers = [String: Bool]()
        for photo in photos {
            guard let stamp = try? FileStamp(photo.url), !stamp.placeholder,
                  let data = try? Data(contentsOf: photo.url, options: .alwaysMapped) else { continue }
            answers[photo.id] = data.withUnsafeBytes { sg_raw_profile_name($0.bindMemory(to: UInt8.self).baseAddress, $0.count) != nil }
        }
        return answers
    }

    // Whether previews of this photo carry the Adobe profile it asks for.
    package nonisolated func showsProfile(_ photo: Photo) -> Bool {
        !photo.edits.profile.usesEngine || engine.frame(photo.digest) != nil ||
            engineProxy(photo).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    // Every engine call writes 16-bit ProPhoto RGB at the size the edits ask for.
    static func engineImage(_ width: Int, _ height: Int, _ develop: UnsafePointer<sg_develop_settings>,
                            alpha: Bool = false,
                            _ draw: (UnsafeMutableBufferPointer<UInt16>, Int, Int) throws -> Int32) throws -> CGImage {
        var w = 0, h = 0
        guard sg_develop_size(width, height, develop, &w, &h) == 0 else { throw Failure("Could not apply these settings.") }
        var pixels = Data(count: w * h * 8)
        let status = try pixels.withUnsafeMutableBytes { try draw($0.bindMemory(to: UInt16.self), w, h) }
        if status == 9 { throw CancellationError() }
        guard status == 0 else { throw Failure("Could not apply these settings (\(status)).") }
        return try wrapCameraRGB16(pixels, width: w, height: h, proPhoto: true, alpha: alpha)
    }

    // Large pictures stop between steps. A preview takes milliseconds, and the
    // next one reuses its work.
    static func cancelled(_ width: Int, _ height: Int) -> (@convention(c) () -> Bool)? {
        max(width, height) > 2048 ? { Task.isCancelled } : nil
    }

    // The engine works on whole pictures. Say so before it asks for more memory
    // than the Mac has, since a failed allocation would close the app.
    private func checkMemory(_ width: Int, _ height: Int) throws {
        let needed = Double(width) * Double(height) * Self.bytesPerPixel
        guard needed <= Double(memory) * 0.75 else {
            throw Failure("This photo is too large to edit on this Mac. It needs about \(Int((needed / 1e9).rounded(.up))) GB of memory.")
        }
    }

    // The only route from the engine to a finished picture. Develop passes a
    // reduced frame and export the full one.
    func develop(_ frame: EngineFrame, edits: Edits, edge: Int, geometryOnly: Bool = false,
                 format: CIFormat = .RGBA8, outputSpace: CGColorSpace = Imaging.rgb) throws -> CGImage {
        try Task.checkCancellation()
        try checkMemory(frame.width, frame.height)
        let image = try frame.image(edits, edge: edge, geometryOnly: geometryOnly)
        try Task.checkCancellation()
        return try convert(image, format: format, space: outputSpace)
    }

    // The same edits on a finished RGB picture. Its native edge tells the engine
    // how large the original is.
    package func develop(_ picture: CIImage, edits: Edits, edge: Int, nativeEdge: Int, geometryOnly: Bool = false,
                 format: CIFormat = .RGBA8, outputSpace: CGColorSpace = Imaging.rgb) throws -> CGImage {
        try Task.checkCancellation()
        let width = Int(picture.extent.width), height = Int(picture.extent.height)
        try checkMemory(width, height)
        let source = try proPhoto(picture, width, height)
        let image = try edits.withEngineSettings(edge: edge, geometryOnly: geometryOnly) { develop in
            try (geometryOnly ? Edits() : edits).withPictureSettings(develop) { settings in
                settings.cancelled = Self.cancelled(width, height)
                return try Self.engineImage(width, height, develop, alpha: true) { output, w, h in
                    source.withUnsafeBufferPointer {
                        sg_rgb_look($0.baseAddress, width, height, max(nativeEdge, width, height), &settings, output.baseAddress, w, h)
                    }
                }
            }
        }
        try Task.checkCancellation()
        return try convert(image, format: format, space: outputSpace)
    }

    // Colour management in and out. Core Image changes nothing else here.
    private func proPhoto(_ picture: CIImage, _ width: Int, _ height: Int) throws -> [UInt16] {
        guard let space = Self.proPhotoSpace() else { throw Failure("Could not read the image.") }
        return try [UInt16](unsafeUninitializedCapacity: width * height * 4) { pixels, count in
            guard let address = pixels.baseAddress else { throw Failure("Could not read the image.") }
            context.render(picture, toBitmap: address, rowBytes: width * 8, bounds: picture.extent, format: .RGBA16, colorSpace: space)
            count = pixels.count
        }
    }

    private func convert(_ picture: CGImage, format: CIFormat, space: CGColorSpace) throws -> CGImage {
        let image = CIImage(cgImage: picture)
        guard let result = context.createCGImage(image, from: image.extent, format: format, colorSpace: space) else {
            throw Failure("Could not create the image.")
        }
        return result
    }

    // Drops the picture this photo showed before, unless a virtual copy shows it too.
    private func claim(_ file: URL, for photo: Photo) {
        guard let old = customProxies.updateValue(file, forKey: photo.id), !customProxies.values.contains(old) else { return }
        try? FileManager.default.removeItem(at: old)
    }

    // Virtual copies with the same values share a picture written for one of them.
    package func shareProxy(_ photo: Photo) {
        guard photo.edits.profile.usesEngine, !customProxies.isEmpty, let file = engineProxy(photo),
              customProxies.values.contains(file) else { return }
        claim(file, for: photo)
    }

    // Thumbnails and offline previews start from a saved picture at 0 EV, like
    // the Apple RAW ones. Nil means neither it nor a prepared frame exists.
    // Keep only the latest one of this session for each photo.
    func engineProxyPreview(_ photo: Photo, edge: Int, geometryOnly: Bool) throws -> CGImage? {
        guard let file = engineProxy(photo) else { return nil }
        var edits = photo.edits
        func saved(_ source: CGImageSource?) -> CGImage? {
            source.flatMap { Self.thumbnail($0, edge: edits.needsDetail ? 2048 : edge) }
        }
        var proxy = saved(CGImageSourceCreateWithURL(file as CFURL, nil))
        if proxy == nil, let frame = engine.frame(photo.digest) {
            let neutral = Self.baked(edits)
            let data = try jpeg(develop(frame, edits: neutral, edge: 2048), quality: 0.94)
            if (try? data.write(to: file, options: .atomic)) != nil, neutral.white != nil || neutral.colour != nil {
                claim(file, for: photo)
            }
            proxy = saved(CGImageSourceCreateWithData(data as CFData, nil))
        }
        guard let proxy else { return nil }
        edits.colour?.grayMixer = nil
        return try develop(CIImage(cgImage: proxy), edits: edits, edge: edge, nativeEdge: max(photo.width, photo.height), geometryOnly: geometryOnly)
    }
}
