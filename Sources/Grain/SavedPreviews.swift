import AppKit
import os

// Writes preview files and removes the ones they replace. Projects share the
// folder, and one can be on a drive that is offline now. Apart from the space limit, only two kinds go:
// the same picture under an earlier name, and one that an edit since this
// project opened drew and replaced.
package final class SavedPreviews: Sendable {
    package let folder: URL
    private let isAlone: @Sendable () -> Bool
    // Names by original, with the photo and virtual copies that show each.
    private let drawn = OSAllocatedUnfairLock(initialState: [String: [String: Set<Photo.ID>]]())
    private struct Tile: Equatable {
        let url: URL
        let turn = UUID()
        var saving = false
    }
    private let requested = OSAllocatedUnfairLock(initialState: [Photo.ID: Tile]())
    private let queue = DispatchQueue(label: "com.paulbalaji.flowstate.tiles", qos: .utility)
    package let writing = DispatchGroup()

    package init(folder: URL, alone: @escaping @Sendable () -> Bool) {
        self.folder = folder
        isAlone = alone
    }

    // An older flowstate still reads the earlier names.
    package static let alone: @Sendable () -> Bool = {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.paulbalaji.flowstate")
            .allSatisfy { $0.processIdentifier == getpid() }
    }

    package func write(_ data: Data, to url: URL) throws {
        let name = url.lastPathComponent
        if name.contains(".none.grid_edits_") {
            try Self.saveExtra(data, named: name, in: folder, raw: false)
        } else {
            try data.write(to: url, options: .atomic)
        }
        let exact = name.replacingOccurrences(of: ".quick_", with: ".")
        let prior = exact.replacingOccurrences(of: ".raw3.", with: ".raw2.")
        var replaced = [prior.replacingOccurrences(of: ".raw2.", with: ".raw.")]
        if prior != exact { replaced.append(prior) }
        if name == exact { replaced.append(name.replacingOccurrences(of: ".none.raw_", with: ".none.quick_raw_")) }
        remove(replaced.filter { $0 != name })
    }

    func request(_ url: URL?, for id: Photo.ID) {
        requested.withLock {
            if $0[id]?.url != url { $0[id] = url.map { Tile(url: $0) } }
        }
    }

    // A new render replaces the file. Undo and virtual copies restore only
    // missing files, reusing the exact JPEG when the tile already has one.
    func keep(_ tile: Imaging.Preview, at url: URL, for photo: Photo, encode: @escaping @Sendable (CGImage) throws -> Data) {
        guard let jpeg = tile.jpeg else { return }
        let drawn = tile.finish == .drawn
        let turn = requested.withLock { tiles -> Tile? in
            guard var turn = tiles[photo.id], turn.url == url, !turn.saving else { return nil }
            turn.saving = drawn
            tiles[photo.id] = turn
            return turn
        }
        guard let turn else { return }
        writing.enter()
        let delay = jpeg.withLock { $0 == nil ? 600 : 0 }
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [self] in
            defer { writing.leave() }
            func current() -> Bool { requested.withLock { $0[photo.id] == turn } }
            guard current() else { return }
            defer {
                if drawn {
                    requested.withLock { if $0[photo.id] == turn { $0[photo.id]?.saving = false } }
                }
            }
            autoreleasepool {
                let bytes = jpeg.withLock { $0 }
                let new = (drawn && bytes == nil) || !Imaging.exists(url)
                if new {
                    guard let data = bytes ?? (try? encode(tile.image)), current(),
                          (try? write(data, to: url)) != nil else { return }
                    jpeg.withLock { $0 = data }
                }
                if current() { show(url, for: photo, new: new) }
            }
        }
    }

    /// What was drawn here of a file that is in the Trash now.
    func forget(_ digest: String) { remove(drawn.withLock { $0.removeValue(forKey: digest).map { Array($0.keys) } ?? [] }) }

    func drew(_ digest: String) -> Bool { drawn.withLock { $0[digest] != nil } }

    // Call once the file is there. The one this photo showed before can go. Grid's finished
    // picture and the RAW one it was drawn from don't replace each other.
    func show(_ url: URL, for photo: Photo, new: Bool = false, replacing: Bool = true) {
        let name = url.lastPathComponent
        remove(drawn.withLock { drawn in
            var names = drawn[photo.digest] ?? [:], unused = [String]()
            for other in names.keys where replacing && other != name && Self.isTile(other) == Self.isTile(name) && names[other]?.remove(photo.id) != nil && names[other]?.isEmpty == true {
                names[other] = nil
                unused.append(other)
            }
            if new || names[name] != nil { names[name, default: []].insert(photo.id) }
            drawn[photo.digest] = names.isEmpty ? nil : names
            return unused
        })
    }

    private static func isTile(_ name: String) -> Bool { name.contains(".none.grid") }

    // Only names this app gives, only plain files, and never through a link.
    private func remove(_ names: [String]) {
        let pattern = #"^[0-9a-f]{64}-v[0-9]+\.(raw[23]?\.none\.((quick_)?raw_[0-9a-f]{64}|(grid_)?edits_[0-9a-f]{32}|grid)|linear\.none\.grid_edits_[0-9a-f]{32})\.jpg$"#
        let names = names.filter { $0.range(of: pattern, options: .regularExpression) != nil }
        guard !names.isEmpty, isAlone() else { return }
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return }
        defer { close(directory) }
        for name in names {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            unlinkat(directory, name, 0)
        }
    }
}

