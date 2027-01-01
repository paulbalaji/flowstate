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
        guard all.allSatisfy({ $0.digest == file && $0.updating == nil && $0.recipe == all[0].recipe && $0.width == all[0].width && $0.height == all[0].height }) else {
            throw Failure("\(name) is \(file), the project has \(all.map { "\($0.digest) \($0.updating ?? "") \($0.width) × \($0.height)" })")
        }
        let saved = try lib.project.afterSaves().savedPhotos().filter { $0.name == name }
        guard saved.map(\.digest) == all.map(\.digest), saved.allSatisfy({ $0.updating == nil && $0.recipe == all[0].recipe }) else { throw Failure("The project on the drive has \(saved.map(\.digest))") }
        return all
    }
}

private func square(_ photo: Photo) -> Bool { abs(photo.shownSize.width / photo.shownSize.height - 1) < 0.01 }

@MainActor func updateIt(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, name = "Couple-Swans.dng"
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
    let now = try shoot.photo(name), second = try sum(made.url)
    guard lib.error == nil, lib.status == "Saved \(name)", second != first, now.id == made.id, now.height > now.width, try shoot.extra() == [name] else {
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
    guard try shoot.family(name).allSatisfy(square), try sum(made.url) == second else { throw Failure("Undo changed the crop or the file") }
    menuStep("Undo")
    undo.redo()
    try waitFor("Redo did not reach the copy: \((try? shoot.family(name).map(\.edits.exposure)) ?? [])") { try shoot.family(name).map(\.edits.exposure) == [1, -1] }
    _ = lib.select([made.id])
    step { lib.change([made.id], editsOnly: true) { $0.edits.exposure = 0; $0.edits.framing = nil } }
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

    // Stop before the files change places changes nothing.
    func untouched(_ step: String) throws {
        try waitFor("\(step) left \((try? shoot.extra()) ?? [])") { try shoot.extra() == [name] && lib.job == nil }
        guard try sum(made.url) == second, shoot.thrown().count == 1 else { throw Failure("\(step) changed the file") }
        try kept(step)
    }
    // Its look is free, its read waits.
    try shoot.holding(1, of: "Couple.dng") { gate, held in
        try shoot.allowed()
        try stage.click("Update")
        try waitFor("Update did not start: \(lib.status)") { held() }
        try stage.click("Stop")
        gate.signal()
    }
    try untouched("Stop")
    guard lib.status == "Cancelled", lib.error == nil else { throw Failure("Stop says \(lib.error ?? lib.status)") }
    for step in [MergedFile.Step.written, .noted, .swapped, .flushed] {
        try same("Stop")
        let before = try sum(made.url), old = shoot.thrown().count
        let gate = DispatchSemaphore(value: 0), here = OSAllocatedUnfairLock(initialState: false)
        MergedFile.reached.withLock { $0 = { if $0 == step { here.withLock { $0 = true }; gate.wait() } } }
        let session = try shoot.session
        session.setShare(56)
        try shoot.allowed()
        try stage.click("Update")
        try waitFor("Update never got to \(step): \(lib.status)") { here.withLock { $0 } }
        try stage.click("Stop")
        MergedFile.reached.withLock { $0 = nil }
        gate.signal()
        try shoot.ended()
        let changed = try sum(made.url) != before, late = step == .swapped || step == .flushed
        guard changed == late, shoot.thrown().count == (late ? old + 1 : old), try shoot.extra() == [name], lib.error == nil, lib.status == (late ? "Saved \(name)" : "Cancelled") else {
            throw Failure("Stop once it's \(step): \(lib.error ?? lib.status), \(changed ? "new" : "old") file, \(try shoot.extra())")
        }
        try kept("Stop once it's \(step)")
        if late {
            // Back to where it was, for the next step.
            try shoot.reopen(try shoot.photo(name))
            try shoot.session.setShare(55)
            try shoot.settled()
            try shoot.allowed()
            try stage.click("Update")
            try shoot.ended()
        }
    }
    let latest = try sum(made.url)

    // No room, no right to write, a file that somebody has changed, a second name for it.
    func fails(_ step: String, _ sentence: String, _ prepare: () throws -> Void, _ after: () throws -> Void) throws {
        try same(step)
        try prepare()
        try shoot.allowed()
        try stage.click("Update")
        try waitFor("\(step) did not end: \(lib.status)") { lib.job == nil }
        try after()
        guard let error = lib.error, error.contains(sentence) else { throw Failure("\(step) says \(lib.error ?? lib.status)") }
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the message") { lib.error == nil }
        guard try sum(made.url) == latest, try shoot.extra() == [name] else { throw Failure("\(step) left \(try shoot.extra())") }
        try kept(step)
    }
    try fails("A full drive", " is full. Free up space and try again.") { MergedFile.room.withLock { $0 = 1_000_000 } } _: { MergedFile.room.withLock { $0 = .max } }
    try fails("A folder without permission", "Can’t write to “Shoot”") { chmod(shoot.folder.path, 0o555) } _: { chmod(shoot.folder.path, 0o755) }
    let link = shoot.folder.deletingLastPathComponent().appending(path: "Second name.dng")
    try fails("A second name", "Original photo protected.") { try FileManager.default.linkItem(at: made.url, to: link) } _: { try FileManager.default.removeItem(at: link) }
    let whole = try Data(contentsOf: made.url)
    try fails("A changed file", Failure.changedOriginal.localizedDescription) { try (whole + Data([0])).write(to: made.url) } _: { try whole.write(to: made.url) }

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
    let itself = try shoot.photo("Cove-Cove.dng")
    try shoot.reopen(itself)
    try shoot.settled()
    try shoot.session.setShare(40)
    try shoot.allowed()
    try stage.click("Update")
    try shoot.ended()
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

    // Quit right after the files have changed places still saves which one is there.
    try shoot.reopen(try shoot.photo(itself.name))
    try shoot.settled()
    try shoot.session.setShare(45)
    let gate = DispatchSemaphore(value: 0), here = OSAllocatedUnfairLock(initialState: false), quitting = Quitting()
    MergedFile.reached.withLock { $0 = { if $0 == .swapped { here.withLock { $0 = true }; gate.wait() } } }
    try shoot.allowed()
    try stage.click("Update")
    try waitFor("Update never changed the file: \(lib.status)") { here.withLock { $0 } }
    var answer: Bool?
    (quitting.projects, quitting.ask, quitting.end) = (shoot.projects, { _ in true }, { answer = $0 })
    guard quitting.applicationShouldTerminate(NSApp) == .terminateLater else { throw Failure("Quit did not wait for Update") }
    gate.signal()
    try waitFor("Quit did not end Update") { answer == true }
    let record = try lib.project.savedPhotos().first { $0.name == itself.name }
    guard let record, record.digest == (try sum(itself.url)), record.updating == nil, record.recipe?.share == 55 else { throw Failure("After Quit the project has \(record?.digest ?? "no photo") \(record?.updating ?? "") \(record?.recipe?.share ?? 0)") }
}

/// What can't be opened or written again is refused before anybody waits for it, and once more before the files change.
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
        _ = try await viewer.update(made, with: thin, in: lib.photos) { _ in throw Failure("The project was told") }
    }
}

