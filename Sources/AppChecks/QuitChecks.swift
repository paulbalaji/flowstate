import AppKit
@testable import Flowstate
import Grain
import SQLite3

@MainActor func requestQuit(_ projects: Projects) -> Bool {
    let quitting = Quitting()
    quitting.projects = projects
    quitting.ask = { _ in false }
    return withExtendedLifetime(projects) { (try? quitReply(quitting)) == .terminateNow }
}

@MainActor private func quitReply(_ quitting: Quitting) throws -> NSApplication.TerminateReply {
    var answer: Bool?
    quitting.end = { answer = $0 }
    let reply = quitting.applicationShouldTerminate(NSApplication.shared)
    guard reply == .terminateLater else { return reply }
    try waitFor("No answer after saving") { answer != nil }
    return answer == true ? .terminateNow : .terminateCancel
}

@MainActor func checkQueuedSaves(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    try interruptedGesture(root.appending(path: "Held edit"))
    try queuedRatings(root.appending(path: "Two windows"))
    try stalledRatings(root.appending(path: "Slow drive"))
    for sheet in [Sheet.album, .snapshot] {
        try pausedName(root.appending(path: sheet.rawValue), sheet: sheet)
    }
    return true
}

@MainActor func checkRetryNumbers(_ root: URL) throws -> Bool {
    try retryNumber(root.appending(path: "Typing"), crop: false)
    try retryNumber(root.appending(path: "Typing Angle"), crop: true)
    try retryNumber(root.appending(path: "Retry by keyboard"), crop: false, keyboard: true)
    return true
}

@MainActor func checkQuitSave(_ root: URL, _ check: (String, () throws -> Bool) -> Void) throws {
    let faults = ["read-only", "moved", "locked", "normal"]
    let tools = ["crop", "slider", "mask", "number"]
    let folder = root.appending(path: "Quit")
    // Each case has its own untouched photo. Only the drive and window are shared.
    let lib = try localLibrary(folder, count: faults.count * tools.count), projects = Projects(library: lib)
    let stage = try Stage(projects: projects)
    defer { stage.close() }
    for (i, tool) in tools.enumerated() {
        check("Quit keeps the \(tool) edit on a read-only, moved, locked or working project") {
            for (j, fault) in faults.enumerated() {
                let index = i * faults.count + j
                lib.endTools()
                lib.select(lib.photos[index])
                try nextTurn("Selecting the photo for \(tool)")
                do { try quit(folder, stage, projects, index, tool, fault) }
                catch { throw Failure("\(fault) \(tool): \(error.localizedDescription)") }
            }
            return true
        }
    }
}

