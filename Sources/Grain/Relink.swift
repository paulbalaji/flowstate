import CryptoKit
import Darwin
import Foundation
import ImageIO
import os
import GrainZig

// A large batch may take seconds to hash. Check both ends again after the
// last hash, so replacing an early file invalidates the whole proposal.
package struct FileStamp: Hashable, Codable {
    struct Identity: Hashable, Codable {
        let device: dev_t
        let inode: ino_t
    }
    let identity: Identity
    let size: off_t
    let seconds, nanos, changeSeconds, changeNanos: Int
    let placeholder: Bool

    // A same-size rewrite can share both timestamps on a coarse clock.
    var coarseTimes: Bool { nanos % 1_000_000 == 0 && changeNanos % 1_000_000 == 0 }

    // A card may expose a precise write time until it rereads the directory
    // entry. Only the same file with the same bytes can adopt the new times.
    func refreshed(_ url: URL, digest: String, file: FileHandle? = nil,
                   afterRename: Bool = false, requireDigest: Bool = false) throws -> FileStamp? {
        guard !placeholder, let current = try FileStamp(url), !current.placeholder, size == current.size else { return nil }
        if let file {
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, current.identity == Identity(device: info.st_dev, inode: info.st_ino),
                  info.st_size == size, !afterRename || info.st_nlink == 1 else { return nil }
        }
        // FAT numbers empty files by directory entry, and macOS 15 numbers any new
        // file on FAT32 provisionally until its rename. Only a descriptor held
        // across the rename can identify one after its number changes.
        let renumbered = current.identity != identity
        guard !renumbered || (afterRename && file != nil && current.identity.device == identity.device) else { return nil }
        if !requireDigest && !renumbered && (current == self || (afterRename && current.seconds == seconds && current.nanos == nanos)) {
            return current
        }
        let handle = try file ?? FolderDiscovery.openLocal(url)
        defer { if file == nil { try? handle.close() } }
        let opened = try FileStamp(descriptor: handle.fileDescriptor)
        guard opened.identity == current.identity, opened.size == size, !opened.placeholder else { return nil }
        try handle.seek(toOffset: 0)
        guard try Imaging.digest(handle) == digest, try FileStamp(descriptor: handle.fileDescriptor) == opened,
              try FileStamp(url) == current else { return nil }
        return current
    }

    // Only reading an original can be abandoned. Stop and Quit still have
    // to verify and account for the copies already made.
    func recheckOriginal(_ url: URL, digest: String) async throws -> FileStamp? {
        try await PhotoBudget.reading(url) {
            if let current = try refreshed(url, digest: digest) { return current }
            // A missing file also fails the check. Only report a change if the file is still there.
            _ = try Self.original(at: url)
            return nil
        }
    }

    static func requireOriginal(_ url: URL) async throws -> FileStamp {
        guard let stamp = try await read(url), !stamp.placeholder else { throw Failure.unreadableOriginal }
        return stamp
    }

    static func original(at url: URL) throws -> FileStamp {
        guard let stamp = try FileStamp(url), !stamp.placeholder else { throw Failure.unreadableOriginal }
        return stamp
    }

    func verifiedDigest(_ url: URL) throws -> String {
        guard !placeholder else { throw Failure("The file is not available locally.") }
        do {
            let handle = try FolderDiscovery.openLocal(url)
            defer { try? handle.close() }
            let opened = try FileStamp(descriptor: handle.fileDescriptor)
            let changed = Failure("A file changed during verification. Search again.")
            guard opened.identity == identity, opened.size == size, !opened.placeholder else { throw changed }
            let digest = try Imaging.digest(handle)
            guard try opened.refreshed(url, digest: digest, file: handle) != nil else { throw changed }
            return digest
        }
    }

    func originalFile(_ url: URL) throws -> OriginalFile {
        let file = try FolderDiscovery.openLocal(url)
        defer { try? file.close() }
        guard try FileStamp(descriptor: file.fileDescriptor) == self else { throw Failure.changedOriginal }
        let data = try Imaging.readFile(file, limit: Int(size))
        let hash = PreviewKey.hex(SHA256.hash(data: data))
        guard try Self.original(at: url) == self else { throw Failure.changedOriginal }
        return OriginalFile(url: url, data: data, hash: hash)
    }

    // Locate must reject ambiguous matches. A card backup and the last
    // check before a move still require exact bytes.
    func matchingOriginal(_ url: URL, among photos: [Photo], actual: String? = nil) throws -> Photo? {
        var found = photos.first { $0.digest == actual }
        guard !placeholder, size <= Imaging.originalLimit,
              photos.contains(where: { $0.digest != actual && $0.canRecogniseRewrite }) else { return found }
        var file = try originalFile(url)
        guard actual == nil || actual == file.hash else { throw Failure.changedOriginal }
        for photo in photos {
            try Task.checkCancellation()
            guard file.match(photo).verified else { continue }
            if let found, found.digest != photo.digest { return nil }
            found = photo
        }
        return found
    }

    func identity(_ url: URL, of photo: Photo, digest: String) async throws -> OriginalFile.Match {
        if digest == photo.digest { return .same }
        guard !placeholder, size <= Imaging.originalLimit, photo.canRecogniseRewrite else { return .different }
        return try await PhotoBudget.reading(url) {
            var file = try originalFile(url)
            guard file.hash == digest else { throw Failure.changedOriginal }
            return file.match(photo)
        }
    }

    func originalDigest(_ url: URL) async throws -> String {
        try await PhotoBudget.reading(url, .digest(self)) { try verifiedDigest(url) }
    }

    // A network share mounted twice has two device numbers for one file, so compare the file number alone.
    func isCopy(of original: Photo, redelivering: Bool) async throws -> Bool {
        do {
            guard let there = try await FileStamp.read(original.url), there.size == size || original.dngDigest != nil,
                  there.identity.inode != identity.inode else { return false }
            if original.needsDetails { return there == original.pendingStamp }
            if redelivering { return true } // Export verifies this source before publication.
            let hash = try await there.originalDigest(original.url)
            return try await there.identity(original.url, of: original, digest: hash).verified
        } catch {
            try Task.checkCancellation()
            return false
        }
    }

    static func read(_ url: URL) async throws -> FileStamp? {
        try await PhotoBudget.reading(url, .stamp) { try FileStamp(url) }
    }

    package init?(_ url: URL) throws {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw Failure("Cannot check \(url.lastPathComponent).")
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure("Expected a regular file.") }
        self.init(info)
    }

    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure("Cannot check the open file.")
        }
        self.init(info)
    }

    init(_ info: stat) {
        identity = Identity(device: info.st_dev, inode: info.st_ino)
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanos = info.st_ctimespec.tv_nsec
        placeholder = info.st_flags & UInt32(SF_DATALESS) != 0
    }
}

