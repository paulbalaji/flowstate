import Foundation
import GrainZig
import os

/// A new DNG that flowstate makes from several photos.
package enum MergedFile {
    case panorama, double

    /// For checks. The drive is full after this many bytes of a merged file.
    package static let room = OSAllocatedUnfairLock(initialState: Int.max)

    /// Turns what the engine says into an error. Call it before anything else can
    /// change errno.
    static func check(_ status: Int32, _ name: String) throws {
        let code = errno
        try Task.checkCancellation()
        if status == SG_PANORAMA_DISK { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        guard status == 0 else { throw Failure("Could not merge \(name).") }
    }

    /// Whether the photos in a file had their colour noise reduced one by one. The start of it is enough.
    static func noiseReduced(_ data: Data) -> Bool {
        data.withUnsafeBytes { sg_merged_noise_reduced($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
}

extension Imaging {
    /// Reads one original at a time and saves the new photo next to the first one.
    /// Nothing stays behind when it fails or stops.
    nonisolated func saveMerged(_ photos: [Photo], as stem: String, avoiding taken: Set<PathKey>,
                                open: (Photo, Data) throws -> EngineFrame = { try EngineFrame($1) },
                                write: (_ index: Int, _ frame: EngineFrame, _ original: Data, _ fd: Int32) throws -> Void) async throws -> PublishedFile {
        let folder = photos[0].url.deletingLastPathComponent()
        let location = WriteLocation(folder)
        try await Self.findOriginals(photos)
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
