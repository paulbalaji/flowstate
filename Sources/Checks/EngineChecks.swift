import CoreGraphics
import CryptoKit
import Foundation
import Grain
import ImageIO

extension Checks {
    static func engineChecks(_ jpeg: Photo, root: URL) async throws {
        let files = FileManager.default
        let folder = root.appending(path: "engine")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let previews = folder.appending(path: "previews"), empty = folder.appending(path: "resources")
        for url in [previews, empty] { try files.createDirectory(at: url, withIntermediateDirectories: false) }
        // An empty folder stands in for missing Lightroom profiles.
        let engine = Imaging(previews: previews, lightroom: empty)

        // Core Image can read this file, but the engine cannot.
        let input = folder.appending(path: "ricoh.dng")
        try syntheticDNG(model: "RICOH GR III", at: input)
        let ricoh = try await engine.ingest(input)
        try profileChecks(ricoh, jpeg: jpeg, folder: folder)

        var adobe = ricoh, plain = ricoh
        adobe.edits.profile = .adobeColor
        plain.edits.exposure = 0.5
        adobe.edits.exposure = 0.5
        let apple = try await bytes(engine.preview(plain, edge: 2048))
        try expect(try await engine.prepareEngine(adobe) == .unsupported && !engine.showsProfile(adobe),
                   "a file the engine cannot read is reported as unsupported")
        try expect(try await bytes(engine.preview(adobe, edge: 2048)) == apple,
                   "an unsupported file stays on Apple RAW")
        _ = try await engine.preview(adobe, edge: 640)
        try expect(engine.cachedPreview(adobe, edge: 640) == nil &&
                   !files.fileExists(atPath: engine.engineProxy(adobe).path),
                   "Apple RAW pixels are never cached as an Adobe profile")
        let delivered = try await deliver(adobe, engine: engine, folder: folder)
        try expect(delivered.failed.isEmpty && delivered.unmatched == 1, "exporting an unsupported file reports the missing profile")

        var mono = adobe
        mono.edits.profile = .adobeMonochrome
        plain.edits = Edits()
        try expect(engine.engineProxy(adobe) != engine.engineProxy(mono), "each Adobe profile has its own saved preview")

        // The engine accepts this header, then fails. Apple RAW must not appear.
        let broken = folder.appending(path: "broken.dng")
        let header = try brokenRicoh()
        try header.write(to: broken)
        var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(adobe)) as? [String: Any] ?? [:]
        record["url"] = broken.absoluteString
        record["digest"] = SHA256.hash(data: header).map { String(format: "%02x", $0) }.joined()
        let failed = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
        let state = try await engine.prepareEngine(failed)
        guard case .failed(let reason) = state, reason.contains("Lightroom Classic") else {
            throw Failure("FAIL missing Lightroom profiles: \(state)")
        }
        print("PASS missing Lightroom profiles are an error")
        for edge in [640, 2048] {
            do {
                _ = try await engine.preview(failed, edge: edge)
                throw Failure("FAIL a failed photo rendered at \(edge)")
            } catch { try expect(error.localizedDescription == reason, "a failed photo shows its error at \(edge)") }
        }
        let refused = try await deliver(failed, engine: engine, folder: folder)
        try expect(refused.failed.count == 1 && refused.written.isEmpty && refused.unmatched == 0,
                   "a failed photo exports an error and no JPEG")

        let cancelled = Task { [adobe] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await engine.prepareEngine(adobe)
        }
        do {
            _ = try await cancelled.value
            throw Failure("FAIL a cancelled photo was prepared")
        } catch is CancellationError { print("PASS a cancelled photo leaves the queue") }

        try files.removeItem(at: input)
        try expect(try await engine.prepareEngine(adobe) == .offline, "an offline original is reported")

