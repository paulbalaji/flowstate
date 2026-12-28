import CoreGraphics
import GrainZig

/// A copy of a thumbnail just large enough to tell what is under a flag.
package struct PhotoTones: Sendable {
    /// Light or dark, whichever stands out more. Red for a rejected photo where it stands out enough.
    package enum Ink: UInt8, Sendable { case light = 1, dark, red }

    package struct Look: Equatable, Sendable {
        package let ink: Ink
        /// Part of the flag would be lost on this photo without a line around it.
        package let outlined: Bool
    }

    private static let edge = 128
    private let pixels: [UInt8], width: Int, height: Int, corner: Double

    init?(_ image: CGImage) {
        let scale = min(1, Double(Self.edge) / Double(max(image.width, image.height)))
        let (width, height) = (max(1, Int((Double(image.width) * scale).rounded())), max(1, Int((Double(image.height) * scale).rounded())))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: Imaging.rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        corner = sg_flag_corner(pixels, width, height)
        (self.pixels, self.width, self.height) = (pixels, width, height)
    }

    /// `flag` is in fractions of the photo. `surface` is the grey around it and behind a dimmed one. `other` is the opacity a rejected photo
    /// has when it is current, or when it isn’t.
    package static func look(on tones: PhotoTones?, flag: CGRect, whole: Bool, opacity: Double, other: Double, surface: Double, inks: sg_flag_inks, rejected: Bool, last: Look?) -> Look {
        func look(_ pixels: UnsafePointer<UInt8>?) -> sg_flag_look {
            sg_flag_look_on(pixels, tones?.width ?? 0, tones?.height ?? 0,
                            sg_flag_area(x: flag.minX, y: flag.minY, width: flag.width, height: flag.height, corner: whole ? tones?.corner ?? -1 : -1),
                            opacity, other, surface, inks, rejected,
                            sg_flag_look(ink: last?.ink.rawValue ?? 0, outlined: last?.outlined ?? false))
        }
        let found = tones.map { $0.pixels.withUnsafeBufferPointer { look($0.baseAddress) } } ?? look(nil)
        return Look(ink: Ink(rawValue: found.ink) ?? .light, outlined: found.outlined)
    }
}
