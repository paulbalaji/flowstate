import AppKit
import os

// Writes preview files and removes the ones they replace. Projects share the
// folder, and one can be on a drive that is offline now. So only two kinds go:
// the same picture under an earlier name, and one that an edit since this
// catalogue opened drew and replaced.
package final class SavedPreviews: Sendable {
    package let folder: URL
    private let isAlone: @Sendable () -> Bool
    // Names by original, with the photo and virtual copies that show each.
    private let drawn = OSAllocatedUnfairLock(initialState: [String: [String: Set<Photo.ID>]]())
    private let turns = OSAllocatedUnfairLock(initialState: [Photo.ID: Int]())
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
        try data.write(to: url, options: .atomic)
        let name = url.lastPathComponent
        let exact = name.replacingOccurrences(of: ".quick_", with: ".")
        var replaced = [exact.replacingOccurrences(of: ".raw2.", with: ".raw.")]
        if name == exact { replaced.append(name.replacingOccurrences(of: ".none.raw_", with: ".none.quick_raw_")) }
        remove(replaced.filter { $0 != name })
    }

    // A slider leaves only the picture it stops at. One at a time and behind everything
    // else, so a slow or full disk holds nothing up. A picture that isn't saved is drawn again.
    func keep(_ tile: CGImage, at url: URL, for photo: Photo, drawn: Bool, encode: @escaping @Sendable (CGImage) throws -> Data) {
        let turn = turns.withLock { turns in
            turns[photo.id, default: 0] += 1
            return turns[photo.id]
        }
        writing.enter()
        queue.asyncAfter(deadline: .now() + .milliseconds(600)) { [self] in
            defer { writing.leave() }
            guard turns.withLock({ $0[photo.id] == turn }) else { return }
            autoreleasepool {
                let new = drawn || !FileManager.default.fileExists(atPath: url.path)
                guard !new || (try? write(encode(tile), to: url)) != nil else { return }
                show(url, for: photo, new: new)
            }
        }
    }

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
        let pattern = #"^[0-9a-f]{64}-v[0-9]+\.(raw2?\.none\.((quick_)?raw_[0-9a-f]{64}|(grid_)?edits_[0-9a-f]{32}|grid)|linear\.none\.grid_edits_[0-9a-f]{32})\.jpg$"#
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
