import AppKit
@testable import Flowstate
import Grain
import SQLite3

@MainActor func requestQuit(_ projects: Projects) -> Bool {
    let quitting = Quitting()
    quitting.projects = projects
    quitting.ask = { _ in false }
    return withExtendedLifetime(projects) { quitting.applicationShouldTerminate(NSApplication.shared) == .terminateNow }
}

@MainActor func checkQuitSave(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    try retryNumber(root.appending(path: "Typing"), crop: false)
    try retryNumber(root.appending(path: "Typing Angle"), crop: true)
    try retryNumber(root.appending(path: "Discard"), crop: false, discard: true)
    var failures = [String]()
    for fault in ["read-only", "moved", "locked", "normal"] {
        for tool in ["crop", "slider", "mask", "number"] {
            let name = "\(fault) \(tool)"
            do { try autoreleasepool { try quit(root.appending(path: name), tool, fault) } }
            catch { failures.append("\(name): \(error.localizedDescription)") }
        }
    }
    if !failures.isEmpty { throw Failure(failures.joined(separator: "\n")) }
    return true
}

@MainActor private func quit(_ root: URL, _ tool: String, _ fault: String) throws {
    let lib = try localLibrary(root, count: 1), projects = Projects(library: lib)
    let stage = try Stage(projects: projects), window = stage.window
    defer { stage.close() }
    let quitting = Quitting()
    quitting.projects = projects
    let original = lib.photos[0].edits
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
    let file = lib.catalogue.file, folder = file.deletingLastPathComponent(), away = root.appending(path: "Away")
    guard tool == "mask" || expected != original, try lib.catalogue.load()[0].edits == original else { throw Failure("No pending edit") }
    var question: NSAlert?
    quitting.ask = { question = $0; return false }
    func request() throws -> NSApplication.TerminateReply {
        guard try !window.handles(stage.keyEvent(12, "q", .command), in: lib) else { throw Failure("⌘Q missed the menu") }
        return quitting.applicationShouldTerminate(NSApplication.shared)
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
        let reply = try request()
        var discard = false
        if reply == .terminateCancel, tool == "crop" {
            if fault == "locked" {
                var answer: Bool?
                lib.unfinished = UnfinishedWork(left: 1, total: 2)
                lib.job = Task {}
                quitting.ask = { $0.messageText == "Quit while exporting?" }
                quitting.end = { answer = $0 }
                guard try request() == .terminateLater else { throw Failure("Quit didn’t wait for the export") }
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
              alert.buttons.last?.hasDestructiveAction == true, lib.photos[0].edits == original else { throw Failure("No safe way back") }
        if tool == "crop", !discard || !lib.cropTool || lib.cropEdits != expected { throw Failure("Lost the crop") }
        if tool == "number" {
            try stage.key(53, "\u{1b}")
            guard lib.canRetryGesture else { throw Failure("Escape discarded an unsaved number") }
        }
        question = nil
    }
    guard try request() == .terminateNow, question == nil else { throw Failure("Cannot quit after reconnecting") }
    let saved = try lib.catalogue.load()[0].edits
    guard tool == "mask" ? saved.masks != nil : saved == expected else { throw Failure("Quit lost the edit") }
}

@MainActor private func retryNumber(_ root: URL, crop: Bool, discard: Bool = false) throws {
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
    let folder = lib.catalogue.file.deletingLastPathComponent()
    guard chmod(folder.path, 0o555) == 0 else { throw Failure("Cannot change permissions") }
    defer { chmod(folder.path, 0o755) }
    try stage.click("Other")
    try waitFor("No retry after switching collections") {
        lib.current == lib.photos[1].id && stage.spoken.frame("Try Again").width > 0
    }
    guard chmod(folder.path, 0o755) == 0 else { throw Failure("Cannot restore permissions") }
    if discard {
        NSApp.sendEvent(try stage.keyEvent(53, "\u{1b}"))
        guard lib.canRetryGesture, lib.error != nil else { throw Failure("Escape lost the unsaved change") }
        for shift in [false, true, false] {
            NSApp.sendEvent(try stage.keyEvent(48, shift ? "\u{19}" : "\t", shift ? .shift : []))
        }
        NSApp.sendEvent(try stage.keyEvent(49, " "))
        guard lib.error == nil, !lib.canRetryGesture, try lib.catalogue.load().allSatisfy({ $0.edits.exposure == 0 }) else {
            throw Failure("Tab, Shift-Tab, Tab and Space did not discard the change")
        }
        return
    }
    try stage.click("Try Again")
    let saved = try lib.catalogue.load()
    let values = saved.map { crop ? -($0.edits.framing?.angle ?? 0) : $0.edits.exposure }
    guard lib.error == nil, values == [2, 0, 2], saved.map(\.edits) == lib.photos.map(\.edits) else {
        throw Failure(lib.error ?? "Try Again didn’t save " + control + " on the original selection: \(values)")
    }
}
