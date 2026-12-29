import Foundation
import Grain

/// Delete in 1.0 with EarlierProject.
extension Checks {
    /// Run only in a child. It has a home of its own and kills itself at the step it is given.
    static func moveEarlierProject() async throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] else { throw Failure("The move needs a home of its own") }
        let home = URL(fileURLWithPath: path), step = CommandLine.arguments.dropFirst(2).first
        try await EarlierProject.$reached.withValue({ if "\($0)" == step { kill(getpid(), SIGKILL) } }) {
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
        for step in [nil, "copied", "published", "listed", "backedUp", "restored"] {
            let home = root.appending(path: "Earlier \(step ?? "whole")"), folder = home.appending(path: "Pictures/flowstate")
            let source = home.appending(path: "Catalogue.sqlite"), kept = home.appending(path: "Kept")
            let project = folder.appending(path: "Photos.flowstate"), backup = folder.appending(path: "Photos Backup.flowstate")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Catalogue.fixture(at: home).save(photos)
            try manager.moveItem(at: home.appending(path: "Shoot.flowstate"), to: source)
            try run(source, "PRAGMA application_id=0")
            try manager.copyItem(at: source, to: kept)
            var list = ProjectList(home: home)
            let entry = list.opened(source, identity: ProjectIdentity(at: source), bookmark: nil)

            func start(until step: String? = nil) throws -> Bool {
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                child.arguments = ["--move-earlier"] + (step.map { [$0] } ?? [])
                child.environment = ProcessInfo.processInfo.environment.merging(["FLOWSTATE_HOME": home.path]) { $1 }
                try child.run()
                child.waitUntilExit()
                if step == nil { return child.terminationReason == .exit && child.terminationStatus == 0 }
                return child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL
            }
            func moved(_ label: String) throws {
                let files = try manager.contentsOfDirectory(atPath: folder.path).sorted()
                try expect(files == ["Photos Backup.flowstate", "Photos.flowstate"] && !manager.fileExists(atPath: source.path),
                           "\(label) leaves Photos, its backup and nothing else")
                let records = ProjectList(home: home).records
                try expect(records.map(\.id) == [entry] && ProjectList.look(for: records[0]) == ProjectIdentity(at: project).map {
                    .ready(project.resolvingSymlinksInPath(), $0)
                }, "\(label) lists Photos once")
                for read in try [Catalogue.project(project, cache: home).load(), Catalogue.read(backup, cache: home)] {
                    try expect(read.map(\.url) == photos.map(\.url) && read.map(\.rating) == [1, 2, 3] && read.map(\.edits) == photos.map(\.edits),
                               "\(label) keeps every edit and rating")
                }
            }
            if step == "restored" {
                let incoming = home.appending(path: "Restoring")
                try Catalogue.fixture(at: home).save([photos[0]])
                try manager.moveItem(at: home.appending(path: "Shoot.flowstate"), to: incoming)
                try run(incoming, "PRAGMA application_id=0")
                let bytes = try Data(contentsOf: incoming)
                let replaced: @Sendable (EarlierProject.Step) -> Void = { step in
                    if step == .backedUp { _ = rename(incoming.path, source.path) }
                }
                do {
                    try await EarlierProject.$reached.withValue(replaced) {
                        _ = try await EarlierProject.move(list, to: folder)
                    }
                } catch { try expect(error.localizedDescription.contains("file changed"), "the move noticed a restore") }
                try expect(!manager.fileExists(atPath: incoming.path), "the restored catalogue arrived during the move")
                try expect((try? Data(contentsOf: source)) == bytes, "moving an earlier project preserves a newly restored catalogue")
            } else if let step {
                try expect(start(until: step) && manager.contentsEqual(atPath: source.path, andPath: kept.path), "a move killed when \(step) leaves the earlier file whole")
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
