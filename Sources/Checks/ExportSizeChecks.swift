import CoreGraphics
import Foundation
import Grain
import ImageIO
import UniformTypeIdentifiers

extension Checks {
    /// The size Export shows before it starts, against the files it then writes.
    static func exportSizeChecks(engine: Imaging, root: URL) async throws {
        let files = FileManager.default, base = root.appending(path: "sizes"), out = base.appending(path: "Out", directoryHint: .isDirectory)
        try files.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        func picture(_ name: String, rough: Int, width w: Int = 2400) throws -> URL {
            let h = w * 2 / 3
            var seed: UInt32 = 7
            let bytes = Data((0..<w * h * 4).map { i in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return i % 4 == 3 ? 255 : UInt8(clamping: 90 + i / 4 % w / 24 + Int(seed >> 24) % (1 + rough))
            })
            guard let provider = CGDataProvider(data: bytes as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                      shouldInterpolate: false, intent: .defaultIntent) else { throw Failure("No fixture") }
            let url = base.appending(path: name)
            guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure("No fixture") }
            CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { throw Failure("No fixture") }
            return url
        }
        // Every preset and a Custom size, on a photo bigger than every preset.
        let largePhoto = try await engine.ingest(picture("large.jpg", rough: 30, width: 6120))
        let edges = [0, 1280, 2048, 3000, 4096, 6000, 1800]
        var samples = [(ExportOptions, ExportSample, ExportSize?)]()
        var mislabeled: ExportSample?
        for edge in edges {
            var options = ExportOptions()
            options.longEdge = edge
            let image = try await engine.exportPreview(largePhoto, options: options)
            guard let sample = try await engine.exportSample(image, of: largePhoto, edge: edge) else { throw Failure("No sample at \(edge)") }
            samples.append((options, sample, try await size([largePhoto], options, [sample])))
            if edge == 1280 { mislabeled = try await engine.exportSample(image, of: largePhoto, edge: 0) }
        }
        for (target, fresh, expected) in samples {
            let unsampled = try await size([largePhoto], target)
            try expect(expected != unsampled, "a fresh drawing contributes at \(target.longEdge)")
            for (previous, old, _) in samples where previous.longEdge != target.longEdge {
                try expect(try await size([largePhoto], target, [old]) == unsampled,
                           "the estimate falls back before \(target.longEdge) has drawn")
                try expect(try await size([largePhoto], target, [old, fresh]) == expected,
                           "switching from \(previous.longEdge) to \(target.longEdge) gives the fresh estimate")
            }
        }
        guard let mislabeled else { throw Failure("No sample at 1280") }
        try expect(try await size([largePhoto], ExportOptions(), [mislabeled]) == size([largePhoto], ExportOptions()),
                   "a mislabeled 1280 drawing cannot describe Full Size")
        func length(_ url: URL) throws -> Int64 { Int64(try files.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0) }
        func written(_ photos: [Photo], _ options: ExportOptions) async throws -> Int64 {
            var total: Int64 = 0
            for plan in try options.plan(photos) {
                for url in try await engine.deliver(plan, folder: out, options: options).written {
                    total += try length(url)
                    try files.removeItem(at: url)
                }
            }
            return total
        }
        func size(_ photos: [Photo], _ options: ExportOptions, _ drawn: [ExportSample] = []) async throws -> ExportSize? {
            try await engine.exportSize(DeliveryBatch.preview(photos, options: options).files, options: options, drawn: drawn)
        }
        let busy = try await engine.ingest(picture("busy.jpg", rough: 60)), calm = try await engine.ingest(picture("calm.jpg", rough: 6))

        // A photo on screen in Export gives its own size at every quality.
        for edge in [0, 1800] {
            var options = ExportOptions()
            options.longEdge = edge
            guard let sample = try await engine.exportSample(engine.exportPreview(busy, options: options), of: busy, edge: edge) else { throw Failure("No sample") }
            for quality in [0.6, 0.8, 0.85, 1] {
                options.quality = quality
                let real = Double(try await written([busy], options)), guess = Double(try await size([busy], options, [sample])?.bytes ?? 0)
                try expect(abs(guess / real - 1) < 0.08, "a drawn photo’s size at \(Int(quality * 100))% and \(edge) px: \(Int(guess)) for \(Int(real))")
            }
            options.maxJPEGBytes = 300_000
            try expect(try await size([busy], options, [sample])?.bytes == 300_000, "an estimate stays below the size limit")
            // The sample belongs to these edits at this size.
            options.maxJPEGBytes = nil
            var edited = busy
            edited.edits.exposure = 1
            let other = try await size([edited], options, [sample])
            try expect(other?.margin ?? 0 > (other?.bytes ?? 0) / 5, "an edited photo no longer counts as drawn")
        }
        // Grid has no tile with a pasted edit until it shows the photo. The earlier one still tells them apart.
        for exposure in [0, 0.5] {
            var sizes = [Int64]()
            for var photo in [calm, busy] {
                photo.edits.exposure = exposure
                sizes.append(try await size([photo], ExportOptions())?.bytes ?? 0)
            }
            try expect(sizes[0] > 0 && sizes[1] > sizes[0] * 2, "a busy photo is larger without drawing it, Exposure \(exposure): \(sizes)")
        }