/// Undo brings a virtual copy back onto a file that Update has written again with another frame.
@MainActor func removeCopy(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, name = "Couple-Swans.dng"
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
    guard lib.error == nil, try shoot.photo(name).height > made.height else { throw Failure("Update: \(lib.error ?? lib.status)") }

    func back(_ step: String, exposure: Double) throws {
        try waitFor("\(step) does not reach it: \(lib.error ?? "") \(lib.photos.map(\.name))") { lib.photos.first { $0.id == copy.id }?.edits.exposure == exposure }
        let family = try shoot.family(name), saved = try lib.project.savedPhotos().filter { $0.name == name }
        guard family.count == 2, saved == family, square(family[1]) else {
            throw Failure("\(step): \(family.map(\.shownSize)) in the window, \(saved.map { "\($0.shownSize) \($0.recipe?.photos.first?.name ?? "")" }) on the drive")
        }
        // What the history of its edits would bring back
        for edits in lib.history(copy.id) ?? [] where edits.framing != nil {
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

// MARK: A crash in the middle

/// The app ends at once right after a step, then opens the same project again. Every step starts with Couple as the frame.
@MainActor func crashWhileUpdating(_ base: URL, home: URL, shoot: URL, output: URL) throws {
    func run(_ step: String) throws {
        try runInApp([DoubleRun.crash.rawValue], home: home, output: output, environment: ["DOUBLE_SHOOT": shoot.path, "DOUBLE_STEP": step])
    }
    try run("prepare")
    for step in MergedFile.Step.allCases.map(\.rawValue) + ["swapped and changed"] {
        do {
            try run("stop \(step)")
            if step.hasSuffix("changed") {
                let file = try FileHandle(forUpdating: shoot.appending(path: "Couple-Cove.dng"))
                try file.seekToEnd()
                try file.write(contentsOf: Data([0]))
                try file.close()
            }
            try run("open \(step)")
        } catch { throw Failure("\(step): \(error.localizedDescription)") }
    }
}

@MainActor func crash(_ shoot: Shoot, _ run: String) throws {
    let stage = shoot.stage, lib = shoot.lib, name = "Couple-Cove.dng", at = run.split(separator: " ").dropFirst().first.map(String.init) ?? ""
    func quit() throws { try shoot.finished("The project was not saved") { try await lib.project.saves.drain() } }
    if run == "prepare" {
        let made = try shoot.merged(["Couple.dng", "Cove.dng"], as: name)
        lib.change([made.id], editsOnly: true) { $0.edits.exposure = 1 }
        try shoot.menu("Create Virtual Copy")
        guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
        lib.change([copy.id], editsOnly: true) { $0.edits.exposure = -1 }
        return try quit()
    }
    let family = lib.photos.filter { $0.name == name }
    guard family.count == 2 else { throw Failure("\(family.count) photos of the double exposure") }
    if run.hasPrefix("stop") {
        try shoot.reopen(family[0])
        try stage.key(7, "x")
        try shoot.settled()
        // The next app only has what this one leaves on the drive.
        MergedFile.reached.withLock { $0 = { if $0.rawValue == at { _exit(0) } } }
        try shoot.confirm()
        try shoot.ended()
        throw Failure("Update never got to \(at): \(lib.error ?? lib.status)")
    }
    let url = family[0].url, late = at != "written" && at != "noted"
    if run.hasSuffix("changed") {
        // Neither the old nor the new one. Nothing is written.
        let found = try sum(url)
        try waitFor("Nothing says that the file has changed") { !lib.checkingOriginals && lib.issue(for: family[0]) == .changed }
        let now = lib.photos.filter { $0.name == name }
        guard now == family, now.allSatisfy({ $0.digest != found && $0.updating != nil }), try sum(url) == found else { throw Failure("A file that somebody changed was taken over") }
        return try quit()
    }
    try waitFor("The double exposure stays unfinished: \(lib.photos.map { "\($0.name) \($0.digest.prefix(6)) \($0.updating?.prefix(6) ?? "")" }), \((try? sum(url))?.prefix(6) ?? "no file")") {
        (try? shoot.family(name)) != nil && !lib.checkingOriginals && lib.issue(for: family[0]) == nil
    }
    let now = try shoot.family(name)
    guard now.map(\.edits.exposure) == [1, -1], now[0].recipe?.photos[0].name == (late ? "Cove.dng" : "Couple.dng") else { throw Failure("It opens with \(now.map(\.edits.exposure)) and \(now[0].recipe?.photos[0].name ?? "no") first") }
    try shoot.reopen(now[0])
    if late { try stage.key(7, "x") }
    try shoot.settled()
    try shoot.confirm()
    try shoot.ended()
    _ = try shoot.family(name)
    guard lib.error == nil, try !shoot.extra().contains(where: { $0.hasSuffix(".partial") }) else { throw Failure("The next Update: \(lib.error ?? lib.status), \(try shoot.extra())") }
    try quit()
}