extension Photo {
    static func properties(at url: URL) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }

    static func captureTime(at url: URL) -> String? {
        guard let properties = properties(at: url) else { return nil }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        return exif?[kCGImagePropertyExifDateTimeOriginal] as? String ?? ""
    }

    func classicMatch(_ file: URL) -> (matches: Bool, orientation: Int?) {
        let info = Self.properties(at: file)
        let exif = info?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let matches = sg_classic_match(Int64(width), Int64(height), capture,
                                       info?[kCGImagePropertyPixelWidth] as? Int64 ?? 0,
                                       info?[kCGImagePropertyPixelHeight] as? Int64 ?? 0,
                                       exif?[kCGImagePropertyExifDateTimeOriginal] as? String ?? "", file == url)
        return (matches, info.map { $0[kCGImagePropertyOrientation] as? Int ?? 1 })
    }

    // An interrupted Add lacks a fingerprint. Without an EXIF date,
    // require the original modification time too. The user confirms the match.
    func pendingMatch(_ file: URL, _ stamp: FileStamp) -> Bool {
        guard let pending, name == file.lastPathComponent, !stamp.placeholder else { return false }
        if classicID != nil { return classicMatch(file).matches }
        guard let prior = pending.stamp, stamp.size == prior.size,
              !stamp.placeholder, let date = pending.capture, date == Self.captureTime(at: file) else { return false }
        return !date.isEmpty || (stamp.seconds == prior.seconds && stamp.nanos == prior.nanos)
    }
}

