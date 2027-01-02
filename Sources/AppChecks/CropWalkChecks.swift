import AppKit
@testable import Flowstate
@testable import Grain
import SQLite3
import SwiftUI
import os

/// Holds the original's next read until the check reaches the state it needs.
@MainActor final class HeldOriginalRead {
    private let gate = DispatchGroup()
    private let requested = OSAllocatedUnfairLock(initialState: false)
    private let previous = PhotoBudget.asking
    private var held = true

    init(_ file: URL) {
        gate.enter()
        PhotoBudget.asking = { [gate, requested, previous] url in
            previous(url)
            guard url == file else { return }
            requested.withLock { $0 = true }
            gate.wait()
        }
    }

    var asked: Bool { requested.withLock { $0 } }

    func resume() {
        guard held else { return }
        held = false
        PhotoBudget.asking = previous
        gate.leave()
    }
}

@MainActor func resolveHeldBalance(_ lib: Library, read: HeldOriginalRead, draft: Photo) throws -> Edits {
    try waitFor("The held RAW never reached the read gate") { read.asked }
    read.resume()
    try waitFor("As Shot did not resolve under held Exposure") { lib.active?.pendingBalance == false }
    guard let active = lib.active, active.id == draft.id, let frame = lib.engineFrame(active),
          lib.holdingDrag, let held = lib.draft, held.id == draft.id, held.edits.exposure == draft.edits.exposure else {
        throw Failure("As Shot changed the held adjustment")
    }
    var resolved = draft
    resolved.resolveBalance(frame.asShotWhite)
    let original = try frame.image(draft.edits, edge: 320, geometryOnly: false)
    let current = try frame.image(held.edits, edge: 320, geometryOnly: false)
    let saved = try frame.image(resolved.edits, edge: 320, geometryOnly: false)
    guard let originalPixels = original.dataProvider?.data, let currentPixels = current.dataProvider?.data,
          let savedPixels = saved.dataProvider?.data, CFEqual(originalPixels, currentPixels), CFEqual(originalPixels, savedPixels) else {
        throw Failure("Resolving As Shot changed the held picture")
    }
    return resolved.edits
}

/// What becomes of a crop when something else happens to it or its photos.
@MainActor struct CropWalks {
    let root: URL

