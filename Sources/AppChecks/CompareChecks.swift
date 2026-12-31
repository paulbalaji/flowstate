import AppKit
@testable import Flowstate
import Grain
import ImageIO
import SQLite3

@MainActor func checkCompare(_ root: URL) throws {
    try checkStacks(root)
    let project = try Project.fixture(at: root.appending(path: "Compare"))
    let frames = try (0..<8).map { i in
        try workspacePhoto(root.appending(path: "burst-\(i).jpg"), bytes: Data([UInt8(i)]))
    }
    try project.save(frames)
    let lib = try Library(project: project)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    func key(_ input: String, shift: Bool = false) throws {
        let modifiers: NSEvent.ModifierFlags = shift ? .shift : []
        if lib.comparison?.handle(input, modifiers: modifiers, repeating: false, in: lib) == true { return }
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        guard let action = WorkspaceShortcut.resolve(input, modifiers: modifiers, single: lib.comparison != nil),
              lib.send(action) || lib.cull(action), lib.error == nil else { throw Failure("Compare key \(input)") }
    }
    let order = lib.visible.map(\.id)
    lib.select(lib.visible[7])
    try key("c")
    guard lib.active?.id == order[6] else { throw Failure("No previous candidate at the end of a shoot") }
    try key("g")
    guard lib.selected == [order[7]], lib.current == order[7] else { throw Failure("Compare changed the selection") }

    lib.ordering = .rating
    lib.current = order[0]
    lib.selected = [order[0], order[3]]
    try key("c")
    guard let pair = lib.comparison, lib.active?.id == order[3] else { throw Failure("Wrong second frame") }
    // Fit clicks publish the point before the view toggles zoom.
    pair.move(1, by: CGPoint(x: 0.25, y: 0.75), jump: true, in: lib)
    try key("z")
    guard pair.state.zoom, pair.pane(0).x == 0.25, pair.pane(1).y == 0.75 else { throw Failure("Compare zoom missed the point") }
    try key("k")
    pair.move(1, by: CGPoint(x: 0.125, y: 0), jump: false, in: lib)
    try key("k")
    pair.move(1, by: CGPoint(x: 0, y: -0.25), jump: false, in: lib)
    guard pair.pane(0).x == 0.25, pair.pane(1).x == 0.375, pair.pane(0).y == 0.5, pair.pane(1).y == 0.5
    else { throw Failure("Lock lost the candidate offset") }
    let viewport = CGRect(x: 96, y: 96, width: 960, height: 640)
    let tile = viewport.insetBy(dx: -96, dy: -96)
    guard PhotoCanvas.sharpArea(viewport, tile: nil) == nil,
          PhotoCanvas.sharpArea(viewport.offsetBy(dx: 97, dy: 0), tile: tile) == nil,
          PhotoCanvas.sharpArea(viewport, tile: tile) == viewport else { throw Failure("Preview passed as native detail") }
    try key("5")
    try key("p", shift: true)
    guard lib.active?.id == order[4], lib.photos.filter({ $0.rating != 0 || $0.flag != .none }).map(\.id) == [order[3]]
    else { throw Failure("Marking a candidate changed the pair or skipped a frame") }
    guard pair.state.zoom, pair.pane(1).x == 0.25, pair.pane(1).y == 0.5 else { throw Failure("Lost zoom on advance") }
    undo.undo()
    guard lib.active?.id == order[4], lib.photos.allSatisfy({ $0.flag == .none }) else { throw Failure("Undo after advancing") }
    undo.redo()
    try key("\u{f702}")
    guard lib.active?.id == order[3], lib.active?.flag == .pick,
          lib.active?.rating == 5 else { throw Failure("Wrong candidate after Redo") }
    try key("\r")
    try key("x", shift: true)
    guard lib.active?.id == order[0], lib.photos[pair.index(0)].flag == .reject else { throw Failure("Lost Select after Swap") }
    try key("\u{f700}")
    try key("u")
    try key("\u{f703}")
    guard lib.active?.id == order[1] else { throw Failure("Next candidate followed the changed rating order") }
    try key("g")
    guard lib.selected == [order[0], order[3]], lib.current == order[3], lib.active?.flag == Flag.none,
          try project.savedPhotos().allSatisfy({ $0.flag == .none }) else { throw Failure("Lost selection or marks on return") }

    // A filter can hide either member of the pair while it is being judged.
    lib.selected = [order[0]]
    lib.current = order[0]
    lib.filter = SavedFilter(name: "", stars: 0, exact: true)
    try key("c")
    guard let hidden = lib.active?.id else { throw Failure("No candidate under a rating filter") }
    try key("2")
    try key("p")
    guard !lib.visible.contains(where: { $0.id == hidden }), lib.active?.id == hidden,
          lib.active?.flag == .pick else { throw Failure("A filtered candidate lost its next mark") }
    lib.sheet = .export
    guard lib.sheet == .export, lib.selection.map(\.id) == [hidden] else { throw Failure("Export missed a filtered candidate") }
    lib.sheet = nil
    try key("d")
    undo.beginUndoGrouping()
    lib.change { $0.edits.exposure = 1 }
    undo.endUndoGrouping()
    guard lib.develop, lib.active?.id == hidden, lib.active?.edits.exposure == 1,
          lib.selection.map(\.id) == [hidden] else { throw Failure("Develop edited a different photo after Compare") }
    undo.undo()
    guard lib.active?.id == hidden, lib.active?.edits.exposure == 0 else { throw Failure("Undo lost the filtered candidate") }
    lib.step(1)
    guard lib.current == lib.visible.first?.id, lib.selected.count == 1 else { throw Failure("Could not leave the filtered candidate") }
    try key("g")
    lib.filter = SavedFilter(name: "")
    lib.current = order[3]
    lib.selected = Set(order)
    try key("c")
    guard let burst = lib.comparison, burst.state.count == 6 else { throw Failure("Lost the burst") }
    var seen = Set<Photo.ID>()
    for _ in order {
        let warm = Set(burst.upcoming.map(\.index))
        for i in 0..<6 { seen.insert(lib.photos[burst.index(i)].id) }
        try key("\u{f703}")
        guard warm.count <= 8, warm.contains(burst.pane(burst.state.active).index), lib.photos[burst.index(0)].id == order[3]
        else { throw Failure("Stepped past a buffered photo or replaced Select") }
    }
    guard seen == Set(order) else { throw Failure("Unreachable burst frames") }
    try key("g")
    guard lib.selected == Set(order), lib.current == order[3] else { throw Failure("Lost the burst selection") }

    lib.select(frames[0])
    undo.beginUndoGrouping()
    lib.createCopy()
    undo.endUndoGrouping()
    guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No copy to compare") }
    lib.selected = [frames[0].id, copy.id]
    lib.current = frames[0].id
    guard lib.send(.comparePhotos), lib.active?.id == copy.id else { throw Failure("Wrong copy selected") }
    undo.undo()
    guard lib.comparison == nil, lib.active?.id == frames[0].id, lib.photos.count == frames.count
    else { throw Failure("Compare kept a deleted candidate after Undo") }
}

