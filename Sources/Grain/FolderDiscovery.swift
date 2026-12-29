import Darwin
import Foundation
import GrainZig
import ImageIO

package struct FolderChanges: Sendable {
    package let additions: [URL]
    package let possibleMoves: [Photo]
    package let offline: [URL]
    package let settling: Bool
}

package actor FolderDiscovery {
    private struct Content: Hashable {
        let format, digest: String
    }

    private let excluded: [String]?
    private var previous = [URL: FileStamp]()
    private var hashes = [FileStamp: String]()
    private var reviewed = Set<URL>()

    package init(excluding: URL? = nil) {
        excluded = excluding?.standardizedFileURL.pathComponents
    }

    struct Directory: Equatable, Sendable {
        let identity: FileStamp.Identity
        let volume: String?
    }

    static func identity(_ url: URL) throws -> Directory {
        let handle = try FolderDiscovery.openLocal(url, directory: true)
        defer { try? handle.close() }
        var info = stat()
        // A remounted drive can reuse the device number. Read fresh volume
        // metadata each time, bypassing any values cached by the browser.
        let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        let values = try fresh.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey])
        guard fstat(handle.fileDescriptor, &info) == 0, values.volumeIsLocal == true else {
            throw Failure("Choose an available local folder.")
        }
        return Directory(identity: FileStamp.Identity(device: info.st_dev, inode: info.st_ino),
                         volume: values.volumeUUIDString)
    }

    // Darwin's no-follow flag covers every component, including directories
    // replaced with links since enumeration. Expand the system aliases only.
    static func openLocal(_ url: URL, directory: Bool = false, ejectable: Bool = false) throws -> FileHandle {
        let path = url.path
        let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = open(physical, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | (directory ? O_DIRECTORY : 0) |
                      (ejectable ? O_EVTONLY : 0))
        guard fd >= 0 else { throw Failure("Cannot open \(url.lastPathComponent) directly.") }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // Background discovery can still show files from available roots. A
    // recovery review must reject an incomplete walk before claiming uniqueness.
    static func walk(_ roots: [URL], excluding excluded: [String]?, visit: (URL) throws -> Void) throws -> [URL] {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser.standardizedFileURL.path
        var visited = Set<PathKey>(), offline = [URL]()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        for root in roots {
            try Task.checkCancellation()
            let folder = root.standardizedFileURL
            guard visited.insert(PathKey(folder.path)).inserted else { continue }
            guard root.isFileURL, folder.path != "/", folder.path.caseInsensitiveCompare(home) != .orderedSame,
                  excluded.map({ !folder.pathComponents.starts(with: $0) }) ?? true,
                  let handle = try? Self.openLocal(folder, directory: true) else {
                offline.append(root)
                continue
            }
            defer { try? handle.close() }
            var incomplete = false
            guard let entries = manager.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                  errorHandler: { _, _ in incomplete = true; return true }) else {
                offline.append(root)
                continue
            }
            for case let entry as URL in entries {
                try Task.checkCancellation()
                // DirectoryEnumerator never follows symlink entries. Calling
                // skipDescendants on a leaf can skip the next real directory.
                guard let values = try? entry.resourceValues(forKeys: keys) else { incomplete = true; continue }
                if values.isSymbolicLink == true { continue }
                // Directory enumeration can expand /var and /tmp through /private.
                // Match the same standardised paths used by ordinary imports.
                let file = entry.standardizedFileURL
                if values.isDirectory == true {
                    if file.path.caseInsensitiveCompare(home) == .orderedSame || file.pathComponents == excluded ||
                        !visited.insert(PathKey(file.path)).inserted {
                        entries.skipDescendants()
                    }
                    continue
                }
                guard values.isRegularFile == true, Imaging.extensions.contains(file.pathExtension.lowercased()) else { continue }
                try visit(file)
            }
            if incomplete { offline.append(root) }
        }
        return offline
    }

    /// `removed` holds the contents that were taken out of the catalogue. They are not new either.
    package func scan(roots: [URL], photos: [Photo], removed: Set<String> = []) throws -> FolderChanges {
        try Task.checkCancellation()
        var known = Set<PathKey>(), formats = Set<String>()
        var masters = [Content: [Photo]]()
        var unfinished = [String: [Photo]]()
        var rewrites = [String: [Photo]]()
        for photo in photos {
            try Task.checkCancellation()
            known.insert(PathKey(photo.url.standardizedFileURL.path))
            guard photo.virtualCopy == nil else { continue }
            formats.insert(photo.format)
            if photo.needsDetails { unfinished[photo.name, default: []].append(photo) }
            if photo.canRecogniseRewrite { rewrites[photo.name.lowercased(), default: []].append(photo) }
            masters[Content(format: photo.format, digest: photo.digest), default: []].append(photo)
        }

        var next = [URL: FileStamp]()
        var candidates = [(url: URL, stamp: FileStamp, compare: Bool)]()
        var settling = false
        let offline = try Self.walk(roots, excluding: excluded) { file in
            // Skip extra metadata reads for registered originals.
            let registered = known.contains(PathKey(file.path))
            let stamp = registered ? nil : (try? FileStamp(file))
            let action = sg_discovery_file(registered, stamp?.placeholder ?? false, stamp?.size == 0,
                                           previous[file] == stamp, !removed.isEmpty || formats.contains(file.pathExtension.uppercased()))
            guard action != SG_DISCOVERY_SKIP, let stamp else { return }
            next[file] = stamp
            if action == SG_DISCOVERY_SETTLE { settling = true; return }
            candidates.append((file, stamp, action == SG_DISCOVERY_COMPARE))
        }

        // Retain only hashes used in this pass. No hash is needed for an
        // existing path, or for a format the catalogue never held.
        var verified = [FileStamp: String]()
        func digest(_ url: URL, _ stamp: FileStamp) throws -> String {
            if let cached = verified[stamp] ?? hashes[stamp] {
                verified[stamp] = cached
                return cached
            }
            let value = try stamp.verifiedDigest(url)
            verified[stamp] = value
            return value
        }
        var moves = Set<URL>()
        var additions = [URL]()
        for (url, stamp, compare) in candidates.sorted(by: { $0.url.path < $1.url.path }) {
            try Task.checkCancellation()
            var possible = false, skip = false
            if compare {
                do {
                    let key = Content(format: url.pathExtension.uppercased(), digest: try digest(url, stamp))
                    skip = removed.contains(key.digest)
                    let pending = (unfinished[url.lastPathComponent] ?? []).filter { $0.pendingMatch(url, stamp) }
                    var matches = masters[key] ?? []
                    if matches.isEmpty, let same = rewrites[url.lastPathComponent.lowercased()],
                       let photo = try stamp.matchingOriginal(url, among: same, actual: key.digest) {
                        matches = masters[Content(format: photo.format, digest: photo.digest)] ?? []
                    }
                    for photo in matches + pending {
                        try Task.checkCancellation()
                        let original = try FileStamp(photo.url)
                        var same = false
                        if let original, !original.placeholder {
                            let actual = try digest(photo.url, original)
                            same = try actual == photo.digest || original.matchingOriginal(photo.url, among: [photo], actual: actual) != nil
                        }
                        switch sg_discovery_source(original == nil, original?.placeholder == true, same) {
                        case SG_DISCOVERY_MOVE: moves.insert(photo.url); possible = true
                        case SG_DISCOVERY_SKIP: skip = true
                        default: break
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    if (try? FileStamp(url)) != stamp { settling = true; next[url] = nil }
                    skip = true
                }
            }
            if !possible && !skip && Imaging.offeredForImport(url) { additions.append(url) }
        }
        try Task.checkCancellation()
        previous = next
        hashes = verified
        reviewed = Set(additions)
        return FolderChanges(additions: additions,
                             possibleMoves: photos.filter { $0.virtualCopy == nil && moves.contains($0.url) },
                             offline: offline, settling: settling)
    }

    // Reading a large batch can outlast a pause in the first file’s copy.
    package func recheck(_ files: [URL]) throws {
        for file in files {
            try Task.checkCancellation()
            guard reviewed.contains(file), let stamp = previous[file], try FileStamp(file) == stamp else {
                throw Failure("File changed or is incomplete. Choose Library → Look for New Photos.")
            }
        }
    }

    package func validateAddition(_ url: URL) throws {
        try Task.checkCancellation()
        let changed = Failure("File changed or is incomplete. Choose Library → Look for New Photos.")
        guard reviewed.contains(url), let stamp = previous[url], !stamp.placeholder,
              try FileStamp(url) == stamp else { throw changed }
        let handle = try Self.openLocal(url)
        defer { try? handle.close() }
        if ["jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
            guard let data = try handle.readToEnd(), Imaging.hasJPEGEnd(data),
                  let image = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetStatus(image) == .statusComplete,
                  CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete else { throw changed }
        }
        try Task.checkCancellation()
        guard try FileStamp(url) == stamp else { throw changed }
    }
}
