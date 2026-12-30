import AppKit
@testable import Flowstate
import Grain

private enum ExportExit: String, CaseIterable {
    case project = "Projects", done = "Done", library = "Library", escape = "Escape", close = "Close", develop = "Develop"
}

/// Each row runs in the app, for the real Export Again menu item. Number keeps both deliveries as evidence.
@MainActor func checkExportVisits(_ projects: Projects) throws {
    menuStep("Open workspace")
    try waitFor("No workspace") { !projects.busy && projects.library?.keyboard.view?.window != nil }
    let window = projects.library?.keyboard.view?.window
    window?.close()
    window?.contentView = nil
    var stage = try Stage(projects: projects)
    defer { stage.close() }
    var lib: Library { stage.lib }
    let manager = FileManager.default
    let all = ["0.jpg", "1.jpg", "2.jpg"]
    func escape() throws { try stage.key(53, "\u{1b}") }
    func open() throws { try stage.key(14, "e", [.shift, .command]) }
    func submit() throws { try stage.key(36, "\r") }
    func again() throws {
        NSApp.mainMenu?.items.compactMap(\.submenu).forEach { $0.delegate?.menuNeedsUpdate?($0) }
        guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 14, keyDown: true) else { throw Failure("No E key") }
        key.flags = [.maskCommand, .maskShift, .maskAlternate]
        guard let event = NSEvent(cgEvent: key), NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
            throw Failure("No Export Again in the menu")
        }
        try nextTurn("Export Again did not start")
    }
    func pick(_ name: String) throws {
        let label = stage.spoken.labels.first { text in
            lib.develop ? text.hasPrefix("Frame ") && text.contains(" · " + name) : text == name || text.hasPrefix(name + " · ")
        }
        guard let label else {
            throw Failure("Cannot see \(name) in \(lib.page)")
        }
        stage.window.passDoubleClickTime()
        let frame = stage.window.convertFromScreen(stage.spoken.frame(label))
        guard !frame.isEmpty else { throw Failure("No frame for \(label) in \(lib.page)") }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        func trace() -> String {
            let hit = stage.window.contentView?.hitTest(point).map { String(describing: type(of: $0)) } ?? "none"
            return "\(lib.page) \(stage.window.convertFromScreen(stage.spoken.frame(label))) hit \(hit), \(stage.state)"
        }
        let before = trace()
        try stage.window.click(point)
        if lib.selected.count != 1 || lib.active?.name != name {
            menuStep("Click on \(name) at \(point) before \(before), after release \(trace())")
            // SwiftUI can deliver the tap after the first main-queue turn.
            // Observe the original click. Never send a second one.
            try waitFor("Click on \(name) at \(point): \(trace())") {
                lib.selected.count == 1 && lib.active?.name == name
            }
            menuStep("Selection arrived after release: \(trace())")
        }
    }
    func leave(_ way: ExportExit) throws {
        switch way {
        case .done, .library, .develop: try stage.click(way.rawValue)
        case .escape: try escape()
        case .project:
            // Projects cannot be opened until the page closes.
            try stage.click("Library")
            try stage.click(projects.title + ", show projects")
            guard let other = projects.list.records.first(where: { $0.id != projects.current }),
                  let tile = stage.spoken.labels.first(where: { $0.hasPrefix(other.name + ",") }) else { throw Failure("No other project") }
            stage.window.passDoubleClickTime()
            try stage.click(tile)
            try waitFor("The project did not change") { !projects.opening && projects.current == other.id && !projects.showsWall }
            guard let library = projects.library else { throw Failure("No library after changing projects") }
            stage.lib = library
            try waitFor("No workspace after changing projects") { lib.keyboard.view?.window === stage.window }
        case .close:
            stage.close()
            stage.window.contentView = nil
            stage = try Stage(projects: projects)
        }
        guard !lib.presenting else { throw Failure("\(way) left \(lib.page) open") }
    }

    func removePhoto() throws {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        for menu in menus { menu.delegate?.menuNeedsUpdate?(menu) }
        guard let item = menus.flatMap(\.items).first(where: { $0.title.hasPrefix("Remove Photo from ") }), let menu = item.menu,
              item.isEnabled else { throw Failure("No Remove command") }
        menu.performActionForItem(at: menu.index(of: item))
        try nextTurn("No removal question")
        try stage.click("Remove")
        guard lib.photos.count == 2 else { throw Failure("Photo still in project") }
    }

    enum Next: String { case shortcut, again, enter, arrows, draft, empty, undo, failure, edit, filter, collection, flag, remove }
    func visit(_ way: ExportExit, _ next: Next) throws {
        let folder = Projects.home.appending(path: way.rawValue).appending(path: next.rawValue)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        if lib.develop { try stage.click("Library") }
        if lib.scope != .all { try stage.click("All photos") }
        if way == .develop && next == .enter { menuStep("Before Library click: \(stage.state)") }
        try pick(all[0])
        if way == .develop && next == .enter { menuStep("After Library click: \(stage.state)") }
        try stage.key(0, "a", .command)
        var options = ExportOptions()
        options.conflict = .number
        var plan: Result<DeliveryBatch.Previous, Error>?
        Task {
            do { plan = .success(try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: folder, options: options).previous) }
            catch { plan = .failure(error) }
        }
        try waitFor("No export destination") { plan != nil }
        lib.previousExport = try plan?.get()
        func files(_ expected: [String]) throws {
            try waitFor("Export did not finish") { lib.job == nil }
            let names = try manager.contentsOfDirectory(atPath: folder.path).sorted()
            guard names == expected.sorted() else { throw Failure("Expected \(expected), wrote \(names), \(stage.state)") }
        }
        func finish(_ expected: [String]) throws {
            let oldResult = stage.spoken.contains("Done")
            try submit()
            if !oldResult {
                try waitFor("Return stayed on \(lib.page): \(lib.error ?? lib.status)") { lib.sheet == nil || lib.error != nil }
            }
            try files(expected)
        }
        if next == .undo || next == .empty {
            lib.undo = stage.window.undoManager
            lib.undo?.removeAllActions()
            try stage.key(9, "v")
            guard lib.undo?.canUndo == true else { throw Failure("No photo edit to undo") }
        }
        let edits = lib.photos.map(\.edits)
        try open()
        guard stage.spoken.contains("Export 3 photos") else { throw Failure("Expected three photos: \(stage.state)") }
        if next == .draft || next == .undo || next == .empty {
            try stage.clickField("Filename prefix")
            let prefix = next == .draft ? "new" : next == .empty ? "" : "web"
            try stage.write(prefix)
            guard stage.typed == prefix else { throw Failure("Typed \(prefix) but saw \(stage.typed ?? "no field"), \(stage.state)") }
            if next != .draft {
                func history(_ redo: Bool, _ expected: String) throws {
                    let flags: NSEvent.ModifierFlags = redo ? [.command, .shift] : .command
                    guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: stage.window.windowNumber, context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)
                    else { throw Failure("No Undo key") }
                    NSApp.sendEvent(key)
                    try nextTurn("No Undo")
                    guard stage.typed == expected, lib.photos.map(\.edits) == edits, lib.undo?.canUndo == true else {
                        throw Failure("Field \(redo ? "Redo" : "Undo") left ‘\(stage.typed ?? "no field")’, photo changed: \(lib.photos.map(\.edits) != edits)")
                    }
                }
                try history(false, "")
                if next == .empty { try history(true, "") }
                if next == .undo {
                    try history(false, "")
                    try history(true, prefix)
                    try history(true, prefix)
                    try history(false, "")
                }
                guard lib.exportDraft?.options.prefix == "" else { throw Failure("Undo left the prefix in the settings") }
                try submit()
                guard lib.exportDraft?.options.prefix == "" else { throw Failure("Return put the prefix back") }
                try finish(all)
            } else {
                try escape()
                try again()
                try files(all)
                try open()
                try finish(all + ["new-0001.jpg", "new-0002.jpg", "new-0003.jpg"])
            }
            return
        }
        if next == .failure {
            guard let url = lib.visible.first?.url else { throw Failure("No photo") }
            let bytes = try Data(contentsOf: url)
            try manager.removeItem(at: url)
            defer { try? bytes.write(to: url) }
            try submit()
            try waitFor("Missing original did not fail") { lib.job == nil && lib.exportSummary != nil }
            try files(Array(all.dropFirst()))
            try waitFor("The failure did not open its report") { stage.spoken.contains("Show in Library") }
            try stage.click("Show in Library")
            try waitFor("The report disappeared in Library") { stage.spoken.contains("Export incomplete") && lib.sheet == nil }
            try pick(all[1])
            try open()
            try finish(["1.jpg", "2.jpg", "1-2.jpg"])
            guard stage.spoken.contains("Export incomplete") else { throw Failure("The unseen failure disappeared") }
            try stage.click("Export incomplete")
            try leave(way)
            return
        }
        // A watched result, or the unsubmitted set that can wrongly survive a click in Library.
        let watching = way == .done || next == .again || next == .shortcut
        if watching {
            // Aim first. Three small photos can be done before a click that still looks for its button.
            let button = stage.window.convertFromScreen(stage.spoken.frame("Export"))
            guard button.width > 0 else { throw Failure("No Export in the bar") }
            try submit()
            try waitFor("No export to watch") { lib.exportProgress != nil }
            try stage.window.click(CGPoint(x: button.midX, y: button.midY))
            try files(all)
            guard stage.spoken.contains("Done") else { throw Failure("No result for the watched export") }
        }
        try leave(way)
        let first = watching ? all : []
        let written = watching ? ["0-2.jpg", "1-2.jpg", "2-2.jpg"] : all
        switch next {
        case .again:
            if way == .project { try pick(all[0]); try stage.key(0, "a", .command) }
            let before = lib.photos.map(\.edits)
            try stage.key(9, "v")
            guard lib.photos.map(\.edits) != before else { throw Failure("No edit before Export Again") }
            try again()
            try files(first + written)
            guard try Data(contentsOf: folder.appending(path: all[0])) != Data(contentsOf: folder.appending(path: written[0])) else {
                throw Failure("Export Again wrote the old edit")
            }
        case .shortcut, .enter:
            try pick(all[1])
            if next == .shortcut { try open() } else { try stage.click("Export") }
            try finish(first + [written[1]])
        case .edit:
            try pick(all[1])
            try stage.key(2, "d")
            try stage.key(9, "v")
            guard lib.develop, lib.photos.map(\.edits) != edits else { throw Failure("No Develop edit") }
            try stage.click("Export")
            try finish([all[1]])
        case .filter, .collection, .flag:
            if next == .collection { try stage.click("Finalists") }
            else {
                try pick(all[0])
                try stage.key(35, "p", .shift)
                if next == .filter { try stage.click("Picked") }
            }
            let expected = all[next == .filter ? 0 : next == .flag ? 1 : 2]
            guard lib.selection.map(\.name) == [expected] else { throw Failure("Expected \(expected): \(stage.state)") }
            try stage.key(2, "d")
            try stage.click("Export")
            try finish([expected])
        case .remove:
            guard lib.develop else { throw Failure("Expected Develop") }
            try stage.key(124, "\u{f703}")
            guard lib.active?.name == all[1] else { throw Failure("Not on the second photo") }
            try removePhoto()
            try stage.click("Export")
            try finish([all[0], all[2]])
        case .arrows:
            if lib.active?.name != all[0] { try pick(all[0]) }
            try stage.key(0, "a", .command)
            if way == .escape { try open() } else { try stage.click("Export") }
            try stage.key(124, "\u{f703}")
            try stage.key(124, "\u{f703}")
            guard lib.current == lib.visible.last?.id, lib.exportDraft?.options.quality == options.quality else {
                throw Failure("→→ changed Quality or left the photo behind: \(lib.exportDraft?.options.quality ?? 0)")
            }
            try stage.key(123, "\u{f702}")
            if !lib.keyboard.reachesAll() {
                try stage.key(48, "\t")
                try waitFor("Tab did not focus Quality: \(stage.state)") {
                    lib.keyboard.rows.allObjects.contains { $0.window === stage.window && $0.focused }
                }
                try stage.key(124, "\u{f703}")
                guard lib.exportDraft?.options.quality == options.quality + 0.01, lib.current == lib.visible[1].id else {
                    throw Failure("Tab and → did not adjust Quality: \(stage.state), \(lib.exportDraft?.options.quality ?? 0)")
                }
                try stage.key(48, "\t")
                guard stage.typed == "" else { throw Failure("Tab did not reach the prefix: \(stage.state)") }
                try submit()
            }
            try stage.click("Remove from export")
            guard lib.selection.map(\.name) == [all[0], all[2]] else { throw Failure("Remove left the wrong Library selection") }
            try finish(first + [written[0], written[2]])
        default: break
        }
    }
    var problems = [String]()
    // Compare the two projects before either has edits. Remove leaves only two photos, so it goes last.
    for way in ExportExit.allCases {
        var actions: [Next] = [.shortcut, .again, .enter, .arrows]
        if way == .escape { actions += [.draft, .empty, .undo, .failure, .edit] }
        if way == .library { actions += [.filter, .collection, .flag] }
        if way == .develop { actions.append(.remove) }
        for action in actions {
            menuStep("\(way.rawValue) · \(action)")
            do { try visit(way, action) }
            catch {
                problems.append("\(way.rawValue) · \(action): \(error.localizedDescription)")
                menuStep(error.localizedDescription)
                if stage.spoken.contains("Done") { try stage.click("Done") }
                else if lib.presenting { try escape() }
                lib.exportDraft = nil
            }
        }
    }
    // In the other project all three originals remain. Only the middle one belongs to the selection after a click.
    menuStep("Remove a single photo in Develop")
    try leave(.project)
    try pick(all[0])
    try stage.key(0, "a", .command)
    try stage.key(124, "\u{f703}")
    guard lib.selection.map(\.name) == [all[1]] else { throw Failure("An arrow in Grid kept \(lib.selected.count) photos selected") }
    try pick(all[0])
    try stage.key(0, "a", .command)
    try stage.key(14, "e")
    try stage.key(124, "\u{f703}")
    guard lib.loupe, lib.active?.name == all[1], lib.selected.count == 3 else { throw Failure("Loupe lost the selection") }
    lib.targetCollection = "Finalists"
    try stage.key(11, "b")
    guard lib.photos.filter({ $0.albums.contains("Finalists") }).map(\.name) == Array(all.suffix(2)) else {
        throw Failure("B added more than the photo in Loupe")
    }
    try stage.key(35, "p", .shift)
    guard lib.active?.name == all[2], lib.selected.count == 3 else { throw Failure("⇧P lost the selection") }
    try stage.key(2, "d")
    try stage.key(9, "v")
    let edits = lib.photos.map(\.edits)
    try stage.key(123, "\u{f702}")
    try stage.key(9, "v", [.option, .command])
    guard edits[1] != edits[2], lib.photos.map(\.edits) == [edits[0], edits[2], edits[2]] else {
        throw Failure("Previous did not change just the current photo")
    }
    try pick(all[1])
    try removePhoto()
    guard lib.selection.map(\.name) == [all[2]] else { throw Failure("Remove jumped to \(lib.selection.map(\.name))") }

    menuStep("Selection hidden during export")
    try stage.click("Library")
    try pick(all[0])
    try stage.key(18, "1")
    try stage.key(0, "a", .command)
    try open()
    try stage.click("Remove from export")
    // Simulate a filter changing behind the page. The original still exists, but no longer passes it.
    lib.filter = SavedFilter(name: "", stars: 0, exact: true)
    try stage.key(6, "z", .command)
    guard lib.error != nil, lib.removedFromExport.count == 1 else { throw Failure("Undo lost the hidden photo") }
    try escape()
    lib.clearFilters()
    try stage.key(6, "z", .command)
    guard lib.selection.map(\.name) == [all[0], all[2]] else { throw Failure("Undo did not restore the photo after clearing the filter") }
    try escape()
    try pick(all[0])
    try open()
    lib.filter = SavedFilter(name: "", stars: 0, exact: true)
    try submit()
    guard lib.selected.isEmpty, lib.sheet == .export, lib.job == nil, stage.spoken.contains("Export 0 photos") else {
        throw Failure("Export replaced a hidden selection: \(stage.state)")
    }
    menuStep("Finished Export")
    if !problems.isEmpty { throw Failure(problems.joined(separator: "\n")) }
}
