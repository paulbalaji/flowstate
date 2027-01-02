import Darwin
import Foundation

// Import and export hold the chosen folder across confirmation and retries.
// Dismissing a dialogue can release the last reference on the main thread.
final class DestinationDirectory: Sendable {
    let handle: FileHandle
    var fileDescriptor: Int32 { handle.fileDescriptor }

    // An export that waits for an answer must not stop the drive from ejecting.
    init(_ folder: URL, ejectable: Bool = false) throws {
        handle = try FolderDiscovery.openLocal(folder, directory: true, ejectable: ejectable)
    }

    // Keep the drive in use while files are being written.
    func hold() -> FileHandle? {
        let fd = openat(fileDescriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        return fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // Ejecting a drive leaves this handle dead even after the same drive returns.
    // A folder that was only moved or swapped keeps its handle and still fails the check below.
    func reconnected(at location: WriteLocation) -> DestinationDirectory {
        var info = stat()
        guard fstat(fileDescriptor, &info) != 0, location.reconnected else { return self }
        return (try? DestinationDirectory(location.folder, ejectable: true)) ?? self
    }

    deinit {
        if Thread.isMainThread {
            DispatchQueue.global(qos: .utility).async { [handle] in try? handle.close() }
        }
    }

    @discardableResult
    func checkDirectory(_ folder: URL, during operation: String) throws -> dev_t {
        var opened = stat(), current = stat()
        let available = fstat(fileDescriptor, &opened) == 0 && lstat(folder.path, &current) == 0
        guard available, opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            if operation == "export", !available || opened.st_dev != current.st_dev {
                throw Failure("The destination folder is no longer available. Start the export again.")
            }
            throw Failure("The destination changed during \(operation).")
        }
        return opened.st_dev
    }
}

/// A file that this app has just put in place. Stop can take it back.
package struct PublishedFile: Sendable {
    package let url: URL
    package let written: Photo.Written
    private let folder: DestinationDirectory
    private let stamp: FileStamp?

    /// Keep the file open across its rename. FAT only gives it a lasting number then.
    init(_ url: URL, in folder: DestinationDirectory, descriptor: Int32, written: Photo.Written) {
        (self.url, self.folder, self.written) = (url, folder, written)
        stamp = try? FileStamp(descriptor: descriptor)
    }

    /// Where the file is afterwards. `unknown` if nobody can look, as without its drive, or finds another file under its name.
    package enum Place { case trashed, left, gone, unknown }

    /// To the Trash and never deleted, as another app may have changed it since in a way
    /// that only its bytes show. What is clearly another file stays.
    @concurrent package nonisolated func takeBack() async -> Place {
        PhotoBudget.asking(url)
        var info = stat()
        if lstat(url.path, &info) == 0, let stamp, case let found = FileStamp(info), found.identity == stamp.identity, found.size == stamp.size,
           abs(found.seconds - stamp.seconds) <= 2, (try? Imaging.moveToTrash(url)) != nil { return .trashed }
        if fstatat(folder.fileDescriptor, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 { return FileStamp(info).identity == stamp?.identity ? .left : .unknown }
        return errno == ENOENT ? .gone : .unknown
    }
}

extension Imaging {
    package static func fullDestination(_ error: Error) -> Failure? {
        guard [ENOSPC, EDQUOT].contains(WriteLocation.writeCode(error)) else { return nil }
        return Failure("The destination drive is full. Free up space and try again. No partial file was saved.")
    }

    /// The only way to the Trash. FLOWSTATE_HOME has one of its own, so no check can reach the real one.
    package static func moveToTrash(_ url: URL) throws {
        let manager = FileManager.default
        guard let home = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"], !home.isEmpty else {
            guard Bundle.main.bundleIdentifier == "com.paulbalaji.flowstate" else {
                print("FAIL Checks cannot use the real Trash. Set FLOWSTATE_HOME.")
                exit(1)
            }
            return try manager.trashItem(at: url, resultingItemURL: nil)
        }
        let trash = URL(fileURLWithPath: home).appending(path: "Trash"), stem = url.deletingPathExtension().lastPathComponent
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        var place = trash.appending(path: url.lastPathComponent), number = 1
        while manager.fileExists(atPath: place.path) {
            number += 1
            place = trash.appending(path: try numbered(stem, number)).appendingPathExtension(url.pathExtension)
        }
        try manager.moveItem(at: url, to: place)
    }

    // A card copy can use names relative to its open folder. Projects may
    // instead move from a private staging folder on the same volume.
    package static func publishExclusive(_ staged: String, to destination: String, in directory: Int32 = AT_FDCWD) throws {
        // ExFAT can't delete a file under its usual name after a composed
        // accent went through the fallback below. Spell names as macOS does.
        let staged = String(cString: FileManager.default.fileSystemRepresentation(withPath: staged))
        let destination = String(cString: FileManager.default.fileSystemRepresentation(withPath: destination))
        if renameatx_np(directory, staged, directory, destination, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == ENOTSUP || code == EOPNOTSUPP else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

        // Without exclusive rename, claim the name before using plain rename.
        // Never reclaim an empty file found there, even after a crash.
        let fd = openat(directory, destination, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        func ownsReservation() -> Bool {
            var opened = stat(), named = stat()
            return fstat(fd, &opened) == 0 && fstatat(directory, destination, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
                opened.st_dev == named.st_dev && opened.st_ino == named.st_ino &&
                named.st_size == 0 && named.st_nlink == 1 && named.st_mode & S_IFMT == S_IFREG
        }
        var published = false
        defer {
            if !published && ownsReservation() { unlinkat(directory, destination, 0) }
            close(fd)
        }
        // The marker belongs to the empty reservation and goes away with it.
        guard fsetxattr(fd, "com.paulbalaji.flowstate.reservation", "1", 1, 0, XATTR_CREATE) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard ownsReservation() else { throw POSIXError(.EEXIST) }
        guard renameat(directory, staged, directory, destination) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
    }
}