        let env = ProcessInfo.processInfo.environment
        for (path, resources) in [("Q3_DNG", "Q3_PROFILE_RESOURCES"), ("GR3_DNG", "GR3_PROFILE_RESOURCES")] {
            guard let path = env[path], let resources = env[resources] else { continue }
            try await checkEngine(URL(fileURLWithPath: path), resources: URL(fileURLWithPath: resources), folder: folder)
        }
    }

    private static func profileChecks(_ ricoh: Photo, jpeg: Photo, folder: URL) throws {
        try expect(ricoh.edits.profile == .standard && Profile.imported == .standard, "imports keep the Standard profile")
        try expect(ricoh.offersAdobe && !jpeg.offersAdobe, "Adobe profiles are offered only to supported cameras")
        for (name, profile) in [("Standard", Profile.standard), ("Vivid", .vivid), ("Soft", .soft), ("Monochrome", .mono)] {
            var saved = Edits()
            saved.basic = BasicEdits()
            var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any] ?? [:]
            var basic = record["basic"] as? [String: Any] ?? [:]
            basic["profile"] = name
            record["basic"] = basic
            let decoded = try JSONDecoder().decode(Edits.self, from: JSONSerialization.data(withJSONObject: record))
            try expect(decoded.profile == profile && !decoded.profile.isAdobe, "a saved \(name) edit stays on Apple RAW")
        }
        for (profile, other) in [(Profile.standard, Profile.mono), (.adobeColor, .adobeMonochrome)] {
            try expect(profile.treatment(monochrome: true) == other && other.treatment(monochrome: false) == profile &&
                       profile.treatment(monochrome: false) == profile, "B&W keeps the renderer of \(profile.title)")
        }

        var photo = ricoh, copy = ricoh
        photo.edits.profile = .adobeColor
        copy.virtualCopy = "copy"
        copy.edits = photo.edits
        copy.edits.profile = .adobeMonochrome
        let catalogue = try Catalogue(at: folder.appending(path: "Catalogue"))
        try catalogue.save([photo, copy])
        let loaded = try catalogue.load()
        try expect(loaded.first { $0.id == photo.id }?.edits == photo.edits &&
                   loaded.first { $0.id == copy.id }?.edits == copy.edits, "Adobe profiles survive the catalogue and virtual copies")

        var synced = ricoh, ordinary = jpeg
        synced.edits.apply(photo.edits, groups: [.profile])
        ordinary.edits.apply(photo.edits, groups: [.profile])
        try expect(synced.edits.profile == .adobeColor && ordinary.edits.profile == .standard,
                   "copied Adobe profiles land only on supported photos")
        ordinary.edits.apply(copy.edits, groups: [.profile])
        try expect(ordinary.edits.profile == .mono, "Adobe Monochrome keeps an unsupported photo black and white")
    }

    private static func checkEngine(_ url: URL, resources: URL, folder: URL) async throws {
        let previews = folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: false)
        // ARC owns the frame and releases it once. A leak would keep it alive
        // after its project closes.
        weak var frame: EngineFrame?
        frame = try await useEngine(Imaging(previews: previews, lightroom: resources), url: url, folder: folder)
        try expect(frame == nil, "\(url.lastPathComponent) releases its frame when the project closes")
    }

    private static func useEngine(_ engine: Imaging, url: URL, folder: URL) async throws -> EngineFrame? {
        var photo = try await engine.ingest(url)
        let name = photo.camera.trimmingCharacters(in: .whitespaces)
        let standard = try await bytes(engine.preview(photo, edge: 640))
        photo.edits.profile = .adobeColor
        var mono = photo, other = photo
        mono.edits.profile = .adobeMonochrome

        // A quick step to another photo cancels this one while it waits.
        let first = Task { [other] in try await engine.prepareEngine(other) }
        first.cancel()
        _ = try? await first.value
        try expect(!engine.hasEngineFrame(photo), "\(name) is not kept after a cancelled step")
        _ = try await engine.preview(photo, edge: 640)
        try expect(engine.cachedPreview(photo, edge: 640) == nil,
                   "\(name) does not cache its temporary preview")

        let clock = ContinuousClock()
        var started = clock.now
        try expect(try await engine.prepareEngine(photo) == .ready && engine.hasEngineFrame(photo), "\(name) prepares")
        let colour = try await engine.preview(photo, edge: 2048)
        let opened = started.duration(to: clock.now)
        func time(_ change: (inout Edits) -> Void) async throws -> Duration {
            var times = [Duration]()
            for index in 1...9 {
                var moved = photo
                moved.edits.exposure = Double(index) / 100
                change(&moved.edits)
                started = clock.now
                _ = try await engine.preview(moved, edge: 2048)
                times.append(started.duration(to: clock.now))
            }
            return times.sorted()[4]
        }
        let exposure = try await time { _ in }
        let warmth = try await time { $0.warmth = $0.exposure * 10_000; $0.exposure = 0 }
        let later = try await time { $0.contrast = 1 + $0.exposure; $0.exposure = 0 }
        print("Timing \(name): open \(opened), exposure \(exposure), temperature \(warmth), contrast \(later)")

        let monochrome = try await bytes(engine.preview(mono, edge: 2048))
        try expect(try bytes(colour) != monochrome, "\(name) profiles differ")
        try expect(stride(from: 0, to: monochrome.count, by: 997 * 4).allSatisfy {
            abs(Int(monochrome[$0]) - Int(monochrome[$0 + 1])) < 2 && abs(Int(monochrome[$0]) - Int(monochrome[$0 + 2])) < 2
        }, "\(name) Adobe Monochrome is grey")
        for photo in [photo, mono] { _ = try await engine.preview(photo, edge: 640) }
        try expect(try Data(contentsOf: engine.engineProxy(photo)) != Data(contentsOf: engine.engineProxy(mono)),
                   "\(name) saves each profile separately")
        other.edits = Edits()
        try expect(try await bytes(engine.preview(other, edge: 640)) == standard, "\(name) keeps its Apple RAW preview")

        // Temp and Tint read as the photo's own white and convert back.
        guard let loaded = engine.engine.frame(photo.digest) else { throw Failure("FAIL \(name) frame") }
        let white = loaded.whiteBalance(Edits())
        var custom = Edits()
        loaded.setTint(white.tint + 20, in: &custom)
        let tinted = loaded.whiteBalance(custom)
        try expect(tinted.temperature == white.temperature && abs(tinted.tint - white.tint - 20) < 0.001,
                   "\(name) Tint keeps the As Shot temperature")
        loaded.setTemperature(4000, in: &custom)
        try expect(abs(loaded.whiteBalance(custom).temperature - 4000) < 0.001 && custom.warmth != 0, "\(name) Temp reads in Kelvin")
        loaded.setTemperature(white.temperature.rounded(), in: &custom)
        loaded.setTint(white.tint.rounded(), in: &custom)
        try expect(custom == Edits(), "\(name) typing the As Shot values restores As Shot")
        print("As Shot \(name): \(white.temperature.rounded()) K, tint \(white.tint.rounded())")

        // Export and preview take the same route at different sizes.
        photo.edits.exposure = 0.5
        photo.edits.warmth = -400
        photo.edits.contrast = 1.1
        let report = try await deliver(photo, engine: engine, folder: folder, edge: 2048)
        guard report.unmatched == 0, let jpeg = try report.renderedJPEG?.verifiedURL(),
              let source = CGImageSourceCreateWithURL(jpeg as CFURL, nil),
              let exported = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("FAIL \(name) export") }
        let mean = try difference(await engine.preview(photo, edge: 2048), exported)
        print("Export against preview \(name): mean \(mean) of 255")
        try expect(mean < 1, "\(name) export matches its Develop preview")

        return engine.engine.frame(photo.digest)
    }

    // A 660 byte GR III header without a picture, from the Zig reader's own
    // test. The engine accepts it, then has nothing to develop.
    private static func brokenRicoh() throws -> Data {
        let packed = """
        dZI7T8MwEMfPTnioAgpRQwQqYImBqgI+AAutihSMaIsqBh4LGysjE6q6t+IjMDEzd0BM9wkYYOsnafgnNnnwuOh//uVyPvvsaF2neSJaoCm5JE
        CxykLSJsYJXpbBFfAU7AknzTkRLkmMCs5jgdmIgyssaRHsgXd4hhxwDVyz3ADXuZTUuABfsam5Al1b9uk/89N9JiYMTwLgN5eJpN3nEuRYnoNm
        LW/3sZ7Nf8Qe/Fxfq7k6geW4t2ouZzhwkt4lntHA9I4NyICznDXOctbZTXJuENhgU3N8SLTF5gzv4JTle7g9znoc2rl9+dd5iMK9/baebnWPlW
        43Q90JVavbPmt2LnfV6fnRvlL2a9hTWmtlrBAjekGNN0HpCj8Vu2dZDI6h24coil8a8Y3nVEr+NXSMG3vCCVfBB9A7+BWx6CP6/AI=
        """
        guard let data = Data(base64Encoded: packed, options: .ignoreUnknownCharacters) else { throw Failure("Fixture") }
        return try (data as NSData).decompressed(using: .zlib) as Data
    }

    private static func deliver(_ photo: Photo, engine: Imaging, folder: URL, edge: Int = 0) async throws -> DeliveryReport {
        var options = ExportOptions()
        options.prefix = UUID().uuidString
        options.longEdge = edge
        options.quality = 1
        return try await engine.deliver(options.plan([photo])[0], folder: folder, options: options)
    }

    private static func bytes(_ image: CGImage) throws -> Data {
        guard let data = image.dataProvider?.data else { throw Failure("Missing pixels") }
        return data as Data
    }

    // Mean sRGB difference per channel over blocks of 16 pixels. Average light,
    // not codes, so the sharper filter of a resized export does not matter.
    // That export can have an extra row at the top. Align at the bottom left.
    private static func difference(_ a: CGImage, _ b: CGImage) throws -> Double {
        guard abs(a.width - b.width) <= 1, abs(a.height - b.height) <= 1 else { throw Failure("Size mismatch") }
        let columns = a.width / 16 - 1, rows = a.height / 16 - 1, width = columns * 16, height = rows * 16
        func blocks(_ image: CGImage) throws -> [Double] {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                    throw Failure("Cannot read pixels")
                }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            let light = (0...255).map { pow(Double($0) / 255, 2.2) }
            var sums = [Double](repeating: 0, count: columns * rows * 3)
            for y in 0..<height {
                for x in 0..<width {
                    for channel in 0..<3 {
                        sums[((y / 16) * columns + x / 16) * 3 + channel] += light[Int(pixels[(y * width + x) * 4 + channel])]
                    }
                }
            }
            return sums.map { 255 * pow($0 / 256, 1 / 2.2) }
        }
        let left = try blocks(a), right = try blocks(b)
        return zip(left, right).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(left.count)
    }
}