        // Add saves only a small picture, and Grid may never have shown the photo.
        let previews = base.appending(path: "Previews")
        try files.createDirectory(at: previews, withIntermediateDirectories: false)
        let fresh = Imaging(previews: previews), add = try await ImportBatch(engine: fresh, destination: nil, photographer: "", library: [])
        var added = [Int64]()
        for listed in try await add.list([calm.url, busy.url]) {
            let waiting = try await fresh.exportSize(DeliveryBatch.preview([listed], options: ExportOptions()).files, options: ExportOptions())
            try expect(waiting == nil, "a photo that Add still has to read has no size")
            let photo = try await fresh.reference(listed)
            added.append(try await fresh.exportSize(DeliveryBatch.preview([photo], options: ExportOptions()).files, options: ExportOptions())?.bytes ?? 0)
        }
        await fresh.finishAdding()
        try expect(added.count == 2 && added[0] > 0 && added[1] > added[0] * 2, "a busy photo is larger right after Add: \(added)")

        // Crop, grain and the long edge decide what a TIFF holds.
        var cropped = busy
        cropped.edits.framing = CropFraming(rect: [0.3, 0.3, 0.6, 0.7], angle: 0)
        cropped.edits.finishing = FinishingEdits()
        cropped.edits.finishing?.grain = 30
        for (photo, edge) in [(busy, 0), (busy, 1000), (cropped, 0), (cropped, 1200)] {
            var options = ExportOptions()
            (options.format, options.longEdge) = (.tiff, edge)
            let real = try await written([photo], options), guess = try await size([photo], options)
            try expect(abs((guess?.bytes ?? 0) - real) <= guess?.margin ?? 0, "a TIFF’s size: \(guess?.bytes ?? 0) for \(real)")
        }

        // Copies are exact. One whose original is away can't be written.
        var raws = [Photo]()
        for name in ["one.dng", "two.dng"] {
            let url = base.appending(path: name)
            try (acceptedDNG + Data(repeating: 1, count: 1000 * name.count)).write(to: url)
            var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(calm)) as? [String: Any] ?? [:]
            fields["url"] = url.absoluteString
            raws.append(try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields)))
        }
        var copies = ExportOptions()
        copies.format = .raw
        let both = try raws.reduce(0) { try $0 + length($1.url) }
        try expect(try await size(raws, copies) == ExportSize(bytes: both, margin: 0), "RAW copies add up to their originals")
        try files.removeItem(at: raws[1].url)
        try expect(try await size(raws, copies)?.bytes == length(raws[0].url), "a missing original takes no space")

        // Replace needs room for the whole new file while the old one is still there. A skipped one needs none.
        try Data(repeating: 0, count: 5_000_000).write(to: out.appending(path: "calm.jpg"))
        let alone = try await size([calm], ExportOptions())
        for (conflict, expected) in [(ExportConflict.skip, nil), (.number, alone), (.replace, alone)] {
            var options = ExportOptions()
            options.conflict = conflict
            let batch = try await engine.prepareExport([calm], project: [calm], folder: out, options: options)
            try expect(try await engine.exportSize(batch.preview.files, options: options) == expected, "the size when a name is taken: \(conflict.rawValue)")
        }

        // Made-up drives. Checks mount no disk images on a Mac that is in use.
        let guess = ExportSize(bytes: 243_100_000, margin: 48_000_000), large = ExportSize(bytes: 12_340_000_000, margin: 2_460_000_000)
        func drive(_ free: Int64) -> DriveRoom { DriveRoom(free: free, name: "Field") }
        for (label, expected) in [(guess.label(drive(1_234_000_000_000)), "About 250 MB, 1.2 TB free on Field"), (guess.label(nil), "About 250 MB"),
                                  (ExportSize(bytes: 31_400_000, margin: 0).label(drive(99_900_000_000)), "31.4 MB, 99 GB free on Field"),
                                  (large.label(drive(4_040_000_000)), "Needs about 12 GB. Only 4 GB free on Field."),
                                  (large.label(drive(13_000_000_000)), "About 12 GB might not fit. 13 GB free on Field.")] {
            try expect(label == expected, "“\(label)”")
        }
        try expect(!large.crowds(nil) && !large.crowds(drive(15_000_000_000)) && large.crowds(drive(13_000_000_000)) && large.crowds(drive(0)),
                   "only a drive that answered can be too small")
        let here = await DriveRoom.read(out), gone = await DriveRoom.read(base.appending(path: "Gone"))
        try expect(here?.free ?? 0 > 0 && here?.name.isEmpty == false && gone == nil, "a folder’s own drive, and none for a missing folder")
    }
}
