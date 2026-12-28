import CoreGraphics
import Foundation
import Grain
import ImageIO
import SQLite3
import UniformTypeIdentifiers

extension Checks {
    /// The default file in an earlier release, including a committed edit still in its write-ahead log.
    static func defaultProjectChecks(_ sample: Photo, root: URL) async throws {
        let home = root.appending(path: "Earlier"), old = home.appending(path: "Catalogue.sqlite")
        let file = home.appending(path: "Project.sqlite"), manager = FileManager.default
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        let source = root.appending(path: "Before the move")
        try Catalogue(at: source).save([sample])
        let path = ProjectList(home: source).defaultFile.path
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Failure("No source") }
        do {
            defer { sqlite3_close(db) }
            guard sqlite3_exec(db, "PRAGMA journal_mode=WAL; UPDATE photos SET record=json_set(record,'$.rating',5)", nil, nil, nil) == SQLITE_OK
                else { throw Failure("No saved rating") }
            for suffix in ["", "-wal", "-shm"] {
                try manager.copyItem(atPath: path + suffix, toPath: old.path + suffix)
            }
        }
        let identity = ProjectIdentity(at: old)
        var list = ProjectList(home: home)
        let id = list.opened(old, identity: identity, bookmark: nil)
        list.update(id, picture: "Earlier")
        try await expectError("another instance keeps the default file in place") {
            try ProjectList.moveDefault(in: home, alone: { false })
        }
        let stray = home.appending(path: "Project.sqlite-wal")
        try Data([42]).write(to: stray)
        try await expectError("a leftover log cannot be applied to the incoming project") {
            try ProjectList.moveDefault(in: home, alone: { true })
        }
        try manager.removeItem(at: stray)
        try ProjectList.moveDefault(in: home, alone: { true })
        try expect(try !manager.fileExists(atPath: old.path) && ProjectIdentity(at: file) == identity &&
                   Catalogue(at: home).load().first?.rating == 5, "the default project keeps its identity and committed log")
        list = ProjectList(home: home)
        try expect(list.records.count == 1 && list[id]?.file == file && list[id]?.picture == "Earlier", "the old tile follows the file after a restart")
        try Data([42]).write(to: old)
        try ProjectList.moveDefault(in: home, alone: { true })
        try expect(try Data(contentsOf: old) == Data([42]) && ProjectIdentity(at: file) == identity, "both files stay when both names exist")
    }

    static func projectListChecks(_ sample: Photo, root: URL) async throws {
        let manager = FileManager.default, home = root.appending(path: "List Home")
        let list = home.appending(path: "Projects/list.json")
        func project(_ name: String) throws -> URL {
            let file = root.appending(path: name + ".flowstate")
            try Data(name.utf8).write(to: file)
            return file
        }
        func add(_ file: URL, to projects: inout ProjectList) throws -> ProjectRecord.ID {
            try projects.opened(file, identity: ProjectIdentity(at: file), bookmark: file.bookmarkData())
        }
        func ready(_ file: URL) -> ProjectPlace? {
            let file = file.resolvingSymlinksInPath()
            return ProjectIdentity(at: file).map { .ready(file, $0) }
        }
        let old = root.appending(path: "Old.flowstate"), older = root.appending(path: "Older.flowstate")
        try expect(ProjectList(home: home).records.isEmpty && !manager.fileExists(atPath: home.path), "reading an absent project list writes nothing")
        let standardCatalogue = try Catalogue(at: home)
        try expect(ProjectList(home: home, recents: [old]).records.map(\.name) == ["Old"], "the list skips an empty Default project")
        // Anything in it counts. Without a tile nobody would find it again.
        try standardCatalogue.saveTrackedFolders([root])
        var early = ProjectList(home: home)
        try expect(early.records.map(\.name) == ["Default project"], "tracking a folder puts the Default project on the list")
        early.update(early.records[0].id, ProjectSummary([]))
        _ = early.remove(early.records[0].id)
        try expect(ProjectList(home: home).hidesDefault, "a Default project without photos can be opened again after it was removed")
        try manager.removeItem(at: list)
        try standardCatalogue.save([sample])
        var projects = ProjectList(home: home, recents: [old, older])
        try expect(projects.records.map(\.name) == ["Default project", "Old", "Older"], "the first list has the Default project and recent projects")

        // What macOS remembers from before the list. Only the disk of this Mac is asked.
        let remembered = ["/Users/me/A.flowstate", "/Users/me/Gone.flowstate", "/Users/me/.Trash/B.flowstate", "/Users/me/Shoot.lrcat",
                          "/private/var/folders/x/T/C.flowstate", "/tmp/D.flowstate", "/Volumes/Card/E.flowstate", "/Volumes/Card/.Trashes/501/F.flowstate"]
        let listed = remembered.map { URL(filePath: $0) }.filter { ProjectList.wasProject($0) { path in !path.hasPrefix("/Volumes") && !path.contains("Gone") } }
        try expect(listed.map(\.lastPathComponent) == ["A.flowstate", "E.flowstate"], "the first list leaves out files that are gone, in the Bin or in a temporary folder")

        let a = try add(project("One"), to: &projects), b = try add(project("Two"), to: &projects)
        projects = ProjectList(home: home, recents: [older])
        try expect(projects.records.map(\.name) == ["Two", "One", "Default project", "Old", "Older"], "last opened comes first after a restart")
        // One write stands for all: a crash leaves the state before or after it.
        projects.begin(a)
        projects = ProjectList(home: home)
        try expect(projects.takeUnfinished()?.id == a && ProjectList(home: home).records.count == 5, "a crash while opening names its project")
        projects = ProjectList(home: home)
        try expect(projects.takeUnfinished() == nil, "only the next start hears of a crash")

        guard let gone = projects.remove(b) else { throw Failure("No project to remove") }
        try expect(ProjectList(home: home)[b] == nil && manager.fileExists(atPath: gone.file.path), "removing forgets the entry and leaves the file")
        projects.restore(gone)
        try expect(ProjectList(home: home).records.first?.id == b, "Undo puts a project back in its place")
        guard let standard = projects.records.first(where: \.isDefault), projects.remove(standard.id) != nil else { throw Failure("No Default project") }
        try expect(ProjectList(home: home).hidesDefault && ProjectList(home: home).records.count == 4, "the Default project stays off the list once removed")
        projects.restore(standard)
        try expect(!ProjectList(home: home).hidesDefault, "Undo brings the Default project back")

        // Moves on the same drive, the Bin, and a drive that is away.
        guard let one = projects[a], let two = projects[b] else { throw Failure("Lost a project") }
        let moved = root.appending(path: "Renamed.flowstate")
        try manager.moveItem(at: one.file, to: moved)
        let place = await ProjectList.find(one)
        try expect(place == ready(moved), "find a project that was moved and renamed")
        let bin = root.appending(path: ".Trash")
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.moveItem(at: moved, to: bin.appending(path: "Renamed.flowstate"))
        let binned = await ProjectList.find(one), kept = await ProjectList.find(two)
        try expect(binned == .missing && kept == ready(two.file), "a project in the Bin is not opened from there")
        // Seen once, a project is this file and no other.
        let recent = ProjectRecord(two.file), found = ProjectList.look(for: recent)
        guard case .ready(let file, let identity) = found else { throw Failure("No project") }
        try expect(!recent.matches(identity) && recent.seen(file, identity).matches(identity), "a file nobody has seen yet matches nothing")
        let away = ProjectRecord(URL(filePath: "/Volumes/No Such Drive/Away.flowstate"))
        let absent = await ProjectList.find(away)
        try expect(absent == .disconnected && away.drive == "No Such Drive", "a drive that is away is not a missing file")
        let again = projects.opened(root.appending(path: "Elsewhere/One.flowstate"), identity: .init(volume: "X", file: "1"), bookmark: nil, replacing: a)
        let other = projects.opened(root.appending(path: "Elsewhere/Three.flowstate"), identity: .init(volume: "X", file: "3"), bookmark: nil, replacing: a)
        try expect(again == a && other != a, "a file by the same name repairs its tile, another one gets its own")

        // Another project where this one was, and another drive with the same name.
        let twin = try project("Twin"), copy = root.appending(path: "Twin copy.flowstate")
        let first = try add(twin, to: &projects)
        guard let known = projects[first] else { throw Failure("Lost a project") }
        try manager.removeItem(at: twin)
        try Catalogue.project(twin, cache: home, create: true).save([sample])
        try expect(ProjectList.look(for: known) == .missing, "another file in the same place is not the project")
        let copied: ()? = try? await Catalogue.backup(known, at: twin, to: copy)
        try expect(copied == nil && !manager.fileExists(atPath: copy.path), "Back Up never copies another project")
        let second = try add(twin, to: &projects)
        try expect(second != first && projects[first] == known, "another project in the same place gets its own tile")
        let shoot = URL(filePath: "/Volumes/Card/Shoot.flowstate"), mine = ProjectIdentity(volume: "mine", file: "7")
        let onDrive = projects.opened(shoot, identity: mine, bookmark: nil)
        for (volume, file, found) in [("mine", "7", ProjectPlace.ready(shoot, mine)), ("mine", "8", .missing), ("other", "7", .disconnected), (nil, "7", .disconnected)] {
            let place = ProjectList.look(for: projects[onDrive]!, mounted: ["Card"]) { .init(volume: volume, file: $0 == shoot ? file : "2") }
            try expect(place == found, "a project on drive \(volume ?? "without an identifier"), file \(file), is \(found)")
        }
        let unnamed = projects.opened(URL(filePath: "/Volumes/Old/Shoot.flowstate"), identity: .init(volume: nil, file: "7"), bookmark: nil)
        let guess = ProjectList.look(for: projects[unnamed]!, mounted: ["Old"]) { _ in .init(volume: nil, file: "7") }
        try expect(guess == .disconnected, "a drive that can't be told from another is not guessed at")
        let waiting = projects[onDrive]!, chosen = projects.opened(shoot, identity: .init(volume: "other", file: "9"), bookmark: nil, replacing: onDrive)
        projects.update(waiting, seen: URL(filePath: "/Volumes/Card/Moved.flowstate"), mine)
        try expect(chosen == onDrive && projects[onDrive]?.file == shoot && projects[onDrive]?.matches(.init(volume: "other", file: "9")) == true, "a late answer about the last file doesn't undo choosing another")
        // A new Mac has another disk with everything in its place.
        let home2 = projects.opened(twin, identity: .init(volume: "old Mac", file: "7"), bookmark: nil)
        try expect(ProjectList.look(for: projects[home2]!) == ready(twin), "projects open after moving to a new Mac")

        // A drive that hangs answers late and holds up no other.
        let hang = DispatchSemaphore(value: 0), clock = ContinuousClock()
        let asked = clock.now
        let stalled = await ProjectList.find(away, within: 0.2) { _ in hang.wait(); return .missing }
        let next = await ProjectList.find(away) { _ in .missing }
        let near = await ProjectList.find(two)
        let took = clock.now - asked
        hang.signal()
        try expect(stalled == .stalled && next == .stalled && near == kept && took < .seconds(3), "a drive that hangs keeps nobody waiting")
        var answer = ProjectPlace.stalled
        for _ in 0..<100 where answer == .stalled {
            try await Task.sleep(for: .milliseconds(20))
            answer = await ProjectList.find(away) { _ in .missing }
        }
        try expect(answer == .missing, "a drive that answers again is asked again")

        let damaged = Data("{\"projects\": [".utf8)
        try damaged.write(to: list)
        projects = ProjectList(home: home, recents: [old])
        try expect(try projects.records.map(\.name) == ["Default project", "Old"]
                   && manager.contentsOfDirectory(at: home.appending(path: "Projects"), includingPropertiesForKeys: nil)
                       .filter { $0.lastPathComponent.hasPrefix("list damaged ") }.map { try Data(contentsOf: $0) } == [damaged], "a damaged list is kept aside and started again")
    }

    /// Reading another project leaves its folder exactly as it was, whatever state it is in.
    static func projectReadChecks(_ sample: Photo, root: URL) async throws {
        let manager = FileManager.default, folder = root.appending(path: "Read Only"), cache = root.appending(path: "Read Only Cache")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Other.flowstate")
        var second = sample.copyVersion()
        second.rating = 4
        try Catalogue.project(file, cache: cache, create: true).save([sample, second])
        func state() throws -> [String: [AnyHashable]] {
            try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: folder.path).map { name in
                let path = folder.appending(path: name).path
                var info = stat()
                lstat(path, &info)
                return try (name, [Data(contentsOf: URL(filePath: path)), info.st_ino, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_mode])
            })
        }
        func query(_ sql: String, _ db: OpaquePointer?) throws { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(sql) } }
        let plain = try state()
        let photos = try Catalogue.read(file, cache: cache)
        try expect(try photos.map(\.id) == [sample.id, second.id] && photos[1].rating == 4 && state() == plain, "reading a project that isn't open changes nothing")
        guard let identity = ProjectIdentity(at: file) else { throw Failure("No project") }
        let record = ProjectRecord(file).seen(file, identity), copy = root.appending(path: "Read Only Backup.flowstate")
        try await Catalogue.backup(record, at: file, to: copy)
        try expect(try state() == plain && manager.fileExists(atPath: copy.path), "backing up a project that isn't open changes nothing")

        // A log that holds photos the file doesn't have yet, then one without its log.
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw Failure("No project") }
        try query("PRAGMA journal_mode=WAL; UPDATE photos SET record=record", db)
        let logged = try state()
        try expect(logged.count == 3 && (try? Catalogue.read(file, cache: cache)) == nil, "a project with a write-ahead log is left alone")
        try expect(try state() == logged, "the project and its log stay byte for byte the same")
        try query("PRAGMA wal_checkpoint(TRUNCATE)", db)
        sqlite3_close(db)
        // macOS keeps both files after closing.
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
        let closed = try state()
        try expect(try closed.count == 1 && (try? Catalogue.read(file, cache: cache)) == nil && state() == closed, "no log is made beside a project")

        // Recovery after a crash belongs to whoever opens it.
        let journal = folder.appending(path: "Other.flowstate-journal")
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw Failure("No project") }
        try query("PRAGMA journal_mode=DELETE", db)
        sqlite3_close(db)
        try Data("recovery".utf8).write(to: journal)
        let crashed = try state()
        let recovered: ()? = try? await Catalogue.backup(record, at: file, to: root.appending(path: "Read Only Crashed.flowstate"))
        try expect(try (try? Catalogue.read(file, cache: cache)) == nil && recovered == nil && state() == crashed, "a project that needs recovery is left alone, also by Back Up")
        try FileManager.default.removeItem(at: folder)
    }

    /// No original exists here, so anything that asks for one fails.
    static func projectPictureChecks(_ sample: Photo, root: URL) throws {
        let previews = root.appending(path: "Project Previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        let engine = Imaging(previews: previews)
        guard let record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any] else { throw Failure("No sample") }
        func photo(_ name: String, day: Int, size: (Int, Int), _ colour: CGColor?) throws -> Photo {
            var record = record
            record["url"] = root.appending(path: "Away/\(name).jpg").absoluteString
            record["digest"] = String(repeating: name, count: 64 / name.count)
            record["capture"] = String(format: "2026:04:%02d 05:12:09", day)
            let photo = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
            guard let colour else { return photo }
            let context = CGContext(data: nil, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(colour)
            context.fill(CGRect(x: 0, y: 0, width: size.0, height: size.1))
            let file = previews.appending(path: previewFile(photo, "embedded"))
            let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure("No thumbnail") }
            return photo
        }
        func colour(_ red: Double, _ green: Double, _ blue: Double) -> CGColor {
            CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [red, green, blue, 1])!
        }
        // Two uprights side by side, the earlier one left.
        let blue = try photo("b", day: 2, size: (320, 640), colour(0, 0, 1)), red = try photo("a", day: 1, size: (320, 640), colour(1, 0, 0))
        var rejected = try photo("c", day: 3, size: (640, 427), colour(0, 1, 0))
        rejected.flag = .reject
        let photos = try [blue, rejected, red, photo("e", day: 5, size: (0, 0), nil)]
        guard let picture = try engine.projectPicture(photos), let source = CGImageSourceCreateWithData((picture.jpeg ?? Data()) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("No picture") }
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = UnsafeRawBufferPointer(start: context.data!, count: image.width * image.height * 4)
        func strongest(_ x: Int, _ y: Int) -> Int? {
            let pixel = (0..<3).map { Int(bytes[(y * image.width + x) * 4 + $0]) }
            return pixel.firstIndex { $0 > 200 }
        }
        let middle = image.height / 2
        try expect(image.width == 676 && image.height == 668 && strongest(20, middle) == 0 && strongest(320, middle) == 0
                   && strongest(356, middle) == 2 && strongest(655, middle) == 2 && strongest(337, middle) == nil,
                   "a project's picture shows its photos in order, without rejects or originals")
        let again = try engine.projectPicture(photos, unless: picture.key)
        try expect(try again?.key == picture.key && again?.jpeg == nil && engine.projectPicture([rejected, photos[3]]) == nil,
                   "the same picture is not drawn twice, and none is made without a thumbnail")
        var updated = photos
        for step in 1...2 {
            for index in updated.indices { updated[index].updateRendering(to: Rendering.current + step) }
            try expect(try engine.projectPicture(updated)?.key == picture.key,
                       "a new rendering version keeps a project's picture until its photos are drawn again, after update \(step)")
        }

        // A preset on every photo in the grid saves no thumbnails.
        func presets(_ photos: [Photo]) -> [Photo] {
            photos.map { photo in
                var photo = photo
                photo.edits.exposure = 1
                return photo
            }
        }
        try expect(try engine.projectPicture(presets(photos))?.key == picture.key, "a project keeps its picture after a preset on photos that were never opened")
        try expect(try engine.projectPicture(presets(updated))?.key == picture.key, "and also after an update")
        // Nine of eighteen days have a thumbnail with the preset. It takes the place of the one without.
        let hues = [colour(1, 0, 0), colour(0, 1, 0), colour(0, 0, 1), colour(1, 1, 0), colour(1, 0, 1), colour(0, 1, 1), colour(1, 1, 1), colour(0, 0, 0), colour(0.5, 0.5, 0.5)]
        let shoot = try presets((0..<18).map { try photo(String(format: "%02x", $0 + 16), day: $0 + 1, size: (640, 427), hues[$0 / 2]) })
        let opened = stride(from: 0, to: 18, by: 2).map { shoot[$0 + $0 / 2 % 2] }
        let own = try PreviewKey.picture(edits: PreviewKey.json(shoot[0].edits), defaults: PreviewKey.json(PreviewKey.defaults))
        for photo in opened {
            try FileManager.default.copyItem(at: previews.appending(path: previewFile(photo, "embedded")), to: previews.appending(path: previewFile(photo, "grid_" + own)))
        }
        guard let mixed = try engine.projectPicture(shoot) else { throw Failure("No picture after a preset") }
        try expect(try mixed.key == engine.projectPicture(opened)?.key, "a photo that shows its edits goes before one that doesn't")
    }
}
