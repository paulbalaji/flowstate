import CoreGraphics
import Darwin
import Foundation
import GrainZig
import ImageIO

/// What an export will weigh, before a file is written.
package struct ExportSize: Equatable, Sendable {
    package let bytes, margin: Int64
    private var size: sg_export_bytes { .init(bytes: bytes, margin: margin) }

    package init(bytes: Int64, margin: Int64) { (self.bytes, self.margin) = (bytes, margin) }
    fileprivate init(_ size: sg_export_bytes) { self.init(bytes: size.bytes, margin: size.margin) }

    private static func text(_ bytes: Int64) -> String {
        let format = ByteCountFormatter()
        (format.countStyle, format.allowsNonnumericFormatting) = (.file, false)
        return format.string(fromByteCount: bytes)
    }

    /// True if the drive might be too small. A drive that hasn't answered never is.
    package func crowds(_ drive: DriveRoom?) -> Bool { drive.map { sg_export_fits(size, $0.free) != 0 } ?? false }

    package func label(_ drive: DriveRoom?) -> String {
        let need = (margin > 0 ? "about " : "") + Self.text(sg_export_rounded(size))
        func sentence(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
        guard let drive else { return sentence(need) }
        let free = Self.text(sg_export_free(drive.free)) + " free on " + drive.name
        switch sg_export_fits(size, drive.free) {
        case 0: return sentence(need) + ", " + free
        case 1: return sentence(need) + " might not fit. " + free + "."
        default: return "Needs " + need + ". Only " + free + "."
        }
    }
}

/// What a drive has left, including what macOS clears for something a person asked for.
package struct DriveRoom: Equatable, Sendable {
    package let free: Int64, name: String
    package init(free: Int64, name: String) { (self.free, self.name) = (free, name) }

    /// Nil for a missing drive, and for a network drive that doesn't say. A sleeping one answers once it's awake.
    @concurrent package static func read(_ folder: URL) async -> DriveRoom? {
        await read(folder) { folder in
            guard let free = CardImport.freeSpace(folder) else { return nil }
            let fresh = URL(fileURLWithPath: folder.path, isDirectory: true)
            let name = try? fresh.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName
            return DriveRoom(free: free, name: name ?? folder.lastPathComponent)
        }
    }

    @concurrent package static func read(_ folder: URL, using reader: @escaping @Sendable (URL) -> DriveRoom?) async -> DriveRoom? {
        await CapacityReads.shared.read(folder, using: reader)
    }
}

/// A capacity query can stall independently of all reads needed to export.
private actor CapacityReads {
    static let shared = CapacityReads()
    private var waiting = [String: [UUID: CheckedContinuation<DriveRoom?, Never>]]()

    func read(_ folder: URL, using reader: @escaping @Sendable (URL) -> DriveRoom?) async -> DriveRoom? {
        let drive = Self.mount(folder), id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                let start = waiting[drive] == nil
                waiting[drive, default: [:]][id] = continuation
                guard start else { return }
                DispatchQueue.global(qos: .utility).async {
                    let room = reader(folder)
                    Task { await self.finished(drive, room) }
                }
            }
        } onCancel: {
            Task { await self.cancel(drive, id) }
        }
    }

    private func cancel(_ drive: String, _ id: UUID) {
        // Keep the place until the underlying system call ends, even with no listeners.
        waiting[drive]?.removeValue(forKey: id)?.resume(returning: nil)
    }

    private func finished(_ drive: String, _ room: DriveRoom?) {
        guard let listeners = waiting.removeValue(forKey: drive) else { return }
        for listener in listeners.values { listener.resume(returning: room) }
    }

    /// Use the kernel's cached mount table. Looking up the folder itself could block.
    private static func mount(_ folder: URL) -> String {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return "/" }
        defer { Darwin.free(mounts) }
        let path = folder.standardizedFileURL.path
        var closest = "/"
        for index in 0..<Int(count) {
            var name = mounts[index].f_mntonname
            let mount = withUnsafeBytes(of: &name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if mount.count > closest.count, path == mount || path.hasPrefix(mount + "/") { closest = mount }
        }
        return closest
    }
}

/// How busy a photo is, taken from the picture Export has on screen anyway.
package struct ExportSample: Equatable, Sendable {
    fileprivate let digest: String, edits: Edits, edge: Int
    fileprivate let width, height: Int
    fileprivate let rates: [Double]

    fileprivate func matches(_ photo: Photo, edge: Int, size: CGSize) -> Bool {
        self.edge == edge && width == Int(size.width) && height == Int(size.height)
            && digest == photo.digest && edits == photo.edits
    }
}

