import Darwin
import Foundation
import GrainZig

/// Delete in 1.0. An earlier app can leave another file at any time.
/// No preference marks the move as done. Only the file itself matters.
package enum EarlierProject {
    static let name = "Catalogue.sqlite"

    package static func exists(in home: URL) -> Bool {
        var info = stat()
        return lstat(home.appending(path: name).path, &info) == 0 || errno != ENOENT
    }

    @concurrent package static func move(_ list: ProjectList, to folder: URL) async throws -> ProjectList {
        let source = list.folder.deletingLastPathComponent().appending(path: name)
        do {
            return try convert(source, list, folder)
        } catch {
            throw Failure("Couldn’t move \(name). \(error.localizedDescription)")
        }
    }

    private static func convert(_ source: URL, _ list: ProjectList, _ folder: URL) throws -> ProjectList {
        let manager = FileManager.default
        let changed = Failure("The file changed during the copy. Try again.")
        let busy = Failure("Quit the other copy of flowstate and try again.")
        guard ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] != nil || SavedPreviews.alone() else { throw busy }
        let fd = open(source.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        // Covers SQLite's locking bytes. Closing another descriptor for the same
        // file would release this lock, so copy from the locked descriptor.
        guard lockf(fd, F_TLOCK, 0) == 0 else { throw busy }
        let original = try FileStamp(descriptor: fd)
        guard try FileStamp(source) == original else { throw changed }
        let sidecars = ["-journal", "-wal", "-shm"].map { URL(fileURLWithPath: source.path + $0) }
        func sidecarStamps() throws -> [FileStamp?] {
            try sidecars.map { file in
                var info = stat()
                if lstat(file.path, &info) != 0, errno == ENOENT { return nil }
                guard info.st_mode & S_IFMT == S_IFREG else { throw Failure("Cannot read \(file.lastPathComponent).") }
                return FileStamp(info)
            }
        }
        let stamps = try sidecarStamps()
        let previous = list.records.first { $0.file.lastPathComponent == name }?.id
        var list = list
        if original.size != 0 || stamps.contains(where: { $0 != nil }) {
            // SQLite may have to roll back a save before it can even read.
            // Give it a private copy and let it rebuild the shared memory.
            let stage = folder.appending(path: ".\(UUID().uuidString)")
            try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: stage) }
            let input = stage.appending(path: name), copy = stage.appending(path: "Photos.flowstate")
            let output = open(input.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(output) }
            guard fcopyfile(fd, output, nil, UInt32(COPYFILE_DATA)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            for (file, stamp) in zip(sidecars, stamps).prefix(2) where stamp != nil {
                try manager.copyItem(at: file, to: stage.appending(path: file.lastPathComponent))
            }
            try Catalogue.snapshot(from: input, project: false, to: copy)
            if !sg_catalogue_untouched(copy.path) {
                let project = try available("Photos", in: folder)
                let backup = try available(project.deletingPathExtension().lastPathComponent + " Backup", in: folder)
                let saved = stage.appending(path: "Backup.flowstate")
                try manager.copyItem(at: copy, to: saved)
                try Task.checkCancellation()
                guard try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
                try Catalogue.publishProject(copy, to: project)
                try list.replace(previous, with: project)
                try Catalogue.publishProject(saved, to: backup)
            } else { try list.replace(previous, with: nil) }
        } else { try list.replace(previous, with: nil) }
        guard try FileStamp(source) == original, try sidecarStamps() == stamps else { throw changed }
        if stamps.contains(where: { $0 != nil }) {
            // macOS SQLite uses its own descriptor locks. Hand over only
            // after both checked copies are in place.
            guard lseek(fd, 0, SEEK_SET) == 0, lockf(fd, F_ULOCK, 0) == 0,
                  try FileStamp(source) == original, try sidecarStamps() == stamps,
                  sg_catalogue_retire(source.path) else { throw Failure("Couldn’t finish saving changes to the earlier file.") }
        } else if unlink(source.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return list
    }

    private static func available(_ name: String, in folder: URL) throws -> URL {
        var index = 1
        while true {
            let file = folder.appending(component: name + (index == 1 ? "" : " \(index)") + ".flowstate")
            var info = stat()
            if lstat(file.path, &info) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return file
            }
            index += 1
        }
    }
}
