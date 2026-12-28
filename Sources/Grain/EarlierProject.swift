import Darwin
import Foundation
import GrainZig

/// Delete in 1.0. An earlier app can leave another file at any time.
/// No preference marks the move as done. Only the file itself matters.
package enum EarlierProject {
    static let name = "Catalogue.sqlite"
    private static let staging = ".flowstate-move-"
    private static let suffixes = ["-journal", "-wal", "-shm"]

    package static func exists(in home: URL) -> Bool {
        var info = stat()
        return lstat(home.appending(path: name).path, &info) == 0 || errno != ENOENT
    }

    @concurrent package static func move(_ list: ProjectList, to folder: URL) async throws -> ProjectList {
        let source = list.folder.deletingLastPathComponent().appending(path: name)
        do {
            return try convert(source, list, folder)
        } catch {
            throw Failure("Couldn’t move \(name) to \(folder.lastPathComponent). \(error.localizedDescription)")
        }
    }

    private static func convert(_ source: URL, _ list: ProjectList, _ folder: URL) throws -> ProjectList {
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
        let removable = writing >= 0 && manager.isWritableFile(atPath: source.deletingLastPathComponent().path)
        let original = try FileStamp(descriptor: fd)
        guard try FileStamp(source) == original else { throw changed }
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
            let path = folder.appending(component: file)
            clear(path)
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
            try Task.checkCancellation()
            guard try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
            if !sg_catalogue_untouched(copy.path) {
                // An earlier read-only file can outlive the move and edits to its new project.
                // Its original backup still matches, and the list identifies the edited file.
                if !removable, !list.hasEarlier {
                    for record in list.records where record.file.deletingLastPathComponent().path == folder.path {
                        guard record.name.wholeMatch(of: /Photos( [0-9]+)?/) != nil,
                              record.matches(ProjectIdentity(at: record.file)) else { continue }
                        if try identical(copy, as: record.name + " Backup", in: folder, files: files) != nil { return list }
                    }
                }
                let project = try publish(copy, as: "Photos", in: folder, files: files)
                try list.replaceEarlier(with: project)
                _ = try publish(copy, as: project.deletingPathExtension().lastPathComponent + " Backup", in: folder, files: files)
            } else { try list.replaceEarlier(with: nil) }
        } else { try list.replaceEarlier(with: nil) }
        guard try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
        // A read-only source may stay. The checked project and backup already count.
        if linked {
            var current = stat()
            if lstat(source.path, &current) == 0, FileStamp(current) == FileStamp(link) { unlink(source.path) }
        } else if removable {
            if stamps.contains(where: { $0 != nil }) {
                guard lseek(fd, 0, SEEK_SET) == 0, lockf(fd, F_ULOCK, 0) == 0,
                      try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
                _ = sg_catalogue_retire(source.path)
            } else { unlink(source.path) }
        }
        return list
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

    /// A quit can leave either file in place. Only a complete, standalone copy qualifies.
    private static func identical(_ copy: URL, as name: String, in folder: URL, files: [String]) throws -> URL? {
        for item in files where item.hasPrefix(name) && item.hasSuffix(".flowstate") {
            let number = item.dropFirst(name.count).dropLast(".flowstate".count)
            guard number.isEmpty || (number.first == " " && Int(number.dropFirst()) != nil) else { continue }
            let file = folder.appending(component: item)
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, !FileStamp(info).placeholder,
                  !Catalogue.needsRecovery(file), FileManager.default.contentsEqual(atPath: copy.path, andPath: file.path),
                  try FileStamp(file) == FileStamp(info), !Catalogue.needsRecovery(file) else { continue }
            return file
        }
        return nil
    }

    private static func publish(_ copy: URL, as name: String, in folder: URL, files: [String]) throws -> URL {
        if let existing = try identical(copy, as: name, in: folder, files: files) { return existing }
        var index = 1
        while true {
            let file = folder.appending(component: name + (index == 1 ? "" : " \(index)") + ".flowstate")
            var info = stat()
            if lstat(file.path, &info) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if !Catalogue.needsRecovery(file) {
                    let staged = copy.deletingLastPathComponent().appending(path: "Publish.flowstate")
                    try FileManager.default.copyItem(at: copy, to: staged)
                    try Catalogue.publishProject(staged, to: file)
                    return file
                }
            }
            index += 1
        }
    }
}