// Count only editable RAW frames and finished Grid edits. The original
// thumbnails and Loupe pictures may be all that's left of an offline shoot.
extension SavedPreviews {
    private static let space = OSAllocatedUnfairLock(initialState: (folder: Optional<URL>.none, bytes: 0))

    static func saveExtra(_ data: Data, named name: String, in folder: URL, raw: Bool) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(folder.path, flags)
        guard root >= 0 else { throw POSIXError(.ENOENT) }
        defer { close(root) }
        if raw { mkdirat(root, "Reductions", 0o700) }
        let frames = openat(root, "Reductions", flags)
        defer { if frames >= 0 { close(frames) } }
        let directory = raw ? frames : root
        guard directory >= 0 else { throw POSIXError(.ENOENT) }
        let temporary = "." + UUID().uuidString
        let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { _ = unlinkat(directory, temporary, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        try space.withLock { estimate in
            var disk = statfs()
            guard fstatfs(directory, &disk) == 0 else { throw POSIXError(.EIO) }
            let limit = min(5_000_000_000, Int(disk.f_bavail) * Int(disk.f_bsize) / 10)
            guard renameat(directory, temporary, directory, name) == 0 else { throw POSIXError(.EIO) }
            // Replacements and deletions only overestimate. Scan on first
            // write and at the limit, not for every tile of a large project.
            estimate.bytes += data.count
            if estimate.folder == folder, estimate.bytes <= limit { return }
            let bytes = try trim(folder, root: root, frames: frames, limit: limit, raw: raw)
            estimate = (folder, bytes)
        }
    }

    private static func trim(_ folder: URL, root: Int32, frames: Int32, limit: Int, raw: Bool) throws -> Int {
        var total = 0, files = [(directory: Int32, name: String, date: timespec, size: Int)]()
        func count(_ url: URL, _ directory: Int32, _ pattern: String) throws {
            let match = try NSRegularExpression(pattern: pattern)
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                var info = stat()
                guard match.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) != nil,
                      fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFREG else { continue }
                total += Int(info.st_size)
                files.append((directory, name, info.st_mtimespec, Int(info.st_size)))
            }
        }
        try count(folder, root, #"^[0-9a-f]{64}-v[0-9]+\.(raw[23]?|linear)\.none\.grid_edits_[0-9a-f]{32}\.jpg\z"#)
        if frames >= 0 {
            try count(folder.appending(path: "Reductions"), frames, #"^[0-9a-fA-F]{64}\.frame\z"#)
        }
        guard total > limit else { return total }
        files.sort { ($0.date.tv_sec, $0.date.tv_nsec) < ($1.date.tv_sec, $1.date.tv_nsec) }
        for entry in files {
            // At 5 GB a single RAW preview can fill the usual 5 MB reserve.
            // Batch those evictions without making extra room at the cost of Grid tiles.
            let target = limit - limit / (raw && entry.directory == frames ? 50 : 1000)
            if total <= limit && total - entry.size < target { break }
            if unlinkat(entry.directory, entry.name, 0) == 0 { total -= entry.size }
        }
        return total
    }
}