extension Imaging {
    /// Encodes about a megapixel of it at every quality worth knowing.
    @concurrent package nonisolated func exportSample(_ image: CGImage, of photo: Photo, edge: Int) async throws -> ExportSample? {
        let side = 1024
        guard image.bitsPerPixel == 32, let pixels = image.dataProvider?.data, let source = CFDataGetBytePtr(pixels) else { return nil }
        var squares = Data(count: side * side * 4)
        let taken = withExtendedLifetime(pixels) {
            squares.withUnsafeMutableBytes { sg_export_sample(source, image.width, image.height, image.bytesPerRow, $0.bindMemory(to: UInt8.self).baseAddress, side) }
        }
        var part = image
        if taken {
            guard let space = image.colorSpace, let provider = CGDataProvider(data: squares as CFData),
                  let small = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                                      bitmapInfo: image.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { return nil }
            part = small
        }
        let rates = try (0..<SG_SIZE_QUALITIES).map { index in
            try Task.checkCancellation()
            var options = ExportOptions()
            options.quality = sg_export_quality(index)
            return try autoreleasepool { Double(try exportJPEG(part, options: options).count) } / Double(part.width * part.height)
        }
        return ExportSample(digest: photo.digest, edits: photo.edits, edge: edge, width: image.width, height: image.height, rates: rates)
    }

    /// What is saved of this photo, the closest to what it looks like now first. `full` is its size with these edits.
    private nonisolated func tile(_ photo: Photo, full: CGSize) throws -> (rate: Double, camera: Bool, edited: Bool)? {
        func rate(_ key: PreviewKey?, _ size: CGSize) -> Double? {
            guard let url = file(key), let bytes = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int else { return nil }
            let shrink = min(1, 640 / max(size.width, size.height))
            return Double(bytes) / (size.width * size.height * shrink * shrink)
        }
        if let own = try rate(gridKey(photo), full) { return (own, false, false) }
        let whole = photo.uprightSize
        if let earlier = rate(Self.key(photo, "grid"), whole) { return (earlier, false, true) }
        // The thumbnail inside a JPEG can be tiny. Only this one needs a look at its header.
        let camera = Self.key(photo, "embedded")
        guard let url = file(camera), let rate = rate(camera, whole), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let header = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = header[kCGImagePropertyPixelWidth] as? Double, let height = header[kCGImagePropertyPixelHeight] as? Double,
              max(width, height) >= min(600, max(whole.width, whole.height)) else { return nil }
        return (rate, true, photo.hasEdits)
    }

    /// Nothing is drawn for this. Nil while Add still has to read one of the photos.
    @concurrent package nonisolated func exportSize(_ files: [DeliveryBatch.Preview.File], options: ExportOptions, drawn: [ExportSample] = []) async throws -> ExportSize? {
        var items = [sg_export_file]()
        for file in files {
            try Task.checkCancellation()
            let photo = file.photo
            var item = sg_export_file()
            item.raw = photo.isRaw
            switch file.kind {
            case .original:
                // One that isn't there can't be copied either.
                guard let stamp = try? await FileStamp.read(photo.url) else { try Task.checkCancellation(); continue }
                (item.kind, item.bytes) = (Int32(SG_SIZE_COPY), stamp.size)
            case .tiff, .jpeg:
                guard !photo.needsDetails, let full = Self.outputSize(photo, native: photo.uprightSize),
                      let size = Self.outputSize(photo, native: photo.uprightSize, edge: options.longEdge) else { return nil }
                item.kind = Int32(file.kind == .tiff ? SG_SIZE_TIFF : SG_SIZE_JPEG)
                (item.pixels, item.long_edge) = (size.width * size.height, max(size.width, size.height))
                guard file.kind == .jpeg else { break }
                (item.iso, item.grain) = (photo.exif?.iso ?? 100, photo.edits.finishing?.grain ?? 0)
                if let tile = try tile(photo, full: full) { (item.tile, item.camera, item.edited) = tile }
                if let sample = drawn.last(where: { $0.matches(photo, edge: options.longEdge, size: size) }) {
                    withUnsafeMutableBytes(of: &item.drawn) { $0.copyBytes(from: sample.rates.withUnsafeBytes { Array($0) }) }
                }
            }
            items.append(item)
        }
        let size = ExportSize(sg_export_size(items, items.count, options.quality, Int64(options.maxJPEGBytes ?? 0)))
        return size.bytes > 0 ? size : nil
    }
}
