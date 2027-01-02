import AppKit
import CryptoKit
import os
@testable import Flowstate
@testable import Grain

private func sum(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() }

private extension Shoot {
    func thrown() -> [URL] { (try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? [] }

    func merged(_ names: [String], as name: String) throws -> Photo {
        try double(names)
        try confirm()
        try ended()
        guard let made = lib.active, made.name == name, lib.error == nil else { throw Failure("\(name) says \(lib.error ?? lib.status)") }
        return made
    }

    func ended() throws { try waitFor("The merge did not end: \(lib.status)") { lib.sheet == nil && lib.job == nil } }

    /// Opens it from the menu of its kind.
    func edit(_ photo: Photo) throws {
        try select(photo)
        try menu(photo.recipe?.kind == .sandwich ? "Edit Sandwich…" : "Edit Double Exposure…")
    }

    func reopen(_ photo: Photo) throws {
        try edit(photo)
        try waitFor("No picture of \(photo.name): \(lib.error ?? "") \(stage.spoken.texts)") {
            stage.spoken.contains(photo.recipe?.kind == .sandwich ? "Preview of the sandwich" : "Preview of the double exposure")
        }
    }

    func select(_ photo: Photo) throws {
        _ = lib.select([photo.id])
        try nextTurn("The menu follows the selection")
    }

    /// The photo and its virtual copies, which always share one file.
    func family(_ name: String) throws -> [Photo] {
        let all = lib.photos.filter { $0.name == name }, file = try sum(photo(name).url)
        guard all.allSatisfy({ $0.digest == file && $0.written?.digest == file && $0.recipe == all[0].recipe && $0.width == all[0].width && $0.height == all[0].height }) else {
            throw Failure("\(name) is \(file), the project has \(all.map { "\($0.digest) \($0.written?.digest ?? "") \($0.width) × \($0.height)" })")
        }
        let saved = try lib.project.afterSaves().savedPhotos().filter { $0.name == name }
        guard saved == all else { throw Failure("The project on the drive has \(saved.map(\.digest)) \(saved.map(\.edits.exposure))") }
        return all
    }

    /// Holds every read of `file` from the moment the project has `next`, so what Update still does with it has to wait.
    /// Until then Grid may read it, and on a slow Mac it does so late.
    func holdingOnceSaved(_ next: String, of file: String, _ work: (DispatchSemaphore, () -> Bool) throws -> Void) throws {
        let gate = DispatchSemaphore(value: 0), state = OSAllocatedUnfairLock(initialState: (saved: false, held: false))
        whenSaved(lib, next) { state.withLock { $0.saved = true } }
        PhotoBudget.asking = { url in
            guard url.lastPathComponent == file, state.withLock({ $0.held = $0.saved; return $0.held }) else { return }
            gate.wait()
            gate.signal()
        }
        defer { PhotoBudget.asking = { _ in }; gate.signal() }
        try work(gate) { state.withLock { $0.held } }
    }
}

/// Update changes the photos right after its save, before anything happens to the earlier file.
@MainActor private func whenSaved(_ lib: Library, _ name: String, _ then: @escaping @MainActor () -> Void) {
    withObservationTracking { _ = lib.photos } onChange: {
        MainActor.assumeIsolated {
            if !lib.project.saves.running, (try? lib.project.load())?.contains(where: { $0.name == name }) == true { then() }
            else { whenSaved(lib, name, then) }
        }
    }
}

private func square(_ photo: Photo) -> Bool { abs(photo.shownSize.width / photo.shownSize.height - 1) < 0.01 }

@MainActor func updateIt(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib
    var name = "Couple-Swans.dng"
    let originals = try shoot.files.map { try sum($0) }
    // Swans stands upright, and that counts even after it's turned back.
    try shoot.pick(["Swans.dng"])
    try stage.key(30, "]", .command)
    try waitFor("The photo did not turn") { try shoot.photo("Swans.dng").edits.turns == 1 }
    let made = try shoot.merged(["Couple.dng", "Swans.dng"], as: name), first = try sum(made.url), count = lib.photos.count
    try shoot.pick(["Swans.dng"])
    try stage.key(33, "[", .command)
    try waitFor("The photo did not turn back") { try shoot.photo("Swans.dng").edits.turns == 0 }

    // Edits, a crop, a snapshot and a virtual copy with edits of its own.
    func crop(_ edits: inout Edits, _ photo: Photo) { edits.setCrop(CropShape.square.applied(to: CropFrame(photo: photo.uprightSize))) }
    lib.change([made.id], editsOnly: true) { $0.edits.exposure = 1 }
    lib.change([made.id], editsOnly: true) { crop(&$0.edits, $0) }
    lib.change([made.id]) { $0.rating = 3 }
    try shoot.select(made)
    try stage.click("Develop")
    lib.beginSnapshot()
    try waitFor("No window for the snapshot") { lib.sheet == .snapshot }
    lib.saveSnapshot("Before")
    try stage.click("Library")
    try shoot.menu("Create Virtual Copy")
    guard let copy = lib.active, copy.virtualCopy != nil, copy.name == name else { throw Failure("No virtual copy") }
    // No event ends a step while a check runs.
    guard let undo = lib.undo else { throw Failure("No Undo") }
    func step(_ work: () throws -> Void) rethrows {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        try work()
    }
    undo.groupsByEvent = false
    while undo.groupingLevel > 0 { undo.endUndoGrouping() }
    step { lib.change([copy.id], editsOnly: true) { $0.edits.exposure = -1 } }
    func kept(_ step: String) throws {
        let family = try shoot.family(name)
        guard family.count == 2, family.map(\.edits.exposure) == [1, -1], family.map(\.rating) == [3, 3], family.allSatisfy(square), family[0].snapshots?.count == 1,
              lib.photos.count == count + 1 else { throw Failure("\(step): \(family.map { "\($0.edits.exposure) \($0.rating) \($0.shownSize)" }), \(lib.photos.count) photos") }
        menuStep(step)
    }
    try kept("Before Update")
    try shoot.select(try shoot.photo("Couple.dng"))
    for title in ["Edit Double Exposure…", "Edit Sandwich…"] {
        if case .success = Result(catching: { try shoot.menu(title) }) { throw Failure("\(title) is there for a single photo") }
    }

    // The window as it was, with Update. Escape writes nothing.
    try shoot.reopen(copy)
    var session = try shoot.session
    guard session.kind == .double, session.share == 70, session.place.fills, session.frame.name == "Couple.dng", session.second.name == "Swans.dng", session.second.edits.turns == 1,
          session.partners.count == 1, stage.spoken.contains("Update"), !stage.spoken.contains("Merge") else { throw Failure("The window opens with \(session.kind), \(session.share), \(stage.spoken.labels)") }
    // The file that it makes has no name yet, and the one it has goes away.
    let tooltip = stage.spoken.all().first { stage.spoken.label($0) == "Update" }.flatMap { stage.spoken.read($0, "accessibilityHelp") as? String }
    guard tooltip == "Save as a new file (Return)" else { throw Failure("The tooltip of Update says \(tooltip ?? "nothing")") }
    try stage.key(53, "\u{1b}")
    try shoot.closed("Escape")
    guard try sum(made.url) == first else { throw Failure("Escape wrote the file") }

    // Another kind, place, amount and frame.
    try shoot.reopen(made)
    session = try shoot.session
    try stage.click("Sandwich")
    try stage.key(7, "x")
    try waitFor("No sandwich: \(stage.spoken.texts)") { session.ready && stage.spoken.contains("Preview of the sandwich") }
    let picture = try shoot.place("Preview of the sandwich"), middle = CGPoint(x: picture.midX, y: picture.midY)
    try shoot.drag(from: middle, [CGSize(width: 10, height: 0), CGSize(width: picture.width / 5, height: 20)])
    try shoot.scroll(-30, at: middle)
    session.setShare(55)
    session.edge = 2048
    try shoot.settled()
    guard let shown = session.shown?.image else { throw Failure("No picture: \(session.problem)") }
    let place = session.place
    try shoot.confirm()
    try shoot.ended()
    name = "Couple-Swans-2.dng"
    let now = try shoot.photo(name), second = try sum(now.url)
    guard lib.error == nil, lib.status == "Saved as \(name). The earlier file is in the Trash.", second != first, lib.selected == [now.id], now.height > now.width, try shoot.extra() == [name] else {
        throw Failure("Update: \(lib.error ?? lib.status), \(now.width) × \(now.height), \(try shoot.extra())")
    }
    guard try shoot.thrown().map({ try sum($0) }) == [first] else { throw Failure("The old file is not in the Trash: \(shoot.thrown())") }
    try kept("Update")
    let plain = now.initialEdits
    let far = try farthest(shown, EngineFrame(Data(contentsOf: now.url)).preview(plain).image(plain, edge: 0, geometryOnly: false))
    guard far <= 1 else { throw Failure("The file differs from the window by \(far) of 255") }
    guard let small = try shoot.finished("No picture in Library", { [viewer = lib.viewer] in await viewer.unedited(now, edge: 300) }), small.height > small.width else { throw Failure("Library shows the old picture") }

    // Undo takes back an edit and leaves the file. A crop from before keeps its shape.
    undo.undo()
    try waitFor("Undo did not reach the copy: \((try? shoot.family(name).map(\.edits.exposure)) ?? [])") { try shoot.family(name).map(\.edits.exposure) == [1, 1] }
    guard try shoot.family(name).allSatisfy(square), try sum(now.url) == second else { throw Failure("Undo changed the crop or the file") }
    menuStep("Undo")
    undo.redo()
    try waitFor("Redo did not reach the copy: \((try? shoot.family(name).map(\.edits.exposure)) ?? [])") { try shoot.family(name).map(\.edits.exposure) == [1, -1] }
    _ = lib.select([now.id])
    step { lib.change([now.id], editsOnly: true) { $0.edits.exposure = 0; $0.edits.framing = nil } }
    guard let saved = try shoot.photo(name).snapshots?.first else { throw Failure("No snapshot") }
    step { lib.applySnapshot(saved) }
    try waitFor("The snapshot did not come back") { try shoot.photo(name).edits.exposure == 1 }
    // The rest is one step. Once a check has ended a step, letting events end them again throws.
    undo.beginUndoGrouping()
    try kept("Undo and a snapshot")

    // Open again, it is what it was.
    func same(_ step: String) throws {
        try shoot.reopen(try shoot.photo(name))
        let session = try shoot.session
        guard session.kind == .sandwich, session.share == 45, session.place == place, session.frame.name == "Swans.dng", session.second.name == "Couple.dng" else {
            throw Failure("\(step) opens \(session.kind), \(session.share), \(session.place), \(session.frame.name)")
        }
        try shoot.settled()
    }
    try same("Update")

    // Stop before the project is saved changes nothing. What is already written goes to the Trash.
    func untouched(_ step: String, thrown: Int, _ status: String) throws {
        try waitFor("\(step) left \((try? shoot.extra()) ?? [])") { try shoot.extra() == [name] && lib.job == nil }
        guard try sum(shoot.photo(name).url) == second, shoot.thrown().count == thrown, lib.status == status, lib.error == nil else {
            throw Failure("\(step): \(lib.error ?? lib.status), \(shoot.thrown())")
        }
        try kept(step)
    }
    func hold(_ file: String, onceSaved next: String? = nil, _ then: () throws -> Void) throws {
        func update(_ gate: DispatchSemaphore, _ held: () -> Bool) throws {
            try shoot.allowed()
            try stage.click("Update")
            try waitFor("Update never read \(file): \(lib.status)") { held() }
            try then()
            gate.signal()
        }
        if let next { try shoot.holdingOnceSaved(next, of: file, update) } else { try shoot.holding(file == "Couple.dng" ? 1 : 0, of: file, update) }
    }
    // Its look is free, its read waits.
    try hold("Couple.dng") { try stage.click("Stop") }
    try untouched("Stop", thrown: 1, "Cancelled")
    try same("Stop")
    try shoot.session.setShare(56)
    try hold("Couple-Swans.dng") { try stage.click("Stop") }
    try untouched("Stop once the new file is there", thrown: 2, "Cancelled. Couple-Swans.dng is in the Trash.")

    // No room, no right to write, a project that can't be saved
    func fails(_ step: String, _ sentence: String, thrown: Int, _ prepare: () throws -> Void, _ after: () throws -> Void) throws {
        try same(step)
        try prepare()
        try after()
        try waitFor("\(step) did not end: \(lib.status)") { lib.job == nil }
        guard let error = lib.error, error.contains(sentence) else { throw Failure("\(step) says \(lib.error ?? lib.status)") }
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the message") { lib.error == nil }
        guard try sum(shoot.photo(name).url) == second, try shoot.extra() == [name], shoot.thrown().count == thrown else { throw Failure("\(step) left \(try shoot.extra()), \(shoot.thrown())") }
        try kept(step)
    }
    func update() throws {
        try shoot.allowed()
        try stage.click("Update")
        try waitFor("Update did not end: \(lib.status)") { lib.job == nil }
    }
    try fails("A full drive", " is full. Free up space and try again.", thrown: 2) { MergedFile.room.withLock { $0 = 1_000_000 } } _: { try update(); MergedFile.room.withLock { $0 = .max } }
    try fails("A folder without permission", "Can’t write to “Shoot”", thrown: 2) { chmod(shoot.folder.path, 0o555) } _: { try update(); chmod(shoot.folder.path, 0o755) }
    try fails("A project that can’t be saved", "Couldn’t save Couple-Swans.dng. ", thrown: 3) { try shoot.session.setShare(57) } _: {
        try hold("Couple-Swans.dng") { try lib.project.hold(true) }
        try waitFor("Update did not end: \(lib.status)") { lib.job == nil }
        try lib.project.hold(false)
    }

    // Another double exposure takes the new file's place before the project is saved. It isn't ours to throw away.
    try fails("Another file under the new name", "The new file can’t be opened. Nothing has changed.", thrown: 3) { try shoot.session.setShare(58) } _: {
        let new = shoot.folder.appending(path: "Couple-Swans.dng"), other = try Data(contentsOf: shoot.photo(name).url)
        try hold("Couple-Swans.dng") { try other.write(to: new, options: .atomic) }
        try waitFor("Update did not end: \(lib.status)") { lib.job == nil }
        guard try Data(contentsOf: new) == other else { throw Failure("Somebody’s file is gone") }
        try FileManager.default.removeItem(at: new)
    }

    // Stop once the project is saved comes too late. A second name keeps the earlier file where it is.
    try same("Another file under the new name")
    try shoot.session.setShare(56)
    try hold(name, onceSaved: "Couple-Swans.dng") { try stage.click("Stop") }
    try shoot.ended()
    name = "Couple-Swans.dng"
    let third = try shoot.photo(name).url, bytes = try sum(third)
    guard lib.error == nil, lib.status == "Saved as \(name). The earlier file is in the Trash.", try shoot.extra() == [name], shoot.thrown().count == 4 else {
        throw Failure("Stop once the project is saved: \(lib.error ?? lib.status), \(try shoot.extra()), \(shoot.thrown())")
    }
    try kept("Stop once the project is saved")
    try FileManager.default.linkItem(at: third, to: shoot.folder.deletingLastPathComponent().appending(path: "Second name.dng"))
    try shoot.reopen(try shoot.photo(name))
    try shoot.settled()
    try shoot.session.setShare(55)
    try update()
    guard lib.error == nil, lib.status == "Saved as Couple-Swans-2.dng. \(name) stays in the folder.", try shoot.extra() == ["Couple-Swans-2.dng", name], shoot.thrown().count == 4, try sum(third) == bytes else {
        throw Failure("With a second name: \(lib.error ?? lib.status), \(try shoot.extra()), \(shoot.thrown())")
    }
    name = "Couple-Swans-2.dng"
    try kept("With a second name")

    // A photo over its own virtual copy, which is gone by the time it's opened again.
    try shoot.select(try shoot.photo("Cove.dng"))
    try shoot.menu("Create Virtual Copy")
    guard let twin = lib.active, twin.virtualCopy != nil else { throw Failure("No virtual copy") }
    _ = lib.select([try shoot.photo("Cove.dng").id, twin.id], current: try shoot.photo("Cove.dng").id)
    try nextTurn("The menu follows the selection")
    try shoot.menu("Merge to Double Exposure…")
    try waitFor("No picture with a virtual copy: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the double exposure") }
    try shoot.confirm()
    try shoot.ended()
    _ = lib.select([twin.id])
    lib.askToRemove()
    lib.confirmRemoval()
    try waitFor("The virtual copy stays") { lib.photos.allSatisfy { $0.id != twin.id } }
    var itself = try shoot.photo("Cove-Cove.dng")
    try shoot.reopen(itself)
    try shoot.settled()
    try shoot.session.setShare(40)
    try shoot.allowed()
    try stage.click("Update")
    try shoot.ended()
    itself = try shoot.photo("Cove-Cove-2.dng")
    guard lib.error == nil, try shoot.family(itself.name)[0].recipe?.share == 60 else { throw Failure("A photo over itself: \(lib.error ?? lib.status)") }
    menuStep("Over its virtual copy, and that gone")

