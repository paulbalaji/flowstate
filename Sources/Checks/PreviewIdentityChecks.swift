import CoreImage
import Foundation
@testable import Grain
import ImageIO
import UniformTypeIdentifiers

extension Checks {
    static func previewIdentityChecks(root: URL) async throws {
        let manager = FileManager.default
        let folder = root.appending(path: "PreviewIdentity")
        let cache = folder.appending(path: "Cache")
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }

        let engine = Imaging(previews: cache)
        let source = folder.appending(path: "frame.jpg")
        try fixture(at: source, stripes: true)
        let bytes = try Data(contentsOf: source)
        let batch = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [])
        let added = try await engine.reference(batch.list([source])[0])
        try manager.removeItem(at: source)
        // The camera JPEG is still right even if 0.8.1 drew the RAW nearly black.
        var phone = try cameraRecord(added, camera: "iPhone 18 Pro", url: folder.appending(path: "away.dng"))
        phone.edits = phone.initialEdits
        let embedded = cache.appending(path: previewFile(phone, "embedded"))
        try bytes.write(to: embedded)
        guard let wall = try engine.projectPicture([phone]) else { throw Failure("Missing camera picture") }
        let stale = previewFile(phone, "grid").replacingOccurrences(of: ".raw3.", with: ".raw2.")
        try fixture(at: cache.appending(path: stale), stripes: false)
        guard let proxy = engine.engineProxy(phone) else { throw Failure("Missing RAW preview name") }
        try fixture(at: URL(fileURLWithPath: proxy.path.replacingOccurrences(of: ".raw3.", with: ".raw2.")), stripes: false)
        let phoneReader = Imaging(previews: cache)
        let tileFromPhone = try await phoneReader.thumbnail(phone)
        let fitFromPhone = try await phoneReader.load(phone, edge: 2048)
        let cover = try phoneReader.projectPicture([phone])
        try expect(tileFromPhone.source == .camera && fitFromPhone.source == .offline && cover?.key == wall.key,
                   "an offline iPhone RAW shows the camera picture in Grid, Loupe and Projects instead of the 0.8.1 rendering")

        phone.edits.exposure = 1
        let picture = try PreviewKey.picture(edits: PreviewKey.json(phone.edits), defaults: PreviewKey.json(PreviewKey.defaults))
        for key in [picture, "grid_" + picture] {
            try fixture(at: cache.appending(path: previewFile(phone, key).replacingOccurrences(of: ".raw3.", with: ".raw2.")), stripes: false)
        }
        let reader = Imaging(previews: cache)
        let editedTile = try await reader.thumbnail(phone)
        let editedFit = try await reader.load(phone, edge: 2048)
        let editedCover = try reader.projectPicture([phone])
        try expect(editedTile.outdated && editedFit.outdated && editedCover != nil && editedCover?.key != wall.key,
                   "an offline edited iPhone RAW keeps its earlier picture in Grid, Loupe and Projects")

        let disconnected = Imaging(previews: cache)
        let grid = try await disconnected.thumbnail(added)
        let saved = try await disconnected.load(added, edge: 2048)
        try expect(try saved.source == .offline && matches(grid.image, saved.image) &&
                   disconnected.cachedPreview(added, edge: 2048) == nil,
                   "Add keeps its thumbnail available offline without caching it as a finished edit")
        try bytes.write(to: source)
        try await engine.saveLoupe(added)
        var turned = added
        turned.edits.turns = 1
        try await engine.saveLoupe(turned)
        try manager.removeItem(at: source)
        await disconnected.prepareLoupe(added, native: false)
        await disconnected.prepareLoupe(turned, native: false)
        var newer = turned
        newer.edits.exposure = 1
        await disconnected.prepareLoupe(newer, native: false)
        try expect(disconnected.loupePreview(added, native: false)?.image.width == 900 &&
                   disconnected.loupePreview(turned, native: false)?.image.width == 600 &&
                   disconnected.loupePreview(newer, native: false) == nil,
                   "Add saves a larger offline picture and isolates a rotated edit from a later exposure")
        // With both large pictures gone a virtual copy must still have its own
        // orientation. A newer edit cannot borrow either thumbnail.
        let tiny = Imaging(previews: cache)
        let names = try manager.contentsOfDirectory(atPath: cache.path)
        for name in names where !name.contains("grid") && !name.hasSuffix("embedded.jpg") {
            try manager.removeItem(at: cache.appending(path: name))
        }
        let originalTile = try await tiny.thumbnail(added)
        let turnedTile = try await tiny.thumbnail(turned)
        try expect(originalTile.image.width == 640 && turnedTile.image.height == 640 &&
                   turnedTile.image.width == originalTile.image.height && tiny.cachedPreview(newer, edge: 640) == nil,
                   "the grid keeps matching thumbnails for the original and rotated edit offline")
        try bytes.write(to: source)
        try manager.removeItem(at: cache.appending(path: previewFile(added, "embedded")))
        var photo = try await engine.ingest(source)
        await engine.prepareLoupe(photo, native: true)
        let tile = try await engine.preview(photo, edge: 640)
        try expect(engine.cachedPreview(photo, edge: 640) === tile &&
                   engine.cachedPreview(photo, edge: 2048) == nil, "warm filmstrip is immediately available at its real size")
        var edited = photo
        edited.edits.exposure = 1
        try expect(engine.cachedPreview(edited, edge: 640) == nil &&
                   engine.cachedPreview(edited, edge: 640, original: true) === tile,
                   "edited and Before requests cannot reuse the wrong pixels")
        try expect(engine.loupePreview(photo, native: true)?.image.width == photo.width &&
                   engine.loupePreview(edited, native: true) == nil,
                   "a focus check uses the full JPEG and never covers an edit with the camera picture")
        let full = try await engine.preview(edited, edge: 2048)
        guard let original = CIImage(contentsOf: source) else { throw Failure("Missing JPEG fixture") }
        let export = try await engine.develop(original, edits: edited.edits, edge: 0, nativeEdge: 0)
        try expect(try matches(full, export), "a JPEG that fits without resizing keeps its export pixels in Develop")
        let repeated = try await engine.preview(edited, edge: 2048)
        try expect(full === repeated && engine.loupePreview(edited, native: false)?.image === full &&
                   engine.cachedPreview(photo, edge: 2048) == nil,
                   "Develop and detail share a completed render only for matching edits")
        _ = try await engine.preview(edited, edge: 512, geometryOnly: true)
        try expect(engine.cachedPreview(edited, edge: 512) == nil, "metering cannot replace Navigator pixels")
        let cancelled = Task { [edited] in
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await engine.preview(edited, edge: 2048)
        }
        do {
            try await cancelled.value
            throw Failure("Cancelled preview returned a frame.")
        } catch is CancellationError { print("PASS cancellation wins over a display cache hit") }

        // A different card reuses the filename and EXIF. Changing lens mode needs a fresh decode.
        try fixture(at: source, stripes: false)
        let replacement = try await engine.ingest(source)
        try expect(replacement.id == photo.id && replacement.digest != photo.digest &&
                   engine.loupePreview(replacement, native: true) == nil &&
                   engine.cachedPreview(replacement, edge: 640) == nil,
                   "a reused card path cannot show the previous photograph")
        let fresh = Imaging(previews: cache)
        await fresh.prepareLoupe(photo, native: true)
        try expect(fresh.loupePreview(photo, native: true) == nil,
                   "a focus check rejects a replacement with matching dimensions and EXIF")
        photo.edits.lens = false
        try await expectError("preview cache miss rejects a replacement with matching EXIF") {
            _ = try await engine.preview(photo, edge: 300)
        }
        try manager.removeItem(at: source)
        try await expectError("replacement did not populate the original's preview cache") {
            _ = try await engine.preview(photo, edge: 300)
        }
        let cached = try await engine.preview(photo, edge: 300, original: true)
        try expect(cached.width == 300, "previously cached lens mode stays available offline")

        let jpeg = try cameraRecord(photo, camera: "LEICA Q3", url: photo.url)
        let legacy = Imaging(previews: cache)
        let existing = try await legacy.preview(jpeg, edge: 640)
        try expect(legacy.cachedPreview(jpeg, edge: 640) === existing && !jpeg.retryPreviewOnReconnect(edge: 640),
                   "Q3 JPEG keeps its ordinary preview")
        try bytes.write(to: source)
        let regenerated = try await engine.preview(photo, edge: 300)
        try expect(regenerated.width == 300, "matching original can regenerate a missing preview")

        try manager.removeItem(at: cache.appending(path: previewFile(photo, "0")))
        var cropped = photo
        guard let framing = CropFraming(rect: [0.25, 0.25, 0.75, 0.75], angle: 0) else {
            throw Failure("Invalid preview crop fixture.")
        }
        cropped.edits.framing = framing
        let first = try await engine.preview(cropped, edge: 640)
        try manager.removeItem(at: source)
        let offline = Imaging(previews: cache)
        let reopened = try await offline.preview(cropped, edge: 640)
        try expect(first.width == 450 && first.height == 300, "framed filmstrip keeps the available crop resolution")
        let sameCrop = try matches(first, reopened)
        try expect(sameCrop, "regenerated lens-off filmstrip crop matches the saved proxy offline")
        var square = photo
        square.edits.crop = .square
        let tileCrop = try await offline.preview(square, edge: 640)
        try expect(tileCrop.width == 600 && tileCrop.height == 600, "offline grid crops to the aspect ratio before resizing")
        try bytes.write(to: source)

        let large = folder.appending(path: "large.jpg")
        try fixture(at: large, stripes: true, width: 3072)
        let wide = try await engine.ingest(large)
        guard let input = CIImage(contentsOf: large) else { throw Failure("Missing large JPEG fixture") }
        let sized = try await engine.develop(input, edits: Edits(), edge: 2048, nativeEdge: 0)
        let fit = try await engine.preview(wide, edge: 2048)
        try expect(try matches(fit, sized), "Fit reduces bright and dark JPEG stripes in the same light as export")

        // Equal-sized bands can reuse the same upload in a three-channel
        // 16-bit TIFF. A vertical ramp makes a repeated band visible.
        let tiff = folder.appending(path: "ramp.tif")
        let w = 2197, h = 1297
        var ramp = [UInt16]()
        ramp.reserveCapacity(w * h * 3)
        for y in 0..<h { ramp.append(contentsOf: repeatElement(UInt16(y * 65535 / (h - 1)), count: w * 3)) }
        guard let provider = CGDataProvider(data: ramp.withUnsafeBytes { Data($0) } as CFData),
              let chart = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: w * 6,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: .byteOrder16Little, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(tiff as CFURL, UTType.tiff.identifier as CFString, 1, nil)
        else { throw Failure("Cannot create the TIFF ramp.") }
        CGImageDestinationAddImage(destination, chart, nil)
        guard CGImageDestinationFinalize(destination), let gradient = CIImage(contentsOf: tiff) else { throw Failure("Missing TIFF ramp.") }
        let record = try await engine.ingest(tiff)
        let reduced = try await engine.preview(record, edge: 2048)
        let reference = try engine.develop(gradient, edits: Edits(), edge: 2048, nativeEdge: 0)
        try expect(try matches(reduced, reference), "Fit keeps each row of a 16-bit RGB TIFF in order")
    }

    static func previewFile(_ photo: Photo, _ picture: String) -> String {
        Imaging.key(photo, picture).file!
    }

    private static func cameraRecord(_ photo: Photo, camera: String, url: URL, correctable: Bool? = nil) throws -> Photo {
        guard var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] else {
            throw Failure("Expected a photo record.")
        }
        if let correctable { record["correctable"] = correctable }
        record["camera"] = camera
        record["url"] = url.absoluteString
        var migrated = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
        migrated.edits.lens = true
        return migrated
    }

    private static func pixels(_ image: CGImage) throws -> Data {
        guard let data = image.dataProvider?.data else { throw Failure("Missing preview pixels.") }
        return data as Data
    }

    private static func matches(_ actual: CGImage, _ expected: CGImage) throws -> Bool {
        guard actual.width == expected.width, actual.height == expected.height,
              actual.bitsPerPixel == 32, expected.bitsPerPixel == 32 else { return false }
        let a = try pixels(actual), b = try pixels(expected)
        var maximum = 0, sum = 0
        for y in 0..<actual.height {
            for x in 0..<(actual.width * 4) {
                let delta = abs(Int(a[y * actual.bytesPerRow + x]) - Int(b[y * expected.bytesPerRow + x]))
                maximum = max(maximum, delta)
                sum += delta
            }
        }
        // The cached half-float intermediate adds a rounding step before
        // conversion to display RGB. No channel may move by more than one code.
        return maximum <= 1 && Double(sum) <= 0.1 * Double(actual.width * actual.height * 3)
    }
}
