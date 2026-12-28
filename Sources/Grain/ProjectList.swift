import Darwin
import Foundation
import GrainZig
import os

/// Tells a file from any other with the same name and path.
package struct ProjectIdentity: Codable, Equatable, Sendable {
    /// Nil for the few drives without an identifier. Any of them could be the one.
    let volume: String?
    let file: String

    package init(volume: String?, file: String) { (self.volume, self.file) = (volume, file) }

    /// Nil if nothing is there. Asks the drive.
    package init?(at url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        // A new URL, because an old one remembers its first drive.
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [
            .volumeUUIDStringKey, .volumeURLForRemountingKey, .volumeURLKey, .volumeSupportsPersistentIDsKey])
        volume = values?.volumeUUIDString ?? values?.volumeURLForRemounting?.absoluteString
        // FAT and exFAT number their files anew. There the place on the drive has to do.
        if values?.volumeSupportsPersistentIDs == false, let root = values?.volume { file = String(url.path.dropFirst(root.path.count)) }
        else { file = String(info.st_ino) }
    }
}

/// What this Mac remembers about one project. Nothing of it goes into the project file.
package struct ProjectRecord: Codable, Identifiable, Equatable, Sendable {
    package let id: UUID
    /// Where the file was last seen. `find` looks for it again.
    package internal(set) var file: URL
    var bookmark: Data?
    /// Survives a move on the same drive. Nil until the file was seen for the first time.
    var identity: ProjectIdentity?
    package internal(set) var opened: Date?
    /// Nil until the project has been read once.
    package internal(set) var summary: ProjectSummary?
    /// What the saved picture shows. Nil without one.
    package internal(set) var picture: String?

    package init(_ file: URL) { (id, self.file) = (UUID(), file) }

    package var isDefault: Bool { ProjectList.isDefault(file) }
    package var name: String { isDefault ? "Default project" : file.deletingPathExtension().lastPathComponent }
    /// The name of an external drive. Nil on the startup disk.
    package var drive: String? { ProjectList.drive(of: file) }

    /// Whether what was found is this project and not another one in its place.
    package func matches(_ found: ProjectIdentity?) -> Bool {
        guard let found else { return false }
        if isDefault { return true }
        guard let identity, let volume = identity.volume else { return false }
        // The disk of this Mac only has another identifier after everything moved to a new Mac.
        return found == identity || drive == nil && found.volume != volume
    }

    /// What `find` returned. From here on only this file is the project.
    package func seen(_ file: URL, _ found: ProjectIdentity) -> ProjectRecord {
        guard !isDefault else { return self }
        var record = self
        (record.file, record.identity) = (file, found)
        return record
    }
}

package struct ProjectSummary: Codable, Equatable, Sendable {
    package let photos, picks: Int
    /// Days such as 2026:06:14.
    package let first, last: String?
    /// External drives that hold originals.
    package let drives: [String]

    /// `folders` saves looking at every photo.
    package init(_ photos: [Photo], folders: Set<URL>? = nil) {
        self.photos = photos.count
        picks = photos.reduce(0) { $0 + ($1.flag == .pick ? 1 : 0) }
        var first: String?, last: String?
        for photo in photos {
            let day = photo.displayCapture
            guard day.utf8.count >= 10, day.utf8.first != UInt8(ascii: "0") else { continue }
            if first.map({ day < $0 }) ?? true { first = day }
            if last.map({ day > $0 }) ?? true { last = day }
        }
        self.first = first.map { String($0.prefix(10)) }
        self.last = last.map { String($0.prefix(10)) }
        drives = Set((folders ?? Set(photos.map(\.url))).compactMap(ProjectList.drive)).sorted()
    }
}

package enum ProjectPlace: Equatable, Sendable {
    case ready(URL, ProjectIdentity), disconnected, missing
    /// The drive is there but doesn't answer.
    case stalled
}