    // One of the two is away, then out of the project.
    let couple = try shoot.photo("Couple.dng"), away = shoot.folder.deletingLastPathComponent().appending(path: "Away.dng")
    try FileManager.default.moveItem(at: couple.url, to: away)
    try shoot.edit(try shoot.photo(name))
    // Develop's small copy can still show it.
    let missing = "Couple.dng isn’t available. Reconnect its drive and try again."
    try waitFor("The window shows nothing: \(stage.spoken.texts)") { lib.double?.ready == true || stage.spoken.texts.contains(missing) }
    if lib.double?.ready == true {
        try shoot.allowed()
        try stage.click("Update")
        try waitFor("Update did not end: \(lib.status)") { lib.job == nil }
        guard lib.error == missing else { throw Failure("Without the file: \(lib.error ?? lib.status)") }
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the message") { lib.error == nil }
    } else {
        try stage.click("Cancel")
        try shoot.closed("Cancel")
    }
    try FileManager.default.moveItem(at: away, to: couple.url)
    _ = lib.select([couple.id])
    lib.askToRemove()
    lib.confirmRemoval()
    try waitFor("Couple stays") { lib.photos.allSatisfy { $0.name != "Couple.dng" } }
    try shoot.edit(try shoot.photo(name))
    guard lib.sheet == nil, lib.error == "Couple.dng isn’t in this project any more. Add it again to change this sandwich." else { throw Failure("Without Couple: \(lib.error ?? lib.status)") }
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left the message") { lib.error == nil }
    guard try shoot.files.map({ try sum($0) }) == originals else { throw Failure("An original changed") }

