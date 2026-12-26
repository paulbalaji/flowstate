import CoreImage
import Foundation
import GrainZig
import ImageIO
import os

// Adobe profiles render in the Zig engine. Every other profile stays on Apple
// RAW. All calls into the prepared engine live in this file.
package enum EngineState: Equatable, Sendable {
    case ready
    // The engine cannot read this file yet. Apple RAW stays, labelled.
    case unsupported
    case offline
    // The engine accepted the file or lacks its profiles. Never fall back.
    case failed(String)
}

extension Photo {
    // A hint from the catalogue. The original itself decides when it is prepared.
    package var offersAdobe: Bool { isRaw && sg_raw_offered(camera, Int64(cameraSettings.iso ?? 0)) }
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

    // The nearest Apple RAW profile, while the engine prepares or if it cannot read the file.
    package var onAppleRAW: Edits {
        var edits = self
        if profile.isAdobe { edits.profile = profile.isMonochrome ? .mono : .standard }
        return edits
    }

    // What Core Image still has to do to a picture that already has its Adobe
    // profile. B&W Mix needs the colours that Adobe Monochrome has removed.
    var onProfiledImage: Edits {
        var edits = onAppleRAW
        if profile.isMonochrome { edits.colour?.grayMixer = nil }
        return edits
    }

    // The engine has applied these three as well. Sliders leave this list as
    // they move into the engine.
    var afterEngine: Edits {
        var edits = onProfiledImage
        edits.exposure = 0
        edits.warmth = 0
        edits.tint = nil
        return edits
    }
}

