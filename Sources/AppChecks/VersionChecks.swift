import Foundation
@testable import Flowstate
@testable import Grain

@MainActor func checkVersions(_ root: URL) throws {
    let cache = root.appending(path: "Versions")
    let catalogue = try Catalogue.fixture(at: cache)
    let url = cache.appending(path: "Wedding.jpg"), bytes = Data([3, 2, 1])
    var photo = try workspacePhoto(url, bytes: bytes)
    photo.edits.exposure = 1
    photo.edits.grainType = .nightColour
    photo.editKeywords("Dress", replacing: [])
    let raw = try workspacePhoto(cache.appending(path: "Wedding.DNG"), bytes: Data([4]))
    try catalogue.save([photo, raw])
    let library = try Library(catalogue: catalogue)
    let undo = UndoManager()
    undo.groupsByEvent = false
    library.undo = undo
    func step(_ action: () -> Void) throws {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
        if let error = library.error { throw Failure(error) }
    }
    library.showOriginalIssues([url: .offline])
    library.scope = .unavailable
    try step { library.createCopy() }
    guard let copy = library.active, copy.virtualCopy != nil, copy.url == url, copy.edits == photo.edits,
          library.visible.map(\.id) == [photo.id, copy.id], library.unavailableCount == 2,
          !FileManager.default.fileExists(atPath: url.path) else { throw Failure("Offline virtual copy") }
    // Even a direct call bypassing the disabled menu must leave the group intact.
    library.ingest([url], destination: nil, photographer: "")
    try step { library.change { $0.rating = 4; $0.flag = .pick } }
    undo.undo()
    guard library.active?.rating == 0, library.active?.flag == Flag.none, library.waitsForCatalogue(redo: false) else {
        throw Failure("Could not undo marks during Add")
    }
    undo.undo()
    guard library.photos.last?.id == copy.id, library.error == "Finish importing first", let adding = library.job else {
        throw Failure("Undo removed a copy during Add")
    }
    // A disk check runs the main loop. Cancel first, before Add can check the deliberately absent original.
    library.cancelPresentation()
    adding.cancel()
    try waitForJob(library, "Cancelled Add did not end")
    let kept = try catalogue.savedPhotos()
    guard kept.count == 3, kept.last?.id == copy.id, kept.last?.rating == 0, kept.last?.flag == Flag.none else {
        throw Failure("Undo during Add did not preserve the unmarked copy")
    }
    undo.undo()
    guard library.unavailableCount == 1, try catalogue.savedPhotos().count == 2 else { throw Failure("Undo virtual copy") }
    library.sheet = .export
    undo.redo()
    guard try catalogue.savedPhotos().count == 2 else { throw Failure("Redo added a copy during export confirmation") }
    library.cancelPresentation()
    library.sheet = nil
    undo.redo()
    library.scope = .all
    try step {
        library.change([copy.id]) {
            $0.rating = 5
            $0.flag = .pick
            $0.editKeywords("Bride", replacing: ["Dress"])
        }
    }
    for order in [Ordering.added, .time, .rating] {
        library.ordering = order
        guard library.visible.map(\.id) == [photo.id, copy.id, raw.id],
              !library.isDuplicate(photo), library.photos.first?.keywords == ["Dress"] else {
            throw Failure("Copy order or independent metadata")
        }
    }
    library.scope = .picks
    library.filter.stars = 5
    library.filter.search = "bride"
    try waitFor("Virtual copy search did not finish") { !library.visible.isEmpty }
    guard library.visible.map(\.id) == [copy.id], library.counts(for: .camera).values.reduce(0, +) == 1 else {
        throw Failure("Filtered virtual copy")
    }
    library.clearFilters()
    library.scope = .all
    try bytes.write(to: url)
    try Data([4]).write(to: raw.url)
    library.showOriginalIssues([:])
    library.select(copy)
    library.send(.develop)
    try step { library.beginSnapshot(); library.saveSnapshot(" ") }
    guard let snapshot = library.active?.snapshots?.first, !snapshot.name.isEmpty else { throw Failure("Missing snapshot") }
    try step { library.beginSnapshot(snapshot); library.saveSnapshot("Delivered") }
    try step { library.monochrome() }
    _ = try catalogue.afterSaves()
    guard let mono = library.active?.edits, mono.profile.isMonochrome, !library.photos[0].edits.profile.isMonochrome,
          let saved = try Catalogue.fixture(at: cache).load().last, saved.snapshots?.first?.name == "Delivered",
          saved.snapshots?.first?.edits == photo.edits,
          saved.keywords == ["Bride"], saved.rating == 5, saved.flag == .pick else { throw Failure("Reopening versions") }
    library.selected = [copy.id, raw.id]
    library.autoSync = true
    try step { library.applySnapshot(snapshot) }
    guard library.active?.edits == photo.edits, library.photos[1].edits == raw.edits else { throw Failure("Snapshot leaked") }
    undo.undo()
    guard library.active?.edits == mono else { throw Failure("Snapshot Undo") }
    try step { library.deleteSnapshot(snapshot) }
    guard try catalogue.savedPhotos().last?.snapshots == nil else { throw Failure("Snapshot returned after deletion") }
    undo.undo()
    try step { library.resetBasic(.tone) }
    guard library.active?.edits.exposure == 0, library.photos[0].edits.exposure == 1 else { throw Failure("Reset copy") }
    undo.undo()
    library.beginSettings(.copySettings)
    library.confirmSettings([.exposure])
    library.select(raw)
    try step { library.paste() }
    guard library.active?.edits.exposure == 1 else { throw Failure("Paste from copy") }
    undo.undo()
    library.select(copy)
    library.selected = [copy.id, raw.id]
    try step { library.syncImmediately() }
    guard library.photos[1].edits.exposure == 1 else { throw Failure("Sync from copy") }
    undo.undo()
    let xmp = cache.appending(path: "Preset.xmp")
    try Data("""
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="2"/>
        </r:RDF>
        """.utf8).write(to: xmp)
    guard let preset = Preset.discover(in: [xmp]).presets.first else { throw Failure("Missing preset") }
    try checkOfflineEdits(root, preset: preset)
    print("PASS saved preview blocks edits, mixed batches skip offline originals and reconnect restores editing")
    try step { library.apply(preset, to: library.selected) }
    guard library.photos.map(\.edits.exposure) == [1, 2, 2] else { throw Failure("Preset targets") }
    var options = ExportOptions()
    options.format = .both
    guard try options.plan([photo, copy, raw, raw.copyVersion()]).map(\.filenames) ==
        [["Wedding.jpg", "Wedding.DNG"], ["Wedding-2.jpg"], ["Wedding-3.jpg", "Wedding-3.DNG"]] else {
        throw Failure("Copies broke RAW pairing or numbering")
    }
    let history = library.history(copy.id)
    try step { library.askToRemove(); library.confirmRemoval() }
    guard try catalogue.savedPhotos().map(\.id) == [photo.id, raw.id], try Data(contentsOf: url) == bytes else {
        throw Failure("Copy removal affected original")
    }
    undo.undo()
    guard let history, !history.isEmpty, library.history(copy.id) == history else { throw Failure("Undo lost Develop History") }
    undo.undo()
    guard library.active?.edits == mono, library.active?.snapshots?.first?.id == snapshot.id else {
        throw Failure("Undo after restoring a copy")
    }
    library.select(photo)
    library.askToRemove()
    guard library.sheetSelection.count == 2 else { throw Failure("Missing family in confirmation") }
    try step { library.confirmRemoval() }
    guard try catalogue.savedPhotos().map(\.id) == [raw.id], try Data(contentsOf: url) == bytes else {
        throw Failure("Original removal affected a file or left an orphan")
    }
    undo.undo()
    guard try catalogue.savedPhotos().count == 3, library.photos.last?.snapshots?.first?.id == snapshot.id else {
        throw Failure("Undo family removal")
    }
}