    menuStep("Without one of the two")
}

/// What can't be opened again is refused before anybody waits for it, and once more before it gets a name.
@MainActor func refuseToWrite(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, viewer = lib.viewer, name = "Couple-Swans.dng"
    let made = try shoot.merged(["Couple.dng", "Swans.dng"], as: name), file = try sum(made.url)
    func off(_ sentence: String) throws {
        try waitFor("Instead of “\(sentence)” the window says \(stage.spoken.texts)") { stage.spoken.texts.contains(sentence) }
        try waitFor("The two were never read") { try shoot.session.shown != nil }
        try stage.key(36, "\r")
        guard try !shoot.session.ready, lib.sheet == .double, lib.job == nil else { throw Failure("Return wrote the file") }
    }
    func refused(_ step: String, _ sentence: String, _ write: @escaping @MainActor () async throws -> Void) throws {
        let reason = try shoot.finished("\(step) never ends") { () -> String? in
            do { try await write() } catch { return error.localizedDescription }
            return nil
        }
        guard reason == sentence, try sum(made.url) == file, try shoot.extra() == [name], shoot.thrown().isEmpty else {
            throw Failure("\(step) says \(reason ?? "nothing"), \(try shoot.extra()), \(shoot.thrown())")
        }
        menuStep(step)
    }
    func light(_ name: String) throws -> DoubleExposure.Light {
        let photo = try shoot.photo(name)
        return try shoot.finished("No light of \(name)") { try await viewer.light(photo) }
    }

    // A frame that is one pixel high
    _ = lib.select([try shoot.photo("Line.jpg").id, try shoot.photo("Couple.dng").id], current: try shoot.photo("Line.jpg").id)
    try nextTurn("The menu follows the selection")
    try shoot.menu("Merge to Double Exposure…")
    try off("The photo that gives the frame is too small.")
    try stage.key(7, "x")
    try shoot.allowed()
    try stage.click("Cancel")
    try shoot.closed("Cancel")
    let couple = try light("Couple.dng"), thin = DoubleExposure(try light("Line.jpg"), couple, kind: .double, amount: 0.7, place: .init())
    try refused("Merge", "The new file can’t be opened. Nothing has changed.") { _ = try await viewer.merge(thin, avoiding: []) }
    try refused("Update", "The new file can’t be opened. Nothing has changed.") {
        _ = try await viewer.merge(thin, over: made, avoiding: []) { _ in throw Failure("The project was told") }
    }
}

