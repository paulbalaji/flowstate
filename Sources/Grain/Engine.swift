import CoreImage
import Foundation
import GrainZig
import ImageIO
import os

// Adobe profiles render in the Zig engine. Every other profile stays on Apple
// RAW. All calls into the prepared engine live in this file.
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

    // What Core Image still has to do to a picture that already has its Adobe
    // profile and white balance. B&W Mix needs the colours that Adobe Monochrome
    // has removed.
    var onProfiledImage: Edits {
        var edits = onAppleRAW
        edits.warmth = 0
        edits.tint = nil
        if profile.isMonochrome { edits.colour?.grayMixer = nil }
        return edits
    }

    // The engine has applied exposure as well. Sliders move here as they move
    // into the engine.
    var afterEngine: Edits {
        var edits = onProfiledImage
        edits.exposure = 0
        return edits
    }
}

// Owns one prepared original. ARC releases it once, after the last render
// that uses it, including on eviction, cancellation and project close.
package final class EngineFrame: @unchecked Sendable {
    private let handle: OpaquePointer
    let width, height: Int
    private let dcp: Data
    private let colour, mono: SDRLook
    private let asShot: sg_raw_settings
    let nativeEdge: Double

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
            sg_raw_prepare(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &frame, &w, &h)
        }
        // The header looked right but the layout inside is not one the engine reads.
        if status == 1 { throw UnsupportedByEngine() }
        guard status == 0, let frame else { throw Failure("Could not develop this RAW (\(status)).") }
        var settings = sg_raw_settings()
        let white = dcp.withUnsafeBytes { sg_raw_as_shot(frame, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &settings) }
        guard white == 0 else {
            sg_raw_release(frame)
            throw Failure("Silvergrain can’t use the \(name) camera profile from Lightroom Classic.")
        }
        (handle, width, height, nativeEdge, asShot) = (frame, w, h, Double(max(w, h)), settings)
    }

    private init(_ source: EngineFrame, handle: OpaquePointer, width: Int, height: Int) {
        (dcp, colour, mono, nativeEdge) = (source.dcp, source.colour, source.mono, source.nativeEdge)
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

    // Part of the picture as fractions from its top left, to draw on its own.
    func window(_ area: CGRect) throws -> EngineFrame {
        let x = min(max(Int((area.minX * Double(width)).rounded()), 0), width - 1), y = min(max(Int((area.minY * Double(height)).rounded()), 0), height - 1)
        let w = min(max(Int((area.width * Double(width)).rounded()), 1), width - x)
        let h = min(max(Int((area.height * Double(height)).rounded()), 1), height - y)
        var frame: OpaquePointer?
        let status = sg_raw_window(handle, x, y, w, h, &frame)
        guard status == 0, let frame else { throw Failure("Could not develop this RAW (\(status)).") }
        return EngineFrame(self, handle: frame, width: w, height: h)
    }

    // Exposure, Temp and Tint act on the RAW. Returns 16-bit ProPhoto RGB.
    func image(_ edits: Edits) throws -> CGImage {
        let profile = edits.profile.isMonochrome ? mono : colour
        var settings = asShot
        settings.exposure_ev = edits.exposure
        settings.monochrome = profile.monochrome
        if let white = edits.white {
            settings.custom_white = true
            settings.temperature = min(max(white.temperature, 2000), 50_000)
            settings.tint = min(max(white.tint, -150), 150)
        }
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
        guard status == 0 else {
            throw Failure(status == 4 || status == 8 ? "Silvergrain can’t use the \(edits.profile.title) profile from Lightroom Classic."
                                                     : "Could not render \(edits.profile.title) (\(status)).")
        }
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
        var unsupported = Set<String>()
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
    nonisolated func unsupported(_ digest: String) -> Bool { cache.withLock { $0.unsupported.contains(digest) } }

    func prepare(_ photo: Photo, lightroom: URL?) throws -> EngineState {
        try Task.checkCancellation()
        if frame(photo.digest) != nil { return .ready }
        if unsupported(photo.digest), let reason = failure(photo.digest) { return .failed(reason) }
        guard let stamp = try? FileStamp(photo.url), !stamp.placeholder else { return .offline }
        do {
            let frame = try autoreleasepool {
                try EngineFrame(Imaging.verifiedOriginal(photo, for: "Preview"), lightroom: lightroom).reduced(edge: 2048)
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

    // The neutral picture at this white balance, in tenths.
    package nonisolated func engineKey(_ photo: Photo) -> PreviewKey {
        key(photo, photo.edits.white.map { "white_\(Int(($0.temperature * 10).rounded()))_\(Int(($0.tint * 10).rounded()))" } ?? "asshot")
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

    // Whether a photo with an Apple RAW profile can change to an Adobe one.
    package nonisolated func offersEngine(_ photo: Photo) -> Bool {
        lightroom != nil && photo.offersEngine && !engine.unsupported(photo.digest)
    }

    // Whether previews of this photo carry the Adobe profile it asks for.
    package nonisolated func showsProfile(_ photo: Photo) -> Bool {
        !photo.edits.profile.usesEngine || engine.frame(photo.digest) != nil ||
            engineProxy(photo).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    // The only route from the engine to a finished picture. Develop passes a
    // reduced frame and export the full one. Core Image adds the other sliders.
    // Pass a picture to use in place of the engine's.
    func develop(_ frame: EngineFrame, picture: CGImage? = nil, edits: Edits, edge: Int, geometryOnly: Bool = false,
                 format: CIFormat = .RGBA8, outputSpace: CGColorSpace = Imaging.rgb) throws -> CGImage {
        try Task.checkCancellation()
        // Reuse the engine's picture while only later sliders move.
        var settings = Edits()
        settings.apply(edits, groups: [.profile, .exposure, .whiteBalance])
        let source: CIImage
        if picture == nil, let lastProfiled, lastProfiled.frame === frame, lastProfiled.edits == settings {
            source = lastProfiled.image
        } else {
            source = CIImage(cgImage: try picture ?? frame.image(settings))
            // Full frames belong to one export. Never keep their pixels.
            lastProfiled = picture == nil && max(source.extent.width, source.extent.height) <= 2048 ? (frame, settings, source) : nil
        }
        try Task.checkCancellation()
        return try render(source, edits: edits.afterEngine, edge: edge, geometryOnly: geometryOnly,
                          nativeEdge: frame.nativeEdge, format: format, outputSpace: outputSpace)
    }

    // Thumbnails and offline previews start from a saved picture at 0 EV, like
    // the Apple RAW ones. Nil means neither it nor a prepared frame exists.
    // White balance cannot be added later, so it is part of that picture. Keep
    // only the latest one of this session for each photo.
    func engineProxyPreview(_ photo: Photo, edge: Int, geometryOnly: Bool) throws -> CGImage? {
        guard let file = engineProxy(photo) else { return nil }
        let edits = photo.edits
        func saved(_ source: CGImageSource?) -> CGImage? {
            source.flatMap { Self.thumbnail($0, edge: edits.needsDetail ? 2048 : edge) }
        }
        var proxy = saved(CGImageSourceCreateWithURL(file as CFURL, nil))
        if proxy == nil, let frame = engine.frame(photo.digest) {
            var neutral = Edits()
            neutral.profile = edits.profile
            neutral.white = edits.white
            let data = try jpeg(develop(frame, edits: neutral, edge: 2048), quality: 0.94)
            try? data.write(to: file, options: .atomic)
            if edits.white != nil, let old = customProxies.updateValue(file, forKey: photo.id), old != file {
                try? FileManager.default.removeItem(at: old)
            }
            proxy = saved(CGImageSourceCreateWithData(data as CFData, nil))
        }
        guard let proxy else { return nil }
        return try render(CIImage(cgImage: proxy), edits: edits.onProfiledImage, edge: edge,
                          geometryOnly: geometryOnly, nativeEdge: Double(max(photo.width, photo.height)))
    }
}
