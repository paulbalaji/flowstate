import Foundation
@testable import Flowstate
import Grain

@MainActor func checkFolders(root: URL) throws {
    guard PhotoCount(files: 0, pairs: 0).short == "0 photos", PhotoCount(files: 1, pairs: 0).short == "1 photo", PhotoCount(files: 2, pairs: 0).short == "2 photos" else {
        throw Failure("Incorrect photo count label")
    }
    let home = root.appending(path: "Folder checks")
    let project = try Project.fixture(at: home)
    let shoot = home.appending(path: "Shoot")
    let night = shoot.appending(path: "Night")
    let bytes = Data("night original".utf8)
    var direct = try workspacePhoto(shoot.appending(path: "day.dng"), bytes: Data("day".utf8), camera: "Leica")
    direct.rating = 4
    let master = try workspacePhoto(night.appending(path: "frame.dng"), bytes: bytes, camera: "Nikon")
    var proof = master
    proof.virtualCopy = "Proof"
    proof.rating = 5
    var sibling = try workspacePhoto(home.appending(path: "Shootout/frame.dng"), bytes: Data("sibling".utf8), camera: "Nikon")
    sibling.rating = 5
    // Project-only paths. Neither synthetic volume needs to be mounted.
    let volumes = try ["Blue", "Green"].map { volume in
        try workspacePhoto(URL(filePath: "/Volumes/\(volume)/Shoot/frame.dng", directoryHint: .notDirectory),
                           bytes: Data(volume.utf8))
    }
    // Appending to an existing branch and adding a sibling during import
    // must preserve expansion and update both direct and subtree counts.
    var index = FolderIndex()
    index.update([direct, master])
    index.toggle(shoot.path)
    index.update([direct, master, proof])
    guard index.rows(recursive: true).map(\.count.photos) == [3, 2],
          index.rows(recursive: false).map(\.count.photos) == [1, 2] else {
        throw Failure("Folder counts drifted while appending frames")
    }
    let malformed = try workspacePhoto(URL(filePath: "/bad/../folder/old.dng", directoryHint: .notDirectory), bytes: bytes)
    index.update([direct, master, proof, sibling, malformed])
    index.reveal(night.path)
    let range = index.range(shoot.path, recursive: true)
    guard index.contains(slot: 2, in: range), !index.contains(slot: 3, in: range),
          index.rows(recursive: true).contains(where: { $0.path == night.path }) else {
        throw Failure("Folder expansion or membership lost during import")
    }

    // A previously tracked folder may be offline. Adding its twin must
    // preserve both byte spellings even on hosts that cannot create both.
    let prior = URL(string: home.absoluteString + "/%E2%84%AB")!
    let added = home.appending(path: "A\u{30A}", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: added, withIntermediateDirectories: false)
    try project.saveTrackedFolders([prior])
    let watches = try Library(project: project)
    watches.trackFolder(added)
    try waitFor("Tracking did not finish") { watches.job == nil }
    watches.stopMonitoring()
    let roots = try project.afterSaves().trackedFolders()
    guard roots.count == 2, roots[0].path.utf8.elementsEqual(prior.path.utf8),
          roots[1].path.utf8.elementsEqual(added.standardizedFileURL.resolvingSymlinksInPath().path.utf8) else {
        throw Failure("Tracking dropped a folder with an equivalent name")
    }

    guard let target = watches.trackedFolder(at: roots[1].path) else { throw Failure("Missing tracked twin") }
    watches.stopTracking(target)
    watches.stopMonitoring()
    guard try project.afterSaves().trackedFolders() == [prior] else { throw Failure("Stopped tracking the wrong folder") }

    try project.save([direct, master, proof, sibling] + volumes)
    try project.saveTrackedFolders([shoot])
    let tracked = try Library(project: project)
    guard tracked.trackedFolders == [shoot] else { throw Failure("Missing tracked root") }
    // Reopen after clearing tracking without starting a live filesystem observer.
    try project.saveTrackedFolders([])
    let lib = try Library(project: Project.fixture(at: home))
    guard lib.trackedFolders.isEmpty, lib.includeSubfolders else { throw Failure("Folder browser defaults") }
    lib.showOriginalIssues([master.url: .offline])

    func expandAll() throws {
        var opened = Set<String>()
        while let row = lib.folderRows.first(where: { $0.hasChildren && !$0.expanded }) {
            guard opened.insert(row.path).inserted else { throw Failure("Folder disclosure did not expand") }
            lib.toggleFolder(row.path)
        }
    }
    func row(_ path: String) throws -> FolderRow {
        guard let item = lib.folderRows.first(where: { $0.path == path }) else {
            throw Failure("Missing catalogue folder \(path)")
        }
        return item
    }
    try expandAll()
    let parent = try row(shoot.path)
    let child = try row(night.path)
    guard parent.count.photos == 3, parent.hasChildren, child.count.photos == 2, child.depth == parent.depth + 1,
          Set(lib.folderRows.map(\.id)).count == lib.folderRows.count else {
        throw Failure("Folder hierarchy lost offline versions or confused path prefixes")
    }
    for photo in volumes {
        let path = photo.url.deletingLastPathComponent()
        let volume = try row(path.deletingLastPathComponent().path)
        let folder = try row(path.path)
        lib.scope = .folder(volume.path)
        lib.includeSubfolders = false
        guard try row(volume.path).count.photos == 0, lib.visible.isEmpty, lib.selected.isEmpty, lib.current == nil else {
            throw Failure("Empty parent folder exposed a nested original")
        }
        lib.includeSubfolders = true
        lib.scope = .folder(folder.path)
        guard folder.name == "Shoot", folder.count.photos == 1, lib.visible.map(\.id) == [photo.id] else {
            throw Failure("Same-named folders merged across volumes")
        }
    }
    lib.scope = .all
    lib.select(sibling)
    lib.select(direct, modifiers: .command)
    lib.select(proof, modifiers: .command)
    lib.scope = .folder(shoot.path)
    lib.toggleFolder(shoot.path)
    guard !lib.folderRows.contains(where: { $0.path == night.path }),
          lib.visible.map(\.id) == [direct.id, master.id, proof.id],
          lib.selected == [direct.id, proof.id], lib.current == proof.id, lib.issue(for: proof) == .offline else {
        throw Failure("Folder selection or disclosure changed the active versions")
    }
    lib.toggleFolder(shoot.path)
    lib.includeSubfolders = false
    guard try row(shoot.path).count.photos == 1, lib.visible.map(\.id) == [direct.id],
          lib.selected == [direct.id], lib.current == direct.id else {
        throw Failure("Direct children did not reconcile selection and counts")
    }
    lib.includeSubfolders = true
    lib.filter.stars = 4
    lib.metadata.select(.camera, value: .text("Nikon"))
    guard try row(shoot.path).count.photos == 3, lib.visible.map(\.id) == [proof.id],
          lib.counts(for: .camera) == [.text("Leica"): 1, .text("Nikon"): 1] else {
        throw Failure("Folder, rating and metadata filters disagree")
    }

    lib.clearFilters()
    lib.scope = .folder(night.path)
    lib.select(master)
    lib.select(proof, modifiers: .command)
    let archive = home.appending(path: "Archive")
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
    let moved = archive.appending(path: "renamed.dng")
    try bytes.write(to: moved)
    let family = try lib.project.relinkForCheck(proof, to: moved)
    lib.applyRelinks([master.url: family])
    try expandAll()
    let destination = moved.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().path
    guard lib.scope == .folder(destination), lib.active?.virtualCopy == "Proof",
          lib.selected == Set(family.map(\.id)), lib.visible.map(\.id) == family.map(\.id),
          !lib.folderRows.contains(where: { $0.path == night.path }),
          try row(shoot.path).count.photos == 1, try row(destination).count.photos == 2 else {
        throw Failure("Verified move failed to follow the active copy into its new folder")
    }
}
