import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import GrainZig
import ImageIO

extension Imaging {
    // Linear DNG stores six bytes per pixel. Leave five times the input
    // for decoding, rendering and delivery. What opens can also be checked.
    static func dngLimit(_ memory: UInt64) -> Int { max(256 << 20, Int(PhotoBudget.limit(memory) / 6)) }

    static func originalLimit(_ url: URL) -> Int {
        url.pathExtension.lowercased() == "dng" ? dngLimit(ProcessInfo.processInfo.physicalMemory) : 256 << 20
    }

    package static func dngDigest(_ url: URL, _ data: Data, checking photo: Photo? = nil) -> String? {
        guard url.pathExtension.lowercased() == "dng", data.count <= originalLimit(url) else { return nil }
        // ImageIO can turn a blank digit into zero at import. A date that
        // still reads exactly as it did then need not have been well formed.
        var checkClock = false
        if let photo, photo.hasRawClock {
            checkClock = Photo.rawCapture(data) != nil || details(url, bytes: data)?.capture != photo.capture
        }
        var result = [UInt8](repeating: 0, count: 32)
        guard data.withUnsafeBytes({ sg_dng_digest($0.baseAddress?.assumingMemoryBound(to: UInt8.self), data.count, checkClock, &result) })
        else { return nil }
        return result.map { String(format: "%02x", $0) }.joined()
    }

    static func verifiedOriginal(_ photo: Photo, limit: Int? = nil) async throws -> Data {
        let raw = try await originalBytes(photo, limit: limit ?? originalLimit(photo.url))
        try verifyOriginal(photo, raw)
        return raw
    }

    static func originalBytes(_ photo: Photo, limit: Int) async throws -> Data {
        try await PhotoBudget.reading(photo.url, .bytes(limit)) {
            // Linked JPEGs still refer to the original protected by Export.
            try readCameraFile(photo.isRaw ? photo.url : photo.url.resolvingSymlinksInPath(), limit: limit)
        }
    }

    static func verifyOriginal(_ photo: Photo, _ raw: Data) throws {
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        guard photo.matchesAcceptedBytes(raw, hash: digest) else { throw Failure.changedOriginal }
        try Task.checkCancellation()
        if photo.isRaw { recordBaseline(photo, raw) }
    }

    static func recordBaseline(_ photo: Photo, _ raw: Data) {
        if photo.exifOrientation == nil, let source = CGImageSourceCreateWithData(raw as CFData, nil) {
            photo.verifiedOrientation(Photo.orientation(source))?.publish()
        }
        if photo.dngDigest == nil, let baseline = dngDigest(photo.url, raw) {
            let update = OriginalAudit.Update(photo, photo.digest, baseline, nil)
            NotificationCenter.default.post(name: OriginalAudit.baseline, object: update)
        }
    }

    package static func readCameraFile(_ url: URL, limit: Int) throws -> Data {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure("Expected a regular file.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try readFile(file, limit: limit)
    }

    static func allocatePages(_ count: Int) throws -> UnsafeMutableRawPointer {
        guard let buffer = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              buffer != MAP_FAILED else { throw Failure("Not enough memory for the photo.") }
        return buffer
    }

    static func readFile(_ file: FileHandle, limit: Int) throws -> Data {
        let descriptor = file.fileDescriptor
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size > 0, info.st_size <= limit else {
            throw Failure("Empty or oversized input.")
        }
        // FileHandle's large allocations stay resident across many photos. Use
        // anonymous pages so the last reader returns them directly to macOS.
        // Never map the original itself. A card can be removed during a read.
        let count = Int(info.st_size)
        try PhotoBudget.readingFile(bytes: UInt64(count))
        let buffer = try allocatePages(count)
        do {
            var offset = 0
            while offset < count {
                try Task.checkCancellation()
                let n = Darwin.read(descriptor, buffer + offset, min(count - offset, 8 << 20))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure("Could not read the complete photo.") }
                try PhotoBudget.progress(n)
                offset += n
            }
            guard try file.read(upToCount: 1)?.isEmpty != false else { throw Failure.changedOriginal }
            return Data(bytesNoCopy: buffer, count: count, deallocator: .unmap)
        } catch {
            munmap(buffer, count)
            throw error
        }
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
