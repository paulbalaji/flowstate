import Darwin
import Foundation
import GrainZig

extension Catalogue {
    private static let moved = Failure("The open project was moved or replaced. Check the file before backing up.")

    @MainActor package func backup(to destination: URL) async throws {
        guard let identity = openedIdentity else { throw Self.moved }
        try await Self.copyCatalogue(from: file, to: destination, identity: identity)
    }

    /// A project from the list, found at `file`. Only reads it.
    @concurrent package static func backup(_ record: ProjectRecord, at file: URL, to destination: URL) async throws {
        guard let identity = try FileStamp(file)?.identity, record.matches(ProjectIdentity(at: file)) else { throw Failure("The project file wasn’t found.") }
        try snapshot(from: file, to: destination, identity: identity)
    }

    @concurrent private static func copyCatalogue(from source: URL, to destination: URL, identity: FileStamp.Identity) async throws {
        guard try FileStamp(source)?.identity == identity else { throw moved }
        try snapshot(from: source, to: destination, identity: identity)
    }

    package static func restore(from source: URL, to destination: URL) async throws {
        try snapshot(from: source, to: destination)
    }

    func backupBeforeUpdate(to version: Int) throws -> URL {
        guard let identity = try FileStamp(file)?.identity, atOriginalPath else { throw Self.moved }
        let base = file.deletingPathExtension().lastPathComponent
        let directory = file.deletingLastPathComponent()
        let prefix = "\(base) before v\(version) "
        let candidates = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in candidates where name.hasPrefix(prefix) && name.hasSuffix(".flowstate") {
            let prior = directory.appending(path: name)
            var info = stat()
            guard lstat(prior.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let stamp = try? FileStamp(prior), !stamp.placeholder, stamp.identity != identity,
                  sg_catalogue_matches_backup(file.path, prior.path),
                  (try? FileStamp(prior)) == stamp else { continue }
            guard try FileStamp(file)?.identity == identity, atOriginalPath else { throw Self.moved }
            return prior
        }
        let date = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let name = "\(prefix)\(date) \(UUID().uuidString.prefix(8)).flowstate"
        let destination = directory.appending(path: name)
        try Self.snapshot(from: file, to: destination, identity: identity, verified: true)
        return destination
    }

    // Use a separate SQLite reader. The open catalogue stays on its own actor.
    static func snapshot(from source: URL, to destination: URL,
                         identity: FileStamp.Identity? = nil, verified: Bool = false) throws {
        try Task.checkCancellation()
        guard source.isFileURL, destination.isFileURL, destination.pathExtension.lowercased() == "flowstate" else {
            throw Failure("Choose a new .flowstate project file.")
        }
        let manager = FileManager.default
        let stage = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }
        let copy = stage.appending(path: "Copy.flowstate")
        try sqliteCopy(from: source, project: true, to: copy, identity: identity)
        try Task.checkCancellation()
        // SQLite integrity does not imply readable edits. Decode the staged
        // records without rewriting them, preserving unknown fields.
        if !verified { try Catalogue.project(copy, cache: stage).verifyBackupRecords() }
        try Task.checkCancellation()
        try publishProject(copy, to: destination)
    }

    /// Both callers supply a private directory. SQLite copies every page and checks the result.
    static func sqliteCopy(from source: URL, project: Bool, to copy: URL, identity: FileStamp.Identity? = nil) throws {
        try Data().write(to: copy, options: .withoutOverwriting)
        // Foundation can abbreviate /private/var to /var, which SQLite's
        // no-follow open rejects. Resolve the parent before opening the file.
        guard let directory = realpath(copy.deletingLastPathComponent().path, nil) else { throw Failure("Cannot access the destination folder.") }
        defer { free(directory) }
        let path = String(cString: directory) + "/" + copy.lastPathComponent
        let result = sg_catalogue_backup(source.path, project, path)
        if result == -2 { throw moved }
        if let identity, try FileStamp(source)?.identity != identity { throw moved }
        guard result == 0 else {
            throw Failure("Could not copy and verify the project. Check the source and available space.")
        }
    }

    package static func publishProject(_ staged: URL, to destination: URL) throws {
        // A leftover journal can be replayed against a new project at this path.
        for suffix in ["-journal", "-wal", "-shm"] {
            var info = stat()
            guard lstat(destination.path + suffix, &info) != 0, errno == ENOENT else {
                throw Failure("A project recovery file already exists here. Choose a new name.")
            }
        }
        do { try Imaging.publishExclusive(staged.path, to: destination.path) }
        catch POSIXError.EEXIST { throw Failure("This file already exists. Choose a new name.") }
        catch { throw Failure("Could not save the project. Choose a different location.") }
    }
}