/// Undo brings a virtual copy back onto the file that Update has written since, with another frame.
@MainActor func removeCopy(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, name = "Couple-Swans.dng", next = "Couple-Swans-2.dng"
    try shoot.pick(["Swans.dng"])
    try stage.key(30, "]", .command)
    try waitFor("The photo did not turn") { try shoot.photo("Swans.dng").edits.turns == 1 }
    let made = try shoot.merged(["Couple.dng", "Swans.dng"], as: name)
    try shoot.select(made)
    try shoot.menu("Create Virtual Copy")
    guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
    guard let undo = lib.undo else { throw Failure("No Undo") }
    func step(_ work: () throws -> Void) rethrows {
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        try work()
    }
    undo.groupsByEvent = false
    while undo.groupingLevel > 0 { undo.endUndoGrouping() }
    step { lib.change([copy.id], editsOnly: true) { $0.edits.setCrop(CropShape.square.applied(to: CropFrame(photo: $0.uprightSize))) } }
    step { lib.change([copy.id], editsOnly: true) { $0.edits.exposure = -1 } }
    try shoot.select(copy)
    step {
        lib.askToRemove()
        lib.confirmRemoval()
    }
    guard lib.error == nil, try shoot.family(name).count == 1 else { throw Failure("The virtual copy stays: \(lib.error ?? "")") }

    try shoot.reopen(made)
    try stage.key(7, "x")
    try shoot.settled()
    try shoot.confirm()
    try shoot.ended()
    guard lib.error == nil, try shoot.photo(next).height > made.height else { throw Failure("Update: \(lib.error ?? lib.status)") }

    func back(_ step: String, exposure: Double) throws {
        try waitFor("\(step) does not reach it: \(lib.error ?? "") \(lib.photos.map(\.name))") { lib.photos.first { $0.virtualCopy == copy.virtualCopy }?.edits.exposure == exposure }
        let family = try shoot.family(next), saved = try lib.project.savedPhotos().filter { $0.name == next }
        guard family.count == 2, square(family[1]), !lib.photos.contains(where: { $0.name == name }) else {
            throw Failure("\(step): \(family.map(\.shownSize)) in the window, \(saved.map { "\($0.shownSize) \($0.recipe?.photos.first?.name ?? "")" }) on the drive")
        }
        // What the history of its edits would bring back
        for edits in lib.history(family[1].id) ?? [] where edits.framing != nil {
            var earlier = family[1]
            earlier.edits = edits
            guard square(earlier) else { throw Failure("\(step): a crop in its history is \(earlier.shownSize)") }
        }
        menuStep(step)
    }
    undo.undo()
    try back("Undo", exposure: -1)
    undo.undo()
    try back("Undo of an edit from before", exposure: 0)
}

