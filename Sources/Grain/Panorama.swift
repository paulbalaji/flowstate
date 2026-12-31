import CoreGraphics
import Foundation
import GrainZig
import ImageIO

/// Overlapping RAW photos joined into one. Holds small copies of them, so the
/// originals can go offline until the full-size merge reads them again.
package final class Panorama: @unchecked Sendable {
    package let photos: [Photo]
    let handle: OpaquePointer
    package private(set) var size = CGSize.zero

    fileprivate init(_ photos: [Photo]) throws {
        guard let handle = sg_panorama_create(photos.count) else { throw Failure("Choose 2 to 32 photos.") }
        (self.photos, self.handle) = (photos, handle)
    }

    deinit { sg_panorama_release(handle) }

    /// One photo per shot, the earliest first. Virtual copies and copies of the
    /// file count once, and a RAW stands for the JPEG taken with it.
    package static func shots(_ selection: [Photo]) -> [Photo] {
        func shot(_ photo: Photo) -> PathKey { PathKey(photo.url.deletingPathExtension().path) }
        func order(_ photo: Photo) -> String { photo.displayCapture + " " + (photo.exif?.subsecond ?? "") + " " + photo.name }
        var files = Set<String>()
        let originals = selection.filter { files.insert($0.digest).inserted }
        let raws = Set(originals.filter { $0.isRaw }.map(shot))
        return originals.filter { $0.isRaw || !raws.contains(shot($0)) }.sorted { order($0) < order($1) }
    }

    /// Why these photos can't be joined, before anything is read.
    package static func refusal(_ shots: [Photo]) -> String? {
        if shots.count < 2 { return "Choose at least two different photos." }
        if shots.count > 32 { return "Choose up to 32 photos." }
        if let other = shots.first(where: { !$0.isRaw }) { return "\(other.name) isn’t a RAW photo. A panorama needs RAW photos." }
        let cameras = Dictionary(grouping: shots, by: \.camera).mapValues(\.count)
        if cameras.count > 1, let other = shots.reversed().min(by: { cameras[$0.camera, default: 0] < cameras[$1.camera, default: 0] }) {
            return "\(other.name) is from another camera. Choose photos from one camera."
        }
        return nil
    }

    fileprivate func add(_ frame: EngineFrame, at index: Int, focal: Double) throws {
        let settings = photos[index].cameraSettings
        var exposure = 0.0
        if let time = settings.shutter, let iso = settings.iso, time > 0, iso > 0 {
            exposure = time * iso
            // A manual lens has no aperture to tell.
            if photos.allSatisfy({ ($0.cameraSettings.aperture ?? 0) > 0 }) { exposure /= pow(settings.aperture ?? 1, 2) }
        }
        let size = frame.originalSize
        let status = sg_panorama_add(handle, index, frame.handle, Int(size.width), Int(size.height), exposure, focal,
                                     Int32(photos[index].edits.turns))
        if status == SG_PANORAMA_PROCESSED {
            throw Failure("\(photos[index].name) is a ProRAW photo. The iPhone has already joined and brightened it area by area. Choose other RAW photos.")
        }
        guard status == 0 else { throw Failure("Could not read \(photos[index].name).") }
    }

    fileprivate func solve() throws {
        var photo = 0
        let status = sg_panorama_solve(handle, { Task.isCancelled }, &photo)
        try Task.checkCancellation()
        switch Int(status) {
        case 0: break
        case Int(SG_PANORAMA_ALONE): throw Failure("\(photos[photo].name) doesn’t overlap enough with the other photos.")
        case Int(SG_PANORAMA_ROUND): throw Failure("These photos go too far around. Choose fewer photos.")
        case Int(SG_PANORAMA_LIGHT): throw Failure("The exposures of these photos are too far apart.")
        default: throw Failure("Could not join these photos.")
        }
        var pixels = [0, 0]
        sg_panorama_size(handle, &pixels)
        size = CGSize(width: pixels[0], height: pixels[1])
    }

    /// Opening the result takes more memory than joining the photos.
    static func tooLarge(_ size: CGSize, memory: UInt64) -> String? {
        // Whole tiles of 256 pixels, at 6 bytes each
        let file = (size.width / 256).rounded(.up) * (size.height / 256).rounded(.up) * 393_216 + 1e6
        let largest = Double(PhotoBudget.limit(memory) / 6), pixels = size.width * size.height
        let room = min(320e6, Double(memory) * 0.75 / Imaging.bytesPerPixel)
        guard file > largest || pixels > room || max(size.width, size.height) > 65535 else { return nil }
        return "This panorama would have \(Int((pixels / 1e6).rounded()).formatted()) megapixels. This Mac can open about \(Int(min(room, largest / 6) / 1e6).formatted()). Choose fewer photos."
    }

    fileprivate func write(_ frame: EngineFrame, at index: Int, original: Data, to fd: Int32) throws {
        func check(_ status: Int32) throws {
            let code = errno
            try Task.checkCancellation()
            if status == SG_PANORAMA_DISK { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            guard status == 0 else { throw Failure("Could not merge \(photos[index].name).") }
        }
        if index == 0 {
            try check(original.withUnsafeBytes {
                sg_panorama_begin(handle, $0.baseAddress?.assumingMemoryBound(to: UInt8.self), $0.count, frame.handle, fd)
            })
        }
        try check(sg_panorama_merge(handle, index, frame.handle) { Task.isCancelled })
    }

    @concurrent package func picture(edge: Int) async throws -> CGImage {
        var pixels = [0, 0]
        guard let frame = sg_panorama_preview(handle, edge, &pixels) else { throw Failure("Could not draw this panorama.") }
        return try EngineFrame(joined: frame, width: pixels[0], height: pixels[1], original: size)
            .image(.rawDefaults, edge: 0, geometryOnly: false)
    }
}

extension Imaging {
    /// Finds how the photos fit together. Throws a sentence for the photographer when they don't.
    @concurrent package nonisolated func panorama(_ shots: [Photo]) async throws -> Panorama {
        if let reason = Panorama.refusal(shots) { throw Failure(reason) }
        let panorama = try Panorama(shots)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, photo) in shots.enumerated() {
                group.addTask { [self] in
                    let frame = try await smallFrame(photo)
                    let focal = try await PhotoBudget.reading(photo.url, .header) {
                        let exif = Photo.properties(at: photo.url)?[kCGImagePropertyExifDictionary] as? [CFString: Any]
                        return exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double ?? 0
                    }
                    try Task.checkCancellation()
                    try panorama.add(frame, at: index, focal: focal)
                }
            }
            try await group.waitForAll()
        }
        try panorama.solve()
        if let reason = Panorama.tooLarge(panorama.size, memory: memory) { throw Failure(reason) }
        return panorama
    }

    /// Reads one original at a time and saves the panorama next to the first
    /// photo. Nothing stays behind when it fails or stops.
    @concurrent package nonisolated func merge(_ panorama: Panorama, avoiding taken: Set<PathKey>) async throws -> URL {
        let first = panorama.photos[0].url, folder = first.deletingLastPathComponent()
        let location = WriteLocation(folder)
        for photo in panorama.photos where try await EngineQueue.stamp(photo) == nil {
            throw Failure("\(photo.name) isn’t available. Reconnect its drive and try again.")
        }
        do {
            let parent = try DestinationDirectory(folder), directory = parent.fileDescriptor
            let temporary = ".flowstate-\(UUID().uuidString).partial"
            let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o666)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var published = false
            defer {
                if !published { unlinkat(directory, temporary, 0) }
                close(fd)
            }
            flock(fd, LOCK_EX | LOCK_NB)
            for (index, photo) in panorama.photos.enumerated() {
                try Task.checkCancellation()
                try await withPhoto(photo, .importing) {
                    let original = try await Self.verifiedOriginal(photo)
                    try Task.checkCancellation()
                    try panorama.write(EngineFrame(original), at: index, original: original, to: fd)
                }
            }
            try Self.flush(fd)
            try parent.checkDirectory(folder, during: "merge")
            let stem = first.deletingPathExtension().lastPathComponent + "-Panorama"
            var suffix = 1
            while !published {
                try Task.checkCancellation()
                let url = folder.appending(path: (suffix == 1 ? stem : try numbered(stem, suffix)) + ".dng", directoryHint: .notDirectory)
                suffix += 1
                if taken.contains(PathKey(url.path)) { continue }
                do { try Self.publishExclusive(temporary, to: url.lastPathComponent, in: directory) }
                catch let error as POSIXError where error.code == .EEXIST { continue }
                published = true
                try? Self.flush(directory)
                return url
            }
            throw CancellationError()
        } catch is CancellationError { throw CancellationError() }
        catch { throw Failure(location.panoramaFailure(error)) }
    }

    // The reduction that Develop saved, or the original.
    private nonisolated func smallFrame(_ photo: Photo) async throws -> EngineFrame {
        if let stamp = try await EngineQueue.stamp(photo), let saved = engine.reductions.read(photo, stamp: stamp) { return saved }
        return try await withPhoto(photo, .importing) {
            try Task.checkCancellation()
            return try EngineFrame(await Self.verifiedOriginal(photo)).reduced(edge: 1024)
        }
    }
}
