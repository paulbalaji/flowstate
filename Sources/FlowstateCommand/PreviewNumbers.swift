import CoreGraphics
import Foundation
import Grain
import GrainZig

struct PreviewRegion {
    let x, y, width, height: Int

    init(_ text: String) throws {
        let values = text.split(separator: ",", omittingEmptySubsequences: false)
        guard values.count == 4, let x = Int(values[0]), let y = Int(values[1]),
              let width = Int(values[2]), let height = Int(values[3]), x >= 0, y >= 0, width > 0, height > 0 else {
            throw CommandError(.usage, "Region must be x,y,width,height in preview pixels.")
        }
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }

    func cropped(_ image: CGImage) -> CGImage? {
        guard width <= image.width, height <= image.height,
              x <= image.width - width, y <= image.height - height else { return nil }
        return image.cropping(to: CGRect(x: x, y: y, width: width, height: height))
    }

    func crop(_ image: CGImage, source: URL) throws -> CGImage {
        guard let cropped = cropped(image) else {
            throw CommandError(.input, file: source, reason: "The region is outside the \(image.width) × \(image.height) preview.",
                               next: "Choose x,y,width,height within those dimensions or set a larger --edge.")
        }
        return cropped
    }
}

struct PreviewNumbers: Encodable {
    struct RGB<Value: Encodable>: Encodable {
        let red, green, blue: Value

        init(_ values: [Value]) { (red, green, blue) = (values[0], values[1], values[2]) }
    }

    struct Clipping: Encodable {
        let black, white: Double
    }

    struct Balance: Encodable {
        var temp, temperature: Double?
        let tint: Double
    }

    let histogram: RGB<[UInt32]>
    let clippedShare: RGB<Clipping>
    let medianColour: RGB<Int>
    let sharpness: Double
    let whiteBalance: Balance

    init(_ image: CGImage, white: WhiteBalance?, edits: Edits) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: image.width, height: image.height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = canvas.data else { throw Failure("Cannot read the preview pixels.") }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var bins = [UInt32](repeating: 0, count: 3 * 256)
        sharpness = sg_preview_numbers(data.assumingMemoryBound(to: UInt8.self), image.width, image.height, canvas.bytesPerRow, &bins)
        let channels = (0..<3).map { Array(bins[$0 * 256 ..< ($0 + 1) * 256]) }
        let pixels = image.width * image.height
        histogram = RGB(channels)
        clippedShare = RGB(channels.map {
            Clipping(black: Double($0[0]) / Double(pixels), white: Double($0[255]) / Double(pixels))
        })
        medianColour = RGB(channels.map { channel in
            var count = 0
            for (code, bin) in channel.enumerated() {
                count += Int(bin)
                if count > (pixels - 1) / 2 { return code }
            }
            return 0
        })
        if let white { whiteBalance = Balance(temp: white.temperature, tint: white.tint) }
        else { whiteBalance = Balance(temperature: EditControl.temperature.displayed(edits.warmth), tint: edits.tint ?? 0) }
    }
}
