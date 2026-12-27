import CoreGraphics
import CryptoKit
import Foundation
import GrainZig

extension Imaging {
    static let originalLimit = 256 << 20

    static func verifiedOriginal(_ photo: Photo, for purpose: String = "Export") throws -> Data {
        let raw = try readCameraFile(photo.url, limit: originalLimit)
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        guard digest == photo.digest else { throw Failure("Original changed since import. \(purpose) skipped.") }
        let damaged = raw.withUnsafeBytes { sg_raw_damaged($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        guard !damaged else { throw Failure("This RAW file is damaged or incomplete.") }
        try Task.checkCancellation()
        return raw
    }

    package static func readCameraFile(_ url: URL, limit: Int) throws -> Data {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure("Expected a regular file.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw Failure("Empty or oversized input.")
        }
        return data
    }

    // The standard ROMM colour space has a linear toe. The measured
    // reference uses a single gamma of 461/256 over the full interval.
    static func proPhotoSpace() -> CGColorSpace? {
        CGColorSpace(calibratedRGBWhitePoint: [0.9642, 1, 0.8249], blackPoint: nil,
                     gamma: Array(repeating: 461.0 / 256, count: 3),
                     matrix: [0.797666111, 0.288037048, 0,
                              0.135192313, 0.711877319, 0,
                              0.031341576, 0.000085633, 0.8249])
    }

    package static func wrapCameraRGB16(_ pixels: Data, width: Int, height: Int, proPhoto: Bool,
                                         alpha: Bool = false) throws -> CGImage {
        // The buffer is already encoded. A second Core Image render
        // would introduce another colour transform and lose 16-bit precision.
        let layout = CGBitmapInfo.byteOrder16Little.rawValue |
            (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        guard let provider = CGDataProvider(data: pixels as CFData),
              let space = proPhoto ? proPhotoSpace() : CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                                  bytesPerRow: width * 8, space: space, bitmapInfo: CGBitmapInfo(rawValue: layout),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw Failure("Could not create the image.") }
        return image
    }
}
