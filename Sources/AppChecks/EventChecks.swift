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
    for way in ["Return", "Right", "Finalists", "Other"] {
        let modifier: NSEvent.ModifierFlags = way == "Right" ? .shift : .command
        print("Auto Sync · G, Frame-0, \(modifier == .shift ? "Shift" : "Command")-click Frame-1, R, ⌥⇧⌘A, ⌘], \(way)\(way == "Other" ? ", Return" : "")")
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
        try stage.key(0, "A", [.option, .command, .shift])
        try stage.key(30, "]", .command)
        guard lib.active?.name == photos[1].name, lib.selected.count == 2, lib.autoSync, lib.cropTool,
              lib.cropEdits.turns == 1 else { throw Failure("No pending turn for two photos before \(way)") }
        switch way {
        case "Return": try stage.key(36, "\r")
        case "Right": try stage.key(124, "\u{f703}", [.numericPad, .function])
        default:
            try stage.click(way)
            let stays = way == "Other"
            guard lib.visible.count == 1, lib.active?.id == photos[stays ? 1 : 0].id else { throw Failure("Collection did not open") }
            if stays { try stage.key(36, "\r") }
        }
        try waitFor("The active turn was lost after \(way)") { lib.photos[1].edits.turns == 1 || lib.error != nil }
        let screen = lib.photos.map(\.edits.turns), saved = try catalogue.load().map(\.edits.turns)
        guard screen == [1, 1, 0], saved == screen else {
            throw Failure("After \(way), expected [1, 1, 0], saw \(screen), saved \(saved)")
        }
        print("PASS Auto Sync turn via \(way)")
    }
    return true
}