private let portraitPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

@MainActor private func checkOfflineEdits(_ root: URL, preset: Preset) throws {
    let drive = root.appending(path: "Drive"), away = root.appending(path: "Away")
    let file = drive.appending(path: "Proof.png")
    try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: false)
    try portraitPNG.write(to: file)
    let db = try Catalogue.fixture(at: root.appending(path: "Offline edits"))
    var source = try workspacePhoto(root.appending(path: "Source.png"), bytes: portraitPNG)
    try portraitPNG.write(to: source.url)
    let other = source.copyVersion()
    source.edits.exposure = -1
    try db.save([source, other])
    let lib = try Library(catalogue: db)
    lib.ingest([file], destination: nil, photographer: "")
    defer { lib.stopMonitoring() }
    try waitForJob(lib, "Offline fixture did not finish importing")
    guard let photo = lib.photos.first(where: { $0.url == file }) else { throw Failure("Missing offline fixture") }
    lib.select(photo)
    lib.send(.develop)
    lib.beginSnapshot()
    lib.saveSnapshot("Original")
    guard let snapshot = lib.active?.snapshots?.first else { throw Failure("Missing snapshot") }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    var edits = photo.edits
    edits.exposure = 1
    undo.beginUndoGrouping()
    // An edit lands before the monitor can report the missing drive.
    try FileManager.default.moveItem(at: drive, to: away)
    lib.commit(photo, edits)
    undo.endUndoGrouping()
    lib.startMonitoring()
    try waitFor("Missing original went unnoticed") { lib.issue(for: photo) == .offline }
    undo.undo()
    guard lib.active?.edits == photo.edits else { throw Failure("Offline Undo") }
    lib.run { _ = try await lib.viewer.load(photo, edge: 640) }
    try waitForJob(lib, "Saved preview did not load")
    undo.redo()
    lib.undo = nil
    guard lib.active?.edits == edits else { throw Failure("Offline Redo") }
    lib.commit(photo, photo.edits)
    lib.commit(photo, photo.edits, reset: true)
    lib.applySnapshot(snapshot)
    lib.send(.crop)
    lib.send(.heal)
    guard !lib.toolOpen else { throw Failure("An editing tool opened offline") }
    guard lib.active?.edits == edits else { throw Failure("Saved preview accepted an invisible edit") }

    lib.select(source)
    lib.selected = [source.id, other.id, photo.id]
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.exposure])
    lib.autoSync = true
    func check(_ exposure: Double) throws {
        let saved = try db.savedPhotos()
        guard saved.map(\.edits.exposure) == [exposure, exposure, 1], saved.last?.edits == edits else {
            throw Failure("Mixed selection changed the wrong photos")
        }
    }
    lib.syncImmediately()
    try check(-1)
    lib.apply(preset, to: lib.selected)
    try check(2)
    lib.paste()
    try check(-1)
    var adjustment = source.edits
    adjustment.exposure = 3
    lib.commit(source, adjustment)
    try check(3)

    lib.select(photo)
    lib.change {
        $0.rating = 4
        $0.flag = .pick
        $0.editKeywords("Proof", replacing: [])
        $0.albums.insert("Print")
    }
    try FileManager.default.moveItem(at: away, to: drive)
    lib.monitor?.request()
    try waitFor("Original did not return") { lib.issue(for: photo) == nil }
    lib.commit(photo, adjustment)
    guard lib.current == photo.id, let saved = try db.savedPhotos().last, saved.edits == adjustment,
          saved.rating == 4, saved.flag == .pick, saved.keywords == ["Proof"], saved.albums.contains("Print") else {
        throw Failure("Reconnect left Develop disabled or lost offline marks")
    }
}

