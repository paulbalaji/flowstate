import AppKit
@testable import Flowstate
import Grain

@MainActor func checkCropSelection(_ folder: URL, changingTargets: Bool) throws -> Bool {
    guard hasSession else { return false }
    let root = folder.appending(path: changingTargets ? "Change Crop Targets" : "Leave Crop")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let photos = try (0..<3).map { i in
        let file = root.appending(path: "Frame-\(i).jpg")
        let bytes = try plainPicture(120, 80, white: 0.2 + 0.2 * CGFloat(i))
        try bytes.write(to: file)
        var photo = try workspacePhoto(file, bytes: bytes, width: 120, height: 80)
        photo.albums = i == 0 ? ["Finalists"] : i == 1 ? ["Other"] : []
        return photo
    }
    // Change who receives the turn, or commit it by leaving Crop.
    let ways = changingTargets ? ["Auto Sync off", "Auto Sync on", "Select All", "One"] : ["Return", "Right", "Finalists", "Other"]
    for way in ways {
        let modifier: NSEvent.ModifierFlags = way == "Right" ? .shift : .command
        print("Auto Sync · G, Frame-0, \(modifier == .shift ? "Shift" : "Command")-click Frame-1, R, \(way == "Auto Sync on" ? "" : "⌥⇧⌘A, ")⌘], \(way)\(way == "Other" ? ", Return" : "")")
        let project = try Project.fixture(at: root.appending(path: "Turn " + way))
        try project.save(photos)
        let lib = try Library(project: project)
        let stage = try Stage(lib)
        defer { stage.close() }
        lib.undo = stage.window.undoManager
        try stage.key(5, "g")
        try stage.click(photos[0].name)
        stage.window.passDoubleClickTime()
        try stage.click(photos[1].name, modifiers: modifier)
        try stage.key(15, "r")
        if way != "Auto Sync on" { try stage.key(0, "A", [.option, .command, .shift]) }
        try stage.key(30, "]", .command)
        guard lib.active?.name == photos[1].name, lib.selected.count == 2, lib.autoSync == (way != "Auto Sync on"), lib.cropTool,
              lib.cropEdits.turns == 1 else { throw Failure("No pending turn for two photos before \(way)") }
        switch way {
        case "Return": try stage.key(36, "\r")
        case "Auto Sync off", "Auto Sync on", "Select All", "One":
            if way == "Select All" { try stage.key(0, "a", .command) }
            else if way == "One" { try stage.click("Frame 2 · " + photos[1].name) }
            else { try stage.click("Auto Sync") }
            try stage.key(36, "\r")
        case "Right": try stage.key(124, "\u{f703}", [.numericPad, .function])
        default:
            try stage.click(way)
            let stays = way == "Other"
            guard lib.visible.count == 1, lib.active?.id == photos[stays ? 1 : 0].id else { throw Failure("Collection did not open") }
            if stays { try stage.key(36, "\r") }
        }
        try waitFor("The active turn was lost after \(way)") { lib.photos[1].edits.turns == 1 || lib.error != nil }
        let screen = lib.photos.map(\.edits.turns), saved = try project.savedPhotos().map(\.edits.turns)
        let expected = ["Auto Sync off", "One"].contains(way) ? [0, 1, 0] : way == "Select All" ? [1, 1, 1] : [1, 1, 0]
        guard screen == expected, saved == screen else {
            throw Failure("After \(way), expected \(expected), saw \(screen), saved \(saved)")
        }
        print("PASS Auto Sync turn via \(way)")
    }

    guard !changingTargets else { return true }

    // A new turn cannot start from an offline Develop photo, even with Auto Sync.
    let lib = try localLibrary(root.appending(path: "Turn offline"))
    let stage = try Stage(lib)
    defer { stage.close() }
    lib.undo = stage.window.undoManager
    try stage.key(0, "a", .command)
    try stage.key(0, "A", [.option, .command, .shift])
    guard lib.autoSync, lib.selected.count == 2, let url = lib.active?.url else { throw Failure("Auto Sync not ready") }
    let away = url.appendingPathExtension("away")
    try FileManager.default.moveItem(at: url, to: away)
    lib.monitor?.request()
    try waitFor("Missing original not noticed") { lib.originalOffline }
    func verify(_ expected: [Int], _ step: String) throws {
        let saved = try lib.project.savedPhotos().map(\.edits.turns)
        guard saved == expected, lib.photos.map(\.edits.turns) == expected else {
            throw Failure("\(step) expected \(expected), saved \(saved)")
        }
    }
    try stage.click("Auto Sync")
    guard !lib.autoSync else { throw Failure("Auto Sync stayed on offline") }
    try stage.key(0, "A", [.option, .command, .shift])
    guard lib.autoSync else { throw Failure("Auto Sync shortcut stopped working offline") }
    let notice = lib.status
    try stage.key(30, "]", .command)
    try verify([0, 0], "Develop offline")
    try stage.key(33, "[", .command)
    try verify([0, 0], "Develop offline left")
    try stage.key(9, "v")
    try stage.key(15, "R", [.command, .shift])
    try stage.key(9, "V", [.command, .shift])
    try stage.key(9, "v", [.command, .option])
    try stage.key(32, "u", .command)
    try stage.key(46, "M", [.command, .option, .shift])
    guard lib.status == notice, lib.photos.allSatisfy({ $0.edits == $0.initialEdits }) else {
        throw Failure("Offline shortcuts changed the photo or replaced the notice")
    }
    try stage.key(5, "g")
    try stage.key(30, "]", .command)
    try verify([0, 1], "Grid with a missing original")
    guard lib.status.contains("Skipped 1 photo because the original is offline") else { throw Failure("No Grid skip notice") }
    let undo = try stage.keyEvent(6, "z", .command)
    if try !stage.window.handles(undo, in: lib) { lib.undo?.undo() }
    try verify([0, 0], "Undo mixed Grid turn")
    guard lib.active?.url == url, lib.selected.count == 2 else { throw Failure("Undo changed the Grid selection") }
    try FileManager.default.moveItem(at: away, to: url)
    lib.monitor?.request()
    // The audit can finish before Grid has replaced the failed read.
    try waitFor("Both originals did not become readable") {
        lib.photos.allSatisfy { lib.issue(for: $0) == nil && lib.viewer.canEdit($0, issue: nil) }
    }
    try stage.key(33, "[", .command)
    try verify([3, 3], "Grid after reconnect")
    try stage.key(2, "d")
    try stage.key(0, "A", [.option, .command, .shift])
    try stage.key(30, "]", .command)
    try verify([0, 0], "Develop after reconnect")
    return true
}

