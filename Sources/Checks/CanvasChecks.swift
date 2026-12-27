import CoreGraphics
import Foundation
import Grain
import ImageIO
import Metal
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
        }
        // Read the first frame last to catch reuse of a published destination.
        try await compareCanvas(frames.reversed(), clipping: true)
        print("PASS Metal canvas colour, orientation, crop, clipping, histogram and retained frames")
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

    private static func compareCanvas(_ frames: [(CanvasFrame, CGImage)], clipping: Bool) async throws {
        let colour = CGColorSpace(name: CGColorSpace.sRGB)!
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        for (frame, reference) in frames {
            let w = reference.width, h = reference.height
            guard frame.width == w, frame.height == h else { throw Failure("Canvas crop size") }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            guard let target = frame.texture.device.makeTexture(descriptor: descriptor) else { throw Failure("Canvas target") }
            var expected = [UInt8](repeating: 0, count: w * h * 4)
            expected.withUnsafeMutableBytes { bytes in
                let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                        bytesPerRow: w * 4, space: colour, bitmapInfo: layout)!
                context.draw(reference, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            for clipping in clipping ? [false, true] : [false] {
                guard let command = frame.draw(to: target, clipping: clipping) else { throw Failure("Canvas draw failed") }
                let status = await withCheckedContinuation { continuation in
                    command.addCompletedHandler { continuation.resume(returning: $0.status) }
                    command.commit()
                }
                guard status == .completed else { throw Failure("Canvas command failed") }
                var bytes = [UInt8](repeating: 0, count: expected.count)
                target.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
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