@MainActor private func waitForJob(_ lib: Library, _ failure: String) throws {
    try waitFor(failure) { lib.job == nil }
    if let error = lib.error { throw Failure(error) }
}

@MainActor func checkRestoration(_ root: URL) throws {
    let bytes = portraitPNG
    // A catalogue saved with just a virtual copy must still allow removal and Undo.
    let db = try Catalogue.fixture(at: root.appending(path: "Orphan"))
    let file = root.appending(path: "Orphan.png")
    try bytes.write(to: file)
    let copy = try workspacePhoto(file, bytes: bytes).copyVersion()
    try db.save([copy])
    let library = try Library(catalogue: db)
    let history = UndoManager()
    history.groupsByEvent = false
    library.undo = history
    library.select(copy)
    library.askToRemove()
    history.beginUndoGrouping()
    library.change { $0.rating = 5 }
    history.endUndoGrouping()
    library.confirmRemoval()
    guard library.sheet == nil, library.error == "The project changed. Check the photos and try again.",
          try db.savedPhotos().first?.rating == 5 else { throw Failure("Removed a copy edited after confirmation opened") }
    library.cancelPresentation()
    history.beginUndoGrouping()
    library.askToRemove()
    library.confirmRemoval()
    history.endUndoGrouping()
    guard try db.savedPhotos().isEmpty else { throw Failure("Cannot remove an orphan copy") }
    history.undo()
    guard try db.savedPhotos().map(\.id) == [copy.id], library.active?.rating == 5, try Data(contentsOf: file) == bytes else {
        throw Failure("Removing an orphan copy lost the photo or its edits")
    }
    for (same, renamed) in [(true, false), (true, true), (false, false)] {
        let folder = root.appending(path: UUID().uuidString)
        let catalogue = try Catalogue.fixture(at: folder)
        let file = folder.appending(path: "portrait.png")
        try bytes.write(to: file)
        var original = try workspacePhoto(file, bytes: same ? bytes : Data([1]))
        original.edits.exposure = 2
        var first = original.copyVersion()
        first.snapshots = [.init(name: "Saved", edits: original.edits)]
        var second = original.copyVersion()
        second.editKeywords("Proof", replacing: [])
        let family = [original, first, second]
        try catalogue.save(family)
        let lib = try Library(catalogue: catalogue)
        let undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        func remove(_ photo: Photo) {
            undo.beginUndoGrouping()
            lib.select(photo)
            lib.askToRemove()
            lib.confirmRemoval()
            undo.endUndoGrouping()
        }
        lib.filter.search = "portrait"
        lib.clearFilters()
        remove(first)
        lib.filter.search = "Proof"
        try waitFor("Search after removal did not finish") { !lib.visible.isEmpty }
        guard lib.visible.map(\.id) == [second.id] else { throw Failure("Search followed the removed row") }
        lib.clearFilters()
        undo.undo()
        guard lib.visible.map(\.id) == family.map(\.id), try catalogue.savedPhotos().map(\.id) == family.map(\.id) else {
            throw Failure("Undo changed the export order")
        }
        if !same { remove(first) }
        remove(original)
        let imported = renamed ? folder.appending(path: "recovered.png") : file
        if renamed { try FileManager.default.moveItem(at: file, to: imported) }
        lib.ingest([imported], destination: nil, photographer: "")
        try waitForJob(lib, "Reimport did not finish")
        guard lib.photos.count == 1 else { throw Failure("Reimport: \(lib.status)") }
        undo.undo()
        if same {
            for photos in [lib.photos, try catalogue.savedPhotos()] {
                guard photos.map(\.virtualCopy) == family.map(\.virtualCopy), photos.allSatisfy({ $0.url == imported }),
                      photos[0].edits.exposure == 2,
                      photos[1].snapshots?.first?.id == first.snapshots?.first?.id else {
                    throw Failure("Reimport lost edits, copies or snapshots")
                }
            }
        } else {
            for attempt in 0..<2 {
                if attempt == 1 { undo.undo() }
                guard lib.error == "A different photo now uses this filename. Move it before trying Undo again.",
                      lib.photos.count == 1, lib.photos[0].digest != original.digest, try catalogue.savedPhotos().count == 1 else {
                    throw Failure("Undo attached edits to a different original")
                }
                lib.cancelPresentation()
                guard undo.canUndo else { throw Failure("Failed Undo was lost") }
            }
        }
    }
}

