import AppKit
@testable import Flowstate
import Grain

@MainActor func checkCropSelection(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let photos = try (0..<3).map { i in
        let file = root.appending(path: "Frame-\(i).jpg")
        let bytes = try plainPicture(120, 80, white: 0.2 + 0.2 * CGFloat(i))
        try bytes.write(to: file)
        var photo = try workspacePhoto(file, bytes: bytes, width: 120, height: 80)
        photo.albums = i == 0 ? ["Finalists"] : i == 1 ? ["Other"] : []
        return photo
    }
    // The same turn, committed by Return, leaving the photo or leaving for a collection.
    for way in ["Return", "Right", "Finalists", "Other", "Auto Sync off", "Auto Sync on", "Select All", "One"] {
        let modifier: NSEvent.ModifierFlags = way == "Right" ? .shift : .command
        print("Auto Sync · G, Frame-0, \(modifier == .shift ? "Shift" : "Command")-click Frame-1, R, \(way == "Auto Sync on" ? "" : "⌥⇧⌘A, ")⌘], \(way)\(way == "Other" ? ", Return" : "")")
        let catalogue = try Catalogue.fixture(at: root.appending(path: "Turn " + way))
        try catalogue.save(photos)
        let lib = try Library(catalogue: catalogue)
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
        let screen = lib.photos.map(\.edits.turns), saved = try catalogue.savedPhotos().map(\.edits.turns)
        let expected = ["Auto Sync off", "One"].contains(way) ? [0, 1, 0] : way == "Select All" ? [1, 1, 1] : [1, 1, 0]
        guard screen == expected, saved == screen else {
            throw Failure("After \(way), expected \(expected), saw \(screen), saved \(saved)")
        }
        print("PASS Auto Sync turn via \(way)")
    }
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