@MainActor private func checkStacks(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Stacks"))
    var frames = try (0..<8).map { i in
        try workspacePhoto(root.appending(path: "exposure-\(i).jpg"), bytes: Data([UInt8(i)]), camera: "Test")
    }
    // One shot has two files. A rated JPEG must protect its RAW as well.
    frames[6].rating = 4
    frames[7].flag = .pick
    frames[7].albums.insert("Delivery")
    frames.append(try workspacePhoto(root.appending(path: "exposure-6.DNG"), bytes: Data([9]), camera: "Test"))
    try project.save(frames)
    let lib = try Library(project: project)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    func perform(_ action: () -> Void) throws {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
        if let error = lib.error { throw Failure(error) }
    }
    lib.selectAll()
    try perform { lib.send(.stack) }
    guard lib.visible.count == 1, lib.selection.count == 1,
          lib.activeStack?.shots == 8, lib.statisticsPhotos.count == 9 else {
        throw Failure("A closed burst lost a file or selected a hidden member")
    }
    lib.targetCollection = "Delivery"
    try perform { lib.send(.addTarget) }
    // A repeated B has no work. An explicit empty group would consume the next Undo.
    lib.send(.addTarget)
    guard try project.savedPhotos().filter({ $0.albums.contains("Delivery") }).map(\.id) == [frames[0].id, frames[7].id]
    else { throw Failure("Target collection included hidden files") }
    undo.undo()
    guard try project.savedPhotos().filter({ $0.albums.contains("Delivery") }).map(\.id) == [frames[7].id]
    else { throw Failure("Undo changed an existing collection member") }
    lib.send(.toggleStack)
    guard lib.visible.count == 9 else { throw Failure("A paired JPEG disappeared") }
    lib.select(frames[6])
    try perform { lib.send(.promote) }
    lib.send(.toggleStack)
    guard lib.current == frames[8].id, lib.selection.map(\.id) == [frames[8].id] else {
        throw Failure("Closing the stack left a hidden selection or promoted a JPEG over its RAW")
    }
    guard lib.send(.comparePhotos), let session = lib.comparison, session.slots.count == 8,
          !session.slots.contains(6), session.state.count == 6 else { throw Failure("Wrong burst in Compare") }
    let winner = session.active
    try perform { lib.chooseFromStack(session) }
    let saved = try project.savedPhotos()
    guard lib.comparison == nil, lib.visible.count == 1, lib.current == frames[winner].id,
          saved[winner].flag == .pick, saved[6].rating == 4, saved[6].flag == .none,
          saved[7].flag == .pick, saved[8].flag == .none, saved.filter({ $0.flag == .reject }).count == 5 else {
        throw Failure("Choosing a burst winner overwrote a protected shot or missed a loser")
    }
    undo.undo()
    let restored = try project.savedPhotos()
    guard restored.map(\.flag) == frames.map(\.flag), lib.current == frames[8].id, lib.visible.first?.id == frames[8].id else {
        throw Failure("Undo lost the previous top or marks")
    }
    lib.selectAll()
    lib.autoSync = true
    guard let top = lib.active else { throw Failure("The closed stack has no photo") }
    var edits = top.edits
    edits.exposure = 1
    try perform { lib.commit(top, edits) }
    guard try project.savedPhotos().filter({ $0.edits.exposure == 1 }).map(\.id) == [top.id] else {
        throw Failure("Auto Sync on a closed stack reached hidden photos")
    }
    undo.undo()
    lib.autoSync = false

    // A hidden shot and the top photo stay in their places in the stack when their files turn up in another folder.
    guard let hidden = lib.photos.first(where: { $0.id == frames[3].id }), hidden.stack?.shot ?? 1 > 1 else {
        throw Failure("The fourth frame is not a hidden shot")
    }
    let stacks = lib.photos.map(\.stack), elsewhere = root.appending(path: "Found")
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    for (photo, byte) in [(hidden, UInt8(3)), (top, 9)] {
        let found = elsewhere.appending(path: photo.name)
        try Data([byte]).write(to: found)
        lib.applyRelinks([photo.url: try project.relinkForCheck(photo, to: found)])
        let reopened = try Library(project: project)
        for library in [lib, reopened] {
            guard library.photos.contains(where: { $0.url == found && $0.stack == photo.stack }), library.photos.map(\.stack) == stacks,
                  library.visible.map(\.name) == [top.name], library.active?.name == top.name else {
                throw Failure("Locate Original took \(photo.name) out of its stack")
            }
        }
    }
    try perform { lib.send(.unstack) }
    guard lib.visible.count == 9, try project.savedPhotos().allSatisfy({ $0.stack == nil }) else {
        throw Failure("Unstack left a photo hidden")
    }
}

