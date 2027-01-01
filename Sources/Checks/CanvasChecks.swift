import CoreGraphics
import Foundation
@testable import Grain
import ImageIO
import Metal
import os
import UniformTypeIdentifiers

extension Checks {
    static func canvasChecks(_ root: URL) async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { print("SKIP no Metal device"); return }
        let file = root.appending(path: "canvas.png")
        defer { try? FileManager.default.removeItem(at: file) }
        let colour = CGColorSpace(name: CGColorSpace.sRGB)!
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let source = CGContext(data: nil, width: 93, height: 65, bitsPerComponent: 8, bytesPerRow: 0,
                               space: colour, bitmapInfo: layout)!
        for (i, rgb) in [(0.0, 0.0, 0.0), (1, 1, 0.5), (0.2, 0.3, 0.6), (0.8, 0.2, 0.1)].enumerated() {
            source.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
            source.fill(CGRect(x: i % 2 * 47, y: i / 2 * 33, width: 47, height: 33))
        }
        let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, source.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure("Cannot create the canvas chart.") }

        let viewer = Imaging(previews: root)
        var photo = try await viewer.ingest(file)
        var frames = [(CanvasFrame, CGImage)]()
        for turn in 0...2 {
            photo.edits.turns = turn
            photo.edits.exposure = -Double(turn) / 3
            photo.edits.contrast = 1 + Double(turn) / 10
            if turn == 1 {
                photo.edits.warmth = 1000
                photo.edits.tint = 18
                photo.edits.profile = .mono
            }
            if turn == 2 {
                photo.edits.crop = .square
                photo.edits.profile = .colour
                photo.edits.basic?.highlights = -20
            }
            let frame = try await viewer.canvas(photo, revision: 0)
            let reference = try await viewer.preview(photo, edge: 2048)
            frames.append((frame, reference))
            // The section crosses both colour boundaries. Give the sampler a
            // different base frame so a dropped section cannot pass as Fit.
            if turn == 2 {
                let rect = CGRect(x: 16, y: 17, width: 34, height: 35)
                guard let tile = try await viewer.detail(photo, rect: rect),
                      let expected = reference.cropping(to: rect) else { throw Failure("Missing native section") }
                try await compareCanvas([(tile, expected)], clipping: false)
                try await checkViewport(frames[0].0, tile, rect)
            }
        }
        photo.edits = Edits()
        photo.edits.framing = CropFraming(rect: [0.25, 0.25, 0.5, 0.5], angle: 0)
        photo.edits.finishing = FinishingEdits()
        photo.edits.finishing?.grain = 45
        let tight = try await viewer.canvas(photo, revision: 0)
        let cropped = try await viewer.preview(photo, edge: 2048)
        try await compareCanvas([(tight, cropped)], clipping: false)
        // The full photo needs reduction. The crop still has its own native
        // pixels, including the single-pixel stripes lost in the first frame.
        let stripes = CGContext(data: nil, width: 4096, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                                space: colour, bitmapInfo: layout)!
        stripes.setFillColor(gray: 1, alpha: 1)
        stripes.fill(CGRect(x: 0, y: 0, width: 4096, height: 512))
        stripes.setFillColor(gray: 0, alpha: 1)
        for x in stride(from: 0, to: 4096, by: 2) {
            stripes.fill(CGRect(x: x, y: 0, width: 1, height: 512))
        }
        let chart = stripes.makeImage()!
        let url = root.appending(path: "stripes.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, chart, nil)
        guard CGImageDestinationFinalize(output) else { throw Failure("Cannot create the stripe chart.") }
        var striped = try await viewer.ingest(url)
        var sharp = striped
        var finishing = FinishingEdits()
        finishing.sharpen = 50
        sharp.edits.finishing = finishing
        let quick = try await viewer.canvas(sharp, revision: 0)
        guard viewer.needsFit(sharp, canvas: true), !viewer.needsFit(sharp),
              let settled = try await viewer.settledCanvas(sharp, over: quick, main: true) else {
            throw Failure("Missing full-resolution sharpening at Fit on a finished picture")
        }
        let reduced = try await viewer.exportFrame(sharp, edge: 2048, format: .RGBA8)
        try await compareCanvas([(settled, reduced.image)], clipping: false)
        for fraction in [0.5, 0.125] {
            striped.edits.framing = CropFraming(rect: [0, 0, fraction, fraction], angle: 0)
            let first = try await viewer.canvas(striped, revision: 0)
            let area = CGRect(x: 0, y: 0, width: 4096 * fraction, height: 512 * fraction)
            guard viewer.needsFit(striped), let fit = try await viewer.settledCanvas(striped, over: first, main: true),
                  fit.nativeSize == first.nativeSize, let expected = chart.cropping(to: area) else {
                throw Failure("Missing crop detail at Fit")
            }
            try await compareCanvas([(fit, expected)], clipping: false)
            var masked = striped
            let subject = try [Float](repeating: 1, count: 6).withUnsafeBufferPointer {
                try MaskSet.subject(nil, mask: nil, combine: .add, width: 3, height: 2, pixels: $0, stride: 3).record
            }
            let exposure = MaskSlider.all.first { $0.name == "Exposure" }!.id
            masked.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure, -1), to: subject).record
            let soft = try await viewer.canvas(masked, revision: 0)
            guard viewer.needsFit(masked), let settled = try await viewer.settledCanvas(masked, over: soft, main: true) else {
                throw Failure("Missing crop detail at Fit with a Subject mask")
            }
            try await compareCanvas([(settled, try await viewer.preview(masked, edge: 2048))], clipping: false)
            try await viewer.keepPreview(striped)
            let reopened = Imaging(previews: root)
            guard let saved = try await reopened.openingPreview(striped), saved.size == area.size,
                  saved.image.width == expected.width, saved.image.height == expected.height else {
                throw Failure("The saved crop was resized or cropped twice")
            }
            try expect(try difference(saved.image, expected).size < 1,
                       "opening a saved crop keeps the original stripes")
        }
        // Read the first frame last to catch reuse of a published destination.
        try await compareCanvas(frames.reversed(), clipping: true)
        print("PASS Metal canvas colour, orientation, crop, clipping, histogram and retained frames")
    }

    /// Develop and its histogram ask for a photo at the same time.
    static func sharedPictureChecks(_ root: URL) async throws {
        let file = root.appending(path: "together.jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        try fixture(at: file, stripes: true, width: 3000, height: 2000)
        let photo = try await Imaging(previews: root).ingest(file)
        for _ in 0..<4 {
            let viewer = Imaging(previews: root)
            async let canvas = viewer.picturePreview(photo)
            async let histogram = viewer.picturePreview(photo)
            let (a, b) = try await (canvas, histogram)
            guard let a, a === b else { throw Failure("Two views decoded the same picture") }
            await viewer.releaseNativeSamples()
            async let drag = viewer.picturePreview(photo, retainingOriginal: true)
            async let nextHistogram = viewer.picturePreview(photo)
            let (restored, shared) = try await (drag, nextHistogram)
            guard restored === a, shared === a, await viewer.activeOriginal(photo) != nil else {
                throw Failure("Restoring the full JPEG replaced its reduced picture")
            }
        }
        print("PASS views that open a picture together share one decode and keep its reduction after export")
        try await cancelledPictureCheck(root, photo: photo)
    }

    private struct PictureCheckPause {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        func wait() async throws {
            entered.continuation.yield(())
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }

        func didEnter() async -> Bool {
            var iterator = entered.stream.makeAsyncIterator()
            return await iterator.next() != nil
        }
    }

    private static func cancelledPictureCheck(_ root: URL, photo: Photo) async throws {
        let folder = root.appending(path: "Waiting JPEG")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let viewer = Imaging(previews: folder)
        var unoriented = photo
        unoriented.exifOrientation = nil
        let source = unoriented
        let seen = OSAllocatedUnfairLock(initialState: [Int]())
        let observer = NotificationCenter.default.addObserver(forName: OriginalAudit.Orientation.verified, object: nil, queue: nil) { note in
            if let orientation = note.object as? OriginalAudit.Orientation, orientation.url == source.url {
                seen.withLock { $0.append(orientation.value) }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let first = PictureCheckPause()
        let second = PictureCheckPause()
        let opening = Task {
            defer { first.entered.continuation.finish() }
            return try await viewer.picturePreview(source, recheck: { stamp, photo in
                try await first.wait()
                return try await stamp.recheckOriginal(photo.url, digest: photo.digest)
            })
        }
        defer { opening.cancel(); first.release.continuation.finish() }
        guard await first.didEnter() else { throw Failure("First view did not start checking the decoded JPEG") }
        let waiting = Task {
            defer { second.entered.continuation.finish() }
            return try await viewer.picturePreview(source, recheck: { stamp, photo in
                try await second.wait()
                return try await stamp.recheckOriginal(photo.url, digest: photo.digest)
            })
        }
        defer { waiting.cancel(); second.release.continuation.finish() }
        guard await second.didEnter() else { throw Failure("Second view did not wait for the decoded JPEG") }

        opening.cancel()
        first.release.continuation.finish()
        do {
            _ = try await opening.value
            throw Failure("The cancelled view returned a frame")
        } catch is CancellationError {}
        second.release.continuation.finish()
        guard let picture = try await waiting.value,
              try await viewer.picturePreview(source) === picture,
              let saved = viewer.file(viewer.neutralKey(source, lens: true)),
              FileManager.default.fileExists(atPath: saved.path),
              seen.withLock({ $0 }) == [1] else {
            throw Failure("The waiting view did not save the shared JPEG and publish its orientation")
        }
        print("PASS a waiting JPEG view saves the shared preview and orientation after the first view cancels")
    }

    private static func checkViewport(_ base: CanvasFrame, _ tile: CanvasFrame, _ rect: CGRect) async throws {
        // Pan past all four edges. Outside the section the scaled preview
        // must stay in the same place as it was before the detail arrived.
        let view = rect.insetBy(dx: -4, dy: -6)
        func pixels(_ frame: CanvasFrame, scale: Int, detail: CanvasFrame? = nil) async throws -> [UInt8] {
            let w = scale == 0 ? tile.width : Int(view.width) * scale
            let h = scale == 0 ? tile.height : Int(view.height) * scale
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            guard let target = frame.texture.device.makeTexture(descriptor: descriptor) else { throw Failure("No viewport target") }
            let draw = scale == 0 ? frame.draw(to: target, clipping: false) :
                frame.draw(to: target, clipping: false, viewport: view, canvas: CGSize(width: 65, height: 65), detail: detail, region: detail == nil ? .zero : rect)
            guard let draw else { throw Failure("No viewport command") }
            draw.commit()
            await draw.completed()
            guard draw.status == .completed else { throw Failure("Viewport draw failed") }
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            target.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return bytes
        }
        let original = try await pixels(tile, scale: 0)
        for scale in 1...2 {
            let preview = try await pixels(base, scale: scale)
            let shown = try await pixels(base, scale: scale, detail: tile)
            for i in 0..<(shown.count / 4) {
                let x = i % (Int(view.width) * scale) / scale - 4
                let y = i / (Int(view.width) * scale) / scale - 6
                let inside = (0..<tile.width).contains(x) && (0..<tile.height).contains(y)
                let from = inside ? (y * tile.width + x) * 4 : i * 4
                let expected = inside ? original : preview
                guard shown[i * 4 ..< i * 4 + 4].elementsEqual(expected[from ..< from + 4]) else {
                    throw Failure("Wrong photo pixel at \(x), \(y) at \(scale * 100)%")
                }
            }
        }
    }

    static func checkRawCanvas(_ original: Photo, viewer: Imaging) async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { print("SKIP no Metal device"); return }
        for profile in Profile.allCases {
            var photo = original
            photo.edits.profile = profile
            if profile.isMonochrome {
                photo.edits.turns = 1
                photo.edits.white = WhiteBalance(5200, 8)
            } else {
                photo.edits.exposure = 0.65
                photo.edits.contrast = 1.08
            }
            let frame = try await viewer.canvas(photo, revision: 0)
            let reference = try await viewer.preview(photo, edge: 2048)
            try await compareCanvas([(frame, reference)], clipping: false)
        }
        print("PASS RAW canvas against both profiles on \(original.camera)")
    }

    /// What the canvas shows, in rows of BGRA from the top.
    static func pixels(_ frame: CanvasFrame, clipping: Bool = false) async throws -> [UInt8] {
        let (w, h) = (frame.width, frame.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let target = frame.texture.device.makeTexture(descriptor: descriptor),
              let command = frame.draw(to: target, clipping: clipping) else { throw Failure("Canvas draw failed") }
        let status = await withCheckedContinuation { continuation in
            command.addCompletedHandler { continuation.resume(returning: $0.status) }
            command.commit()
        }
        guard status == .completed else { throw Failure("Canvas command failed") }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        target.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return bytes
    }

    static func compareCanvas(_ frames: [(CanvasFrame, CGImage)], clipping: Bool) async throws {
        let colour = CGColorSpace(name: CGColorSpace.sRGB)!
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        for (frame, reference) in frames {
            let w = reference.width, h = reference.height
            guard frame.width == w, frame.height == h else { throw Failure("Canvas crop size") }
            var expected = [UInt8](repeating: 0, count: w * h * 4)
            expected.withUnsafeMutableBytes { bytes in
                let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                        bytesPerRow: w * 4, space: colour, bitmapInfo: layout)!
                context.draw(reference, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            for clipping in clipping ? [false, true] : [false] {
                let bytes = try await pixels(frame, clipping: clipping)
                if !clipping {
                    var bins = [UInt32](repeating: 0, count: 768)
                    for i in stride(from: 0, to: bytes.count, by: 4) {
                        for c in 0..<3 { bins[c * 256 + Int(bytes[i + 2 - c])] += 1 }
                    }
                    guard try frame.histogram() == bins else { throw Failure("Canvas and histogram differ") }
                }
                for i in stride(from: 0, to: bytes.count, by: 4) {
                    var pixel = Array(expected[i..<(i + 4)])
                    if clipping {
                        if pixel.prefix(3).allSatisfy({ $0 == 0 }) { pixel = [255, 0, 0, 255] }
                        else if pixel.prefix(3).contains(255) { pixel = [0, 0, 255, 255] }
                    }
                    for j in 0..<4 where abs(Int(bytes[i + j]) - Int(pixel[j])) > 1 {
                        throw Failure("Canvas at \(i / 4) expected \(pixel), got \(bytes[i..<(i + 4)])")
                    }
                }
            }
        }
    }
}