// MARK: What follows the photo to its new file

enum UpdateBalanceRead { case beforeUpdate, afterUpdate }

/// Settings copied from it, a slider that is held down, its exports and tracked folders all know the new file.
@MainActor func followIt(_ shoot: Shoot, balance: UpdateBalanceRead? = nil) throws {
    let pendingBalance = balance != nil
    let stage = shoot.stage, lib = shoot.lib, name = "Couple-Swans.dng", next = "Couple-Swans-2.dng", manager = FileManager.default
    try shoot.pick(["Swans.dng"])
    try stage.key(30, "]", .command)
    try waitFor("The photo did not turn") { try shoot.photo("Swans.dng").edits.turns == 1 }
    let made = try shoot.merged(["Couple.dng", "Swans.dng"], as: name)
    lib.change([made.id], editsOnly: true) { $0.edits.contrast = 12; $0.edits.setCrop(CropShape.square.applied(to: CropFrame(photo: $0.uprightSize))) }
    try shoot.select(try shoot.photo(name))

    // One export is there, and one failed.
    let exports = shoot.folder.deletingLastPathComponent().appending(path: "Exports"), shut = shoot.folder.deletingLastPathComponent().appending(path: "Shut")
    for folder in [exports, shut] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
    func plan(_ folder: URL) throws -> DeliveryBatch.Previous {
        try shoot.finished("No export destination") { try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: folder, options: ExportOptions()).previous }
    }
    func again(behind: Bool = false) throws {
        try shoot.menu("Export Again")
        // A report that finds another window open waits for later.
        if behind { lib.beginSettings(.copySettings) }
        try waitFor("The export did not end: \(lib.status)") { lib.job == nil }
        guard lib.replacement == nil, lib.error == nil else { throw Failure("Export Again asks: \(lib.error ?? "to replace")") }
    }
    lib.previousExport = try plan(exports)
    try again()
    let delivered = exports.appending(path: "Couple-Swans.jpg"), picture = try sum(delivered)
    lib.sheet = nil
    lib.previousExport = try plan(shut)
    chmod(shut.path, 0o555)
    defer { chmod(shut.path, 0o755) }
    try again(behind: true)
    lib.cancelPresentation()
    guard try manager.contentsOfDirectory(atPath: shut.path).isEmpty, let failed = lib.exportSummary, lib.canRetry(failed) else { throw Failure("No export failed: \(lib.status)") }
    chmod(shut.path, 0o755)

    try shoot.select(try shoot.photo(name))
    lib.beginSettings(.copySettings)
    lib.confirmSettings(Set(EditGroup.allCases))
    guard lib.sheet == nil, lib.exportSummary != nil else { throw Failure("Copy took the report away") }
    try shoot.menu("Create Virtual Copy")
    guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
    if pendingBalance {
        try stage.key(5, "g")
        lib.stopMonitoring()
    }

    // Exposure is held on the copy while the frame changes from wide to upright.
    try shoot.reopen(try shoot.photo(name))
    try stage.key(7, "x")
    try shoot.settled()
    try shoot.allowed()
    var early = 0.0
    var resolvedEdits: Edits?
    try shoot.holding(0, of: next) { gate, held in
        try stage.click("Update")
        try waitFor("Update never read its new file: \(lib.status)") { held() }
        let oldRead = pendingBalance ? HeldOriginalRead(copy.url) : nil
        defer { oldRead?.resume() }
        _ = lib.select([copy.id])
        if pendingBalance {
            // The Update preview can warm the old photo. Stage the pending
            // balance after that preview, with both originals behind gates.
            try shoot.finished("The RAW frame was not evicted") { await lib.viewer.trimCaches(keeping: nil) }
            guard lib.engineFrame(copy) == nil, let undo = lib.undo else { throw Failure("The copy did not start cold with Undo available") }
            while undo.groupingLevel > 0 { undo.endUndoGrouping() }
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
            lib.change([copy.id], editsOnly: true) { $0.edits.warmth = 200 }
            undo.endUndoGrouping()
            undo.groupsByEvent = true
            guard lib.active?.id == copy.id, lib.active?.pendingBalance == true else {
                throw Failure("The selected virtual copy did not start with a pending balance")
            }
        }
        try stage.click("Develop")
        try waitFor("No sliders") { stage.spoken.contains("Exposure") }
        let title = try shoot.place("Exposure"), rows = lib.keyboard.rows.allObjects.filter { $0.window != nil }.map { $0.convert($0.bounds, to: nil) }
        guard let row = rows.first(where: { $0.insetBy(dx: -10, dy: -2).contains(CGPoint(x: title.midX, y: title.midY)) }) else { throw Failure("No slider for Exposure") }
        let size = SliderScale.row, thumb = CGPoint(x: row.midX + (size.label_width - size.field_width) / 2, y: row.midY)
        try shoot.drag(from: thumb, [CGSize(width: 12, height: 0), CGSize(width: 12, height: 0)]) {
            guard let draft = lib.draft, draft.id == copy.id, draft.edits.exposure != 0, !pendingBalance || draft.pendingBalance else {
                throw Failure("Held Exposure \(lib.draft?.edits.exposure ?? 0), selected copy \(lib.draft?.id == copy.id), pending \(lib.draft?.pendingBalance == true), old read held \(oldRead?.asked == true)")
            }
            early = draft.edits.exposure
            if let oldRead, balance == .beforeUpdate {
                resolvedEdits = try resolveHeldBalance(lib, read: oldRead, draft: draft)
            }
            gate.signal()
            if let oldRead, balance == .afterUpdate {
                try waitFor("Update did not publish its new file: \(lib.status)") { lib.active?.name == next }
                oldRead.resume()
            }
            try waitFor("Update did not end: \(lib.status)") { lib.job == nil }
            if let error = lib.error { throw Failure(error) }
        }
    }
    try waitFor("The slider stays held") { lib.draft == nil }
    let family = try shoot.family(next)
    guard lib.error == nil, lib.status.hasPrefix("Saved as \(next)"), family.count == 2, family[1].edits.exposure == early, family[0].edits.exposure == 0, family.map(\.edits.contrast) == [12, 12], family.allSatisfy(square),
          lib.active?.id == family[1].id, !lib.photos.contains(where: { $0.name == name }) else {
        throw Failure("A held slider: \(lib.error ?? lib.status), \(family.map { "\($0.edits.exposure) \($0.edits.contrast) \($0.shownSize)" }) instead of \(early)")
    }
    menuStep("A slider held down")
    if pendingBalance {
        if let resolvedEdits {
            let updated = family[1]
            let expected = resolvedEdits.fitted(from: copy.uprightSize, to: updated.uprightSize)
            guard updated.edits == expected,
                  try lib.project.savedPhotos().first(where: { $0.id == updated.id })?.edits == expected else {
                throw Failure("Update lost the resolved Exposure or white balance")
            }
        }
        try checkUpdatedBalance(shoot, next: next, copy: copy)
        return
    }
    try stage.click("Library")

    guard let source = lib.copied?.source, source.id == family[0].id, square(source) else { throw Failure("The copied settings are still from \(lib.copied?.source.name ?? "nothing")") }
    _ = lib.select([try shoot.photo("Cove.dng").id])
    lib.paste()
    guard try shoot.photo("Cove.dng").edits.contrast == 12 else { throw Failure("Paste: \(lib.error ?? lib.status)") }

    // Try Again writes the new picture under the name that the report has. Export Again names it after the new file, next to the earlier one.
    guard let report = lib.exportSummary, lib.canRetry(report), report.batch.pictures.map(\.id) == [family[0].id] else { throw Failure("The report lost its photo") }
    lib.retryExport()
    try waitFor("Try Again did not end: \(lib.status)") { lib.job == nil }
    guard lib.error == nil, try manager.contentsOfDirectory(atPath: shut.path) == ["Couple-Swans.jpg"], let size = CGImageSourceCreateWithURL(shut.appending(path: "Couple-Swans.jpg") as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }),
          abs(size.width - size.height) < 8 else { throw Failure("Try Again: \(lib.error ?? lib.status), \(try manager.contentsOfDirectory(atPath: shut.path))") }
    lib.sheet = nil
    try shoot.select(try shoot.photo(next))
    lib.previousExport = try plan(exports)
    try again()
    guard try manager.contentsOfDirectory(atPath: exports.path).sorted() == ["Couple-Swans-2.jpg", "Couple-Swans.jpg"], try sum(delivered) == picture else {
        throw Failure("Export Again wrote \(try manager.contentsOfDirectory(atPath: exports.path).sorted())")
    }
    lib.sheet = nil
    lib.findOriginal(delivered)
    try waitFor("Find Exported Edit did not end: \(lib.status)") { lib.job == nil }
    guard lib.active?.id == family[0].id, lib.error == nil else { throw Failure("The export before Update belongs to \(lib.active?.name ?? "nothing"): \(lib.error ?? lib.status)") }
}

