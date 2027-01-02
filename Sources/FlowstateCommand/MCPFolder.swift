import Darwin
import Foundation
import Grain

/// Names from the directory or the fixed outputs are a single component.
/// Opening and publishing relative to the live descriptor keeps the boundary
/// even if somebody replaces the folder's path while a render is running.
final class MCPFolder: Sendable {
    struct Entry {
        let name: String
        let stamp: FileStamp
    }

    let url: URL
    private let fd: Int32
    private let device: dev_t
    private let inode: ino_t

    init(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("Choose an existing local directory for \(url.path).") }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            throw Failure("Choose a local folder.")
        }
        (self.url, self.fd, device, inode) = (url, fd, info.st_dev, info.st_ino)
    }

    deinit { close(fd) }

    func sameDirectory(as other: MCPFolder) -> Bool { device == other.device && inode == other.inode }

    private func component(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    func list() throws -> [Entry] {
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard copy >= 0 else { throw Failure("Cannot read the photos folder.") }
        guard let directory = fdopendir(copy) else {
            close(copy)
            throw Failure("Cannot list the photos folder.")
        }
        defer { closedir(directory) }
        var entries = [Entry]()
        for _ in 0..<10_000 {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw Failure("Cannot list the photos folder.") }
                return entries.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
            }
            let length = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) { name in
                name.withMemoryRebound(to: CChar.self, capacity: length) { String(validatingUTF8: $0) }
            }
            guard let name, component(name), !name.hasPrefix("."),
                  Imaging.extensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased()) else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            entries.append(Entry(name: name, stamp: FileStamp(info)))
            if entries.count > 2_000 { break }
        }
        throw Failure("Choose a folder with at most 2,000 photos and fewer than 10,000 entries.")
    }

    func open(_ name: String) throws -> FileHandle {
        guard component(name) else { throw Failure("Invalid photo reference.") }
        let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Failure("The photo is missing or no longer a regular file.") }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0 else {
            close(input)
            throw Failure("The photo needs a local regular file.")
        }
        return FileHandle(fileDescriptor: input, closeOnDealloc: true)
    }

    func write(_ data: Data, stem: String, suffix: String, number: Bool) throws -> String {
        let name = stem + "." + suffix
        guard component(name) else { throw Failure("Invalid output name.") }
        let names = (1...(number ? 1000 : 1)).map { index in
            index == 1 ? name : "\(stem)-\(index).\(suffix)"
        }
        do { return try Imaging.publish(data, in: fd, names: names) }
        catch is CancellationError { throw CancellationError() }
        catch let issue as POSIXError where issue.code == .EEXIST {
            throw Failure("The output name is already in use.")
        } catch {
            if let full = Imaging.fullDestination(error) { throw full }
            throw Failure("Cannot publish in the export folder.")
        }
    }
}
