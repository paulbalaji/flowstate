import AppKit
import Grain
import SQLite3

/// What becomes of a crop when something else happens to it or its photos.
@MainActor struct CropWalks {
    let root: URL

    private func turn() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }

    /// Level, upright and level again. Each walk has its own catalogue.
    private func open(_ name: String, known: Bool = true, files: Bool = false) throws -> (lib: Library, undo: UndoManager, photos: [Photo]) {
        let folder = root.appending(path: "Walk " + name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sizes = [(480, 320), (320, 480), (480, 320)]
        var photos = [Photo]()
        for (i, size) in sizes.enumerated() {
            let url = folder.appending(path: "frame-\(i).jpg"), bytes = Data(name.utf8 + [UInt8(i)])
            if files { try bytes.write(to: url) }
            photos.append(try workspacePhoto(url, bytes: bytes, width: size.0, height: size.1, orientation: known ? 1 : nil))
        }
        let catalogue = try Catalogue(at: folder.appending(path: "Catalogue"))
        try catalogue.save(photos)
        let lib = try Library(catalogue: catalogue), undo = UndoManager()
        lib.personal = PersonalPresets(root: folder.appending(path: "Presets"))
        lib.undo = undo
        lib.select(photos[0])
        lib.send(.develop)
        turn()
        return (lib, undo, photos)
    }

    private func crop(_ lib: Library, angle: Double = 0) throws {
        if !lib.cropTool { lib.send(.crop) }
        lib.crop.shape = .square
        if angle != 0 {
            lib.crop.angle = angle
            lib.crop.finish()
        }
        turn()
        guard lib.cropTool, lib.cropEdits.framing != nil else { throw Failure("No crop to test with") }
    }

    private func shape(_ lib: Library, _ slot: Int) -> CGSize {
        let photo = lib.photos[slot], size = photo.uprightSize
        let shown = photo.edits.turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
        return photo.edits.cropFrame(photo: shown).size
    }

    private func square(_ lib: Library, _ slot: Int) -> Bool {
        let size = shape(lib, slot)
        return lib.photos[slot].edits.framing != nil && abs(size.width - size.height) < 0.5
    }

    func turnWithAutoSync() throws -> Bool {
        let (lib, undo, photos) = try open("turn")
        lib.select(photos[1])
        try crop(lib)
        lib.send(.finishTool)
        turn()
        let prior = lib.photos.map(\.edits)
        lib.select(photos[0])
        lib.selected = [photos[0].id, photos[1].id]
        lib.autoSync = true
        lib.send(.crop)
        lib.rotateCrop(1)
        lib.send(.finishTool)
        turn()
        var expected = prior
        expected[0].turns = 1
        expected[1].turns = 1
        guard lib.photos.map(\.edits) == expected, square(lib, 1) else { throw Failure("A turn changed the other photo's crop to \(shape(lib, 1))") }
        undo.undo()
        guard lib.photos.map(\.edits) == prior else { throw Failure("Undo a turn with Auto Sync") }
        turn()
        // A new crop still fits each photo, also with a turn.
        try crop(lib)
        lib.rotateCrop(1)
        lib.send(.finishTool)
        guard square(lib, 0), square(lib, 1), lib.photos[1].edits.turns == 1 else { throw Failure("A turned crop does not fit the other photo") }
        return true
    }

    func escapeInAngle() throws -> Bool {
        let (lib, undo, photos) = try open("escape")
        lib.selected = [photos[0].id, photos[2].id]
        lib.autoSync = true
        for escape in [true, false] {
            lib.send(.crop)
            _ = lib.beginSlider()
            lib.crop.angle = 12
            guard lib.crop.angle == 12 else { throw Failure("The angle does not follow its slider") }
            lib.cancelSlider(holdingKeys: escape)
            lib.cancelSlider()
            guard lib.crop.angle == 0 else { throw Failure("A cancelled drag leaves the angle at \(lib.crop.angle)") }
            lib.send(.finishTool)
            turn()
            guard !lib.cropTool, !undo.canUndo, lib.photos.map(\.edits) == photos.map(\.edits) else { throw Failure("Return saved a cancelled angle") }
        }
        try crop(lib, angle: 5)
        let before = lib.cropEdits
        _ = lib.beginSlider()
        lib.crop.angle = -20
        lib.cancelSlider(holdingKeys: true)
        guard abs(lib.crop.angle - 5) < 1e-9, lib.cropEdits == before else { throw Failure("A cancelled drag lost the angle before it") }
        return true
    }
}
