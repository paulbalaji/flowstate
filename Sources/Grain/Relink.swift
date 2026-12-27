import Darwin
import Foundation
import ImageIO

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

    func verifiedDigest(_ url: URL) throws -> String {
        guard !placeholder else { throw Failure("The file is not available locally.") }
        let handle = try FolderDiscovery.openLocal(url)
        defer { try? handle.close() }
        guard try FileStamp(descriptor: handle.fileDescriptor) == self else { throw Failure("A file changed during verification. Search again.") }
        let digest = try Imaging.digest(handle)
        guard try FileStamp(url) == self else { throw Failure("A file changed during verification. Search again.") }
        return digest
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

    private init(_ info: stat) {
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

    // An interrupted Add lacks a fingerprint. Without an EXIF date,
    // require the original modification time too. The user confirms the match.
    func pendingMatch(_ file: URL, _ stamp: FileStamp) -> Bool {
        guard let pending, name == file.lastPathComponent, !stamp.placeholder else { return false }
        if classicID != nil {
            guard let info = Self.properties(at: file), width > 1, height > 1,
                  info[kCGImagePropertyPixelWidth] as? Int == width,
                  info[kCGImagePropertyPixelHeight] as? Int == height else { return false }
            let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any]
            if let date = exif?[kCGImagePropertyExifDateTimeOriginal] as? String, !capture.isEmpty {
                return String(capture.prefix(19)).replacingOccurrences(of: "-", with: ":")
                    .replacingOccurrences(of: "T", with: " ") == date
            }
            return file == url
        }
        guard let prior = pending.stamp, stamp.size == prior.size,
              !stamp.placeholder, let date = pending.capture, date == Self.captureTime(at: file) else { return false }
        return !date.isEmpty || (stamp.seconds == prior.seconds && stamp.nanos == prior.nanos)
    }
}

package struct VerifiedMove: Sendable {
    let details: Photo?
    let photo: Photo
    let destination: URL
    private let before: FileStamp?
    private let after: FileStamp

    package static func verify(_ requests: [(Photo, URL)], requireDirect: Bool = false) throws -> [VerifiedMove] {
        guard !requests.isEmpty else { throw Failure("Select an original to reconnect.") }
        var sources = Set<URL>(), destinations = Set<FileStamp.Identity>()
        var moves = [VerifiedMove]()
        for (photo, file) in requests {
            try Task.checkCancellation()
            let url = file.standardizedFileURL.resolvingSymlinksInPath()
            guard url.isFileURL, !requireDirect || file == url,
                  url != photo.url || (photo.needsDetails && !requireDirect), url.pathExtension.uppercased() == photo.format,
                  let after = try FileStamp(url),
                  !photo.needsDetails || photo.pendingMatch(url, after) else {
                throw Failure("The chosen file does not match the original.")
            }
            let hash = try after.verifiedDigest(url)
            var details: Photo?
            if let pending = photo.pending, let properties = Photo.properties(at: url),
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int {
                details = Imaging.details(url, properties: properties, digest: hash, photographer: pending.credit,
                                          correctable: Imaging.supportsLensCorrection(url), width: width, height: height)
                details?.resolveLensWarp()
            } else if hash != photo.digest { throw Failure("The chosen file does not match the original.") }
            guard sources.insert(photo.url).inserted, destinations.insert(after.identity).inserted else {
                throw Failure("Each original needs a different file.")
            }
            let before = try FileStamp(photo.url)
            if let before, try before == photo.pendingStamp || before.verifiedDigest(photo.url) == photo.digest {
                throw Failure("The original is already available.")
            }
            moves.append(VerifiedMove(details: details, photo: photo, destination: url, before: before, after: after))
        }
        for move in moves { try move.checkUnchanged() }
        return moves
    }

    func checkUnchanged() throws {
        try Task.checkCancellation()
        guard try FileStamp(photo.url) == before, try FileStamp(destination) == after else {
            throw Failure("A file changed during verification. Search again.")
        }
    }
}