/// The projects on this Mac, the last one opened first. Kept in one file in flowstate's own folder.
package struct ProjectList {
    private struct Saved: Codable {
        /// Set while a project opens. Still set at the next start, that project never got as far as Library.
        var opening: UUID?
        /// The Default catalogue was taken off the list although it has photos.
        var hidesDefault: Bool?
        var projects: [ProjectRecord]
    }

    package let folder: URL
    package let defaultFile: URL
    private var saved: Saved
    package var records: [ProjectRecord] { saved.projects }
    package var hidesDefault: Bool { saved.hidesDefault == true }
    private var file: URL { folder.appending(path: "list.json") }

    package static let defaultName = "Project.sqlite"
    private static let previousName = "Catalogue.sqlite"

    /// Before the list, a preview reader or a Finder request can open the file.
    package static func moveDefault(in home: URL, alone: () -> Bool = SavedPreviews.alone) throws {
        let failed = Failure("Couldn’t update the Default project. Quit any other copy of flowstate and check write permissions and free space before trying again.")
        let busy = Failure("Quit the other copy of flowstate before updating the Default project.")
        func exists(_ path: String) throws -> Bool {
            var info = stat()
            if lstat(path, &info) == 0 { return true }
            guard errno == ENOENT else { throw failed }
            return false
        }
        guard try !exists(home.appending(path: defaultName).path), try exists(home.appending(path: previousName).path) else { return }
        // Foundation can shorten /private/var to /var, which SQLite refuses with NOFOLLOW.
        guard let resolved = realpath(home.path, nil) else { throw failed }
        defer { free(resolved) }
        let folder = String(cString: resolved)
        let old = folder + "/" + previousName, file = folder + "/" + defaultName
        let directory = open(resolved, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failed }
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw busy }
        guard try !exists(file) else { return }
        guard alone() else { throw busy }
        for suffix in ["-wal", "-shm", "-journal"] where try exists(file + suffix) {
            throw Failure("A recovery file is already beside the Default project. Keep both files and check your backup.")
        }
        guard sg_catalogue_move_default(old, file) else { throw failed }
    }

    /// `recents` only counts when there is no list yet, newest first.
    package init(home: URL, recents: [URL] = []) {
        folder = home.appending(path: "Projects")
        defaultFile = home.appending(path: ProjectList.defaultName)
        saved = Saved(projects: [])
        if let data = try? Data(contentsOf: file) {
            if let found = try? JSONDecoder().decode(Saved.self, from: data) {
                saved = found
                // The home folder can have another name, as after moving to a new Mac.
                // A crash after renaming the file can leave the list at the old name.
                var moved = false
                for index in records.indices {
                    if records[index].file.lastPathComponent == Self.previousName {
                        saved.projects[index].bookmark = nil
                        moved = true
                    } else if !records[index].isDefault { continue }
                    saved.projects[index].file = defaultFile
                }
                if moved { save() }
                sort()
                return
            }
            try? FileManager.default.moveItem(at: file, to: folder.appending(path: "list damaged \(UUID().uuidString).json"))
        }
        var files = recents
        // Every flowstate before the list made one, used or not.
        if FileManager.default.fileExists(atPath: defaultFile.path), !Catalogue.isUntouched(defaultFile) { files.insert(defaultFile, at: 0) }
        saved.projects = files.map(ProjectRecord.init)
    }

    package subscript(id: ProjectRecord.ID) -> ProjectRecord? { records.first { $0.id == id } }

    /// Taken once. The next start is an ordinary one again.
    package mutating func takeUnfinished() -> ProjectRecord? {
        guard let id = saved.opening else { return nil }
        saved.opening = nil
        save()
        return self[id]
    }

    package mutating func begin(_ id: ProjectRecord.ID) {
        saved.opening = id
        save()
    }

    /// Library is on screen, or opening ended without a crash.
    package mutating func settle() {
        guard saved.opening != nil else { return }
        saved.opening = nil
        save()
    }

    /// `replacing` names a tile whose file is gone. Another file by the same name takes its place.
    package mutating func opened(_ file: URL, identity: ProjectIdentity?, bookmark: Data?, replacing id: ProjectRecord.ID? = nil) -> ProjectRecord.ID {
        let index = records.firstIndex { $0.identity?.volume != nil && $0.identity == identity }
            // Another project in the same place gets its own tile. Without identifiers the place is all there is.
            ?? records.firstIndex { $0.file.path == file.path && ($0.matches(identity) || $0.identity?.volume == nil) }
            ?? records.firstIndex { $0.id == id && $0.file.lastPathComponent == file.lastPathComponent }
        var record = index.map { saved.projects.remove(at: $0) } ?? ProjectRecord(file)
        (record.file, record.identity, record.bookmark, record.opened) = (file, identity, bookmark, .now)
        saved.projects.insert(record, at: 0)
        if record.isDefault { saved.hidesDefault = nil }
        save()
        return record.id
    }

    package mutating func update(_ id: ProjectRecord.ID, _ summary: ProjectSummary) {
        guard let index = records.firstIndex(where: { $0.id == id }), records[index].summary != summary else { return }
        saved.projects[index].summary = summary
        save()
    }

    /// What `find` returned for `record`: seen for the first time, or after a move.
    /// Saved before anything of the file is shown.
    @discardableResult
    package mutating func update(_ record: ProjectRecord, seen file: URL, _ found: ProjectIdentity) -> ProjectRecord {
        let seen = record.seen(file, found)
        // A slow drive can answer after another file was chosen for the tile.
        if seen != record, let index = records.firstIndex(where: { $0.id == record.id }),
           records[index].file == record.file, records[index].identity == record.identity {
            (saved.projects[index].file, saved.projects[index].identity) = (file, seen.identity)
            save()
        }
        return seen
    }

    package func picture(_ id: ProjectRecord.ID) -> URL { folder.appending(path: id.uuidString + ".jpg") }

    /// The picture itself is already in its place.
    package mutating func update(_ id: ProjectRecord.ID, picture: String?) {
        guard let index = records.firstIndex(where: { $0.id == id }), records[index].picture != picture else { return }
        saved.projects[index].picture = picture
        save()
    }

    /// Only by the name flowstate gave it. Whatever else is in the folder belongs to someone else.
    package func deletePicture(_ id: ProjectRecord.ID) { try? FileManager.default.removeItem(at: picture(id)) }

    /// Forgets the entry. The project file stays.
    package mutating func remove(_ id: ProjectRecord.ID) -> ProjectRecord? {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return nil }
        let record = saved.projects.remove(at: index)
        if record.isDefault { saved.hidesDefault = true }
        save()
        return record
    }

    package mutating func restore(_ record: ProjectRecord) {
        guard self[record.id] == nil else { return }
        saved.projects.append(record)
        if record.isDefault { saved.hidesDefault = nil }
        sort()
        save()
    }

    // Entries from before the list keep the order macOS had them in.
    private mutating func sort() {
        saved.projects = records.enumerated().sorted {
            let (a, b) = ($0.element.opened ?? .distantPast, $1.element.opened ?? .distantPast)
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
    }

    // Losing the list must never stop anyone from working on a photo.
    private func save() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: file, options: .atomic)
        } catch {
            Logger(subsystem: "com.paulbalaji.flowstate", category: "Projects").error("Cannot save the project list: \(error)")
        }
    }

    /// For the first list, from the files that macOS remembers. Asks no other drive, so none can hold up the start.
    package static func wasProject(_ file: URL, exists: (String) -> Bool = FileManager.default.fileExists) -> Bool {
        guard file.pathExtension.lowercased() == "flowstate", !inBin(file) else { return false }
        let path = file.path, plain = path.hasPrefix("/private/") ? String(path.dropFirst(8)) : path
        guard !["/tmp/", "/var/tmp/", "/var/folders/"].contains(where: plain.hasPrefix) else { return false }
        return drive(of: file) != nil || exists(path)
    }

    private static func inBin(_ file: URL) -> Bool { file.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" } }

    static func isDefault(_ file: URL) -> Bool { file.lastPathComponent == ProjectList.defaultName }

    static func drive(of file: URL) -> String? {
        let path = file.pathComponents
        return path.count > 2 && path[1] == "Volumes" ? path[2] : nil
    }

    // MARK: Finding a file

    /// Every mounted drive, from what the system already knows. Asks no drive, so none can hold this up.
    package static func mountedDrives() -> Set<String> {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let empty = statfs()
        var disks = Array(repeating: empty, count: Int(count) + 8)
        let found = getfsstat(&disks, Int32(disks.count * MemoryLayout.stride(ofValue: empty)), MNT_NOWAIT)
        return Set(disks.prefix(Int(max(0, found))).compactMap { disk in
            let path = withUnsafeBytes(of: disk.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return drive(of: URL(filePath: path, directoryHint: .isDirectory))
        })
    }

    /// Asks the drive, so it can take for ever. `find` never does.
    package static func look(for record: ProjectRecord, mounted: Set<String> = mountedDrives(),
                             at disk: (URL) -> ProjectIdentity? = { ProjectIdentity(at: $0) }) -> ProjectPlace {
        func there(_ url: URL) -> ProjectPlace? {
            // A bookmark follows its file into the Bin.
            guard !inBin(url), let found = disk(url),
                  // Until the first look there's only the path that macOS remembered.
                  record.identity == nil || record.matches(found) else { return nil }
            return .ready(url, found)
        }
        var stale = false
        if let bookmark = record.bookmark,
           let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
           let place = there(url.standardizedFileURL.resolvingSymlinksInPath()) { return place }
        if let drive = record.drive {
            guard mounted.contains(drive) else { return .disconnected }
            // Another drive can have the same name. One without an identifier could be any.
            guard let volume = disk(URL(filePath: "/Volumes/" + drive))?.volume,
                  record.identity == nil || record.identity?.volume == volume else { return .disconnected }
        }
        return there(record.file) ?? .missing
    }

    // One line per drive. A drive that hangs keeps one thread, whatever is asked of it,
    // and holds up no other.
    private static let lines = OSAllocatedUnfairLock<(queues: [String: DispatchQueue], stuck: Set<String>)>(initialState: ([:], []))

    package static func find(_ record: ProjectRecord, within limit: Double = 5,
                             look: @escaping @Sendable (ProjectRecord) -> ProjectPlace = { look(for: $0) }) async -> ProjectPlace {
        let drive = record.drive ?? ""
        let queue: DispatchQueue? = lines.withLock { lines in
            guard !lines.stuck.contains(drive) else { return nil }
            if lines.queues[drive] == nil { lines.queues[drive] = DispatchQueue(label: "Projects on " + drive, qos: .userInitiated) }
            return lines.queues[drive]
        }
        guard let queue else { return .stalled }
        return await withCheckedContinuation { continuation in
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<ProjectPlace, Never>?>(initialState: continuation)
            @Sendable func answer(_ place: ProjectPlace) {
                let first = waiting.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }
                first?.resume(returning: place)
            }
            queue.async {
                let place = look(record)
                answer(place)
                lines.withLock { _ = $0.stuck.remove(drive) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
                lines.withLock { lines in
                    guard waiting.withLock({ $0 != nil }) else { return }
                    lines.stuck.insert(drive)
                }
                answer(.stalled)
            }
        }
    }
}
