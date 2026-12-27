import AppKit
import Grain

@MainActor func checkCompare(_ root: URL) throws {
    try checkStacks(root)
    let catalogue = try Catalogue(at: root.appending(path: "Compare"))
    let frames = try (0..<8).map { i in
        try workspacePhoto(root.appending(path: "burst-\(i).jpg"), bytes: Data([UInt8(i)]))
    }
    try catalogue.save(frames)
    let lib = try Library(catalogue: catalogue)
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
          try catalogue.load().allSatisfy({ $0.flag == .none }) else { throw Failure("Lost selection or marks on return") }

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
    guard lib.sheetTargets == [hidden] else { throw Failure("Export missed a filtered candidate") }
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
    let catalogue = try Catalogue(at: root.appending(path: "Stacks"))
    var frames = try (0..<8).map { i in
        try workspacePhoto(root.appending(path: "exposure-\(i).jpg"), bytes: Data([UInt8(i)]), camera: "Test")
    }
    // One shot has two files. A rated JPEG must protect its RAW as well.
    frames[6].rating = 4
    frames[7].flag = .pick
    frames[7].albums.insert("Delivery")
    frames.append(try workspacePhoto(root.appending(path: "exposure-6.DNG"), bytes: Data([9]), camera: "Test"))
    try catalogue.save(frames)
    let lib = try Library(catalogue: catalogue)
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
    guard try catalogue.load().filter({ $0.albums.contains("Delivery") }).map(\.id) == [frames[0].id, frames[7].id]
    else { throw Failure("Target collection included hidden files") }
    undo.undo()
    guard try catalogue.load().filter({ $0.albums.contains("Delivery") }).map(\.id) == [frames[7].id]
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
    let saved = try catalogue.load()
    guard lib.comparison == nil, lib.visible.count == 1, lib.current == frames[winner].id,
          saved[winner].flag == .pick, saved[6].rating == 4, saved[6].flag == .none,
          saved[7].flag == .pick, saved[8].flag == .none, saved.filter({ $0.flag == .reject }).count == 5 else {
        throw Failure("Choosing a burst winner overwrote a protected shot or missed a loser")
    }
    undo.undo()
    let restored = try catalogue.load()
    guard restored.map(\.flag) == frames.map(\.flag), lib.current == frames[8].id, lib.visible.first?.id == frames[8].id else {
        throw Failure("Undo lost the previous top or marks")
    }
    try perform { lib.send(.unstack) }
    guard lib.visible.count == 9, try catalogue.load().allSatisfy({ $0.stack == nil }) else {
        throw Failure("Unstack left a photo hidden")
    }
}