// Owns one prepared original. ARC releases it once, after the last render
// that uses it, including on eviction, cancellation and project close.
package final class EngineFrame: @unchecked Sendable {
    private let handle: OpaquePointer
    private let width, height: Int
    private let dcp: Data
    private let colour, mono: SDRLook
    private let asShot: sg_raw_settings
    let nativeEdge: Double

    // Nil means the engine does not support this file. Anything later throws.
    init?(_ raw: Data, lightroom: URL?) throws {
        let name: String? = raw.withUnsafeBytes { bytes in
            sg_raw_profile_name(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count).map { String(cString: $0) }
        }
        guard let name else { return nil }
        guard let lightroom else { throw Failure("Adobe profiles need Lightroom Classic on this Mac.") }
        colour = try ExportProfile.color.adobe(from: lightroom)
        mono = try ExportProfile.monochrome.adobe(from: lightroom)
        dcp = try ExportProfile.camera(name, from: lightroom)
        try Task.checkCancellation()
        var frame: OpaquePointer?, w = 0, h = 0
        let status = raw.withUnsafeBytes { bytes in
            sg_raw_prepare(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &frame, &w, &h)
        }
        // The header looked right but the layout inside is not one the engine reads.
        if status == 1 { return nil }
        guard status == 0, let frame else { throw Failure("Could not develop this RAW (\(status)).") }
        var settings = sg_raw_settings()
        let white = dcp.withUnsafeBytes { sg_raw_as_shot(frame, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &settings) }
        guard white == 0 else {
            sg_raw_release(frame)
            throw Failure("Could not read the white balance of this RAW (\(white)).")
        }
        (handle, width, height, nativeEdge, asShot) = (frame, w, h, Double(max(w, h)), settings)
    }

    private init(_ source: EngineFrame, handle: OpaquePointer, width: Int, height: Int) {
        (dcp, colour, mono, nativeEdge) = (source.dcp, source.colour, source.mono, source.nativeEdge)
        (self.handle, self.width, self.height, asShot) = (handle, width, height, source.asShot)
    }

    deinit { sg_raw_release(handle) }

    // Temp and Tint as Lightroom shows them, for a photo's stored edits.
    package func whiteBalance(_ edits: Edits) -> (temperature: Double, tint: Double) {
        (sg_white_kelvin(asShot.temperature, edits.warmth), asShot.tint + (edits.tint ?? 0))
    }

    package func setTemperature(_ kelvin: Double, in edits: inout Edits) {
        edits.warmth = sg_white_warmth(asShot.temperature, kelvin)
    }

    package func setTint(_ tint: Double, in edits: inout Edits) {
        let change = tint - asShot.tint
        edits.tint = abs(change) < 0.5 ? nil : change
    }

    // The copy owns its pixels and can outlive the full frame.
    func reduced(edge: Int) throws -> EngineFrame {
        let scale = Double(edge) / nativeEdge
        guard scale < 1 else { return self }
        let w = Int((Double(width) * scale).rounded()), h = Int((Double(height) * scale).rounded())
        var frame: OpaquePointer?
        let status = sg_raw_reduce(handle, w, h, &frame)
        guard status == 0, let frame else { throw Failure("Could not develop this RAW (\(status)).") }
        return EngineFrame(self, handle: frame, width: w, height: h)
    }

    // Exposure, Temp and Tint act on the RAW. Returns 16-bit ProPhoto RGB.
    func image(_ edits: Edits) throws -> CGImage {
        let profile = edits.profile.isMonochrome ? mono : colour
        var settings = asShot
        settings.exposure_ev = edits.exposure
        settings.monochrome = profile.monochrome
        settings.custom_white = edits.warmth != 0 || (edits.tint ?? 0) != 0
        settings.temperature = sg_white_kelvin(asShot.temperature, edits.warmth)
        settings.tint = min(max(asShot.tint + (edits.tint ?? 0), -150), 150)
        let stride = width * 8
        var pixels = Data(count: stride * height)
        let status = pixels.withUnsafeMutableBytes { output in
            dcp.withUnsafeBytes { input in
                profile.points.withUnsafeBytes { curve in
                    sg_raw_look(handle, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                output.bindMemory(to: UInt16.self).baseAddress, width, height, output.count, stride,
                                profile.table, profile.table.count,
                                curve.bindMemory(to: UInt8.self).baseAddress, curve.count, &settings)
                }
            }
        }
        // The camera cannot record a very low Temp with a strong magenta Tint.
        if status == 8, settings.custom_white { throw Failure("This Temp and Tint can’t be used together. Raise Temp or reduce Tint.") }
        guard status == 0 else { throw Failure("Could not render \(edits.profile.title) (\(status)).") }
        return try Imaging.wrapCameraRGB16(pixels, width: width, height: height, proPhoto: true)
    }
}

// Preparing takes seconds, so it runs apart from the actor that draws previews
// and one photo at a time. The engine cannot stop part way. A photo that is no
// longer wanted leaves the queue before it reads the original.
package actor EngineQueue {
    private struct Cache {
        var frames = [(digest: String, frame: EngineFrame)]()
        var failures = [String: String]()
    }
    private nonisolated let cache = OSAllocatedUnfairLock(initialState: Cache())
    // A reduced 60 MP frame holds 17 MB. The full one holds about 450 MB and is
    // dropped as soon as it has been reduced.
    package static let limit = 8

    package nonisolated func frame(_ digest: String) -> EngineFrame? {
        cache.withLock { cache in
            guard let index = cache.frames.firstIndex(where: { $0.digest == digest }) else { return nil }
            let entry = cache.frames.remove(at: index)
            cache.frames.append(entry)
            return entry.frame
        }
    }

    nonisolated func failure(_ digest: String) -> String? { cache.withLock { $0.failures[digest] } }

    func prepare(_ photo: Photo, lightroom: URL?) throws -> EngineState {
        try Task.checkCancellation()
        if frame(photo.digest) != nil { return .ready }
        cache.withLock { $0.failures[photo.digest] = nil }
        guard let stamp = try? FileStamp(photo.url), !stamp.placeholder else { return .offline }
        do {
            let frame = try autoreleasepool {
                try EngineFrame(Imaging.verifiedOriginal(photo, for: "Preview"), lightroom: lightroom)?.reduced(edge: 2048)
            }
            guard let frame else { return .unsupported }
            cache.withLock { cache in
                if cache.frames.count == Self.limit { cache.frames.removeFirst() }
                cache.frames.append((photo.digest, frame))
            }
            return .ready
        } catch is CancellationError { throw CancellationError() }
        catch {
            cache.withLock { $0.failures[photo.digest] = error.localizedDescription }
            return .failed(error.localizedDescription)
        }
    }
}

