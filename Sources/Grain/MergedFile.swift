import Foundation
import GrainZig
import os

/// A new DNG that flowstate makes from several photos.
package enum MergedFile {
    case panorama, double

    /// For checks. The drive is full after this many bytes of a merged file.
    package static let room = OSAllocatedUnfairLock(initialState: Int.max)

    /// For checks. What Update has just done, in this order.
    package enum Step: String, CaseIterable, Sendable { case written, noted, swapped, flushed, saved }
    package static let reached = OSAllocatedUnfairLock<(@Sendable (Step) -> Void)?>(initialState: nil)
    package static func reach(_ step: Step) { reached.withLock { $0 }?(step) }
    /// Where Update puts the old file. Checks have a folder of their own for it.
    package static let trash = OSAllocatedUnfairLock<@Sendable (URL) throws -> Void>(initialState: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) })

    /// Turns what the engine says into an error. Call it before anything else can
    /// change errno.
    static func check(_ status: Int32, _ name: String) throws {
        let code = errno
        try Task.checkCancellation()
        if status == SG_PANORAMA_DISK { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        guard status == 0 else { throw Failure("Could not merge \(name).") }
    }

    /// How a double exposure was made, from the start of its file.
    static func recipe(_ data: Data) -> DoubleExposure.Recipe? {
        struct Record: Decodable { let recipe: DoubleExposure.Recipe? }
        return data.withUnsafeBytes { bytes in
            var size = 0
            guard let json = sg_merged_record(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size) else { return nil }
            return try? JSONDecoder().decode(Record.self, from: Data(bytes: json, count: size)).recipe
        }
    }

    /// Whether the photos in a file had their colour noise reduced one by one. The start of it is enough.
    static func noiseReduced(_ data: Data) -> Bool {
        data.withUnsafeBytes { sg_merged_noise_reduced($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
}

extension Imaging {
    /// Reads one original at a time and saves the new photo next to the first one.
    nonisolated func saveMerged(_ photos: [Photo], as stem: String, avoiding taken: Set<PathKey>,
                                open: (Photo, Data) throws -> EngineFrame = { try EngineFrame($1) },
                                write: (_ index: Int, _ frame: EngineFrame, _ original: Data, _ fd: Int32) throws -> Void) async throws -> PublishedFile {
        let folder = photos[0].url.deletingLastPathComponent()
        return try await writeMerged(photos, in: folder, open: open, write: write) { temporary, parent, fd in
            for suffix in 1... {
                try Task.checkCancellation()
                let url = folder.appending(path: (suffix == 1 ? stem : try numbered(stem, suffix)) + ".dng", directoryHint: .notDirectory)
                if taken.contains(PathKey(url.path)) { continue }
                do { try Self.publishExclusive(temporary, to: url.lastPathComponent, in: parent.fileDescriptor) }
                catch let error as POSIXError where error.code == .EEXIST { continue }
                let file = PublishedFile(url, in: parent, descriptor: fd)
                try? Self.flush(parent.fileDescriptor)
                return file
            }
            throw CancellationError()
        }
    }

    /// Nothing stays behind when it fails or stops. `publish` gives the finished file its name.
    nonisolated func writeMerged<T>(_ photos: [Photo], in folder: URL, open: (Photo, Data) throws -> EngineFrame,
                                    write: (_ index: Int, _ frame: EngineFrame, _ original: Data, _ fd: Int32) throws -> Void,
                                    publish: (_ temporary: String, _ parent: DestinationDirectory, _ fd: Int32) async throws -> T) async throws -> T {
        let location = WriteLocation(folder)
        try await Self.findOriginals(photos)
        do {
            let parent = try DestinationDirectory(folder), directory = parent.fileDescriptor
            // What a crash may have left of an earlier one
            try? Self.clearPartials(in: folder, directory: directory)
            let temporary = ".flowstate-\(UUID().uuidString).partial"
            let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o666)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer {
                // Once it has its own name, this one is gone.
                unlinkat(directory, temporary, 0)
                close(fd)
            }
            flock(fd, LOCK_EX | LOCK_NB)
            for (index, photo) in photos.enumerated() {
                try Task.checkCancellation()
                try await withPhoto(photo, .importing) {
                    var original = try await Self.verifiedOriginal(photo, limit: photo.isRaw ? nil : Int(memory / 4))
                    try Task.checkCancellation()
                    let frame = try open(photo, original)
                    // The new photo copies its time from here.
                    if index == 0, case .corrected(let copy) = photo.newTime(original) { original = copy }
                    try write(index, frame, original, fd)
                }
            }
            PublishedFile.setTime(fd)
            try Self.flush(fd)
            try parent.checkDirectory(folder, during: "merge")
            return try await publish(temporary, parent, fd)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try await Self.findOriginals(photos)
            throw Failure(location.mergeFailure(error))
        }
    }

    // Names the first photo that has gone, as its own error would only say that a file doesn't exist.
    static func findOriginals(_ photos: [Photo]) async throws {
        for photo in photos {
            try Task.checkCancellation()
            if try await EngineQueue.stamp(photo) == nil { throw Failure("\(photo.name) isn’t available. Reconnect its drive and try again.") }
        }
    }

    /// Nil for a photo that flowstate didn't merge, and for an offline one, which
    /// can't be merged either.
    package static func merged(_ photo: Photo) async -> MergedFile? {
        guard photo.format == "DNG" else { return nil }
        let kind = try? await PhotoBudget.reading(photo.url) {
            let file = try FileHandle(forReadingFrom: photo.url)
            defer { try? file.close() }
            guard let start = try file.read(upToCount: 128 << 10) else { return Int32(0) }
            return start.withUnsafeBytes { sg_merged_kind($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        }
        switch Int(kind ?? 0) {
        case Int(SG_MERGED_PANORAMA): return .panorama
        case Int(SG_MERGED_DOUBLE): return .double
        default: return nil
        }
    }
}