@MainActor func checkFindOriginal(_ root: URL) throws {
    let home = root.appending(path: "Find Original")
    let catalogue = try Catalogue.fixture(at: home)
    let url = home.appending(path: "Portrait.png")
    let bytes = portraitPNG
    try bytes.write(to: url)
    let original = try workspacePhoto(url, bytes: bytes)
    var copy = original.copyVersion()
    copy.edits.exposure = 1
    try catalogue.save([original, copy])
    let library = try Library(catalogue: catalogue)
    let options = ExportOptions()
    let plan = try options.plan([copy])[0]
    let renamed = home.appending(path: "From client.jpg")
    library.run {
        let result = try await library.worker.deliver(plan, folder: home, options: options, journal: Catalogue.Journal(catalogue))
        guard let file = result.written.first else { throw Failure("Export failed. \(result.failed)") }
        try FileManager.default.moveItem(at: file, to: renamed)
    }
    try waitForJob(library, "Export and rename did not finish")
    library.change([copy.id]) { $0.edits.exposure = -1 }
    library.scope = .picks
    library.findOriginal(renamed)
    try waitForJob(library, "Find Original did not finish")
    guard let hit = library.originalSearch?.matches.first, hit.exact, library.develop, library.active?.id == copy.id,
          library.active?.edits.exposure == -1 else { throw Failure("Lookup changed or lost the current edit") }
    let found = library.status
    library.select(original)
    let elsewhere = library.status
    library.select(copy)
    guard found.hasPrefix("Exported from this photo"), elsewhere == "Ready", library.status == "Ready", library.active?.id == copy.id else {
        throw Failure("The export's message stayed for another photo: \(found), \(elsewhere)")
    }
    let undo = UndoManager()
    undo.groupsByEvent = false
    library.undo = undo
    for asCopy in [false, true] {
        undo.beginUndoGrouping()
        library.recover(hit, asCopy: asCopy)
        undo.endUndoGrouping()
        let saved = try catalogue.savedPhotos()
        guard saved[1].edits.exposure == -1, saved[0].edits == original.edits,
              asCopy ? saved.count == 3 && saved.last?.edits == copy.edits : saved[1].snapshots?.first?.edits == copy.edits
        else { throw Failure("Lost a version while recovering an export") }
        undo.undo()
        let prior = try catalogue.savedPhotos()
        guard prior.count == 2, prior[1].snapshots == nil, prior[1].edits.exposure == -1,
              try Data(contentsOf: url) == bytes else { throw Failure("Undo failed to preserve the original and its edit") }
    }
}