extension Imaging {
    // Bump the revision if the engine's output changes, so saved previews are rebuilt.
    static let engineRevision = 1

    package nonisolated func engineProxy(_ photo: Photo) -> URL {
        cache(photo.digest, lens: true, revision: "engine\(Self.engineRevision)-" +
              (photo.edits.profile.isMonochrome ? "monochrome" : "colour"))
    }

    package nonisolated func prepareEngine(_ photo: Photo) async throws -> EngineState {
        try await engine.prepare(photo, lightroom: lightroom)
    }

    package nonisolated func hasEngineFrame(_ photo: Photo) -> Bool { engine.frame(photo.digest) != nil }

    // Whether previews of this photo carry the Adobe profile it asks for.
    package nonisolated func showsProfile(_ photo: Photo) -> Bool {
        !photo.edits.profile.isAdobe || engine.frame(photo.digest) != nil ||
            FileManager.default.fileExists(atPath: engineProxy(photo).path)
    }

    // The only route from the engine to a finished picture. Develop passes a
    // reduced frame and export the full one. Core Image adds the other sliders.
    func develop(_ frame: EngineFrame, edits: Edits, edge: Int, geometryOnly: Bool = false,
                 format: CIFormat = .RGBA8, outputSpace: CGColorSpace = Imaging.rgb) throws -> CGImage {
        try Task.checkCancellation()
        // Reuse the engine's picture while only later sliders move.
        var settings = Edits()
        settings.apply(edits, groups: [.profile, .exposure, .whiteBalance])
        let source: CIImage
        if let lastProfiled, lastProfiled.frame === frame, lastProfiled.edits == settings {
            source = lastProfiled.image
        } else {
            source = CIImage(cgImage: try frame.image(settings))
            // Full frames belong to one export. Never keep their pixels.
            lastProfiled = max(source.extent.width, source.extent.height) <= 2048 ? (frame, settings, source) : nil
        }
        try Task.checkCancellation()
        return try render(source, edits: edits.afterEngine, edge: edge, geometryOnly: geometryOnly,
                          nativeEdge: frame.nativeEdge, format: format, outputSpace: outputSpace)
    }

    // Thumbnails and offline previews start from a saved neutral picture, like
    // the Apple RAW ones. Nil means neither it nor a prepared frame exists.
    func engineProxyPreview(_ photo: Photo, edge: Int, geometryOnly: Bool) throws -> CGImage? {
        let edits = photo.edits, file = engineProxy(photo)
        func saved(_ source: CGImageSource?) -> CGImage? {
            source.flatMap { Self.thumbnail($0, edge: edits.needsDetail ? 2048 : edge) }
        }
        var proxy = saved(CGImageSourceCreateWithURL(file as CFURL, nil))
        if proxy == nil, let frame = engine.frame(photo.digest) {
            var neutral = Edits()
            neutral.profile = edits.profile
            let data = try jpeg(develop(frame, edits: neutral, edge: 2048), quality: 0.94)
            try? data.write(to: file, options: .atomic)
            proxy = saved(CGImageSourceCreateWithData(data as CFData, nil))
        }
        guard let proxy else { return nil }
        return try render(CIImage(cgImage: proxy), edits: edits.onProfiledImage, edge: edge,
                          geometryOnly: geometryOnly, nativeEdge: Double(max(photo.width, photo.height)))
    }
}
