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

/// A file that this app has just put in place, and the only one it may take away again.
package struct PublishedFile: Sendable {
    package let url: URL
    private let folder: DestinationDirectory
    private let stamp: FileStamp?

    /// Keep the file open across its rename. FAT only gives it a lasting number then.
    /// It's in place already, so if it can't be checked `remove` leaves it there.
    init(_ url: URL, in folder: DestinationDirectory, descriptor: Int32) {
        (self.url, self.folder) = (url, folder)
        stamp = try? FileStamp(descriptor: descriptor)
    }

    /// What `remove` knows of the file afterwards. `unknown` if nobody can look, as without its drive.
    package enum Removal { case removed, left, unknown }

    /// Something else may have taken the place of the file or its folder since, or
    /// another app may have changed it. When in doubt the file stays.
    package func remove() -> Removal {
        let name = url.lastPathComponent
        var info = stat()
        guard fstatat(folder.fileDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .removed : .unknown }
        guard info.st_mode & S_IFMT == S_IFREG, let stamp else { return .left }
        let found = FileStamp(info)
        guard found.identity == stamp.identity, found.size == stamp.size, Self.isTime((found.seconds, found.nanos), readBackFrom: (stamp.seconds, stamp.nanos)) else { return .left }
        return unlinkat(folder.fileDescriptor, name, 0) == 0 ? .removed : .left
    }

    /// A card keeps less of a time than macOS does of an open file: exFAT hundredths of
    /// a second, FAT every other second. Any other difference comes from somebody else.
    static func isTime(_ found: (seconds: Int, nanos: Int), readBackFrom ours: (seconds: Int, nanos: Int)) -> Bool {
        let hundredth = ours.nanos / 10_000_000 * 10_000_000
        return found == ours || found == (ours.seconds, hundredth) || found.nanos == 0 && found.seconds % 2 == 0 && abs(found.seconds - ours.seconds) <= 2
    }
}

extension Imaging {
    // A card copy can use names relative to its open folder. Projects may
    // instead move from a private staging folder on the same volume.
    static func publishExclusive(_ staged: String, to destination: String, in directory: Int32 = AT_FDCWD) throws {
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