@MainActor func checkProjectPosition(_ root: URL) throws {
    let folder = root.appending(path: "Position")
    let file = folder.appending(path: "Trip.flowstate")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let db = try Catalogue.project(file, cache: root, create: true)
    var photos = try (0..<5).map { index in
        var photo = try workspacePhoto(folder.appending(path: "frame-\(index).jpg"), bytes: Data([UInt8(index)]))
        photo.rating = 4
        return photo
    }
    let copy = photos[2].copyVersion()
    try db.save(photos + [copy])
    let lib = try Library(catalogue: db)
    lib.scope = .folder(folder.path)
    lib.includeSubfolders = false
    lib.ordering = .rating
    lib.filter = SavedFilter(name: "", search: "frame", stars: 3)
    try waitFor("Folder search did not finish") { !lib.visible.isEmpty }
    lib.select(copy)
    lib.send(.develop)
    lib.send(.crop)
    lib.autoSync = true
    lib.savePosition()
    lib.select(photos[1])
    func reopen() throws -> Library { try Library(catalogue: Catalogue.project(file, cache: root)) }
    let restored = try reopen()
    guard restored.scope == lib.scope, !restored.includeSubfolders, restored.filter == lib.filter,
          restored.ordering == .rating, restored.current == copy.id, restored.selected == [copy.id],
          restored.develop, !restored.cropTool, !restored.autoSync else {
        throw Failure("Reopening lost the selected copy or brought back a pending tool")
    }
    _ = try db.remove([copy])
    let removed = try reopen()
    guard !removed.develop, removed.current == photos[3].id else {
        throw Failure("A deleted copy opened another photo in Develop or lost the neighbouring frame")
    }
    removed.scope = .album("Set")
    removed.send(.develop)
    removed.savePosition()
    photos[3].rating = 1
    try db.save([photos[3]])
    let filtered = try reopen()
    guard !filtered.develop, filtered.scope == .album("Set"), filtered.current == photos[4].id else {
        throw Failure("A hidden photo opened the wrong edit")
    }
    guard filtered.selected == [photos[4].id], filtered.cull(.rate(5, advance: false)),
          try filtered.catalogue.savedPhotos().map(\.rating) == [4, 4, 4, 1, 5] else {
        throw Failure("Rating after reopen changed a hidden photo")
    }
    print("PASS rating after reopen changes only the visible neighbour")
}