@MainActor private func quit(_ root: URL, _ stage: Stage, _ projects: Projects, _ index: Int, _ tool: String, _ fault: String) throws {
    let lib = stage.lib, window = stage.window
    let quitting = Quitting()
    quitting.projects = projects
    let original = lib.photos[index].edits
    var expected = original
    switch tool {
    case "crop":
        try stage.key(15, "r")
        lib.crop.shape = .square
        lib.crop.angle = 4
        lib.crop.finish()
        expected = lib.cropEdits
    case "mask":
        try paint(lib, release: false)
        guard lib.masks.dragging else { throw Failure("No brush stroke") }
    default:
        try waitFor("No Exposure") { stage.spoken.frame("Exposure").width > 0 }
        let frame = window.convertFromScreen(stage.spoken.frame("Exposure"))
        let point = CGPoint(x: frame.maxX - 18, y: frame.midY)
        if tool == "number" {
            try window.click(point)
            try waitFor("No number field") { window.firstResponder is NSTextView }
            try stage.key(19, "2")
            expected.exposure = 2
        } else {
            try window.send(.leftMouseDown, at: point)
            try window.send(.leftMouseDragged, at: CGPoint(x: point.x + 24, y: point.y))
            expected = lib.draft?.edits ?? original
        }
    }
    let file = lib.project.file, folder = file.deletingLastPathComponent(), away = root.appending(path: "Away")
    guard tool == "mask" || expected != original, try lib.project.savedPhotos()[index].edits == original else { throw Failure("No pending edit") }
    var question: NSAlert?
    var draggingAtWarning = false
    quitting.ask = {
        draggingAtWarning = lib.holdingDrag
        window.loseRelease()
        question = $0
        return false
    }
    func request() throws -> NSApplication.TerminateReply {
        guard try !window.handles(stage.keyEvent(12, "q", .command), in: lib) else { throw Failure("⌘Q missed the menu") }
        return try quitReply(quitting)
    }
    if fault != "normal" {
        var writer: OpaquePointer?
        switch fault {
        case "read-only": guard chmod(folder.path, 0o555) == 0 else { throw Failure("Cannot change permissions") }
        case "moved": try FileManager.default.moveItem(at: folder, to: away)
        default:
            guard sqlite3_open(file.path, &writer) == SQLITE_OK, sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
                throw Failure("Cannot lock project")
            }
        }
        defer {
            if fault == "read-only" { chmod(folder.path, 0o755) }
            if fault == "moved" { try? FileManager.default.moveItem(at: away, to: folder) }
            sqlite3_close(writer)
        }
        if fault == "moved", tool == "mask" {
            // A write ahead of the stroke can fail before the button comes up.
            try lib.project.saves.submit("the project") { _ in }
            try waitFor("No earlier save failure") { lib.saveFailure != nil }
        }
        let reply = try request()
        guard !draggingAtWarning else { throw Failure("Quit took the mouse release and left a drag active") }
        var discard = false
        if reply == .terminateCancel, tool == "crop" {
            if fault == "locked" {
                var answer: Bool?
                lib.unfinished = UnfinishedWork(left: 1, total: PhotoCount(files: 2, pairs: 0))
                lib.job = Task {}
                quitting.ask = { $0.messageText == "Quit while exporting?" }
                quitting.end = { answer = $0 }
                guard quitting.applicationShouldTerminate(NSApp) == .terminateLater else { throw Failure("Quit didn’t wait for the export") }
                try waitFor("No answer after the export") { answer != nil }
                guard answer == false else { throw Failure("Quit after export lost the edit") }
                lib.job = nil
                lib.unfinished = nil
            }
            quitting.ask = { _ in true }
            discard = try request() == .terminateNow
            quitting.ask = { question = $0; return false }
        }
        guard reply == .terminateCancel else { throw Failure("Quit allowed with unsaved changes") }
        guard let alert = question, alert.buttons.first?.keyEquivalent == "\r", alert.buttons.last?.keyEquivalent != "\r",
              alert.buttons.last?.hasDestructiveAction == true, lib.saveFailure != nil, tool == "mask" || lib.photos[index].edits == expected else { throw Failure("No safe way back") }
        if tool == "crop", !discard || !lib.cropTool || lib.cropEdits != expected { throw Failure("Lost the crop") }
        if tool == "number" {
            try stage.key(53, "\u{1b}")
            guard lib.saveFailure != nil else { throw Failure("Escape discarded an unsaved number") }
        }
        question = nil
    }
    if lib.saveFailure != nil { lib.retrySave() }
    guard try request() == .terminateNow, question == nil else { throw Failure("Cannot quit after reconnecting") }
    let saved = try lib.project.savedPhotos()[index].edits
    guard tool == "mask" ? saved.masks != nil : saved == expected else { throw Failure("Quit lost the edit") }
}

@MainActor private func retryNumber(_ root: URL, crop: Bool, keyboard: Bool = false) throws {
    let lib = try localLibrary(root, count: 3)
    lib.change([lib.photos[1].id]) { $0.albums.insert("Other") }
    lib.selected = [lib.photos[0].id, lib.photos[2].id]
    lib.autoSync = true
    let stage = try Stage(lib), window = stage.window
    defer { stage.close() }
    if crop {
        print("Auto Sync · first and third, R, Angle 2, read-only, Other, reconnect, Try Again")
        try stage.key(15, "r")
    }
    let control = crop ? "Crop, Angle" : "Exposure"
    try waitFor("Missing " + control) { stage.spoken.frame(control).width > 0 }
    let frame = window.convertFromScreen(stage.spoken.frame(control))
    try window.click(CGPoint(x: frame.maxX - 18, y: frame.midY))
    try waitFor("No number field") { window.firstResponder is NSTextView }
    try stage.key(19, "2")
    let folder = lib.project.file.deletingLastPathComponent()
    guard chmod(folder.path, 0o555) == 0 else { throw Failure("Cannot change permissions") }
    defer { chmod(folder.path, 0o755) }
    try stage.click("Other")
    try waitFor("No retry after switching collections") {
        lib.current == lib.photos[1].id && stage.spoken.frame("Try Again").width > 0
    }
    guard chmod(folder.path, 0o755) == 0 else { throw Failure("Cannot restore permissions") }
    if keyboard {
        NSApp.sendEvent(try stage.keyEvent(53, "\u{1b}"))
        guard lib.saveFailure != nil, lib.error != nil else { throw Failure("Escape lost the unsaved change") }
        for shift in [false, true, false] {
            NSApp.sendEvent(try stage.keyEvent(48, shift ? "\u{19}" : "\t", shift ? .shift : []))
        }
        guard lib.errorButton == .confirm else { throw Failure("Tab offered to discard a queued save") }
        NSApp.sendEvent(try stage.keyEvent(49, " "))
    } else {
        try stage.click("Try Again")
    }
    let saved = try lib.project.savedPhotos()
    let values = saved.map { crop ? -($0.edits.framing?.angle ?? 0) : $0.edits.exposure }
    guard lib.error == nil, values == [2, 0, 2], saved.map(\.edits) == lib.photos.map(\.edits) else {
        throw Failure(lib.error ?? "Try Again didn’t save " + control + " on the original selection: \(values)")
    }
}