    private func turn() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }

    /// Level, upright and level again. Each walk has its own project.
    private func open(_ name: String, unread: Set<Int> = [], files: Bool = false) throws -> (lib: Library, undo: UndoManager, photos: [Photo]) {
        let folder = root.appending(path: "Walk " + name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sizes = [(480, 320), (320, 480), (480, 320)]
        var photos = [Photo]()
        for (i, size) in sizes.enumerated() {
            let url = folder.appending(path: "frame-\(i).jpg"), bytes = Data(name.utf8 + [UInt8(i)])
            if files { try bytes.write(to: url) }
            photos.append(try workspacePhoto(url, bytes: bytes, width: size.0, height: size.1, orientation: unread.contains(i) ? nil : 1))
        }
        let project = try Project.fixture(at: folder.appending(path: "Catalogue"))
        try project.save(photos)
        let lib = try Library(project: project), undo = UndoManager()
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

    func refusedCrop() throws -> Bool {
        for name in ["Export", "Export Again", "Copy", "Save Preset"] {
            let (lib, _, _) = try open("refused " + name)
            try crop(lib, angle: 7)
            let expected = lib.cropEdits
            var writer: OpaquePointer?
            defer { sqlite3_close(writer) }
            guard sqlite3_open(root.appending(path: "Walk refused \(name)/Catalogue/Shoot.flowstate").path, &writer) == SQLITE_OK,
                  sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock the catalogue") }
            switch name {
            case "Export": lib.sheet = .export
            case "Copy": lib.beginSettings(.copySettings)
            case "Save Preset": lib.beginPreset()
            default: lib.exportAgain()
            }
            try waitFor("No refusal for " + name) { lib.saveFailure != nil }
            guard sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot unlock the catalogue") }
            lib.cancelPresentation()
            guard lib.error != nil, lib.photos[0].edits == expected else { throw Failure(name + " lost a refused crop") }
            lib.retrySave()
            guard try lib.project.savedPhotos()[0].edits == expected else { throw Failure("Retry lost the crop") }
        }
        return true
    }

    /// Photos from older projects only know from their original which way up they are.
    func unknownOrientation() throws -> Bool {
        let (lib, undo, photos) = try open("orientation", unread: [0, 1, 2])
        let source = CGContext(data: nil, width: 480, height: 320, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        // The last one lies on its side, so only the file says that it is upright.
        for (photo, tag) in zip(photos, [1, 6, 6]) {
            guard let source, let file = CGImageDestinationCreateWithURL(photo.url as CFURL, "public.jpeg" as CFString, 1, nil) else { throw Failure("No JPEG") }
            CGImageDestinationAddImage(file, source, [kCGImagePropertyOrientation: tag] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw Failure("No JPEG") }
        }
        let started = Photo.headerReadsOnMain, stored = try lib.project.savedPhotos()
        lib.readOrientations()
        try waitFor("The originals are never read") { !lib.photos.contains(where: \.needsOrientation) }
        guard !undo.canUndo, try lib.project.savedPhotos().filter(\.needsOrientation).count == stored.count else { throw Failure("Reading an orientation changed the catalogue") }
        func fits(_ what: String) throws {
            turn()
            let size = lib.photos[2].edits.cropFrame(photo: CGSize(width: 320, height: 480)).size
            guard lib.photos[2].edits.framing != nil, abs(size.width - size.height) < 0.5 else { throw Failure("\(what) stretched a square to \(size)") }
            undo.undo()
            turn()
            guard lib.photos[2].edits == photos[2].edits else { throw Failure("Undo \(what)") }
        }
        try crop(lib)
        lib.send(.finishTool)
        turn()
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.crop])
        lib.beginPreset()
        _ = lib.savePreset(name: "Square", folder: "Studio", groups: [.crop], replacing: nil)
        guard let preset = lib.personal.presets.first else { throw Failure(lib.error ?? "Preset not saved") }
        lib.selected = [photos[0].id, photos[2].id]
        lib.beginSettings(.syncSettings)
        lib.confirmSettings([.crop])
        try fits("Sync")
        lib.select(photos[2])
        turn()
        lib.paste()
        try fits("Paste")
        lib.apply(preset)
        try fits("a preset")
        lib.select(photos[0])
        lib.select(photos[2])
        lib.applyPrevious()
        try fits("Previous")
        let reads = Photo.headerReadsOnMain - started
        guard reads == 0 else { throw Failure("Read \(reads) originals on the main thread") }
        return true
    }

    /// Opening a pipe waits for its other end, like a drive that no longer answers.
    func silentDrive() throws -> Bool {
        let (lib, undo, photos) = try open("silent", unread: [1]), slow = photos[1]
        guard lib.photos[1].needsOrientation, mkfifo(slow.url.path, 0o600) == 0 else { throw Failure("No silent drive") }
        // Whoever still waits is let go after a while, so this check can fail but never hang.
        let pipe = slow.url.path
        @Sendable func letGo() {
            let end = Darwin.open(pipe, O_RDWR | O_NONBLOCK)
            usleep(50_000)
            close(end)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { letGo() }
        lib.change([photos[0].id], editsOnly: true) { $0.edits.contrast = 1.3 }
        turn()
        try crop(lib)
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.crop, .exposure])
        turn()
        let copied = lib.photos.map(\.edits)
        lib.selected = Set(photos.map(\.id))
        lib.autoSync = true
        lib.crop.angle = 6
        lib.send(.finishTool)
        turn()
        let skipped = "Skipped 1 photo. Its original hasn’t been read yet."
        guard lib.photos[0].edits.framing?.angle == -6, lib.photos[2].edits.framing?.angle == -6, lib.photos[1].edits == slow.edits,
              lib.status == skipped else { throw Failure("Auto Sync with a silent drive: \(lib.status)") }
        let synced = lib.photos.map(\.edits)
        lib.autoSync = false
        lib.beginPreset()
        _ = lib.savePreset(name: "Bright", folder: "Studio", groups: [.crop, .contrast], replacing: nil)
        lib.select(slow)
        if let preset = lib.personal.presets.first { lib.preview(.preset(preset)) }
        guard let shown = lib.previewEdits(for: lib.photos[1]), shown.contrast == 1.3 else {
            throw Failure("A missing orientation hid the preset’s Contrast preview")
        }
        guard shown.framing == nil else { throw Failure("A preset shows its crop on a photo it would skip") }
        lib.endPreview()
        lib.status = "Ready"
        lib.paste()
        turn()
        guard lib.photos.map(\.edits) == synced, lib.status == skipped else { throw Failure("Paste with a silent drive: \(lib.status)") }
        // Without a crop nothing has to wait.
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.exposure])
        lib.paste()
        guard lib.status.hasPrefix("Pasted") else { throw Failure("Paste without a crop: \(lib.status)") }
        letGo()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
        guard lib.photos.map(\.edits) == synced else { throw Failure("An edit arrived late") }
        undo.undo()
        guard lib.photos.map(\.edits) == copied, try lib.project.savedPhotos().map(\.edits) == copied else { throw Failure("Undo Auto Sync with a silent drive") }
        return true
    }

    func redoAfterCrop() throws -> Bool {
        let (lib, undo, photos) = try open("redo")
        try crop(lib, angle: 3)
        lib.send(.finishTool)
        turn()
        let cropped = lib.photos[0].edits
        lib.send(.crop)
        lib.crop.angle = 7
        lib.crop.finish()
        turn()
        var brighter = cropped
        brighter.exposure = 2
        lib.commit(photos[0], brighter)
        turn()
        undo.undo()
        turn()
        undo.undo()
        turn()
        guard lib.cropEdits == cropped, undo.canRedo else { throw Failure("Undo exposure and a crop drag") }
        lib.send(.finishTool)
        turn()
        guard undo.canRedo else { throw Failure("Leaving an unchanged crop takes Redo away") }
        undo.redo()
        guard lib.photos[0].edits == brighter else { throw Failure("Redo the exposure after leaving Crop") }
        return true
    }

    func driveGone() throws -> Bool {
        for noticed in [true, false] {
            let (lib, undo, photos) = try open(noticed ? "gone" : "unnoticed", files: true)
            lib.startMonitoring()
            defer { lib.stopMonitoring() }
            try crop(lib, angle: 7)
            let expected = lib.cropEdits, url = photos[0].url, away = url.appendingPathExtension("away")
            try FileManager.default.moveItem(at: url, to: away)
            if noticed { lib.showOriginalIssues([url: .offline]) } else { lib.send(.finishTool) }
            turn()
            guard !lib.cropTool, lib.photos[0].edits == expected, try lib.project.savedPhotos()[0].edits == expected else {
                throw Failure("A crop is lost when its original goes away")
            }
            try FileManager.default.moveItem(at: away, to: url)
            lib.showOriginalIssues([:])
            turn()
            lib.send(.finishTool)
            guard lib.photos[0].edits == expected else { throw Failure("A crop is lost when its original comes back") }
            undo.undo()
            guard !undo.canUndo, lib.photos.map(\.edits) == photos.map(\.edits) else { throw Failure("Undo a crop kept without its original") }
        }
        return true
    }

    func replacedCrop() throws -> Bool {
        let ways: [(String, (Library) -> Void)] = [
            ("Paste", { $0.paste() }), ("Reset", { lib in if let photo = lib.active { lib.commit(photo, Edits(), reset: true) } }),
            ("Previous", { $0.applyPrevious() }), ("a preset", { lib in if let preset = lib.personal.presets.first { lib.apply(preset) } })
        ]
        for (name, act) in ways {
            let (lib, undo, photos) = try open("replaced " + name)
            try crop(lib)
            lib.beginSettings(.copySettings)
            lib.confirmSettings([.crop])
            lib.beginPreset()
            _ = lib.savePreset(name: "Square", folder: "Studio", groups: [.crop], replacing: nil)
            lib.send(.finishTool)
            lib.select(photos[2])
            turn()
            undo.removeAllActions()
            try crop(lib, angle: 8)
            let unfinished = lib.cropEdits
            act(lib)
            turn()
            let after = name == "Reset" ? photos[2].edits : lib.photos[0].edits
            guard lib.error == nil, lib.cropEdits == after, lib.photos[2].edits == after else { throw Failure("\(name) over an unfinished crop") }
            undo.undo()
            turn()
            guard lib.cropEdits == unfinished, lib.photos[2].edits == unfinished else { throw Failure("Undo \(name) does not go back to the unfinished crop") }
            undo.undo()
            guard !undo.canUndo, lib.photos[2].edits == photos[2].edits else { throw Failure("Undo the crop before \(name)") }
        }
        return true
    }

    func presetShape() throws -> Bool {
        let (lib, undo, photos) = try open("preset")
        try crop(lib, angle: 3)
        lib.beginPreset()
        _ = lib.savePreset(name: "Square", folder: "Studio", groups: [.crop], replacing: nil)
        guard let preset = lib.personal.presets.first else { throw Failure(lib.error ?? "Preset not saved") }
        lib.send(.finishTool)
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.crop])
        lib.select(photos[1])
        turn()
        lib.paste()
        turn()
        let pasted = lib.photos[1].edits
        undo.undo()
        turn()
        lib.preview(.preset(preset))
        let shown = lib.previewEdits(for: photos[1])
        lib.apply(preset)
        turn()
        guard square(lib, 1), lib.photos[1].edits == pasted, shown == pasted else { throw Failure("A preset crops to \(shape(lib, 1)), unlike Paste") }
        undo.undo()
        guard lib.photos[1].edits == photos[1].edits else { throw Failure("Undo a preset with a crop") }
        return true
    }

    func retryCropAfterCollectionChange() throws -> Bool {
        for next in ["retry", "replace", "undo"] { try leaveCrop(next) }
        return true
    }

    private func leaveCrop(_ next: String) throws {
        let (lib, undo, photos) = try open("collection " + next, files: true)
        lib.change([photos[1].id]) { $0.albums.insert("Other") }
        try crop(lib, angle: 4)
        var expected = lib.cropEdits
        let folder = lib.project.file.deletingLastPathComponent()
        guard chmod(folder.path, 0o555) == 0 else { throw Failure("Cannot make the project folder read-only") }
        defer { chmod(folder.path, 0o755) }
        lib.scope = .album("Other")
        try waitFor("Switching collections did not try to save the crop") { lib.current == photos[1].id && lib.error != nil }
        guard chmod(folder.path, 0o755) == 0 else { throw Failure("Cannot restore the project folder") }
        lib.cancelPresentation()
        guard lib.saveFailure != nil else { throw Failure("Escape lost the crop") }
        lib.retrySave()
        let earlier = lib.photos[0].edits
        lib.scope = .all
        lib.select(photos[0])
        if next != "retry" {
            try crop(lib, angle: 9)
            expected = lib.cropEdits
            lib.send(.finishTool)
            turn()
            guard try lib.project.savedPhotos()[0].edits == expected else { throw Failure("The newer crop wasn’t saved") }
            if next == "undo" {
                undo.undo()
                expected = earlier
            }
        }
        guard requestQuit(Projects(library: lib)), try lib.project.savedPhotos()[0].edits == expected else {
            throw Failure("Quit saved the wrong crop after switching collections: \(next)")
        }
    }

    func failedCropKeepsRedo() throws -> Bool {
        let (lib, undo, photos) = try open("failed")
        try crop(lib, angle: 4)
        var brighter = photos[0].edits
        brighter.exposure = 2
        lib.commit(photos[0], brighter)
        turn()
        undo.undo()
        turn()
        let expected = lib.cropEdits
        _ = try lib.project.afterSaves()
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        guard undo.canRedo, sqlite3_open(root.appending(path: "Walk failed/Catalogue/Shoot.flowstate").path, &writer) == SQLITE_OK,
              sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock the catalogue") }
        // Accepting the crop is a new edit. Its Undo must already work
        // before either the refusal or the next window event arrives.
        guard lib.keepTool(), !undo.canRedo, lib.photos[0].edits == expected else { throw Failure("Crop was not accepted") }
        undo.undo()
        guard undo.canRedo, lib.photos[0].edits == photos[0].edits else { throw Failure("Undo waited for the crop") }
        try waitFor("No refusal for the crop") { lib.saveFailure != nil }
        guard sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot unlock the catalogue") }
        lib.retrySave()
        guard try lib.project.savedPhotos()[0].edits == photos[0].edits, undo.canRedo else { throw Failure("Retry lost Undo or Redo") }
        undo.redo()
        guard try lib.project.savedPhotos()[0].edits == expected else { throw Failure("Redo after retry lost the crop") }
        return true
    }

    private func jpeg(_ orientation: Int) throws -> Data {
        let data = NSMutableData()
        guard let bitmap = CGContext(data: nil, width: 480, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = bitmap.makeImage(), let file = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { throw Failure("No picture to test with") }
        CGImageDestinationAddImage(file, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw Failure("No picture to test with") }
        return data as Data
    }

    private func legacy(_ name: String, replaced: Bool = false, camera: String = "") throws -> (Library, Photo) {
        let folder = root.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try jpeg(6), url = folder.appending(path: "frame.jpg")
        try bytes.write(to: url)
        let photo = try workspacePhoto(url, bytes: bytes, camera: camera, width: 480, height: 320, orientation: nil)
        let project = try Project.fixture(at: folder.appending(path: "Catalogue"))
        var copy = photo
        copy.virtualCopy = "Proof"
        try project.save([photo, copy])
        if replaced { try jpeg(1).write(to: url) }
        let lib = try Library(project: project)
        lib.readOrientations()
        try waitFor("No orientation") { !lib.photos.contains(where: \.needsOrientation) }
        if replaced { try bytes.write(to: url) }
        return (lib, lib.photos[0])
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) throws {
        var result: Result<Void, Error>?
        Task {
            do { try await operation(); result = .success(()) }
            catch { result = .failure(error) }
        }
        try waitFor("No result") { result != nil }
        try result?.get()
    }

    func replacedRAW() throws -> Bool {
        let project = try Project.fixture(at: root.appending(path: "Swapped"))
        let url = root.appending(path: "Changed.dng"), bytes = try greyDNG(4000), other = try greyDNG(8000)
        let photo = try workspacePhoto(url, bytes: bytes, width: 768, height: 512)
        try project.save([photo])
        let lib = try Library(project: project)
        let reads = OSAllocatedUnfairLock(initialState: 0), previous = PhotoBudget.transferred
        defer { PhotoBudget.transferred = previous }
        PhotoBudget.transferred = { if $0 == other.count { reads.withLock { $0 += 1 } } }
        try other.write(to: url)
        try run {
            let viewer = Imaging(previews: project.previews)
            for _ in 0..<6 { _ = try? await viewer.thumbnail(photo) }
        }
        let grid = reads.withLock { $0 }
        try other.write(to: url, options: .atomic)
        try run {
            for _ in 0..<6 {
                guard try await lib.viewer.prepareEngine(photo) == .failed(Failure.changedOriginal.localizedDescription)
                else { throw Failure("Develop missed the replacement") }
            }
        }
        let develop = reads.withLock { $0 } - grid
        let editable = lib.viewer.canEdit(photo, issue: nil)
        guard let key = Imaging.key(photo, "embedded").file else { throw Failure("No thumbnail key") }
        try workspaceJPEG().write(to: project.previews.appending(path: key))
        lib.select(photo)
        let stage = try Stage(lib)
        defer { stage.close() }
        try stage.key(2, "d")
        try dragExposure(stage)
        let saved = try project.afterSaves().savedPhotos().first?.edits.exposure
        guard grid == 1, develop == 1, !editable, saved == 0, lib.status.contains("Skipped") else {
            throw Failure("Grid read \(grid), Develop \(develop), editable \(editable), Exposure \(saved ?? -10), \(lib.status)")
        }
        try bytes.write(to: url, options: .atomic)
        try run {
            guard try await lib.viewer.prepareEngine(photo) == .ready, lib.viewer.canEdit(photo, issue: nil)
            else { throw Failure("The original came back but the refusal stayed") }
        }
        try waitFor("RAW not restored") { lib.issue(for: photo) == nil && !lib.checkingOriginals }
        try dragExposure(stage)
        guard try project.savedPhotos()[0].edits.exposure != 0 else { throw Failure("No Exposure after recovery") }
        guard !lib.status.contains("Skipped") else { throw Failure("Saved Exposure still says \(lib.status)") }
        return true
    }

    private func dragExposure(_ stage: Stage) throws {
        stage.window.passDoubleClickTime()
        try waitFor("No Exposure") { stage.spoken.frame("Exposure").width > 0 }
        let box = stage.window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
        let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
        let to = CGPoint(x: from.x + 42, y: from.y)
        try stage.window.send(.leftMouseDown, at: from)
        try stage.window.send(.leftMouseDragged, at: to)
        try stage.window.send(.leftMouseUp, at: to)
    }

    func interruptedRAW(cancelRetry: Bool) throws -> Bool {
        let folder = root.appending(path: cancelRetry ? "Cancelled" : "Interrupted")
        let project = try Project.fixture(at: folder)
        let url = folder.appending(path: "Card.dng"), bytes = try greyDNG(4000)
        let photo = try workspacePhoto(url, bytes: bytes, width: 768, height: 512)
        try bytes.write(to: url)
        try project.save([photo])
        let lib = try Library(project: project), previous = PhotoBudget.transferred
        defer { PhotoBudget.transferred = previous }
        PhotoBudget.transferred = { _ in
            let done = DispatchSemaphore(value: 0)
            Task { await PhotoBudget.unmounted(folder); done.signal() }
            _ = done.wait(timeout: .now() + 5)
        }
        try run {
            guard case .failed = try await lib.viewer.prepareEngine(photo) else { throw Failure("Expected drive loss") }
            let retry = Task { try await lib.viewer.prepareEngine(photo) }
            if cancelRetry { PhotoBudget.transferred = { _ in retry.cancel() } }
            switch await retry.result {
            case .failure(is CancellationError) where cancelRetry, .success(.failed) where !cancelRetry: break
            default: throw Failure("Expected interruption on retry")
            }
            PhotoBudget.transferred = previous
            guard try await lib.viewer.prepareEngine(photo) == .ready else { throw Failure("Drive loss condemned the original") }
        }
        lib.select(photo)
        let stage = try Stage(lib)
        defer { stage.close() }
        try stage.key(2, "d")
        try dragExposure(stage)
        guard try project.savedPhotos()[0].edits.exposure != 0 else { throw Failure("Exposure refused after retry") }
        return true
    }

    func restoredRAW(locate: Bool) throws -> Bool {
        let folder = root.appending(path: locate ? "Return" : "Restore")
        let project = try Project.fixture(at: folder)
        let url = folder.appending(path: "B.dng"), bytes = try greyDNG(4000)
        var photo = try workspacePhoto(url, bytes: bytes, width: 768, height: 512)
        if !locate {
            guard let digest = Imaging.dngDigest(url, bytes) else { throw Failure("No digest for the RAW fixture") }
            photo.edits.warmth = 200
            photo.dngDigest = digest
        }
        let jpeg = try workspaceJPEG()
        var source = try workspacePhoto(folder.appending(path: "A.jpg"), bytes: jpeg, width: 24, height: 16)
        try jpeg.write(to: source.url)
        source.edits.exposure = 1
        try project.save([source, photo])
        let lib = try Library(project: project), undo = UndoManager()
        lib.select(source)
        if !locate {
            undo.groupsByEvent = false
            lib.undo = undo
            undo.beginUndoGrouping()
            lib.change([photo.id]) { $0.edits.warmth = 300 }
            undo.endUndoGrouping()
            undo.groupsByEvent = true
        }
        try greyDNG(8000).write(to: url)
        try run {
            guard case .failed = try await lib.viewer.prepareEngine(photo) else { throw Failure("Expected a replacement") }
        }
        if locate {
            let copy = folder.appending(path: "Copy.dng")
            try bytes.write(to: copy)
            lib.applyRelinks([url: try project.relinkForCheck(photo, to: copy)])
            let moved = lib.photos[1]
            try run {
                guard try await lib.viewer.prepareEngine(moved) == .ready else { throw Failure("Copy unavailable") }
            }
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: copy, to: url)
            lib.applyRelinks([copy: try project.relinkForCheck(moved, to: url)])
            try run {
                guard try await lib.viewer.prepareEngine(photo) == .ready, lib.viewer.canEdit(photo, issue: nil)
                else { throw Failure("The frame returned but editing stayed blocked") }
            }
        }
        let stage = try Stage(lib)
        defer { stage.close() }
        if !locate { lib.undo = undo }
        try stage.key(8, "C", [.command, .shift])
        try stage.click("Modified")
        try stage.click("Copy")
        if !locate {
            try waitFor("Replacement missed") { lib.issue(for: photo) == .changed && !lib.checkingOriginals }
            try Data().write(to: url.deletingPathExtension().appendingPathExtension("xmp"))
            lib.monitor?.request()
            try waitFor("Sidecar check") { !lib.checkingOriginals }
            guard !lib.viewer.canEdit(photo, issue: nil) else { throw Failure("Sidecar released the replacement") }
            let actions = try SpokenView(VStack { ProjectActions(projects: Projects(library: lib), library: lib) },
                                         size: CGSize(width: 400, height: 700))
            defer { actions.close() }
            let read = HeldOriginalRead(url)
            defer { read.resume() }
            try actions.press("Check Originals")
            try bytes.write(to: url, options: .atomic)
            try waitFor("Check Originals did not reach the restored RAW's balance") {
                read.asked && lib.issue(for: photo) == nil
            }
            try stage.key(0, "a", .command)
            try stage.key(9, "V", [.command, .shift])
            let pending = try project.savedPhotos()[1]
            guard pending.url == url, pending.pendingBalance, pending.edits.warmth == 300,
                  pending.edits.exposure == 0, lib.status.contains("Skipped") else {
                throw Failure("Paste changed the RAW while its balance was pending: \(lib.status)")
            }
            read.resume()
            try waitFor("Check Originals did not resolve the balance") {
                !lib.photos[1].pendingBalance && !lib.checkingOriginals
            }
            undo.undo()
            var expected = photo
            guard let asShot = lib.engineFrame(photo)?.asShotWhite else { throw Failure("No As Shot after Check Originals") }
            expected.resolveBalance(asShot)
            guard try project.savedPhotos()[1].edits == expected.edits else {
                throw Failure("Undo after Check Originals made the RAW unavailable for Paste")
            }
        }
        try stage.key(0, "a", .command)
        let white = lib.photos[1].edits.white
        try stage.key(9, "V", [.command, .shift])
        let saved = try project.savedPhotos()[1]
        guard saved.url == url, saved.edits.exposure == 1, saved.edits.white == white, locate || white != nil else {
            throw Failure("Paste after restore: \(lib.status)")
        }
        return true
    }

    enum LocateEdit { case cancel, source, recipient, syncLater, typing }

    func locateDuring(_ edit: LocateEdit, raw: Bool = false, junk: Bool = false, leavingFolder: Bool = false) throws -> Bool {
        let ext = raw ? "dng" : "jpg"
        let base = root.appending(path: "Locate \(edit) \(ext) \(junk) \(leavingFolder)")
        let folder = base.appending(path: "Originals")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photos = try ["A", "B", "C"].map { name in
            if raw && name == "A" {
                let url = folder.appending(path: "A.dng"), bytes = try greyDNG(4000)
                try bytes.write(to: url)
                return try workspacePhoto(url, bytes: bytes, width: 768, height: 512)
            }
            let url = folder.appending(path: "\(name).jpg"), bytes = try jpeg(1) + Data(name.utf8)
            try bytes.write(to: url)
            return try workspacePhoto(url, bytes: bytes, width: 480, height: 320)
        }
        let photo = photos[0], file = (leavingFolder ? base : folder).appending(path: "Moved.\(ext)")
        try FileManager.default.moveItem(at: photo.url, to: file)
        let replacement = try junk ? Data([1, 2, 3]) : raw ? greyDNG(8000) : jpeg(6)
        try replacement.write(to: photo.url)
        let project = try Project.fixture(at: folder.appending(path: "Catalogue"))
        try project.save(photos)
        let lib = try Library(project: project), undo = UndoManager()
        if leavingFolder { lib.scope = .folder(folder.path) }
        lib.select(photos[0])
        let stage = try Stage(lib)
        defer { stage.close() }
        lib.undo = undo
        try stage.key(2, "d")
        let stepRight = edit != .source
        if stepRight { try stage.key(124, "\u{f703}") }
        if edit != .cancel {
            lib.selected = [photos[0].id, photos[1].id]
            lib.autoSync = edit == .source || edit == .recipient
        }
        if edit == .typing {
            try waitFor("No Exposure") { stage.spoken.frame("Exposure").width > 0 }
            try nextTurn("The panel did not follow")
            let row = stage.window.convertFromScreen(stage.spoken.frame("Exposure"))
            try stage.window.click(CGPoint(x: row.maxX - 18, y: row.midY))
            try waitFor("No number field") { stage.window.firstResponder is NSTextView }
            try stage.key(19, "2")
            try stage.key(47, ".")
        } else {
            try stage.key(15, "r")
            try waitFor("Crop did not open") { stage.spoken.contains("Rotate right") }
            try stage.click("Rotate right")
            guard lib.active?.id == photos[stepRight ? 1 : 0].id, lib.cropEdits.turns == 1 else {
                throw Failure("No pending turn on the intended photo")
            }
        }
        if edit == .source || edit == .recipient {
            // A late Develop read sees the replacement before Locate finishes.
            try run {
                if raw {
                    guard try await lib.viewer.prepareEngine(photo) == .failed(Failure.changedOriginal.localizedDescription)
                    else { throw Failure("The RAW preview missed the replacement") }
                    return
                }
                do { _ = try await lib.viewer.load(photo, edge: 2048, geometryOnly: true) }
                catch where error.localizedDescription == Failure.changedOriginal.localizedDescription { return }
                throw Failure("The preview accepted the replacement")
            }
        }
        let family = try lib.project.relinkForCheck(photo, to: file)
        lib.applyRelinks([photo.url: family])
        if edit == .typing {
            if leavingFolder, lib.selected != [photos[1].id] { throw Failure("The moved photo stayed selected") }
            try stage.key(23, "5")
            try stage.key(36, "\r")
            let saved = try lib.project.afterSaves().savedPhotos()
            guard saved.map(\.edits.exposure) == [0, 2.5, 0], saved.allSatisfy({ $0.rating == 0 }) else {
                throw Failure("Locate interrupted Exposure: \(saved.map(\.edits.exposure)), stars \(saved.map(\.rating))")
            }
            return true
        }
        if edit == .syncLater {
            guard lib.cropTool else { throw Failure("Locate closed the other crop") }
            try stage.key(0, "A", [.option, .shift, .command])
            guard lib.autoSync else { throw Failure("Auto Sync did not turn on") }
            try stage.key(36, "\r")
        }
        if edit != .cancel {
            let turns = try lib.project.afterSaves().savedPhotos().map(\.edits.turns)
            guard turns == [1, 1, 0] else { throw Failure("Unexpected synced turns \(turns)") }
            guard !lib.cropTool else { throw Failure("Locate left Crop open after saving both turns") }
            let moved = lib.photos[0]
            guard moved.url == file, lib.viewer.canEdit(moved, issue: lib.issue(for: moved)) else {
                throw Failure("Locate left the new original uneditable")
            }
            try run { _ = try await lib.viewer.load(moved, edge: 2048, geometryOnly: true) }
            undo.undo()
        } else {
            guard lib.cropTool, lib.cropEdits.turns == 1 else { throw Failure("Locate interrupted the other crop") }
            try stage.click("Cancel")
        }
        let saved = try lib.project.afterSaves().savedPhotos()
        guard saved[0].url == file, saved.map(\.edits) == photos.map(\.edits) else {
            throw Failure("Locate kept the turn after \(edit == .cancel ? "Cancel" : "Undo")")
        }
        return true
    }

    func keepBalanceThroughRead(snapshot: Bool) throws -> Bool {
        let name = snapshot ? "Snapshot" : "Held slider"
        let folder = root.appending(path: name + " balance")
        let project = try Project.fixture(at: folder)
        let file = folder.appending(path: name + ".dng"), bytes = try greyDNG(5000)
        try bytes.write(to: file)
        var photo = try workspacePhoto(file, bytes: bytes, width: 768, height: 512)
        photo.edits.warmth = 200
        if snapshot {
            photo.snapshots = [.init(name: "Pending white", edits: photo.edits)]
            photo.edits.exposure = 1
        }
        try project.save([photo])
        let lib = try Library(project: project), undo = UndoManager()
        let read = HeldOriginalRead(file)
        defer { read.resume() }
        lib.select(photo)
        let stage = try Stage(lib)
        defer { stage.close() }
        lib.undo = undo
        try stage.key(2, "d")
        try waitFor("No pending engine read or Exposure") {
            read.asked && stage.spoken.frame("Exposure").width > 0
        }

        let box = stage.window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
        let thumb = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
        let end = CGPoint(x: thumb.x + 24, y: thumb.y)
        var expected = photo.edits
        if snapshot {
            expected.exposure = 0
        } else {
            try stage.window.send(.leftMouseDown, at: thumb)
            try stage.window.send(.leftMouseDragged, at: end)
            guard let draft = lib.draft, draft.pendingBalance, draft.edits.exposure != 0 else {
                throw Failure("Did not stage a held relative Exposure")
            }
            expected = draft.edits
        }
        read.resume()
        try waitFor("Balance did not resolve") { lib.active?.pendingBalance == false }
        guard let resolved = lib.active, let frame = lib.engineFrame(resolved) else { throw Failure("No As Shot balance") }
        var result = resolved
        result.edits = expected
        result.resolveBalance(frame.asShotWhite)
        expected = result.edits
        guard !undo.canUndo else { throw Failure("Reading As Shot registered an Undo step") }
        if snapshot {
            let panel = try SpokenView(SnapshotPanel(lib: lib), size: CGSize(width: 300, height: 180))
            defer { panel.close() }
            try panel.press("Pending white")
        } else {
            guard let held = lib.draft, held.edits.exposure == expected.exposure,
                  held.edits.rawWhite(frame.asShotWhite) == expected.white else {
                throw Failure("Reading As Shot changed the adjustment under the pointer")
            }
            let draftImage = try frame.image(held.edits, edge: 320, geometryOnly: false)
            let savedImage = try frame.image(expected, edge: 320, geometryOnly: false)
            guard let draftPixels = draftImage.dataProvider?.data, let savedPixels = savedImage.dataProvider?.data,
                  CFEqual(draftPixels, savedPixels) else {
                throw Failure("The held picture and resolved edit draw different pixels")
            }
            try stage.window.send(.leftMouseUp, at: end)
        }

        func kept(_ edits: Edits, _ step: String) throws {
            let disk = try project.savedPhotos()[0]
            guard let active = lib.active, disk.edits == edits, active.edits == edits,
                  lib.viewer.canEdit(active, issue: lib.issue(for: active)) else {
                throw Failure("\(step) left relative warmth \(disk.edits.warmth) and Exposure \(disk.edits.exposure) on disk")
            }
        }
        try kept(expected, name)
        undo.undo()
        try kept(resolved.edits, "One Undo")
        guard !undo.canUndo, undo.canRedo else { throw Failure("Expected one Undo step") }
        undo.redo()
        try kept(expected, "Redo")
        return true
    }

    func reopenBalanceAfterUndo() throws -> Bool {
        let folder = root.appending(path: "Cold Undo balance")
        let project = try Project.fixture(at: folder)
        let file = folder.appending(path: "Cold.dng"), bytes = try greyDNG(5000)
        try bytes.write(to: file)
        var photo = try workspacePhoto(file, bytes: bytes, width: 768, height: 512)
        photo.edits.warmth = 200
        try project.save([photo])
        let lib = try Library(project: project), undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        for warmth in [300.0, 400.0] {
            undo.beginUndoGrouping()
            lib.change([photo.id]) { $0.edits.warmth = warmth }
            undo.endUndoGrouping()
        }
        undo.undo()
        try run { try await lib.resolveBalances() }
        guard let asShot = lib.engineFrame(photo)?.asShotWhite, !lib.photos[0].pendingBalance else { throw Failure("No initial As Shot") }
        undo.redo()
        var expected = photo
        expected.edits.warmth = 400
        expected.resolveBalance(asShot)
        guard try project.savedPhotos()[0].edits == expected.edits else {
            throw Failure("Redo registered before the read brought back a relative balance")
        }

        undo.undo()
        try run { await lib.viewer.trimCaches(keeping: nil) }
        guard lib.engineFrame(photo) == nil else { throw Failure("The RAW frame was not evicted") }
        let read = HeldOriginalRead(file)
        defer { read.resume() }
        undo.undo()
        guard try project.savedPhotos()[0].edits == photo.edits, lib.photos[0].pendingBalance, !read.asked else {
            throw Failure("Undo of a cold RAW did not keep its pending balance without a read")
        }
        lib.select(photo)
        let stage = try Stage(lib)
        defer { stage.close() }
        lib.undo = undo
        try stage.key(2, "d")
        try waitFor("No read on opening the cold RAW") { read.asked }
        read.resume()
        try waitFor("The pending balance restored by Undo was not resolved on opening") { !lib.photos[0].pendingBalance }
        var restored = photo
        restored.resolveBalance(asShot)
        guard try project.savedPhotos()[0].edits == restored.edits, !undo.canUndo, undo.canRedo else {
            throw Failure("Opening the RAW changed its balance or added an Undo step")
        }
        return true
    }

    func retryBalanceSave() throws -> Bool {
        let folder = root.appending(path: "Retry balance")
        let project = try Project.fixture(at: folder)
        let file = folder.appending(path: "Retry.dng"), bytes = try greyDNG(5000)
        try bytes.write(to: file)
        var photo = try workspacePhoto(file, bytes: bytes, width: 768, height: 512)
        photo.edits.warmth = 200
        try project.save([photo])
        let lib = try Library(project: project), undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        undo.beginUndoGrouping()
        lib.change([photo.id]) { $0.edits.exposure = 1 }
        undo.endUndoGrouping()
        let pending = try project.savedPhotos()
        try run {
            guard try await lib.viewer.prepareEngine(photo) == .ready else { throw Failure("No As Shot for Retry") }
        }

        let writer = DispatchGroup(), allowed = OSAllocatedUnfairLock(initialState: false)
        writer.enter()
        var released = false
        defer { if !released { writer.leave() } }
        try project.saves.submit("Earlier save") { _ in
            writer.wait()
            guard allowed.withLock({ $0 }) else { throw Failure("Injected disk-full write") }
        }
        try run { try await lib.resolveBalances() }
        writer.leave()
        released = true
        try waitFor("The queued writer did not fail") { lib.saveFailure?.contains("Injected disk-full write") == true }
        let resolved = lib.photos
        guard try project.load() == pending, !resolved[0].pendingBalance, undo.canUndo else {
            throw Failure("The failed write lost the pending record, visible balance or Undo")
        }

        allowed.withLock { $0 = true }
        lib.confirmError()
        guard try project.savedPhotos() == resolved else { throw Failure("Try Again did not converge disk and the list") }
        undo.undo()
        var expected = resolved
        expected[0].edits.exposure = 0
        guard try project.savedPhotos() == expected, lib.photos == expected, !undo.canUndo, undo.canRedo else {
            throw Failure("One Undo after Try Again did not keep the resolved balance")
        }
        undo.redo()
        guard try project.savedPhotos() == resolved, lib.photos == resolved else { throw Failure("Redo after Try Again lost the edit") }
        return true
    }

    func pasteBalanceCopiedBeforeRead() throws -> Bool {
        let folder = root.appending(path: "Copied balance")
        let project = try Project.fixture(at: folder)
        let file = folder.appending(path: "Copied.dng"), bytes = try greyDNG(5000)
        try bytes.write(to: file)
        var source = try workspacePhoto(file, bytes: bytes, width: 768, height: 512)
        source.edits.warmth = 200
        var copy = source.copyVersion()
        copy.edits.warmth = -300
        try project.save([source, copy])
        let lib = try Library(project: project), undo = UndoManager()
        lib.undo = undo
        undo.groupsByEvent = false
        lib.select(copy)
        undo.beginUndoGrouping()
        lib.change([copy.id]) { $0.edits.exposure = 1 }
        undo.endUndoGrouping()
        undo.beginUndoGrouping()
        lib.askToRemove()
        lib.confirmRemoval()
        undo.endUndoGrouping()
        guard try project.savedPhotos().map(\.id) == [source.id] else { throw Failure("The pending copy was not removed") }

        let read = HeldOriginalRead(file)
        defer { read.resume() }
        lib.select(source)
        let stage = try Stage(lib)
        defer { stage.close() }
        lib.undo = undo
        try stage.key(2, "d")
        try waitFor("No read to hold while copying") { read.asked }
        try stage.key(8, "C", [.command, .shift])
        try stage.click("Modified")
        try stage.click("Copy")
        guard let copied = lib.copied, copied.source.pendingBalance, copied.groups.contains(.whiteBalance) else {
            throw Failure("Copy did not capture the pending balance")
        }
        read.resume()
        try waitFor("The copied RAW did not resolve") { lib.active?.pendingBalance == false }
        let white = lib.active?.edits.white
        guard let asShot = lib.engineFrame(source)?.asShotWhite else { throw Failure("No As Shot before Paste") }

        undo.undo()
        copy.resolveBalance(asShot)
        var removed = copy
        removed.edits.exposure = 1
        guard try project.savedPhotos().first(where: { $0.id == copy.id })?.edits == removed.edits, lib.active?.edits == removed.edits,
              let step = lib.history(copy.id)?.first, step.relativeBalance else {
            throw Failure("Undo removal did not restore the copy with its resolved balance and History")
        }
        undo.groupsByEvent = true
        lib.restoreStep(step, on: removed)
        guard try project.savedPhotos().first(where: { $0.id == copy.id })?.edits == copy.edits else { throw Failure("Restoring History revived a relative balance") }
        try stage.key(9, "V", [.command, .shift])
        guard let white, try project.savedPhotos().first(where: { $0.id == copy.id })?.edits.white == white, lib.active?.edits.white == white,
              !lib.status.contains("skipped") else { throw Failure("Paste skipped the resolved clipboard balance: \(lib.status)") }
        return true
    }

    func locateDuringEdit(crop: Bool, raw: Bool = false, readsBeforeLocate: Bool = false) throws -> Bool {
        let tool = crop ? "Crop" : "Exposure"
        let name = tool + (readsBeforeLocate ? " after As Shot" : "")
        let file = root.appending(path: "Located \(name)." + (raw ? "dng" : "jpg"))
        let lib: Library, photo: Photo
        if raw {
            let old = root.appending(path: "Held \(name).dng"), bytes = try greyDNG(5000)
            try bytes.write(to: file)
            try (readsBeforeLocate ? bytes : greyDNG(8000)).write(to: old)
            var pending = try workspacePhoto(old, bytes: bytes, width: 768, height: 512)
            pending.edits.warmth = 200
            var copy = pending
            copy.virtualCopy = "Proof"
            let project = try Project.fixture(at: root.appending(path: "Held \(name)"))
            try project.save([pending, copy])
            lib = try Library(project: project)
            photo = lib.photos[0]
            guard photo.pendingBalance else { throw Failure("Expected a pending RAW balance") }
        } else {
            (lib, photo) = try legacy("Locate during \(tool)")
        }
        let oldRead = readsBeforeLocate ? HeldOriginalRead(photo.url) : nil
        defer { oldRead?.resume() }
        lib.select(photo)
        let stage = try Stage(lib), undo = UndoManager()
        defer { stage.close() }
        lib.undo = undo
        try stage.key(2, "d")
        var expected: Edits
        if crop {
            try stage.key(15, "r")
            try waitFor("Crop did not open") { stage.spoken.contains("Rotate right") }
            try stage.click("Rotate right")
            try stage.key(7, "x")
            expected = lib.cropEdits
            guard expected.turns == 1, expected.framing != nil else { throw Failure("No pending crop") }
        } else {
            try waitFor("No Exposure") { stage.spoken.frame("Exposure").width > 0 }
            try nextTurn("The panel did not follow")
            let box = stage.window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
            let thumb = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
            try stage.window.send(.leftMouseDown, at: thumb)
            try stage.window.send(.leftMouseDragged, at: CGPoint(x: thumb.x + 24, y: thumb.y))
            guard lib.holdingDrag, let draft = lib.draft, draft.edits.exposure != 0 else { throw Failure("No held Exposure") }
            expected = draft.edits
        }

        var previous = [photo.edits, photo.edits]
        if let oldRead {
            guard let draft = lib.draft, draft.pendingBalance else { throw Failure("Expected held Exposure with relative white balance") }
            expected = try resolveHeldBalance(lib, read: oldRead, draft: draft)
            previous = lib.photos.map(\.edits)
            try greyDNG(8000).write(to: photo.url)
        } else if raw {
            try run {
                guard try await lib.viewer.prepareEngine(photo) == .failed(Failure.changedOriginal.localizedDescription)
                else { throw Failure("Expected the old RAW path to fail") }
            }
        } else {
            try FileManager.default.moveItem(at: photo.url, to: file)
            try jpeg(1).write(to: photo.url)
        }
        let family = try lib.project.relinkForCheck(photo, to: file)
        let read = raw && !readsBeforeLocate ? HeldOriginalRead(file) : nil
        defer { read?.resume() }
        lib.applyRelinks([photo.url: family])
        guard !lib.cropTool else { throw Failure("Cancel is still offered for a saved crop") }
        if !crop { try stage.window.send(.leftMouseUp, at: stage.window.mouse) }
        func kept(_ edits: [Edits], after step: String) throws {
            let saved = try lib.project.savedPhotos()
            guard lib.draft == nil, lib.active?.url == file, lib.photos.map(\.edits) == edits,
                  saved.map(\.url) == [file, file], saved.map(\.edits) == edits, lib.error == nil else {
                throw Failure("\(step) did not keep the edits and new path: \(saved.map { ($0.edits.turns, $0.edits.exposure, $0.pendingBalance) }) · \(lib.error ?? lib.status)")
            }
        }
        let editedFamily = [expected, previous[1]]
        try kept(editedFamily, after: "Locate")
        if let read {
            try waitFor("No pending read of the relocated RAW") { read.asked }
            undo.undo()
            try kept([photo.edits, photo.edits], after: "One Undo while the read is held")
            guard !undo.canUndo, undo.canRedo else { throw Failure("Locate left more than one Undo step") }
            undo.redo()
            try kept([expected, photo.edits], after: "Redo while the read is held")

            read.resume()
            try waitFor("Relocated RAW balance did not resolve") { lib.photos.allSatisfy { !$0.pendingBalance } }
            guard let asShot = lib.engineFrame(lib.photos[0])?.asShotWhite else { throw Failure("No As Shot balance") }
            var prior = photo, edited = photo
            edited.edits = expected
            prior.resolveBalance(asShot)
            edited.resolveBalance(asShot)
            try kept([edited.edits, prior.edits], after: "Reading the balance")
            undo.undo()
            try kept([prior.edits, prior.edits], after: "One Undo after the read")
            guard !undo.canUndo, undo.canRedo, lib.viewer.canEdit(lib.photos[0], issue: lib.issue(for: lib.photos[0])) else {
                throw Failure("Undo left another step or made the RAW uneditable")
            }
            undo.redo()
            try kept([edited.edits, prior.edits], after: "Redo after the read")
        } else {
            undo.undo()
            try kept(previous, after: "One Undo")
            if readsBeforeLocate {
                guard !undo.canUndo, undo.canRedo else { throw Failure("Locate left more than one Undo step") }
                undo.redo()
                try kept(editedFamily, after: "Redo")
            }
        }
        return true
    }

    func movedCrop() throws -> Bool {
        let (lib, photo) = try legacy("Moved crop")
        lib.select(photo)
        lib.send(.develop)
        try crop(lib)
        lib.send(.finishTool)
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.crop])
        let destination = root.appending(path: "Moved.jpg")
        try FileManager.default.moveItem(at: photo.url, to: destination)
        try run {
            let family = try await lib.project.relinkInWorkspace(photo, to: destination)
            guard family.count == 2, family.allSatisfy({ $0.uprightSize.width == 320 }) else {
                throw Failure("The reconnected family lost its orientation")
            }
            lib.applyRelinks([photo.url: family])
            lib.select(lib.photos[1])
            lib.paste()
        }
        guard lib.photos.allSatisfy({ $0.url == destination && $0.uprightSize.width == 320 }),
              square(lib, 1) else { throw Failure("Paste lost the orientation of a reconnected copy") }
        return true
    }

    func pairedCrop() throws -> Bool {
        let (_, photo) = try legacy("Paired crop", camera: "Test Camera")
        var jpeg = photo
        jpeg.edits.crop = .classicPortrait
        var raw = try workspacePhoto(photo.url.deletingPathExtension().appendingPathExtension("dng"), bytes: Data([1]), camera: photo.camera)
        raw.edits.exposure = 1
        try FileManager.default.removeItem(at: photo.url)
        let reads = Photo.headerReadsOnMain
        // The upright JPEG is already 2:3. That crop keeps every pixel.
        let full = try ExportOptions().plan([raw, jpeg])
        guard full.first?.photoIDs == [raw.id], Photo.headerReadsOnMain == reads else {
            throw Failure("A full-frame crop hid the RAW edit or pairing read the original")
        }
        jpeg.edits.crop = .square
        let plans = try ExportOptions().plan([raw, jpeg])
        guard plans.first?.photoIDs == [jpeg.id], Photo.headerReadsOnMain == reads else {
            throw Failure("A saved crop did not count as a JPEG edit or pairing read the original")
        }
        return true
    }

    func verifiedCrop(export: Bool) throws -> Bool {
        if !export && MTLCreateSystemDefaultDevice() == nil { return false }
        let (lib, photo) = try legacy(export ? "Export orientation" : "Develop orientation", replaced: true)
        guard photo.uprightSize.width == 480 else { throw Failure("Expected a temporary replacement") }
        lib.startMonitoring()
        defer { lib.stopMonitoring() }
        guard try lib.project.savedPhotos().allSatisfy(\.needsOrientation) else { throw Failure("A header alone was saved") }
        try run {
            if export {
                let batch = try await lib.viewer.prepareExport([photo], project: lib.photos, folder: root, options: ExportOptions())
                let reports = try await lib.viewer.export(batch, journal: Project.Journal(lib.project))
                guard reports.first?.written.count == 1 else { throw Failure("No export") }
            } else {
                _ = try await lib.viewer.canvas(photo, revision: 0)
            }
        }
        turn()
        guard try lib.project.savedPhotos().allSatisfy({ !$0.needsOrientation && $0.uprightSize.width == 320 }) else {
            throw Failure("Reopening lost the verified orientation")
        }
        return true
    }

    func lostExportFolder() throws -> Bool {
        let (lib, photo) = try legacy("Lost folder")
        let folder = root.appending(path: "Destination")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try run {
            let batch = try await lib.viewer.prepareExport([photo], project: lib.photos, folder: folder, options: ExportOptions())
            try FileManager.default.removeItem(at: folder)
            let report = try await lib.viewer.export(batch)[0]
            guard report.written.isEmpty, report.failed.count == 1, report.failed[0].contains("Start the export again.") else {
                throw Failure("Lost destination: \(report.failed)")
            }
        }
        return true
    }

    /// An original can be half copied or replaced for a while. What it says then doesn't count.
    func brokenOriginal() throws -> Bool {
        let folder = root.appending(path: "Walk broken")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = try jpeg(6)
        for (name, broken) in [("unreadable", Data([1, 2])), ("replaced", try jpeg(1))] {
            let url = folder.appending(path: name + ".jpg"), slow = folder.appending(path: name + "-slow.jpg")
            try broken.write(to: url)
            let photos = [try workspacePhoto(folder.appending(path: "source.jpg"), bytes: Data([0]), width: 480, height: 320),
                          try workspacePhoto(url, bytes: original, width: 480, height: 320, orientation: nil),
                          try workspacePhoto(slow, bytes: Data([1]), width: 480, height: 320, orientation: nil)]
            let project = try Project.fixture(at: folder.appending(path: name))
            try project.save(photos)
            let lib = try Library(project: project)
            lib.select(photos[0])
            lib.send(.develop)
            try crop(lib)
            lib.beginSettings(.copySettings)
            lib.confirmSettings([.crop])
            lib.send(.finishTool)
            lib.readOrientation(of: [photos[1]])
            // The answer comes when the Mac gets to it. Only "nothing arrives" can be given a time.
            if name == "replaced" { try waitFor("The replaced original was not read") { !lib.photos[1].needsOrientation } }
            else { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4)) }
            guard lib.photos[1].needsOrientation == (name == "unreadable") else { throw Failure("The \(name) original was not read") }
            lib.change([photos[1].id]) { $0.rating = 4 }
            guard try project.savedPhotos()[1].needsOrientation else { throw Failure("The catalogue keeps what the \(name) original says") }
            lib.showOriginalIssues([url: .changed])
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
            guard lib.photos[1].needsOrientation else { throw Failure("An original that is \(name) says which way up its photo is") }
            // The next read never ends. The answer before it must still arrive.
            guard mkfifo(slow.path, 0o600) == 0 else { throw Failure("No silent drive") }
            defer {
                let end = Darwin.open(slow.path, O_RDWR | O_NONBLOCK)
                usleep(50_000)
                close(end)
            }
            try original.write(to: url, options: .atomic)
            lib.showOriginalIssues([:])
            lib.readOrientation(of: [photos[2], photos[1]])
            try waitFor("The original says nothing after it is back") { !lib.photos[1].needsOrientation }
            lib.select(lib.photos[1])
            turn()
            lib.paste()
            guard lib.photos[1].uprightSize == CGSize(width: 320, height: 480), square(lib, 1) else {
                throw Failure("After an original was \(name), Paste crops to \(shape(lib, 1))")
            }
        }
        return true
    }
}
