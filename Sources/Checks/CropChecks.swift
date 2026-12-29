import CoreImage
import Foundation
@testable import Grain
import ImageIO
import UniformTypeIdentifiers

/// Red and green say where on the photo a pixel came from, so a crop that is
/// off, mirrored or turned the wrong way shows up as wrong numbers.
enum CropChecks {
    private static let photo = CGSize(width: 900, height: 600)

    private static func map() -> CGImage {
        let w = Int(photo.width), h = Int(photo.height)
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            bytes[4 * (y * w + x)] = UInt8(((Double(x) + 0.5) / 900 * 255).rounded())
            bytes[4 * (y * w + x) + 1] = UInt8(((Double(y) + 0.5) / 600 * 255).rounded())
            bytes[4 * (y * w + x) + 2] = 128
        } }
        return bytes.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        }
    }

    private static func bytes(_ image: CGImage) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
        out.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return out
    }

    /// The largest distance, in photo pixels, between where the frame says a
    /// point lies and where the picture took it from. `turns` are clockwise.
    /// One 8-bit step is 3.5 pixels, so files that were rounded twice get two.
    private static func miss(_ image: CGImage, _ frame: CropFrame, turns: Int) -> Double {
        let data = bytes(image), a = frame.degrees * .pi / 180
        var worst = 0.0
        for i in [0.05, 0.5, 0.95] { for j in [0.05, 0.5, 0.95] {
            // Measure the centre of the sampled patch, including the half pixel.
            let row = Int(j * Double(image.height)), column = Int(i * Double(image.width))
            let u = ((Double(column) + 0.5) / Double(image.width) - 0.5) * frame.size.width
            let v = ((Double(row) + 0.5) / Double(image.height) - 0.5) * frame.size.height
            var x = frame.centre.x + cos(a) * u - sin(a) * v, y = frame.centre.y + sin(a) * u + cos(a) * v
            var size = frame.photo
            // Back to the photo before its quarter turns.
            for _ in 0..<turns { (x, y) = (y, size.width - x); size = CGSize(width: size.height, height: size.width) }
            // Average a small patch, since JPEG and 8 bits blur single pixels.
            var (red, green) = (0.0, 0.0)
            for r in row - 4...row + 4 { for c in column - 4...column + 4 {
                red += Double(data[4 * (r * image.width + c)]) / 81
                green += Double(data[4 * (r * image.width + c) + 1]) / 81
            } }
            worst = max(worst, abs(red / 255 * 900 - x), abs(green / 255 * 600 - y))
        } }
        return worst
    }

    static func run(_ root: URL, engine: Imaging) async throws {
        let source = map(), input = CIImage(cgImage: source)
        func shown(_ turns: Int) -> CGSize { turns % 2 == 0 ? photo : CGSize(width: photo.height, height: photo.width) }

        var worst = 0.0
        for turns in 0..<4 { for angle in [-31.0, -4, 0, 7, 45] {
            var edits = Edits()
            edits.turns = turns
            let frame = CropFrame(photo: shown(turns)).turned(to: angle).resized([.right, .bottom], by: CGSize(width: -90, height: -130), locked: false, minimum: 20)
                .panned(by: CGSize(width: 25, height: -15))
            edits.setCrop(frame)
            let image = try engine.develop(input, edits: edits, edge: 0, nativeEdge: 900)
            try Checks.expect(abs(Double(image.width) - frame.size.width) <= 1 && abs(Double(image.height) - frame.size.height) <= 1, "crop size at \(angle)° after \(turns) turns")
            worst = max(worst, miss(image, frame, turns: turns))
        } }
        try Checks.expect(worst < 4, "the frame on screen is the picture that is rendered, at any angle and turn (off by \(worst) of 900 pixels)")

        // Fixed shapes from before free crops move over when they are next changed.
        var same = true, transform = FinishingEdits()
        (transform.vertical, transform.rotation, transform.offsetX) = (30, 3, 8)
        for finishing in [nil, transform] { for shape in Crop.allCases where shape != .original { for turns in 0..<4 { for centre in [0.0, 0.37, 1] {
            var old = Edits()
            (old.crop, old.turns, old.centerX, old.centerY, old.finishing) = (shape, turns, centre, 1 - centre, finishing)
            var new = old
            new.setCrop(old.cropFrame(photo: shown(turns)))
            let before = try engine.develop(input, edits: old, edge: 0, nativeEdge: 900), after = try engine.develop(input, edits: new, edge: 0, nativeEdge: 900)
            same = same && new.crop == .original && before.width == after.width && bytes(before) == bytes(after)
        } } } }
        try Checks.expect(same, "older fixed shapes keep every pixel as free crops, with and without Transform")

        // The tool draws the frame on the photo after Transform. The result has to match it.
        for turns in 0..<4 {
            var whole = Edits(), finishing = FinishingEdits()
            (finishing.vertical, finishing.horizontal, finishing.rotation, finishing.scale, finishing.offsetX, finishing.offsetY) = (30, -20, 3, 110, 8, -6)
            (whole.turns, whole.finishing) = (turns, finishing)
            var cropped = whole
            let size = shown(turns), box = CGRect(x: size.width * 0.2, y: size.height * 0.15, width: size.width * 0.5, height: size.height * 0.6)
            var frame = CropFrame(photo: size).resized([.left, .top], by: CGSize(width: box.minX, height: box.minY), locked: false, minimum: 20)
            frame = frame.resized([.right, .bottom], by: CGSize(width: box.maxX - size.width, height: box.maxY - size.height), locked: false, minimum: 20)
            cropped.setCrop(frame)
            guard let expected = try engine.develop(input, edits: whole, edge: 0, nativeEdge: 900).cropping(to: box) else { throw Failure("No crop with Transform.") }
            let image = try engine.develop(input, edits: cropped, edge: 0, nativeEdge: 900)
            let apart = image.width == expected.width && image.height == expected.height
                ? zip(bytes(image), bytes(expected)).map { abs(Int($0) - Int($1)) }.max()! : 255
            try Checks.expect(apart <= 1, "Transform moves the photo, never the crop, after \(turns) turns (\(apart) levels apart)")
        }

        let folder = root.appending(path: "Crops"), out = root.appending(path: "Cropped")
        for url in [folder, out] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        var landscape: Photo?
        for tag in 1...8 {
            // Stored as the sensor lay, upright after the tag is applied.
            let back = CGImagePropertyOrientation(rawValue: [6: 8, 8: 6][tag] ?? UInt32(tag))!
            guard let stored = CIContext().createCGImage(input.oriented(back), from: input.oriented(back).extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!),
                  let file = CGImageDestinationCreateWithURL(folder.appending(path: "tag-\(tag).jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure("No crop fixture.") }
            CGImageDestinationAddImage(file, stored, [kCGImagePropertyOrientation: tag, kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw Failure("No crop fixture.") }
            var item = try await engine.ingest(folder.appending(path: "tag-\(tag).jpg"))
            let balance = try await engine.meter(item)
            item.edits.turns = tag % 4
            let frame = CropFrame(photo: shown(tag % 4)).shaped(1).turned(to: -8).panned(by: CGSize(width: 40, height: 30))
            item.edits.setCrop(frame)
            var transformed = item
            transformed.edits.finishing = transform
            try Checks.expect(try await engine.meter(transformed) == balance,
                              "Auto white balance ignores crop, straighten, turns and Transform with EXIF orientation \(tag)")
            if tag == 1 {
                var whole = item
                whole.edits = Edits()
                let tone = try await engine.meter(whole, whiteBalance: false)
                try Checks.expect(try await engine.meter(item, whiteBalance: false) != tone, "Auto tone still measures the crop")
                // A small patch of warmer greys would change Auto if it saw only this crop.
                let patch = CropFrame(photo: photo).resized([.left, .top], by: CGSize(width: 480, height: 300), locked: false, minimum: 20)
                    .resized([.right, .bottom], by: CGSize(width: -360, height: -260), locked: false, minimum: 20)
                whole.edits.setCrop(patch)
                try Checks.expect(try await engine.meter(whole) == balance, "Auto white balance ignores a warm crop")
            }
            var options = ExportOptions()
            options.prefix = "tag-\(tag)"
            let preview = try await engine.preview(item, edge: 2048)
            let made = try await engine.deliver(options.plan([item])[0], folder: out, options: options)
            guard let url = made.written.first, let read = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let export = CGImageSourceCreateImageAtIndex(read, 0, nil) else { throw Failure("Missing cropped export.") }
            let off = max(miss(preview, frame, turns: tag % 4), miss(export, frame, turns: tag % 4))
            try Checks.expect(item.uprightSize == photo && preview.width == export.width && preview.height == export.height && off < 7,
                              "preview and export share the crop with EXIF orientation \(tag) (off by \(off) of 900 pixels)")
            if tag == 1 { landscape = item }
        }

        // Pasted onto an upright photo, a square stays square and a turned crop stays inside.
        guard var wide = landscape else { return }
        let tall = folder.appending(path: "tall.jpg")
        guard let file = CGImageDestinationCreateWithURL(tall as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure("No crop fixture.") }
        CGImageDestinationAddImage(file, source, [kCGImagePropertyOrientation: 6] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw Failure("No crop fixture.") }
        var target = try await engine.ingest(tall)
        wide.edits.turns = 0
        wide.edits.setCrop(CropFrame(photo: photo).shaped(1).turned(to: 9))
        target.edits = try wide.edits.applying(to: [target], fromRaw: wide.isRaw, groups: [.crop], previous: nil, cropOf: wide.cropSize).changes[0].edits
        let pasted = target.edits.cropFrame(photo: target.uprightSize)
        try Checks.expect(target.uprightSize == CGSize(width: 600, height: 900) && abs(pasted.ratio - 1) < 1e-6 && pasted.degrees == 9 &&
                          abs(pasted.panned(by: .zero).centre.x - pasted.centre.x) < 1e-6, "a crop pasted between level and upright photos keeps its shape")
    }
}