// Both windows edit the same project. Refuse the first save and send the
// other events before the main queue can deliver its failure.
@MainActor private func queuedRatings(_ root: URL) throws {
    let lib = try localLibrary(root, count: 1)
    let first = try Stage(lib)
    defer { first.close() }
    let second = try Stage(lib)
    defer { second.close() }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    _ = try lib.project.afterSaves()
    var writer: OpaquePointer?
    defer { sqlite3_close(writer) }
    guard sqlite3_open(lib.project.file.path, &writer) == SQLITE_OK,
          sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot hold the writer") }
    for (stage, code, stars) in [(first, 18, 1), (second, 19, 2), (first, 20, 3)] {
        undo.beginUndoGrouping()
        try stage.sendKey(UInt16(code), String(stars))
        undo.endUndoGrouping()
        guard lib.active?.rating == stars else { throw Failure("A window lost a rating") }
    }
    if try !second.window.handles(second.keyEvent(6, "z", .command), in: lib) { undo.undo() }
    guard lib.active?.rating == 2 else { throw Failure("Undo waited for a save") }
    try waitFor("A refused rating went unnoticed") { second.spoken.frame("Try Again").width > 0 }
    try second.key(53, "\u{1b}")
    guard lib.saveFailure != nil, lib.active?.rating == 2, try lib.project.load().first?.rating == 0,
          sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Escape lost a rating") }
    try second.click("Try Again")
    _ = try lib.project.afterSaves()
    guard try Project.fixture(at: root.appending(path: "Project")).load()[0].rating == 2 else {
        throw Failure("Retry replayed an older rating over Undo")
    }
}

/// A drive that stops answering must not take an entire shoot's ratings with it.
@MainActor private func stalledRatings(_ root: URL) throws {
    let lib = try localLibrary(root)
    let stage = try Stage(lib)
    defer { stage.close() }
    let saves = try lib.project.afterSaves().saves
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    try saves.submit("the project") { _ in
        guard gate.wait(timeout: .now() + 30) == .success else { throw Failure("The drive did not return") }
    }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    let start = saves.revision
    for step in 0..<50 {
        let recording = !saves.paused
        if recording { undo.beginUndoGrouping() }
        try stage.sendKey(step.isMultiple(of: 2) ? 18 : 19, step.isMultiple(of: 2) ? "1" : "2")
        if recording { undo.endUndoGrouping() }
    }
    let accepted = saves.revision - start
    guard accepted == 7, undo.canUndo, lib.error == nil else { throw Failure("Expected eight waiting saves, got \(accepted + 1)") }
    try waitFor("The stalled drive hid unsaved ratings") {
        stage.spoken.texts.contains { $0.hasPrefix("Saving… \(accepted + 1) changes") }
    }
    let rating = lib.active?.rating
    try stage.key(6, "z", .command)
    let explained = stage.spoken.texts.contains { $0.contains("Undo") && $0.contains("Saving") }
    guard lib.active?.rating == rating, saves.revision == start + accepted, explained else {
        throw Failure("Undo at eight saves: rating \(lib.active?.rating ?? -1), \(saves.notice ?? "no notice")")
    }
    try stage.key(124, "\u{f703}")
    guard lib.current == lib.photos[1].id else { throw Failure("A slow save blocked the next photo") }
    gate.signal()
    guard try lib.project.savedPhotos()[0].rating == rating, saves.notice == nil else { throw Failure("Lost a queued rating") }

    let notice = "Undo skipped while saving. Try again."
    try waitFor("Undo was silently dropped") { stage.spoken.texts.contains(notice) }
    if try !stage.window.handles(stage.keyEvent(6, "z", .command), in: lib) { undo.undo() }
    guard try lib.project.savedPhotos()[0].rating == 2, lib.status != notice else {
        throw Failure("Retry left \(lib.photos.map(\.rating)), \(lib.status)")
    }
    try stage.key(3, "f")
    let again = DispatchSemaphore(value: 0)
    defer { again.signal() }
    try pauseEditing(lib.project, until: again)
    try stage.sendKey(6, "z", [.command, .shift])
    again.signal()
    _ = try lib.project.afterSaves()
    let redo = "Redo skipped while saving. Try again."
    guard undo.canRedo, lib.status == redo else { throw Failure("Redo was lost while saving") }
    try waitFor("Full view hid the Redo retry") { stage.spoken.texts.contains(redo) }
    if try !stage.window.handles(stage.keyEvent(6, "z", [.command, .shift]), in: lib) { undo.redo() }
    guard try lib.project.savedPhotos()[0].rating == rating, lib.status != redo else { throw Failure("Redo did not retry") }
    try stage.key(3, "f")
    lib.undo = nil

    let file = lib.project.file
    let moved = root.appending(path: "Away.flowstate")
    try FileManager.default.moveItem(at: file, to: moved)
    try stage.key(20, "3")
    try waitFor("No refusal for the renamed project") { stage.spoken.frame("Try Again").width > 0 }
    try FileManager.default.moveItem(at: moved, to: file)
    try stage.click("Try Again")
    guard try lib.project.savedPhotos()[1].rating == 3 else { throw Failure("Retry lost the rating after a rename") }
}

