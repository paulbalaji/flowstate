import CoreImage
import Foundation
import GrainZig
import ImageIO
import os

package enum EngineState: Equatable, Sendable {
    case ready
    case offline
    // Unsupported photos too. They show the reason and never another rendering.
    case failed(String)
}

package struct UnsupportedByEngine: LocalizedError {
    package init() {}
    package var errorDescription: String? { "This camera or RAW format isn’t supported yet." }
}

extension Edits {
    package var profile: Profile {
        get { basic?.profile ?? .colour }
        set {
            var settings = basic ?? BasicEdits()
            settings.profile = newValue
            basic = settings == BasicEdits() ? nil : settings
        }
    }
}

// Owns one prepared original. ARC releases it once, after the last render
// that uses it, including on eviction, cancellation and project close.
package final class EngineFrame: @unchecked Sendable {
    private let handle: OpaquePointer
    let width, height: Int
    private let asShot: sg_raw_settings

    init(_ raw: Data) throws {
        try Task.checkCancellation()
        var frame: OpaquePointer?, w = 0, h = 0
        let status = raw.withUnsafeBytes { bytes in
            sg_raw_prepare(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, nil, &frame, &w, &h)
        }
        if status != 0, raw.withUnsafeBytes({ sg_raw_damaged($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) {
            throw Failure("This RAW file is damaged or incomplete.")
        }
        if status == 1 { throw UnsupportedByEngine() }
        if status == 11 { throw Failure("Multiple exposures aren’t supported yet.") }
        if status == 12 { throw Failure("High Efficiency RAW isn’t supported yet. Choose lossless compression on the camera.") }
        if status == 13 { throw Failure("This photo needs a lens correction that flowstate doesn’t support yet.") }
        if status == 5 { throw Failure("Could not develop this RAW. The file may be damaged.") }
        if status == 9 { throw Failure("This photo needs a valid ISO in its EXIF data.") }
        guard status == 0, let frame else {
            Logger().error("RAW preparation failed with status \(status)")
            throw Failure("Could not open this RAW file. Check the original and its compression setting.")
        }
        var settings = sg_raw_settings()
        guard sg_raw_as_shot(frame, nil, 0, &settings) == 0 else {
            sg_raw_release(frame)
            throw Failure("Could not read this photo’s white balance.")
        }
        (handle, width, height, asShot) = (frame, w, h, settings)
    }

    private init(_ source: EngineFrame, handle: OpaquePointer, width: Int, height: Int) {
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
        guard status == 0, let frame else {
            Logger().error("RAW preview failed with status \(status)")
            throw Failure("Could not prepare a preview of this RAW photo.")
        }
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
        let profile = edits.profile.isMonochrome ? SG_MONOCHROME : SG_COLOUR
        var settings = asShot
        settings.exposure_ev = edits.exposure
        settings.cancelled = Imaging.cancelled(width, height)
        if let white = edits.rawWhite(asShotWhite) {
            settings.custom_white = true
            settings.temperature = min(max(white.temperature, 2000), 50_000)
            settings.tint = min(max(white.tint, -150), 150)
        }
        return try edits.withEngineSettings(edge: edge, geometryOnly: geometryOnly) { develop in
            settings.develop = develop
            return try Imaging.engineImage(width, height, develop) { output, w, h in
                let status = sg_raw_profile(handle, Int32(profile), output.baseAddress, w, h, &settings)
                if status == 4 { throw Failure("Could not read this camera’s colour information.") }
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
        var failures = [String: String]()
        var unsupported = Set<String>()
    }
    private nonisolated let cache = OSAllocatedUnfairLock(initialState: Cache())
    // A reduced 60 MP frame holds about 136 MB once it has edits. The full one
    // holds about 600 MB and is dropped as soon as it has been reduced.
    package static let limit = 6

    package nonisolated func frame(_ digest: String) -> EngineFrame? {
        cache.withLock { cache in
            guard let index = cache.frames.firstIndex(where: { $0.digest == digest }) else { return nil }
            let entry = cache.frames.remove(at: index)
            cache.frames.append(entry)
            return entry.frame
        }
    }

    nonisolated func failure(_ digest: String) -> String? { cache.withLock { $0.failures[digest] } }
    nonisolated func unsupported(_ digest: String) -> Bool { cache.withLock { $0.unsupported.contains(digest) } }

    func prepare(_ photo: Photo) throws -> EngineState {
        try Task.checkCancellation()
        if frame(photo.digest) != nil { return .ready }
        if unsupported(photo.digest), let reason = failure(photo.digest) { return .failed(reason) }
        guard let stamp = try? FileStamp(photo.url), !stamp.placeholder else { return .offline }
        do {
            let frame = try autoreleasepool {
                try EngineFrame(Imaging.verifiedOriginal(photo, for: "Preview")).reduced(edge: 2048)
            }
            cache.withLock { cache in
                // A failure stands until another attempt succeeds.
                cache.failures[photo.digest] = nil
                if cache.frames.count == Self.limit { cache.frames.removeFirst() }
                cache.frames.append((photo.digest, frame))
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
    // Apply exposure before the camera curve, and white balance and B&W Mix
    // while the RAW colours are still available.
    private static func baked(_ edits: Edits) -> Edits {
        var saved = Edits()
        saved.profile = edits.profile
        saved.white = edits.white
        saved.exposure = edits.exposure
        if let whites = edits.basic?.whites, whites != 0 {
            var basic = saved.basic ?? BasicEdits()
            basic.whites = whites
            saved.basic = basic
        }
        // The camera response depends on the noise reduction amounts.
        if let detail = edits.finishing, detail.luminance != 0 || detail.chroma != 0 {
            saved.apply(edits, groups: [.luminanceNoise, .colorNoise])
        }
        if edits.profile.isMonochrome, let mix = edits.colour?.grayMixer {
            var colour = ColourEdits()
            colour.grayMixer = mix
            saved.colour = colour
        }
        return saved
    }

    static func balanceKey(_ saved: Edits) -> String {
        func tenths(_ values: [Double]) -> String { values.map { "_\(Int(($0 * 10).rounded()))" }.joined() }
        let white = saved.white.map { "white" + tenths([$0.temperature, $0.tint]) } ?? "asshot"
        let mix = saved.colour?.grayMixer.map { bands in "_mix" + tenths(ColourEdits.names.map { bands[$0] ?? 0 }) } ?? ""
        return white + mix
    }

    static func engineKey(_ photo: Photo) -> PreviewKey {
        let saved = Self.baked(photo.edits)
        let whites = saved.basic?.whites ?? 0
        let curve = whites == 0 ? "" : "_whites\(whites.bitPattern)"
        let exposure = saved.exposure == 0 ? "" : "_ev\(saved.exposure.bitPattern)"
        if saved.finishing != nil, let picture = try? PreviewKey.picture(saved) {
            return key(photo, "raw_" + picture)
        }
        return key(photo, saved.profile.rawValue + "_" + balanceKey(saved) + exposure + curve)
    }

    package nonisolated func engineProxy(_ photo: Photo) -> URL? { file(Self.engineKey(photo)) }

    package nonisolated func prepareEngine(_ photo: Photo) async throws -> EngineState {
        try await engine.prepare(photo)
    }

    package nonisolated func hasEngineFrame(_ photo: Photo) -> Bool { engine.frame(photo.digest) != nil }

    // Why nothing can be drawn for this photo.
    package nonisolated func engineFailure(_ photo: Photo) -> String? {
        photo.isRaw ? engine.failure(photo.digest) : nil
    }

    package nonisolated func showsProfile(_ photo: Photo) -> Bool {
        !photo.isRaw || engine.frame(photo.digest) != nil ||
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

    // A batch edit may reach the grid before a photo has opened in Develop.
    func engineProxyPreview(_ photo: Photo, edge: Int, geometryOnly: Bool) throws -> CGImage? {
        guard let file = engineProxy(photo) else { return nil }
        var edits = photo.edits
        func saved(_ source: CGImageSource?) -> CGImage? {
            source.flatMap { Self.thumbnail($0, edge: edits.needsDetail ? 2048 : edge) }
        }
        var proxy = saved(CGImageSourceCreateWithURL(file as CFURL, nil))
        if proxy == nil {
            let frame: EngineFrame
            if let prepared = engine.frame(photo.digest) {
                frame = prepared
            } else {
                // A grid cell has no pending Develop frame to replace an As Shot stand-in.
                let needsWhite = edge == 640 && edits.white != nil
                guard photo.rendering?.earlier != nil || needsWhite || edits.exposure != 0 || (edits.basic?.whites ?? 0) != 0 ||
                      (edits.finishing?.luminance ?? 0) != 0 || (edits.finishing?.chroma ?? 0) != 0,
                      let stamp = try? FileStamp(photo.url), !stamp.placeholder else { return nil }
                frame = try EngineFrame(Self.verifiedOriginal(photo, for: "Preview")).reduced(edge: 2048)
            }
            let neutral = Self.baked(edits)
            let data = try jpeg(develop(frame, edits: neutral, edge: 2048), quality: 0.94)
            // Another project, including one on an offline drive, can still
            // reference a previous picture. Only replace this exact key.
            try? data.write(to: file, options: .atomic)
            proxy = saved(CGImageSourceCreateWithData(data as CFData, nil))
        }
        guard let proxy else { return nil }
        // Do not apply the RAW adjustments a second time.
        edits.exposure = 0
        edits.basic?.whites = 0
        edits.finishing?.luminance = 0
        edits.finishing?.chroma = 0
        edits.warmth = 0
        edits.tint = nil
        edits.colour?.grayMixer = nil
        return try develop(CIImage(cgImage: proxy), edits: edits, edge: edge, nativeEdge: max(photo.width, photo.height), geometryOnly: geometryOnly)
    }
}
