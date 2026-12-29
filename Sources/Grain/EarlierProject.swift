import Darwin
import Foundation
import GrainZig

/// Delete in 1.0. An earlier app can leave another file at any time.
/// No preference marks the move as done. Only the file itself matters.
package enum EarlierProject {
    static let name = "Catalogue.sqlite"
    private static let staging = ".flowstate-move-"
    private static let suffixes = ["-journal", "-wal", "-shm"]

    /// Checks stop or hold the move here, on the worker.
    package enum Step { case copied, published, backedUp, listed, unlocked }
    @TaskLocal package static var reached: @Sendable (Step) -> Void = { _ in }

    package static func exists(in home: URL) -> Bool {
        var info = stat()
        return lstat(home.appending(path: name).path, &info) == 0 || errno != ENOENT
    }

    @concurrent package static func move(_ list: ProjectList, to folder: URL,
                                         flush: @Sendable (Int32) throws -> Void = Imaging.flush) async throws -> ProjectList {
        let source = list.folder.deletingLastPathComponent().appending(path: name)
        do { return try convert(source, list, folder, flush) }
        catch { throw Failure("Couldn’t move \(name) to \(folder.lastPathComponent). \(error.localizedDescription)") }
    }

    private static func convert(_ source: URL, _ list: ProjectList, _ folder: URL, _ flush: (Int32) throws -> Void) throws -> ProjectList {
        let manager = FileManager.default
        let changed = Failure("The file changed during the copy. Try again.")
        let busy = Failure("Quit the other copy of flowstate and try again.")
        guard ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil || SavedPreviews.alone() else { throw busy }
        let real = source.resolvingSymlinksInPath()
        var link = stat()
        guard lstat(source.path, &link) == 0 else { throw changed }
        let linked = link.st_mode & S_IFMT == S_IFLNK
        let writing = open(real.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let fd = writing >= 0 ? writing : open(real.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        // Covers SQLite's locking bytes. Closing another descriptor for the same
        // file would release this lock, so copy from the locked descriptor.
        guard writing < 0 || lockf(fd, F_TLOCK, 0) == 0 else { throw busy }
        let original = try FileStamp(descriptor: fd)
        let sidecars = suffixes.map { URL(fileURLWithPath: real.path + $0) }
        func sidecarStamps() throws -> [FileStamp?] {
            try sidecars.map { file in
                var info = stat()
                if lstat(file.path, &info) != 0, errno == ENOENT { return nil }
                guard info.st_mode & S_IFMT == S_IFREG else { throw Failure("Cannot read \(file.lastPathComponent).") }
                return FileStamp(info)
            }
        }
        let stamps = try sidecarStamps()
        var list = list
        let files = try manager.contentsOfDirectory(atPath: folder.path)
        // Only our private staging directories, never an arbitrary hidden UUID or a link.
        for file in files where file.hasPrefix(staging) && UUID(uuidString: String(file.dropFirst(staging.count))) != nil {
            let stage = folder.appending(component: file)
            if list.publishing == nil, let project = interruptedMove(stage, files: files, list: list) {
                try list.willPublish(project)
            }
            clear(stage)
        }
        if original.size != 0 || stamps.contains(where: { $0 != nil }) {
            // Let SQLite recover in private. Its backup copies every page and runs integrity_check.
            // Warnings about individual edits belong to the photo when the project opens.
            let stage = folder.appending(component: staging + UUID().uuidString)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { clear(stage) }
            let input = stage.appending(path: name), copy = stage.appending(path: "Copy.flowstate")
            // SQLite needs write access to its private journal even if the original is read-only.
            func stageFile(_ descriptor: Int32, at file: URL) throws {
                let output = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { close(output) }
                guard fcopyfile(descriptor, output, nil, UInt32(COPYFILE_DATA)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            try stageFile(fd, at: input)
            for i in 0..<2 where stamps[i] != nil {
                let journal = open(sidecars[i].path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard journal >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { close(journal) }
                try stageFile(journal, at: stage.appending(path: name + suffixes[i]))
            }
            try Catalogue.sqliteCopy(from: input, project: false, to: copy)
            reached(.copied)
            guard try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
            if !sg_catalogue_untouched(copy.path) {
                func identical(_ item: String) -> Bool {
                    let file = folder.appending(component: item)
                    var info = stat()
                    return lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && !FileStamp(info).placeholder
                        && !Catalogue.needsRecovery(file) && manager.contentsEqual(atPath: copy.path, andPath: file.path)
                }
                // The backup still matches after the project is edited or renamed.
                let backup = files.first { $0.wholeMatch(of: /Photos( [0-9]+)? Backup( [0-9]+)?\.flowstate/) != nil && identical($0) }
                // A restored catalogue can have its backup but no project. Follow
                // the bookmark first so a rename never creates a second copy.
                let prior = list.records.first {
                    $0.file.deletingLastPathComponent().path == folder.path && backup?.hasPrefix($0.name + " Backup") == true
                }
                let place = prior.map { ProjectList.look(for: $0) }
                var saved = [list.file]
                if let backup { saved.append(folder.appending(component: backup)) }
                // Identical bytes alone could be a copy someone else made. Once listing
                // succeeds, removing the project from the list must also survive a retry.
                if list.hasEarlier || backup == nil || place == .missing || list.publishing != nil {
                    let found = list.publishing.flatMap { identity in
                        files.first {
                            $0.wholeMatch(of: /Photos( [0-9]+)?\.flowstate/) != nil &&
                                ProjectIdentity(at: folder.appending(component: $0)) == identity && identical($0)
                        }
                    }
                    let project = try found.map { folder.appending(component: $0) } ?? publish(copy, as: "Photos", in: folder) {
                        try list.willPublish($0)
                    }
                    reached(.published)
                    saved.append(project)
                    if backup == nil { saved.append(try publish(copy, as: project.deletingPathExtension().lastPathComponent + " Backup", in: folder)) }
                    reached(.backedUp)
                    try list.replaceEarlier(with: project, replacing: place == .missing ? prior?.id : nil)
                    reached(.listed)
                } else if case .ready(let project, _) = place { saved.append(project) }
                // Rename makes the names visible. Flush their contents and directory
                // entries before retirement, including on a retry after a failed flush.
                do {
                    // Pictures or the home folder can be a link. Resolve the
                    // folder, but never follow a replacement link at the file.
                    for url in saved {
                        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
                        let file = try FolderDiscovery.openLocal(parent.appending(component: url.lastPathComponent))
                        defer { try? file.close() }
                        try flush(file.fileDescriptor)
                    }
                    for url in Set(saved.map { $0.deletingLastPathComponent() }) {
                        let directory = try FolderDiscovery.openLocal(url.resolvingSymlinksInPath(), directory: true)
                        defer { try? directory.close() }
                        do { try flush(directory.fileDescriptor) }
                        catch POSIXError.EINVAL, POSIXError.ENOTSUP {} // Some drives can only flush files.
                    }
                } catch { return list }
            } else { try list.replaceEarlier(with: nil) }
        } else { try list.replaceEarlier(with: nil) }
        // A read-only source may stay. The checked project and backup already count.
        guard linked || writing >= 0 else { return list }
        guard try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
        let expected = linked ? FileStamp(link) : original
        if !linked, stamps.contains(where: { $0 != nil }) {
            // Fold the WAL into the database before separating their names, even across a crash.
            guard lseek(fd, 0, SEEK_SET) == 0, lockf(fd, F_ULOCK, 0) == 0,
                  sg_catalogue_consolidate(source.path) else { throw busy }
            reached(.unlocked)
            guard lockf(fd, F_TLOCK, 0) == 0 else { throw busy }
            // SQLite released the lock. A restore could have changed the same file.
            // A checkpoint can change it too. Verify that copy again on the next start.
            guard !original.coarseTimes, try FileStamp(descriptor: fd) == original else { return list }
            guard try FileStamp(source) == expected else { throw changed }
            // SQLite can leave cold journals behind. Only remove ones we copied.
            for (i, stamp) in try sidecarStamps().enumerated() {
                guard let stamp else { continue }
                guard stamp == stamps[i] else { throw changed }
                try retire(sidecars[i], stamp)
            }
        }
        try retire(source, expected)
        return list
    }

    // A restore can replace the file even after the last check. Take the name away
    // first, then check the file we actually took. Renaming changes ctime.
    private static func retire(_ file: URL, _ expected: FileStamp) throws {
        let held = file.deletingLastPathComponent().appending(component: "Recovered " + UUID().uuidString + " " + file.lastPathComponent)
        try Imaging.publishExclusive(file.path, to: held.path)
        var info = stat()
        let found = lstat(held.path, &info) == 0 ? FileStamp(info) : nil
        guard let found, found.identity == expected.identity, found.size == expected.size,
              found.seconds == expected.seconds, found.nanos == expected.nanos else {
            do { try Imaging.publishExclusive(held.path, to: file.path) }
            catch { throw Failure("The file changed. Check “\(held.lastPathComponent)” beside it.") }
            throw Failure("The file changed during the copy. Try again.")
        }
        unlink(held.path)
    }

    // 0.9.0 left no identity. Its private SQLite copy and the published file share the exact write time.
    // A later list can mean removal, and a later file change can mean replacement. Never guess on coarse clocks.
    private static func interruptedMove(_ stage: URL, files: [String], list: ProjectList) -> URL? {
        let fd = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        let end = FileStamp(info)
        guard !end.coarseTimes,
              fstatat(fd, "Copy.flowstate", &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let copy = FileStamp(info), published = (end.seconds, end.nanos)
        if let saved = try? FileStamp(list.file), (saved.seconds, saved.nanos) >= published { return nil }
        let matches = files.compactMap { name -> URL? in
            guard name.wholeMatch(of: /Photos( [0-9]+)?\.flowstate/) != nil else { return nil }
            let file = stage.deletingLastPathComponent().appending(component: name)
            var candidate = stat()
            guard lstat(file.path, &candidate) == 0, candidate.st_mode & S_IFMT == S_IFREG else { return nil }
            let item = FileStamp(candidate)
            guard (item.seconds, item.nanos) == (copy.seconds, copy.nanos),
                  (item.changeSeconds, item.changeNanos) <= published else { return nil }
            return file
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func clear(_ stage: URL) {
        let fd = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        for file in [name, "Copy.flowstate", "Publish.flowstate"] {
            for suffix in [""] + suffixes { unlinkat(fd, file + suffix, 0) }
        }
        rmdir(stage.path) // Only if empty.
    }

    private static func publish(_ copy: URL, as name: String, in folder: URL,
                                before: (URL) throws -> Void = { _ in }) throws -> URL {
        var index = 1
        while true {
            let file = folder.appending(component: name + (index == 1 ? "" : " \(index)") + ".flowstate")
            var info = stat()
            if lstat(file.path, &info) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if !Catalogue.needsRecovery(file) {
                    let staged = copy.deletingLastPathComponent().appending(path: "Publish.flowstate")
                    try FileManager.default.copyItem(at: copy, to: staged)
                    try before(staged)
                    try Catalogue.publishProject(staged, to: file)
                    return file
                }
            }
            index += 1
        }
    }
}
