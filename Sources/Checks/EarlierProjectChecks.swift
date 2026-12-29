import Foundation
import Grain

/// Delete in 1.0 with EarlierProject.
extension Checks {
    /// Run only in a child. It has a home of its own and kills itself at the step it is given.
    static func moveEarlierProject() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] else { throw Failure("The move needs a home of its own") }
        let home = URL(fileURLWithPath: path), step = CommandLine.arguments.dropFirst(2).first
        try await EarlierProject.$reached.withValue({
            guard "\($0)" == step else { return }
            // The worker can reach retirement before the process dies.
            guard kill(getpid(), SIGKILL) == 0 else { perror("kill"); exit(1) }
            while true { pause() }
        }) {
            _ = try await EarlierProject.move(ProjectList(home: home), to: home.appending(path: "Pictures/flowstate"))
        }
    }

    static func earlierProjectChecks(_ engine: Imaging, root: URL) async throws {
        let manager = FileManager.default
        var photos = [Photo]()
        for number in 1...3 {
            let file = root.appending(path: "Earlier \(number).jpg")
            try fixture(at: file, stripes: false, width: 30 * number, height: 20)
            var photo = try await engine.ingest(file)
            photo.rating = number
            photo.edits.exposure = Double(number) / 4
            photos.append(photo)
        }
        for step in [nil, "copied", "published", "backedUp", "listed", "flush", "folder error", "unsupported",
                     "0.9.0", "removed", "replacement", "linked Pictures", "linked home", "restored", "in place", "WAL"] {
            let home = root.appending(path: "Earlier \(step ?? "whole")"), folder = home.appending(path: "Pictures/flowstate")
            let source = home.appending(path: "Catalogue.sqlite"), kept = home.appending(path: "Kept")
            let project = folder.appending(path: "Photos.flowstate"), backup = folder.appending(path: "Photos Backup.flowstate")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Catalogue.fixture(at: home).save(photos)
            try manager.moveItem(at: home.appending(path: "Shoot.flowstate"), to: source)
            try run(source, "PRAGMA application_id=0")
            try manager.copyItem(at: source, to: kept)
            var list = ProjectList(home: home)
            let entry = step == "0.9.0" || step == "backedUp" || step == "replacement" ? nil : list.opened(source, identity: ProjectIdentity(at: source), bookmark: nil)

            func start(until step: String? = nil) throws -> Bool {
                let before = try FileStamp(source)
                let child = Process()
                let output = Pipe()
                child.standardOutput = output
                child.standardError = output
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["--move-earlier"] + (step.map { [$0] } ?? [])
                child.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": home.path]) { $1 }
                try child.run()
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                child.waitUntilExit()
                let stopped = step == nil ? child.terminationReason == .exit && child.terminationStatus == 0
                    : child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL
                let whole = step == nil || manager.contentsEqual(atPath: source.path, andPath: kept.path)
                if !stopped || !whole {
                    print("Move \(step ?? "finish"): \(child.terminationReason == .exit ? "exit" : "signal") \(child.terminationStatus), whole \(whole)", text)
                    print("Before", before as Any, "after", try FileStamp(source) as Any, "kept", try FileStamp(kept) as Any)
                }
                if let step { try expect(whole, "a move killed when \(step) leaves the earlier file whole") }
                return stopped
            }
            func moved(_ label: String, edited: [Photo]? = nil) throws {
                let files = try manager.contentsOfDirectory(atPath: folder.path).sorted()
                try expect(files == ["Photos Backup.flowstate", "Photos.flowstate"] && !manager.fileExists(atPath: source.path),
                           "\(label) leaves Photos, its backup and nothing else")
                let records = ProjectList(home: home).records
                try expect(records.count == 1 && (entry == nil || records[0].id == entry) &&
                           ProjectList.look(for: records[0]) == ProjectIdentity(at: project).map {
                    .ready(project.resolvingSymlinksInPath(), $0)
                }, "\(label) lists Photos once")
                let current = try Catalogue.project(project, cache: home).load()
                for (read, expected) in [(current, edited ?? photos), (try Catalogue.read(backup, cache: home), photos)] {
                    try expect(read.map(\.url) == expected.map(\.url) && read.map(\.rating) == expected.map(\.rating) && read.map(\.edits) == expected.map(\.edits),
                               "\(label) keeps every edit and rating")
                }
            }
            if let step, step == "linked Pictures" || step == "linked home" {
                let link = step == "linked home" ? home : folder.deletingLastPathComponent()
                let target = root.appending(component: "Target for " + step)
                try manager.moveItem(at: link, to: target)
                try manager.createSymbolicLink(at: link, withDestinationURL: target)
                try expect(start(), "the earlier project moves through a \(step) folder")
                try moved("a move through a \(step) folder")
            } else if step == "flush" || step == "folder error" || step == "unsupported" {
                let saved = try await EarlierProject.move(list, to: folder) { fd in
                    var info = stat()
                    guard fstat(fd, &info) == 0 else { throw Failure("Invalid flush descriptor") }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        if step == "unsupported" { throw POSIXError(.ENOTSUP) }
                        if step == "folder error" { throw POSIXError(.EIO) }
                    } else if info.st_mode & S_IFMT == S_IFREG, step == "flush" { throw POSIXError(.ENOSPC) }
                    try Imaging.flush(fd)
                }
                if step == "unsupported" {
                    try moved("a move without directory flush support")
                    continue
                }
                try expect(manager.contentsEqual(atPath: source.path, andPath: kept.path), "a failed flush keeps the earlier file whole")
                try expect(saved.records.count == 1 && saved.records.first?.id == entry, "a failed flush returns the saved project list")
                var edited = photos
                edited[0].edits.exposure = 2
                edited[0].rating = 5
                try Catalogue.project(project, cache: home).save(edited)
                try expect(start(), "the next start retries the flush")
                try moved("a move after a failed flush", edited: edited)
            } else if step == "0.9.0" {
                // 0.9.0 left the private SQLite copy, but no list or pending identity, on its first move.
                try expect(start(until: "backedUp"), "the earlier project stays until listing")
                try manager.removeItem(at: home.appending(path: "Projects/list.json"))
                try expect(start(), "the next start finishes the 0.9.0 move")
                try moved("a 0.9.0 move interrupted after backup")
            } else if step == "removed" {
                try expect(start(until: "listed"), "the earlier file stays after listing")
                var published = ProjectList(home: home)
                guard let id = published.records.first?.id, published.remove(id) != nil else { throw Failure("No project to remove") }
                try expect(start() && ProjectList(home: home).records.isEmpty && manager.fileExists(atPath: project.path),
                           "a retry leaves a removed project off the list")
            } else if step == "replacement" {
                try expect(start(until: "backedUp"), "the earlier file stays after backup")
                let replacement = folder.appending(path: "Photos 9.flowstate")
                try manager.moveItem(at: project, to: home.appending(path: "Aside"))
                try manager.copyItem(at: backup, to: replacement)
                try expect(start() && ProjectList(home: home).records.map(\.file) == [project] &&
                           manager.contentsEqual(atPath: replacement.path, andPath: backup.path),
                           "a retry never takes another identical project for its own")
            } else if step == "WAL" {
                try run(source, "PRAGMA journal_mode=WAL")
                try Data([0]).write(to: URL(fileURLWithPath: source.path + "-shm"))
                try expect(start() && start(), "a move with a journal finishes on restart")
                try moved("moving a project with a journal")
            } else if step == "restored" || step == "in place" {
                let inPlace = step == "in place"
                if inPlace { try Data([0]).write(to: URL(fileURLWithPath: source.path + "-shm")) }
                let incoming = home.appending(path: "Restoring")
                try Catalogue.fixture(at: home).save([photos[0]])
                try manager.moveItem(at: home.appending(path: "Shoot.flowstate"), to: incoming)
                try run(incoming, "PRAGMA application_id=0")
                let bytes = try Data(contentsOf: incoming)
                let prior = ProjectIdentity(at: source)
                let replaced: @Sendable (EarlierProject.Step) -> Void = { step in
                    if inPlace {
                        // Rewrite the same inode while SQLite has released its lock.
                        guard step == .unlocked, let file = try? FileHandle(forWritingTo: source) else { return }
                        try? file.write(contentsOf: bytes)
                        try? file.truncate(atOffset: UInt64(bytes.count))
                        try? file.close()
                    } else if step == .listed { _ = rename(incoming.path, source.path) }
                }
                do {
                    try await EarlierProject.$reached.withValue(replaced) {
                        _ = try await EarlierProject.move(list, to: folder)
                    }
                } catch { try expect(error.localizedDescription.contains("file changed"), "the move noticed a restore") }
                if inPlace {
                    try expect(prior != nil && ProjectIdentity(at: source) == prior, "the restore kept the same file")
                } else { try expect(!manager.fileExists(atPath: incoming.path), "the restored catalogue arrived during the move") }
                try expect((try? Data(contentsOf: source)) == bytes, "moving an earlier project preserves a newly restored catalogue")
            } else if let step {
                try expect(start(until: step), "the move stops with SIGKILL when \(step)")
                if step == "backedUp" {
                    try expect(manager.fileExists(atPath: backup.path) && ProjectList(home: home).records.isEmpty,
                               "the backup is published before Photos is listed")
                } else if step == "listed" {
                    try expect(manager.fileExists(atPath: backup.path) && ProjectList(home: home).records.map(\.file) == [project],
                               "listing Photos requires its backup")
                }
                try expect(start(), "the next start finishes a move killed when \(step)")
                try moved("a move killed when \(step)")
            } else {
                try expect(start(), "the earlier project moves")
                try moved("the first move")
                try manager.removeItem(at: project)
                try manager.copyItem(at: kept, to: source)
                try expect(start(), "an earlier file that was put back moves")
                try moved("an earlier file put back after Photos was deleted")
            }
        }
    }
}