/// Ten shots a second, starting at `minute`.
@MainActor func writeBurst(_ numbers: ClosedRange<Int>, minute: Int, in folder: URL) throws -> [URL] {
    guard let source = CGImageSourceCreateWithData(try workspaceJPEG() as CFData, nil) else { throw Failure("No picture") }
    return try numbers.map { i in
        let file = folder.appending(path: String(format: "DCIM/%d-%02d.jpg", minute, i))
        guard let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil) else { throw Failure("No burst") }
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test Body"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: String(format: "2026:04:20 05:%02d:%02d", minute, i / 10),
                kCGImagePropertyExifSubsecTimeOriginal: String(format: "%d0", i % 10)
            ]
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure("No burst") }
        return file
    }
}

/// Imports a burst in every way through the workspace, and works with the stack by click and key.
@MainActor func checkBurstImport(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "Bursts", directoryHint: .isDirectory)
    let shoot = base.appending(path: "Shoot"), card = base.appending(path: "Card"), copies = base.appending(path: "Copies", directoryHint: .isDirectory)
    for folder in [shoot.appending(path: "DCIM"), card.appending(path: "DCIM"), copies] {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let first = base.appending(path: "first.jpg")
    try workspaceJPEG().write(to: first)
    let stage = try Stage(base.appending(path: "Project"), photo: first)
    defer { stage.close() }
    let lib = stage.lib, spoken = stage.spoken
    func stacked() throws -> [String: Photo.Stack] {
        let saved = try lib.project.savedPhotos()
        guard saved.map(\.stack) == lib.photos.map(\.stack) else { throw Failure("The catalogue has other stacks than the grid") }
        return Dictionary(uniqueKeysWithValues: saved.compactMap { photo in photo.stack.map { (photo.url.lastPathComponent, $0) } })
    }
    func offered(_ label: String?, _ step: String) throws {
        try waitFor("\(step) did not finish") { lib.job == nil }
        // What follows an import in the background must not take the offer away.
        try waitFor("\(step) did not check the originals") { !lib.checkingOriginals }
        lib.index()
        guard lib.error == nil, lib.burstOffer?.label == label, label.map({ spoken.contains($0) }) ?? true else {
            throw Failure("\(step): \(lib.error ?? lib.burstOffer?.label ?? "no offer"), expected \(label ?? "none")")
        }
    }

    // Add leaves every photo visible until the click.
    _ = try writeBurst(1...3, minute: 10, in: shoot)
    try stage.open(shoot, "Import 3 photos")
    try stage.click("Import 3 photos")
    try offered("Stack 1 burst (3 shots)", "Add")
    guard lib.visible.count == 4, try stacked().isEmpty else { throw Failure("Add stacks without asking") }
    try stage.click("Stack 1 burst (3 shots)")
    guard try stacked().count == 3, lib.visible.count == 2, lib.burstOffer == nil,
          ["1 of ", "2 of "].contains(String(lib.selectionSummary.prefix(5))), lib.selectionSummary.hasSuffix(" of 2 shown · 2 hidden in stacks · 1 selected") else { throw Failure("The offer does not stack the burst: \(lib.selectionSummary)") }

    // Another top by key, then two more frames of the same burst. They go behind it.
    try stage.photoHasKeys(after: "Import")
    guard let top = lib.visible.first(where: { $0.stack != nil }) else { throw Failure("The burst has no top") }
    lib.select(top)
    try stage.key(1, "s")
    try stage.key(124, "\u{F703}")
    try stage.key(1, "S", .shift)
    try stage.key(1, "s")
    guard lib.active?.name == "10-02.jpg", lib.visible.count == 2, try stacked()["10-02.jpg"]?.shot == 1 else {
        throw Failure("S, → and ⇧S do not choose another top: \(stage.state), stacks \(try stacked().mapValues(\.shot))")
    }
    // A closed stack is one photo for a mark and for an export.
    try stage.key(35, "p")
    guard lib.photos.filter({ $0.flag == .pick }).map(\.name) == ["10-02.jpg"], lib.selection.count == 1 else {
        throw Failure("A mark on a closed stack reaches hidden photos")
    }
    try stage.click(Page.export.rawValue)
    try waitFor("Export doesn’t say that a closed stack is 1 photo") { spoken.contains("Export 1 photo") }
    try stage.key(53, "\u{1b}")
    try stage.photoHasKeys(after: "Export")
    let before = try stacked()
    let later = try writeBurst(4...5, minute: 10, in: shoot)
    lib.ingest(later, destination: nil, photographer: "")
    try offered("Add 2 photos to 1 stack", "A second Add")
    guard lib.visible.count == 4 else { throw Failure("A second Add hides its photos") }
    try stage.click("Add 2 photos to 1 stack")
    var after = try stacked()
    guard lib.visible.count == 2, Set(after.values.map(\.id)).count == 1, after["10-04.jpg"]?.shot == 4, after["10-05.jpg"]?.shot == 5,
          before.allSatisfy({ after[$0] == $1 }), lib.photos.count(where: { $0.flag == .pick }) == 1 else {
        throw Failure("New frames change the stack they join: \(after)")
    }
    guard let undo = lib.undo else { throw Failure("The window has no Undo") }
    undo.undo()
    guard try stacked() == before, lib.visible.count == 4 else { throw Failure("Undo does not take just the new frames out") }
    undo.redo()
    after = try stacked()

    // Stop says nothing. The next import sees the frames that were left.
    let rest = try writeBurst(1...40, minute: 20, in: shoot)
    lib.ingest(rest, destination: nil, photographer: "")
    try waitFor("Add did not start") { lib.photos.count(where: { !$0.needsDetails }) >= 9 || lib.job == nil }
    lib.job?.cancel()
    try waitFor("Add did not stop") { lib.job == nil }
    let known = Set(lib.photos.map(\.url)), missing = rest.filter { !known.contains($0) }
    guard !missing.isEmpty, missing.count < 40, lib.burstOffer == nil else { throw Failure("A stopped Add offers part of a burst, or it was not stopped") }
    lib.ingest(missing, destination: nil, photographer: "")
    try offered("Stack 1 burst (40 shots)", "Add after Stop")
    // The next action is an answer too. The menu still knows the burst.
    try stage.key(124, "\u{F703}")
    guard lib.burstOffer == nil, !spoken.contains("Stack 1 burst (40 shots)"), try stacked() == after else { throw Failure("The offer outlives the next key") }
    lib.stackBursts()
    guard try stacked().count == 45, lib.visible.count == 3 else { throw Failure("Stack Bursts misses the burst: \(lib.status)") }

    // Copy from a card, then the same card again with two more frames.
    lib.ingest([first], destination: copies, photographer: "")
    try offered(nil, "Copy of one photo")
    for (range, label) in [(1...3, "Stack 1 burst (3 shots)"), (4...5, "Add 2 photos to 1 stack")] {
        _ = try writeBurst(range, minute: 30, in: card)
        let button = "Import \(range.count) photos"
        try stage.open(card, button)
        try stage.click("Copy")
        try waitFor("Copy does not start in the last folder") { spoken.texts.contains { $0.hasPrefix("To " + copies.folderLabel + "\n") } }
        try stage.click(button)
        try offered(label, "Copy")
        try stage.click(label)
    }
    let copied = try lib.project.savedPhotos().filter { $0.name.hasPrefix("30-") }
    guard copied.count == 5, copied.allSatisfy({ $0.url.deletingLastPathComponent().path == copies.path }), Set(copied.map(\.stack?.id)).count == 1,
          copied.map(\.stack?.shot) == [1, 2, 3, 4, 5], lib.visible.count == 5 else { throw Failure("Copy splits a burst: \(copied.map(\.stack))") }

    // ⇧⌘G and ⌘G.
    guard let last = lib.visible.first(where: { $0.name == "30-01.jpg" }) else { throw Failure("The copied stack has no top") }
    lib.select(last)
    try stage.key(5, "G", [.command, .shift])
    guard lib.visible.count == 9, try stacked().count == 45 else { throw Failure("⇧⌘G does not open the stack for good") }
    lib.selected = Set(copied.map(\.id))
    try stage.key(5, "g", .command)
    guard lib.visible.count == 5, try stacked().count == 50, lib.active?.name == "30-01.jpg" else { throw Failure("⌘G does not stack the selection") }

    // Half a burst went to one folder, stacked or not. The card comes back with the rest, for another folder.
    for (minute, stacks) in [(40, false), (50, true)] {
        let old = try manager.contentsOfDirectory(at: card.appending(path: "DCIM"), includingPropertiesForKeys: nil)
        for file in old { try manager.removeItem(at: file) }
        let one = copies.appending(path: "One \(minute)", directoryHint: .isDirectory), two = copies.appending(path: "Two \(minute)", directoryHint: .isDirectory)
        for folder in [one, two] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
        lib.ingest(try writeBurst(1...3, minute: minute, in: card), destination: one, photographer: "")
        try offered("Stack 1 burst (3 shots)", "The first half")
        if stacks { try stage.click("Stack 1 burst (3 shots)") }
        // Import then starts in the second folder.
        let other = base.appending(path: "other-\(minute).jpg")
        try (workspaceJPEG() + Data([UInt8(minute)])).write(to: other)
        lib.ingest([other], destination: two, photographer: "")
        try offered(nil, "Copy of another photo")
        _ = try writeBurst(4...5, minute: minute, in: card)
        try stage.open(card, "Import 2 photos")
        guard spoken.texts.contains("3 photos are already in One \(minute)") else { throw Failure("Import does not say where the first half is") }
        try stage.click("Copy")
        try waitFor("Copy does not start in the last folder") { spoken.texts.contains { $0.hasPrefix("To " + two.folderLabel + "\n") } }
        // As from a card. The check has no removable drive.
        lib.importCards = [card]
        lib.importDraft?.testDrives = [card, copies]
        try stage.click("Import 2 photos")
        let label = stacks ? "Add 2 photos to 1 stack" : "Stack 1 burst (5 shots)"
        try offered(label, "The second half")
        guard spoken.texts.contains(where: { $0 == "3 already in One \(minute) · 2 photos copied and checked." }) else {
            throw Failure("The offer hides what was copied: \(lib.status), \(spoken.texts)")
        }
        try stage.click(label)
        let burst = try lib.project.savedPhotos().filter { $0.name.hasPrefix("\(minute)-") }
        guard burst.count == 5, Set(burst.map(\.stack?.id)).count == 1, burst.map(\.stack?.shot) == [1, 2, 3, 4, 5],
              burst.map({ $0.url.deletingLastPathComponent().lastPathComponent }) == ["One \(minute)", "One \(minute)", "One \(minute)", "Two \(minute)", "Two \(minute)"] else {
            throw Failure("Two folders split a burst: \(burst.map(\.stack))")
        }
    }
    return true
}