@MainActor private func checkUpdatedBalance(_ shoot: Shoot, next: String, copy: Photo) throws {
    try waitFor("The updated copy did not resolve its balance") {
        shoot.lib.photos.contains { $0.name == next && $0.virtualCopy == copy.virtualCopy && !$0.pendingBalance }
    }
    func updatedCopy() throws -> Photo {
        guard let photo = try shoot.family(next).first(where: { $0.virtualCopy == copy.virtualCopy }) else {
            throw Failure("The updated family lost its virtual copy")
        }
        return photo
    }
    let updated = try updatedCopy()
    guard updated.edits.white != nil, let undo = shoot.lib.undo else { throw Failure("No resolved balance or Undo after Update") }
    menuStep("Balance resolved after Update")
    var previous = updated.edits
    previous.exposure = 0
    undo.undo()
    guard try updatedCopy().edits == previous else { throw Failure("Undo after Update did not keep the resolved balance") }
    menuStep("Undo kept the balance and the updated copy")
    undo.redo()
    guard try updatedCopy().edits == updated.edits else { throw Failure("Redo after Update did not restore Exposure") }
}

// MARK: Quit

/// What takes its time when Quit arrives: the save of the last edit, or that save or the earlier file for longer than Quit waits.
private enum Slow { case save, saveTooLong, fileTooLong }

