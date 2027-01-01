import CoreGraphics
import Foundation
import GrainZig
import ImageIO
import os

/// Overlapping RAW photos joined into one. Holds small copies of them, so the
/// originals can go offline until the full-size merge reads them again.
package final class Panorama: @unchecked Sendable {
    /// How photos that fit together would look, from pictures the project already
    /// has. No original is read for a panorama before its sketch says that the
    /// result fits this Mac.
    package struct Sketch: Sendable {
        package let photos: [Photo]
        /// Nil when those pictures can't tell. The originals may.
        package let image: CGImage?
    }

    package let photos: [Photo]
    let handle: OpaquePointer
    package private(set) var size = CGSize.zero

    fileprivate init(_ photos: [Photo]) throws {
        guard let handle = sg_panorama_create(photos.count) else { throw Failure("Choose 2 to 32 photos.") }
        (self.photos, self.handle) = (photos, handle)
    }

    deinit { sg_panorama_release(handle) }

    /// For checks. The drive is full after this many bytes of a panorama.
    package static let room = OSAllocatedUnfairLock(initialState: Int.max)

    /// One photo per shot, the earliest first. A photo stands for its virtual copies
    /// and for copies of its file, whatever their times say, and a RAW for the JPEG
    /// taken with it. The order they were chosen in never matters.
    package static func shots(_ selection: [Photo]) -> [Photo] {
        func shot(_ photo: Photo) -> PathKey { PathKey(photo.url.deletingPathExtension().path) }
        func name(_ photo: Photo) -> [String] { [photo.url.deletingPathExtension().lastPathComponent, photo.url.path, photo.virtualCopy ?? ""] }
        func sorted(_ photos: [Photo], by key: (Photo) -> [String]) -> [Photo] {
            photos.map { ($0, key($0)) }.sorted { $0.1.lexicographicallyPrecedes($1.1) }.map(\.0)
        }
        var files = Set<String>()
        let originals = sorted(selection) { [$0.virtualCopy == nil ? "" : "copy"] + name($0) }.filter { files.insert($0.digest).inserted }
        let raws = Set(originals.filter { $0.isRaw }.map(shot))
        return sorted(originals.filter { $0.isRaw || !raws.contains(shot($0)) }) { [$0.displayCapture, $0.exif?.subsecond ?? ""] + name($0) }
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
        var apart: UInt32 = 0
        let status = sg_panorama_solve(handle, { Task.isCancelled }, &apart)
        try Task.checkCancellation()
        switch Int(status) {
        case 0: break
        case Int(SG_PANORAMA_APART): throw Failure(Self.gap(photos.map(\.name), apart: apart))
        case Int(SG_PANORAMA_ROUND): throw Failure("These photos go too far around. Choose fewer photos.")
        case Int(SG_PANORAMA_LIGHT): throw Failure("The exposures of these photos are too far apart.")
        default: throw Failure("Could not join these photos.")
        }
        var pixels = [0, 0]
        sg_panorama_size(handle, &pixels)
        size = CGSize(width: pixels[0], height: pixels[1])
    }

    /// `apart` has a bit for each photo that doesn't join the others. Several of
    /// them belong together.
    static func gap(_ names: [String], apart: UInt32) -> String {
        if names.count == 2 { return "\(names[0]) and \(names[1]) don’t overlap enough." }
        let some = names.indices.filter { apart >> $0 & 1 == 1 }
        guard some.count > 1 else { return "\(names[some[0]]) doesn’t overlap enough with its neighbours. Leave it out, or add a photo between them." }
        let row = some.count > 2 && some.last! - some[0] == some.count - 1
        let list = row ? "\(names[some[0]]) to \(names[some.last!])" : some.map { names[$0] }.formatted(.list(type: .and))
        return "This is more than one panorama. \(list) belong together. Merge them on their own, or add a photo between them and the rest."
    }

    fileprivate func sketch(_ image: CGImage, at index: Int) throws {
        let width = image.width, height = image.height, full = photos[index]
        let scale = Double(max(full.width, full.height)) / Double(max(width, height))
        // A camera's own picture can show less than its RAW.
        guard abs(Double(min(full.width, full.height)) / Double(min(width, height)) / scale - 1) < 0.02,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: Imaging.rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("Could not draw \(full.name).") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data,
              sg_panorama_sketch(handle, index, pixels.assumingMemoryBound(to: UInt8.self), width, height,
                                 Int((Double(width) * scale).rounded()), Int((Double(height) * scale).rounded()), Int32(full.edits.turns)) == 0 else {
            throw Failure("Could not draw \(full.name).")
        }
    }

    fileprivate func sketched(edge: Int) -> CGImage? {
        var size = [0, 0]
        guard sg_panorama_sketched(handle, edge, &size, nil),
              let context = CGContext(data: nil, width: size[0], height: size[1], bitsPerComponent: 8, bytesPerRow: size[0] * 4,
                                      space: Imaging.rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = context.data, sg_panorama_sketched(handle, edge, &size, pixels.assumingMemoryBound(to: UInt8.self)) else { return nil }
        return context.makeImage()
    }

    /// Opening the result takes more memory than joining the photos. A size from
    /// small pictures can be off by `error`, so then only a clear case counts.
    static func tooLarge(_ size: CGSize, memory: UInt64, error: Double = 0) -> String? {
        // Whole tiles of 256 pixels, at 6 bytes each
        let file = (size.width / 256).rounded(.up) * (size.height / 256).rounded(.up) * 393_216 + 1e6
        let largest = Double(PhotoBudget.limit(memory) / 6), pixels = size.width * size.height
        let room = min(320e6, Double(memory) * 0.75 / Imaging.bytesPerPixel)
        let excess = max(file / largest, pixels / room, max(size.width, size.height) / 65535)
        guard excess > 1 + error else { return nil }
        // Rounded apart, so that a close case doesn't read as if it fits.
        return "This panorama would have about \(Int((pixels / 1e6).rounded(.up)).formatted()) megapixels. This Mac can open about \(Int(pixels / excess / 1e6).formatted()). Choose fewer photos."
    }

    fileprivate func write(_ frame: EngineFrame, at index: Int, original: Data, to fd: Int32) throws {
        func check(_ status: Int32) throws {
            let code = errno
            try Task.checkCancellation()
            if status == SG_PANORAMA_DISK { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            guard status == 0 else { throw Failure("Could not merge \(photos[index].name).") }
        }
        try original.withUnsafeBytes {
            let bytes = $0.bindMemory(to: UInt8.self)
            if index == 0 { try check(sg_panorama_begin(handle, bytes.baseAddress, bytes.count, frame.handle, fd, Self.room.withLock { $0 })) }
            try check(sg_panorama_merge(handle, index, bytes.baseAddress, bytes.count, frame.handle) { Task.isCancelled })
        }
    }

    @concurrent package func picture(edge: Int) async throws -> CGImage {
        var pixels = [0, 0]
        guard let frame = sg_panorama_preview(handle, edge, &pixels) else { throw Failure("Could not draw this panorama.") }
        return try EngineFrame(joined: frame, width: pixels[0], height: pixels[1], original: size)
            .image(.rawDefaults, edge: 0, geometryOnly: false)
    }
}

extension Imaging {
    private enum AlignmentStep: Sendable {
        case reduced(index: Int, frame: EngineFrame, focal: Double)
        case matched
    }

    /// A first look, before any original is read. Throws a sentence for the
    /// photographer when these photos can't make a panorama on this Mac.
    @concurrent package nonisolated func sketch(_ chosen: [Photo]) async throws -> Panorama.Sketch {
        // A panorama that lies among its photos would only repeat them.
        let joined = await withTaskGroup { group in
            for photo in chosen { group.addTask { await Self.isPanorama(photo) ? photo : nil } }
            return await group.reduce(into: [Photo.ID: Photo]()) { if let photo = $1 { $0[photo.id] = photo } }
        }
        let shots = chosen.filter { joined[$0.id] == nil }
        if shots.count < 2, let photo = joined.values.first { throw Failure("\(photo.name) is already a panorama. Choose at least two single photos.") }
        if let reason = Panorama.refusal(shots) { throw Failure(reason) }
        let panorama = try Panorama(shots)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, photo) in shots.enumerated() {
                    group.addTask { [self] in
                        let place = await PhotoBudget.start(.importing, bytes: 64_000_000, memory: memory)
                        defer { place() }
                        try Task.checkCancellation()
                        guard let picture = await smallPicture(photo) else { throw Failure("No picture of \(photo.name).") }
                        try panorama.sketch(picture, at: index)
                    }
                }
                try await group.waitForAll()
            }
            try panorama.solve()
        } catch {
            try Task.checkCancellation()
            return Panorama.Sketch(photos: shots, image: nil)
        }
        if let reason = Panorama.tooLarge(panorama.size, memory: memory, error: 0.05) { throw Failure(reason) }
        return Panorama.Sketch(photos: shots, image: panorama.sketched(edge: 2400))
    }

    /// Finds how the photos fit together. Throws a sentence for the photographer when they don't.
    @concurrent package nonisolated func panorama(_ sketch: Panorama.Sketch) async throws -> Panorama {
        let panorama = try Panorama(sketch.photos)
        // Allow for the original and the decoder's scratch alongside camera RGB.
        // PhotoBudget separately accounts for the other work on this Mac.
        let pixels = sketch.photos.map { min(320e6, Double(max(0, $0.width)) * Double(max(0, $0.height))) }
        let charges = pixels.map { UInt64(max(210e6, $0 * 6 + 32e6)) }
        let largest = pixels.max() ?? 0
        let large = min(1, max(0, (largest - 33e6) / 27e6))
        let room = UInt64(1e9 + large * 1.3e9)
        do {
            try await withThrowingTaskGroup(of: AlignmentStep.self) { group in
                var reserved: UInt64 = 0
                var next = 0
                while true {
                    while next < charges.count, reserved == 0 || reserved + charges[next] <= room {
                        let index = next
                        reserved += charges[index]
                        next += 1
                        group.addTask { [self] in
                            let (frame, focal) = try await alignmentFrame(sketch.photos[index])
                            return .reduced(index: index, frame: frame, focal: focal)
                        }
                    }
                    guard let step = try await group.next() else { break }
                    if case let .reduced(index, frame, focal) = step {
                        // Only the small frame is left. Feature finding can use
                        // the CPU while the next original is being decoded.
                        reserved -= charges[index]
                        group.addTask {
                            try Task.checkCancellation()
                            try panorama.add(frame, at: index, focal: focal)
                            return .matched
                        }
                    }
                }
            }
        } catch {
            try await Self.findOriginals(sketch.photos)
            throw error
        }
        try panorama.solve()
        if let reason = Panorama.tooLarge(panorama.size, memory: memory) { throw Failure(reason) }
        return panorama
    }

    /// Reads one original at a time and saves the panorama next to the first
    /// photo. Nothing stays behind when it fails or stops.
    @concurrent package nonisolated func merge(_ panorama: Panorama, avoiding taken: Set<PathKey>) async throws -> PublishedFile {
        let first = panorama.photos[0].url, folder = first.deletingLastPathComponent()
        let location = WriteLocation(folder)
        try await Self.findOriginals(panorama.photos)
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
                    var original = try await engine.read(photo)
                    try Task.checkCancellation()
                    let frame = try EngineFrame(original)
                    // The panorama copies its time from here.
                    if index == 0, case .corrected(let copy) = photo.newTime(original) { original = copy }
                    try panorama.write(frame, at: index, original: original, to: fd)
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
                let file = PublishedFile(url, in: parent, descriptor: fd)
                try? Self.flush(directory)
                return file
            }
            throw CancellationError()
        } catch is CancellationError { throw CancellationError() }
        catch {
            try await Self.findOriginals(panorama.photos)
            throw Failure(location.panoramaFailure(error))
        }
    }

    // Names the first photo that has gone, as its own error would only say that a file doesn't exist.
    private static func findOriginals(_ photos: [Photo]) async throws {
        for photo in photos {
            try Task.checkCancellation()
            if try await EngineQueue.stamp(photo) == nil { throw Failure("\(photo.name) isn’t available. Reconnect its drive and try again.") }
        }
    }

    // Offline photos may be, but then the merge can't start.
    private static func isPanorama(_ photo: Photo) async -> Bool {
        guard photo.format == "DNG" else { return false }
        return (try? await PhotoBudget.reading(photo.url) {
            let file = try FileHandle(forReadingFrom: photo.url)
            defer { try? file.close() }
            guard let start = try file.read(upToCount: 128 << 10) else { return false }
            return start.withUnsafeBytes { sg_panorama_made($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        }) ?? false
    }

    // The picture that Add or Develop saved, without the photo's edits.
    private nonisolated func smallPicture(_ photo: Photo) async -> CGImage? {
        var photo = photo
        photo.edits = photo.initialEdits
        if let camera = file(Self.key(photo, "embedded")).flatMap({ Self.read($0, edge: 512) }) { return camera }
        return await availableProxy(photo).flatMap { Self.read($0, edge: 512) }
    }

    // From the reduction that Develop saved, or the original. Give up the
    // photo's place in the queue as soon as only its small copy is left.
    private nonisolated func alignmentFrame(_ photo: Photo) async throws -> (EngineFrame, Double) {
        let focal = try await PhotoBudget.reading(photo.url) {
            let exif = Photo.properties(at: photo.url)?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            return exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double ?? 0
        }
        let saved = try await withPhoto(photo, .importing, bytesPerPixel: 8) { () -> EngineFrame? in
            guard let stamp = try await EngineQueue.stamp(photo) else { return nil }
            return engine.reductions.read(photo, stamp: stamp)
        }
        if let saved { return (saved, focal) }
        let frame = try await withPhoto(photo, .importing) {
            try Task.checkCancellation()
            return try EngineFrame(await engine.read(photo)).reduced(edge: 1024)
        }
        return (frame, focal)
    }
}
