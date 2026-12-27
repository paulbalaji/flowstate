import Foundation
import Grain

extension Checks {
    static func projectListChecks(root: URL) async throws {
        let manager = FileManager.default, home = root.appending(path: "List Home")
        let list = home.appending(path: "Projects/list.json")
        func project(_ name: String) throws -> URL {
            let file = root.appending(path: name + ".flowstate")
            try Data(name.utf8).write(to: file)
            return file
        }
        func add(_ file: URL, to projects: inout ProjectList) throws -> ProjectRecord.ID {
            try projects.opened(file, identity: file.lastPathComponent, bookmark: file.bookmarkData())
        }
        let old = root.appending(path: "Old.flowstate"), older = root.appending(path: "Older.flowstate")
        try expect(ProjectList(home: home).records.isEmpty && !manager.fileExists(atPath: home.path), "reading an absent project list writes nothing")
        _ = try Catalogue(at: home)
        var projects = ProjectList(home: home, recents: [old, older])
        try expect(projects.records.map(\.name) == ["Default catalogue", "Old", "Older"], "the first list has the Default catalogue and recent projects")

        let a = try add(project("One"), to: &projects), b = try add(project("Two"), to: &projects)
        projects = ProjectList(home: home, recents: [older])
        try expect(projects.records.map(\.name) == ["Two", "One", "Default catalogue", "Old", "Older"], "last opened comes first after a restart")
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
        guard let standard = projects.records.first(where: \.isDefault), projects.remove(standard.id) != nil else { throw Failure("No Default catalogue") }
        try expect(ProjectList(home: home).hidesDefault && ProjectList(home: home).records.count == 4, "the Default catalogue stays off the list once removed")
        projects.restore(standard)
        try expect(!ProjectList(home: home).hidesDefault, "Undo brings the Default catalogue back")

        // Moves on the same drive, the Bin, and a drive that is away.
        guard let one = projects[a], let two = projects[b] else { throw Failure("Lost a project") }
        let moved = root.appending(path: "Renamed.flowstate")
        try manager.moveItem(at: one.file, to: moved)
        let place = await ProjectList.find(one)
        try expect(place == .ready(moved.resolvingSymlinksInPath()), "find a project that was moved and renamed")
        let bin = root.appending(path: ".Trash")
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.moveItem(at: moved, to: bin.appending(path: "Renamed.flowstate"))
        let binned = await ProjectList.find(one), kept = await ProjectList.find(two)
        try expect(binned == .missing && kept == .ready(two.file.resolvingSymlinksInPath()), "a project in the Bin is not opened from there")
        let away = ProjectRecord(URL(filePath: "/Volumes/No Such Drive/Away.flowstate"))
        let absent = await ProjectList.find(away)
        try expect(absent == .disconnected && away.drive == "No Such Drive", "a drive that is away is not a missing file")
        let again = projects.opened(root.appending(path: "Elsewhere/One.flowstate"), identity: "new", bookmark: nil, replacing: a)
        let other = projects.opened(root.appending(path: "Elsewhere/Three.flowstate"), identity: "three", bookmark: nil, replacing: a)
        try expect(again == a && other != a, "a file by the same name repairs its tile, another one gets its own")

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
        try expect(try projects.records.map(\.name) == ["Default catalogue", "Old"]
                   && Data(contentsOf: home.appending(path: "Projects/list damaged.json")) == damaged, "a damaged list is kept aside and started again")
    }
}