private func classicSQL(_ classic: URL, _ statement: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(classic.path, &db) == SQLITE_OK else { throw Failure("Cannot create the Lightroom catalogue") }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw Failure(String(cString: sqlite3_errmsg(db))) }
}

@MainActor func classicFixture(_ base: URL, count: Int = 3, edits: String = "") throws -> URL {
    let classic = base.appending(path: "Test.lrcat")
    try FileManager.default.createDirectory(at: base.appending(path: "DCIM"), withIntermediateDirectories: true)
    _ = try writeBurst(1...count, minute: 10, in: base)
    var statement = """
      CREATE TABLE Adobe_variablesTable(name,value);
      INSERT INTO Adobe_variablesTable VALUES('Adobe_DBVersion','1504001');
      CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
      INSERT INTO AgLibraryRootFolder VALUES(1,'\(base.path.replacingOccurrences(of: "'", with: "''"))/');
      CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
      INSERT INTO AgLibraryFolder VALUES(1,1,'DCIM/');
      CREATE TABLE AgLibraryFile(id_local,folder,baseName,extension);
      CREATE TABLE Adobe_images(id_local,id_global,rootFile,masterImage,rating,pick,colorLabels,captureTime,fileWidth,fileHeight,orientation,copyName);
      CREATE TABLE AgLibraryCollection(id_local,name,creationId,systemOnly);
      CREATE TABLE AgLibraryCollectionImage(image,collection);
      CREATE TABLE Adobe_imageDevelopSettings(hasDevelopAdjustmentsEx,hasDevelopAdjustments,hasMasks,hasBigData,hasRetouch,image,text);
      CREATE TABLE Adobe_libraryImageDevelopSnapshot(image);
      CREATE TABLE Adobe_libraryImageDevelopHistoryStep(image);
      CREATE TABLE AgLibraryFolderStack(stack);
      CREATE TABLE AgLibraryCollectionStack(stack);
      CREATE TABLE AgLibraryDuplicateStack(stack);
      CREATE TABLE AgLibraryKeywordImage(image);
      CREATE TABLE AgLibraryIPTC(caption);
      CREATE TABLE Adobe_AdditionalMetadata(xmp);
      """
    for i in 1...count {
        statement += "INSERT INTO AgLibraryFile VALUES(\(i),1,'10-0\(i)','jpg');"
        statement += "INSERT INTO Adobe_images VALUES(\(i),'\(i)',\(i),NULL,0,0,NULL,'2026-04-20T05:10:00',24,16,'AB',NULL);"
    }
    try classicSQL(classic, statement + edits)
    return classic
}