@MainActor func pauseEditing(_ project: Project, until gate: DispatchSemaphore) throws {
    let saves = try project.afterSaves().saves
    try saves.submit("the project") { _ in
        guard gate.wait(timeout: .now() + 90) == .success else { throw Failure("The drive did not return") }
    }
    for _ in 1..<8 where !saves.paused { try saves.submit("the project") { _ in } }
    guard saves.paused else { throw Failure("Editing did not pause") }
}

// While the drive is stalled Return must leave the name for the next Return.
@MainActor private func pausedName(_ root: URL, sheet: Sheet) throws {
    let lib = try localLibrary(root, count: 1)
    let stage = try Stage(lib)
    defer { stage.close() }
    lib.sheet = sheet
    try waitFor("No name field") { stage.typed != nil && stage.spoken.contains("Save") }
    try stage.write("abc")
    guard let name = stage.typed, name.hasSuffix("abc") else { throw Failure("Could not enter a name") }

    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    try pauseEditing(lib.project, until: gate)
    func pressReturn() throws {
        let event = try stage.keyEvent(36, "\r")
        if try !stage.window.handles(event, in: lib), !stage.window.performKeyEquivalent(with: event) {
            stage.window.sendEvent(event)
        }
        try nextTurn("Return")
    }
    try nextTurn("Editing paused")
    try pressReturn()
    guard lib.sheet == sheet, stage.typed == name, lib.error == nil else { throw Failure("Return lost the \(sheet) name while editing was paused") }
    gate.signal()
    _ = try lib.project.afterSaves()
    try nextTurn("Editing resumed")
    try pressReturn()
    let photo = try lib.project.savedPhotos()[0]
    guard lib.sheet == nil, sheet == .album ? photo.albums.contains(name) : photo.snapshots?.first?.name == name else {
        throw Failure("Return did not save the \(sheet) name after editing resumed")
    }
}

/// Hold an older write until the next adjustment is on screen. Its refusal
/// must neither roll back the preview nor split the Auto Sync selection.
@MainActor private func interruptedGesture(_ root: URL) throws {
    let lib = try localLibrary(root)
    lib.selected = Set(lib.photos.map(\.id))
    lib.autoSync = true
    let stage = try Stage(lib), window = stage.window
    defer { stage.close() }
    try waitFor("No Exposure slider") { stage.spoken.frame("Exposure").width > 0 }
    let db = try lib.project.afterSaves()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    _ = Task {
        try await db.saves.perform { _ in
            guard gate.wait(timeout: .now() + 30) == .success else { throw Failure("The drive did not return") }
        }
    }
    try waitFor("No writer") { db.saves.running }
    try stage.key(18, "1")
    guard db.saves.hasPendingChanges else { throw Failure("No pending rating") }
    let box = window.convertFromScreen(stage.spoken.frame("Exposure"))
    let end = CGPoint(x: box.midX + 18, y: box.midY)
    try window.send(.leftMouseDown, at: CGPoint(x: box.midX, y: box.midY))
    try window.send(.leftMouseDragged, at: end)
    guard let held = lib.draft?.edits.exposure, held != 0 else { throw Failure("Exposure did not move") }

    let away = root.appending(path: "Away.flowstate")
    try FileManager.default.moveItem(at: db.file, to: away)
    gate.signal()
    try waitFor("No refusal during a drag") { lib.saveFailure != nil }
    try nextTurn("The workspace did not show the held adjustment")
    guard lib.draft?.edits.exposure == held else { throw Failure("An older failure cancelled Exposure") }
    try window.send(.leftMouseUp, at: end)
    guard lib.photos.map({ $0.edits.exposure }) == [held, held] else { throw Failure("Release lost the adjustment") }
    try FileManager.default.moveItem(at: away, to: db.file)
    try waitFor("No retry after release") { stage.spoken.contains("Try Again") }
    NSApp.sendEvent(try stage.keyEvent(36, "\r"))
    let saved = try db.savedPhotos()
    guard saved.first?.rating == 1, saved.map({ $0.edits.exposure }) == [held, held], lib.error == nil else {
        throw Failure("Try Again lost the rating or the adjustment")
    }
}