package struct VerifiedMove: Sendable {
    let details: Photo?
    let photo: Photo
    let destination: URL
    private let before: (stamp: FileStamp, digest: String)?
    private let after: FileStamp
    private let destinationHash: String
    let revisedDigest: String?

    package static func verify(_ requests: [(Photo, URL)], requireDirect: Bool = false) async throws -> [VerifiedMove] {
        guard !requests.isEmpty else { throw Failure("Select an original to reconnect.") }
        var sources = Set<URL>(), destinations = Set<FileStamp.Identity>()
        var moves = [VerifiedMove]()
        for (photo, file) in requests {
            try Task.checkCancellation()
            let url = try await PhotoBudget.reading(file) { file.standardizedFileURL.resolvingSymlinksInPath() }
            guard url.isFileURL, !requireDirect || file == url,
                  url != photo.url || (photo.needsDetails && !requireDirect), url.pathExtension.uppercased() == photo.format,
                  let after = try await FileStamp.read(url) else {
                throw Failure("The chosen file does not match the original.")
            }
            if photo.needsDetails {
                let matches = try await PhotoBudget.reading(url) { photo.pendingMatch(url, after) }
                guard matches else { throw Failure("The chosen file does not match the original.") }
            }
            let hash = try await after.originalDigest(url)
            let details: Photo? = photo.needsDetails ? try await PhotoBudget.reading(url) {
                guard let pending = photo.pending, let properties = Photo.properties(at: url),
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
                var details = Imaging.details(url, properties: properties, digest: hash, photographer: pending.credit,
                                              correctable: Imaging.supportsLensCorrection(url), width: width, height: height)
                details.resolveLensWarp()
                return details
            } : nil
            let match = try await details == nil ? after.identity(url, of: photo, digest: hash) : .same
            guard match.verified else { throw Failure("The chosen file does not match the original.") }
            guard sources.insert(photo.url).inserted, destinations.insert(after.identity).inserted else {
                throw Failure("Each original needs a different file.")
            }
            var before: (FileStamp, String)?
            if let stamp = try await FileStamp.read(photo.url) {
                let available = Failure("The original is already available.")
                if stamp == photo.pendingStamp { throw available }
                let actual = try await stamp.originalDigest(photo.url)
                if try await stamp.identity(photo.url, of: photo, digest: actual).verified { throw available }
                before = (stamp, actual)
            }
            moves.append(VerifiedMove(details: details, photo: photo, destination: url, before: before, after: after,
                                      destinationHash: hash, revisedDigest: match == .same ? nil : hash))
        }
        return moves
    }

    func checkUnchanged() async throws {
        try Task.checkCancellation()
        let changed = Failure("A file changed during verification. Search again.")
        if let before {
            guard try await before.stamp.recheckOriginal(photo.url, digest: before.digest) != nil else { throw changed }
        } else if try await FileStamp.read(photo.url) != nil { throw changed }
        guard try await after.recheckOriginal(destination, digest: destinationHash) != nil else { throw changed }
    }
}

extension Photo {
    package var localStamp: FileStamp? {
        guard let stamp = try? FileStamp(url), !stamp.placeholder else { return nil }
        return stamp
    }

    /// The same for a photo being drawn. A silent drive takes no place from other photos once this one is cancelled.
    package func askStamp() async throws -> FileStamp? {
        guard let stamp = try? await FileStamp.read(url), !stamp.placeholder else {
            try Task.checkCancellation()
            return nil
        }
        return stamp
    }

    // Only the kernel's cached mount table. Resolving a link or asking the
    // folder for its volume could block every other read on a sleeping disk.
    package static func mountedVolumes(browsableOnly: Bool = false) -> [URL] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var mounts = Array(repeating: statfs(), count: Int(count) + 8)
        let bytes = Int32(mounts.count * MemoryLayout<Darwin.statfs>.stride)
        let loaded = getfsstat(&mounts, bytes, MNT_NOWAIT)
        guard loaded > 0 else { return [] }
        return mounts.prefix(Int(loaded)).compactMap { entry in
            if browsableOnly && entry.f_flags & UInt32(MNT_DONTBROWSE) != 0 { return nil }
            let path = withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return URL(filePath: path, directoryHint: .isDirectory)
        }
    }

    private static let drives = OSAllocatedUnfairLock(initialState: roots(mountedVolumes()))

    private static func roots(_ volumes: [URL]) -> [String: String] {
        var paths = ["/": "/"]
        for volume in volumes { paths[volume.path] = volume.path }
        return paths
    }

    package static func updateVolumes(_ volumes: [URL]) {
        let paths = roots(volumes)
        drives.withLock { $0 = paths }
    }

    /// Walk up to the closest mount once per folder, including nested mounts.
    package static func drive(_ url: URL) -> String {
        let path = url.path
        let folder = url.hasDirectoryPath ? path : url.deletingLastPathComponent().path
        return drives.withLock { paths in
            if let drive = paths[path] ?? paths[folder] { return drive }
            var parent = folder
            while paths[parent] == nil && !parent.isEmpty {
                let above = (parent as NSString).deletingLastPathComponent
                // Keep a disconnected /Volumes entry separate until it returns.
                if above == "/Volumes" { paths[parent] = parent; break }
                parent = above
            }
            let drive = paths[parent] ?? "/"
            paths[folder] = drive
            return drive
        }
    }
}