extension Stage {
    func importClassic(_ classic: URL, _ button: String) throws {
        lib.reviewClassic(classic)
        try waitFor("Lightroom's catalogue was not read") { lib.job == nil }
        guard lib.error == nil, lib.classicPlan?.count ?? 0 > 0 else { throw Failure("Nothing to import: \(lib.error ?? "")") }
        try waitFor("No \(button)") { spoken.contains(button) }
        try click(button)
        try waitFor("\(button) did not finish") { lib.job == nil && lib.classicDone }
        try waitFor("No Show in Library") { spoken.contains("Show in Library") }
        try click("Show in Library")
        try waitFor("The photos were not read") { lib.job == nil && !lib.photos.contains(where: \.needsDetails) }
    }
}

/// Whatever selects a photo by its identity opens its stack. A key never reaches a photo that the grid hides.
@MainActor func checkHiddenPhotos(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Hidden", directoryHint: .isDirectory)
    let out = base.appending(path: "Out", directoryHint: .isDirectory)
    for folder in [base.appending(path: "DCIM"), out] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let first = base.appending(path: "first.jpg")
    try workspaceJPEG().write(to: first)
    let stage = try Stage(base.appending(path: "Project"), photo: first)
    defer { stage.close() }
    let lib = stage.lib
    guard let undo = lib.undo else { throw Failure("The window has no Undo") }
    func id(_ name: String) throws -> Photo.ID {
        guard let photo = lib.photos.first(where: { $0.name == name && $0.virtualCopy == nil }) else { throw Failure("No \(name)") }
        return photo.id
    }
    func close(_ name: String) throws {
        if try lib.stack(id(name))?.expanded == true { try lib.toggleStack(id(name)) }
        guard try lib.stack(id(name))?.expanded == false else {
            throw Failure("\(name) is in no closed stack: \(String(describing: lib.stack(try id(name)))), presenting \(lib.presenting), develop \(lib.develop), job \(lib.job != nil)")
        }
    }
    func unstack(_ name: String) throws {
        _ = try lib.project.afterSaves()
        try close(name)
        let top = try id(name)
        lib.select([top])
        try stage.key(5, "G", [.command, .shift])
        guard lib.stack(top) == nil else { throw Failure("Unstack \(name): \(lib.error ?? stage.state)") }
    }
    /// Presses X. It must reach just these photos, and the grid must show each of them.
    func reaches(_ names: Set<String>, _ step: String) throws {
        let chosen = Set(lib.photos.filter { lib.selected.contains($0.id) }.map(\.name))
        try stage.key(7, "x")
        let rejected = lib.photos.filter { $0.flag == .reject }
        let unseen = rejected.filter { lib.visibleIndex($0.id) == nil }.map(\.name)
        if !rejected.isEmpty { undo.undo() }
        guard chosen == names, Set(rejected.map(\.name)) == names, unseen.isEmpty else {
            throw Failure("\(step) selects \(chosen.sorted()), and X rejects \(rejected.map(\.name)), hidden \(unseen)")
        }
        guard !lib.photos.contains(where: { $0.flag == .reject }) else { throw Failure("Undo keeps a reject") }
    }
    var failures = [String]()
    func attempt(_ body: () throws -> Void) { do { try body() } catch { failures.append(error.localizedDescription) } }

    // Edits from a second Lightroom import reach a frame inside a closed stack.
    let classic = try classicFixture(base)
    try stage.importClassic(classic, "Import 3 photos")
    try stage.photoHasKeys(after: "Import from Lightroom")
    lib.selected = try [id("10-01.jpg"), id("10-02.jpg"), id("10-03.jpg")]
    lib.current = try id("10-01.jpg")
    try stage.key(5, "g", .command)
    guard lib.visible.count == 2 else { throw Failure("⌘G does not stack the Lightroom photos: \(stage.state)") }
    try classicSQL(classic, "INSERT INTO Adobe_imageDevelopSettings VALUES(1,NULL,0,0,NULL,2,'s={ProcessVersion=\"15.4\", Exposure2012=2}')")
    try stage.importClassic(classic, "Import Edits")
    attempt { try reaches(["10-02.jpg"], "Show in Library after Import Edits") }

    attempt {
        // Three hidden frames match a filter, and their export is stopped after the filter is gone.
        lib.ingest(try writeBurst(1...3, minute: 20, in: base), destination: nil, photographer: "")
        try waitFor("Add did not finish") { lib.job == nil }
        try waitFor("The originals were not checked") { !lib.checkingOriginals }
        try nextTurn("The offer was not drawn")
        guard lib.burstOffer?.label == "Stack 1 burst (3 shots)", stage.spoken.contains("Stack 1 burst (3 shots)") else { throw Failure("No offer: \(lib.burstOffer?.label ?? lib.status)") }
        try stage.click("Stack 1 burst (3 shots)")
        guard try lib.stack(id("20-01.jpg"))?.shots == 3 else { throw Failure("The offer does not stack: \(lib.status), can \(lib.canStack), \(lib.burstOffer?.label ?? "no offer")") }
        try close("10-01.jpg")
        let hidden: Set = ["10-03.jpg", "20-02.jpg", "20-03.jpg"]
        try lib.change(Set(hidden.map(id))) { $0.rating = 5 }
        lib.filter.stars = 5
        lib.selectAll()
        guard Set(lib.selection.map(\.name)) == hidden else { throw Failure("The filter does not show the frames") }
        var result: Result<DeliveryBatch, Error>?
        Task {
            do { result = .success(try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: out, options: ExportOptions())) }
            catch { result = .failure(error) }
        }
        try waitFor("Export preparation did not end") { result != nil }
        guard let batch = try result?.get() else { throw Failure("No export plan") }
        _ = withObservationTracking { lib.exporting } onChange: { MainActor.assumeIsolated { lib.job?.cancel() } }
        lib.export(batch)
        lib.clearFilters()
        try waitFor("Export did not stop") { lib.job == nil && lib.exportSummary != nil }
        try stage.click("Export cancelled")
        try waitFor("Stopped exports have no Show in Library") { stage.spoken.contains("Show in Library") }
        try stage.click("Show in Library")
        attempt { try reaches(hidden, "Show in Library after a stopped export") }
        lib.exportAgain()
        try waitFor("Export Again did not end") { lib.job == nil }
        let written = Set(try FileManager.default.contentsOfDirectory(atPath: out.path))
        if written != hidden { failures.append("Export Again writes \(written.sorted())") }
        lib.cancelPresentation()

        // The original of a copy is inside a closed stack when the copy goes.
        try close("10-01.jpg")
        try close("20-01.jpg")
        try lib.select([id("20-02.jpg")])
        lib.createCopy()
        guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
        try close("20-01.jpg")
        lib.select(copy)
        lib.askToRemove()
        lib.confirmRemoval()
        attempt { try reaches(["20-02.jpg"], "Remove Virtual Copy") }

        // D in Compare keeps its photo on screen. Undo then hides that photo in a stack again.
        try unstack("20-01.jpg")
        lib.selected = try [id("20-02.jpg"), id("20-03.jpg")]
        lib.current = try id("20-02.jpg")
        try stage.key(8, "c")
        guard lib.comparison != nil else { throw Failure("C does not compare") }
        try stage.key(2, "d")
        guard lib.develop, lib.keepingCandidate, lib.active?.name == "20-03.jpg" else { throw Failure("D opens \(lib.active?.name ?? "nothing")") }
        undo.undo()
        attempt { try reaches(["20-01.jpg"], "Undo in Develop") }
        lib.send(.grid)

        // Two bursts end up in one stack. Each shot keeps a number of its own.
        try unstack("10-01.jpg")
        // A slow drive can fill the save queue between the two keys.
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        try pauseEditing(lib.project, until: gate)
        DispatchQueue.main.async { gate.signal() }
        try unstack("20-01.jpg")
        lib.selected = try [id("10-01.jpg"), id("20-01.jpg")]
        try stage.key(5, "g", .command)
        lib.selectAll()
        lib.stackBursts()
        let shots = lib.photos.compactMap(\.stack)
        if Set(shots.map(\.id)).count != 1 || shots.map(\.shot).sorted() != [1, 2, 3, 4, 5, 6] || lib.status != "Added 4 photos to 1 stack" {
            failures.append("Two bursts in one stack have the shots \(shots.map(\.shot)): \(lib.status)")
        }
    }
    guard failures.isEmpty else { throw Failure(failures.joined(separator: "\n")) }
    return true
}