/// Until the project is saved Quit leaves the photo and its file as they were. After that the photo has the new file.
/// An edit made while Update runs is saved each time. If that takes too long Quit asks, and Keep Open loses nothing.
@MainActor func quitWhileUpdating(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, names = ["Couple-Cove.dng", "Couple-Cove-2.dng"]
    let made = try shoot.merged(["Couple.dng", "Cove.dng"], as: names[0])
    var share = try shoot.photo(made.name).recipe?.share ?? 0, exposure = 0.0
    /// `hold` stops Update where Quit arrives. What counts is what there is in the moment the app would end.
    func quit(_ step: String, from name: String, to next: String, saved: Bool, slow: Slow = .save, files: [String], thrown: Int,
              _ hold: ((DispatchSemaphore, () -> Bool) throws -> Void) throws -> Void) throws {
        let quitting = Quitting(), save = DispatchSemaphore(value: 0), saves = lib.project.saves
        defer { save.signal() }
        let cleanup = DispatchSemaphore(value: 0)
        defer { cleanup.signal() }
        var left: (photos: [Photo], files: [String], thrown: Int)?, answer: Bool?, questions = [String]()
        func look() {
            guard !saves.running, let photos = try? lib.project.load(), let files = try? shoot.extra() else { return }
            left = (photos.filter { $0.recipe != nil }, files, shoot.thrown().count)
        }
        // Quit's 10 seconds also pass while the whole process is stopped. Only a step about the limit has one.
        (quitting.projects, quitting.limit) = (shoot.projects, slow == .save ? .seconds(3600) : .milliseconds(200))
        quitting.ask = { questions.append($0.messageText); return questions.count == 1 }
        quitting.end = { answer = $0; look() }
        let photo = try shoot.photo(name)
        try shoot.reopen(photo)
        try shoot.settled()
        let other = share == 55 ? 40.0 : 45
        try shoot.session.setShare(other)
        try hold { gate, held in
            try shoot.allowed()
            // Grid can read the earlier file as late as this, which says nothing about the save.
            Task { try? await PhotoBudget.reading(photo.url) {} }
            try stage.click("Update")
            try waitFor("Update never got \(step): \(lib.status)") { held() }
            _ = try shoot.photo(saved ? next : name)
            @MainActor func lastEdit() throws {
                if slow != .fileTooLong { try saves.submit("the project") { _ in save.wait() } }
                exposure += 1
                lib.change(Set(lib.photos.filter { $0.recipe != nil }.map(\.id)), editsOnly: true) { $0.edits.exposure = exposure }
                if slow == .fileTooLong { _ = try lib.project.afterSaves() }
            }
            if saved { try lastEdit() }
            guard quitting.applicationShouldTerminate(NSApp) == .terminateLater else { throw Failure("Quit \(step) did not wait for Update") }
            if !saved {
                // Update waits for earlier saves before checking cancellation. Hold its cleanup
                // instead, so the last edit is still waiting when Quit itself drains the writer.
                let cleaning = OSAllocatedUnfairLock(initialState: false)
                PhotoBudget.asking = { url in
                    guard url.lastPathComponent == next else { return }
                    cleaning.withLock { $0 = true }
                    cleanup.wait()
                    cleanup.signal()
                }
                gate.signal()
                try waitFor("Cancelled Update did not reach cleanup") { cleaning.withLock { $0 } }
                try lastEdit()
                cleanup.signal()
            } else if slow != .fileTooLong {
                gate.signal()
            }
            try waitFor("Quit \(step) did not end Update") {
                if slow == .save, saves.sealed { save.signal() }
                return answer != nil
            }
        }
        if slow == .saveTooLong {
            guard left == nil else { throw Failure("Quit \(step) came after the save") }
            save.signal()
            try shoot.ended()
            _ = try lib.project.afterSaves()
            look()
        }
        if saved { share = 100 - other }
        guard answer == (slow != .saveTooLong), questions == ["Quit while merging?"] + (slow == .saveTooLong ? ["Couldn’t save the project"] : []),
              let left, left.photos.map(\.name) == [saved ? next : name], left.photos[0].edits.exposure == exposure, left.photos[0].recipe?.share == share,
              left.photos[0].digest == (try? sum(left.photos[0].url)), left.files == files, left.thrown == thrown else {
            throw Failure("Quit \(step): \(answer ?? false) after \(questions), \(left.map { "\($0.photos.map { "\($0.name) \($0.edits.exposure) \($0.recipe?.share ?? 0)" }), \($0.files), \($0.thrown) in the Trash" } ?? "the project wasn’t saved")")
        }
        try shoot.ended()
        menuStep("Quit \(step)")
    }
    // The new file is read once more before the project is saved. Nobody else knows it yet.
    try quit("before the save", from: names[0], to: names[1], saved: false, files: [names[0]], thrown: 1) { try shoot.holding(0, of: names[1], $0) }
    try quit("after the save", from: names[0], to: names[1], saved: true, files: [names[1]], thrown: 2) { try shoot.holdingOnceSaved(names[1], of: names[0], $0) }
    try quit("while the save takes too long", from: names[1], to: names[0], saved: true, slow: .saveTooLong, files: [names[0]], thrown: 3) { try shoot.holdingOnceSaved(names[0], of: names[1], $0) }
    // The drive doesn't answer any more, so the earlier file stays.
    try quit("when the earlier file can’t be read", from: names[0], to: names[1], saved: true, slow: .fileTooLong, files: names.reversed(), thrown: 3) { try shoot.holdingOnceSaved(names[1], of: names[0], $0) }
}