@MainActor func checkUndoAfterCrop(_ root: URL) throws -> Bool {
    for unflag in [false, true] {
        let lib = try localLibrary(root.appending(path: unflag ? "Unflag" : "Rate"))
        let stage = try Stage(lib), undo = UndoManager()
        defer { stage.close() }
        if unflag {
            lib.selectAll()
            lib.change { $0.flag = .pick }
            lib.scope = .picks
            lib.select(lib.photos[0])
        }
        lib.undo = undo
        let first = lib.photos[0]
        var edits = first.edits
        edits.exposure = 1
        lib.commit(first, edits)
        try nextTurn("Exposure")
        try stage.key(15, "r")
        try stage.key(30, "]", .command)
        guard lib.cropTool, lib.cropEdits.turns == 1 else { throw Failure("No pending turn") }
        if unflag { try stage.key(32, "u") }
        else { try stage.key(23, "%", .shift) }
        try waitFor("The mark did not leave the crop") { lib.current != first.id && lib.photos[0].edits.turns == 1 }
        guard unflag ? lib.photos[0].flag == .none : lib.photos[0].rating == 5 else { throw Failure("Missing mark") }
        for _ in 0..<3 where undo.canUndo {
            let before = lib.photos[0]
            let event = try stage.keyEvent(6, "z", .command)
            if try !stage.window.handles(event, in: lib) { undo.undo() }
            try nextTurn("Undo")
            guard lib.photos[0].mark != before.mark || lib.photos[0].edits != before.edits else { throw Failure("Empty Undo after leaving Crop") }
        }
        guard !undo.canUndo, lib.photos[0].mark == first.mark, lib.photos[0].edits == first.edits else {
            throw Failure("Undo did not end at the starting photo")
        }
    }
    return true
}