// MARK: A crash in the middle

/// The app ends at once when the new file is there, or when the project knows it and the earlier one is still there.
/// Then it opens the same project again. A tracked folder offers neither file.
@MainActor func crashWhileUpdating(_ base: URL, home: URL, shoot: URL, output: URL) throws {
    func run(_ step: String) throws {
        try runInApp([DoubleRun.crash.rawValue], home: home, output: output, environment: ["DOUBLE_SHOOT": shoot.path, "DOUBLE_STEP": step])
    }
    try run("prepare")
    for step in ["before", "after"] {
        do {
            try run("stop \(step)")
            try plainPicture(768, 512, white: 0.5).write(to: shoot.appending(path: "New \(step).jpg"))
            try run("open \(step)")
        } catch { throw Failure("\(step) the save: \(error.localizedDescription)") }
    }
}

@MainActor func crash(_ shoot: Shoot, _ run: String) throws {
    let stage = shoot.stage, lib = shoot.lib
    func quit() throws { try shoot.finished("The project was not saved") { try await lib.project.saves.drain() } }
    if run == "prepare" {
        let made = try shoot.merged(["Couple.dng", "Cove.dng"], as: "Couple-Cove.dng")
        lib.change([made.id], editsOnly: true) { $0.edits.exposure = 1 }
        try shoot.menu("Create Virtual Copy")
        guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
        lib.change([copy.id], editsOnly: true) { $0.edits.exposure = -1 }
        lib.trackFolder(shoot.folder)
        try waitFor("The folder isn’t tracked: \(lib.error ?? lib.status)") { lib.trackedFolders.count == 1 && lib.job == nil }
        return try quit()
    }
    guard let photo = lib.photos.first(where: { $0.recipe != nil }) else { throw Failure("No double exposure") }
    let files = FileManager.default, late = run.hasSuffix("after"), folder = shoot.folder
    // Before the second crash the first Update has been made again, next to the file that it left.
    let (name, next) = late ? ("Couple-Cove-3.dng", "Couple-Cove.dng") : ("Couple-Cove.dng", "Couple-Cove-2.dng")
    if run.hasPrefix("stop") {
        guard photo.name == name else { throw Failure("It starts with \(photo.name)") }
        try shoot.reopen(photo)
        try stage.key(7, "x")
        try shoot.settled()
        try waitFor("The originals are still being checked") { !lib.checkingOriginals }
        // The next app only has what this one leaves on the drive. The new file is read before the save.
        if late { whenSaved(lib, next) { _exit(0) } } else { PhotoBudget.asking = { if $0.lastPathComponent == next { _exit(0) } } }
        try shoot.confirm()
        try shoot.ended()
        throw Failure("Update never got there: \(lib.error ?? lib.status)")
    }
    let both = try [name, next].map { try sum(folder.appending(path: $0)) }, family = try shoot.family(late ? next : name)
    guard family.map(\.edits.exposure) == [1, -1], lib.photos.filter({ $0.recipe != nil }).count == 2, family[0].digest == both[late ? 1 : 0], both[0] != both[1] else {
        throw Failure("It opens with \(family.map(\.name)) \(family.map(\.edits.exposure))")
    }
    let new = "New \(run.split(separator: " ")[1]).jpg"
    try waitFor("The folder was never read: \(lib.newPhotos), \(lib.scanningFolders)") { lib.newPhotos.contains { $0.lastPathComponent == new } && !lib.scanningFolders }
    guard lib.newPhotos.allSatisfy({ $0.pathExtension == "jpg" }), lib.possibleMoves.isEmpty else { throw Failure("The folder offers \(lib.newPhotos.map(\.lastPathComponent)) \(lib.possibleMoves.map(\.name))") }
    try shoot.reopen(family[0])
    try shoot.settled()
    try shoot.session.setShare(late ? 40 : 45)
    try shoot.confirm()
    try shoot.ended()
    let now = late ? "Couple-Cove-4.dng" : "Couple-Cove-3.dng"
    guard lib.error == nil, try shoot.family(now).map(\.edits.exposure) == [1, -1], try !files.contentsOfDirectory(atPath: folder.path).contains(where: { $0.hasSuffix(".partial") }) else {
        throw Failure("The next Update: \(lib.error ?? lib.status), \(try files.contentsOfDirectory(atPath: folder.path))")
    }
    try quit()
}
