import AppKit
@testable import Flowstate
import Grain
import SwiftUI

/// Says what the bar asked of the window, and doesn't do it.
final class BarWindow: PointerWindow {
    var asked = [String]()
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func performDrag(with event: NSEvent) { asked.append("drag") }
    override func performZoom(_ sender: Any?) { asked.append("zoom") }
    override func performMiniaturize(_ sender: Any?) { asked.append("minimise") }
}

/// What a check of the bar looks at. Each opens a window of its own.
enum TopBarPart { case row, clicks, empty }

/// One row for the window's own buttons, the project and the four views, in a window as the app has it.
@MainActor func checkTopBar(_ root: URL, _ part: TopBarPart) throws -> Bool {
    guard hasSession else { return false }
    let home = root.appending(path: "Top bar \(part)"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let name = "Glacier National Park, Many Glacier and the Highline Trail, September 2026"
    let project = try Project.open(home.appending(path: name + ".flowstate"), cache: home, create: true)
    try project.save([workspacePhoto(home.appending(path: "a.jpg"), bytes: Data([1])), workspacePhoto(home.appending(path: "b.jpg"), bytes: Data([2]))])
    let card = home.appending(path: "Card")
    try FileManager.default.createDirectory(at: card.appending(path: "DCIM"), withIntermediateDirectories: true)

    let lib = try Library(project: project), projects = Projects(library: lib)
    let window = BarWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: WorkspaceLayout.minimum),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    let view = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade))
        .environment(\.controlActiveState, .key), in: window)
    defer { view.close() }
    window.orderBack(nil)
    let height = TopBar.height, back = "Back to " + name, forward = name + ", show projects", words = Page.allCases.map(\.rawValue)
    var top: CGFloat { window.frame.height }
    func place(_ name: String) throws -> CGRect {
        let frame = window.convertFromScreen(view.frame(name))
        guard frame.width > 0 else { throw Failure("The bar has no \(name): \(view.labels)") }
        return frame
    }
    func click(_ name: String, at corner: CGPoint? = nil, asks: [String] = []) throws {
        let frame = try place(name)
        window.asked = []
        try window.click(corner ?? CGPoint(x: frame.midX, y: frame.midY))
        guard window.asked == asks else { throw Failure("A click on \(name) asks the window to \(window.asked)") }
        view.host.layoutSubtreeIfNeeded()
    }
    func shows(_ page: Page, _ step: String) throws {
        try waitFor("\(step) shows \(lib.page), not \(page)") { lib.page == page }
        try waitFor("After \(step) the line isn’t under \(page.rawValue) alone: \(view.labels.prefix(30))") { words.filter { view.isSelected($0) } == [page.rawValue] }
    }
    func enabled(_ name: String, in bar: SpokenView) -> Bool {
        bar.all().contains { bar.label($0) == name && $0.value(forKey: "accessibilityEnabled") as? Bool == true }
    }
    func usable(_ expected: [Page], _ step: String, in bar: SpokenView = view) throws {
        var left = [String]()
        try waitFor("\(step) leaves \(left) usable, expected \(expected.map(\.rawValue))") {
            left = words.filter { enabled($0, in: bar) }
            return left == expected.map(\.rawValue)
        }
    }
    func row(_ step: String, _ appearance: WorkspaceAppearance, size: CGSize = WorkspaceLayout.minimum) throws {
        // Accessibility can still report the previous row after AppKit has resized the window.
        var lights = [CGRect](), projectName = CGRect.zero, places = [CGRect]()
        try waitFor("\(step): window \(window.frame.size) (expected \(size)), bar \(top - window.contentLayoutRect.height) high (expected \(height)), " +
                    "buttons \(lights), name \(projectName), views \(places)") {
            view.host.layoutSubtreeIfNeeded()
            lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }.map { $0.convert($0.bounds, to: nil) }
            projectName = window.convertFromScreen(view.frame(forward))
            places = words.map { window.convertFromScreen(view.frame($0)) }
            let width = window.frame.width
            return window.frame.size == size && top - window.contentLayoutRect.height == height &&
                lights.count == 3 && lights.allSatisfy { abs($0.midY - (top - height / 2)) <= 0.5 } &&
                abs(projectName.midY - lights[0].midY) <= 0.5 && projectName.minX > lights[2].maxX &&
                projectName.width > 0 && projectName.width <= 320 &&
                zip(places, places.dropFirst()).allSatisfy { abs($0.maxX - $1.minX) < 0.5 } &&
                abs(places[3].maxX + appearance.frame.edge - width) < 0.5 && places.allSatisfy { $0.width > 0 && abs($0.height - height) < 0.5 }
        }
        let point = CGPoint(x: window.frame.width / 2, y: top - height + 2)
        guard let grip = view.host.superview?.hitTest(point) as? WindowGrip.Grip else { throw Failure("No bar at \(point)") }
        let bar = grip.convert(grip.bounds, to: nil)
        let left = lights[0].minX - bar.minX, above = bar.maxY - lights[0].maxY
        guard abs(left - above) <= 1 else { throw Failure("\(step): close button has \(left) pt on the left, \(above) above") }
        guard abs(projectName.minX - TopBar.inset) <= 0.5, projectName.maxX <= size.width / 2 - 28 - 24 else {
            throw Failure("\(step): the project at \(projectName) should start at \(TopBar.inset) and leave the wordmark clear")
        }
    }

    try shows(.library, "Opening")
    window.title = "Another title"
    try row("Opening", .dark)

    // The name and its symbol, as they are drawn. A message hides their frame.
    let named = try place(forward)
    func look() throws -> Data {
        view.host.layoutSubtreeIfNeeded()
        let area = view.host.convert(named, from: nil)
        guard let bitmap = view.host.bitmapImageRepForCachingDisplay(in: area) else { throw Failure("No picture of the bar") }
        view.host.cacheDisplay(in: area, to: bitmap)
        guard let bytes = bitmap.bitmapData else { throw Failure("No picture of the bar") }
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
    let usual = try look()

    switch part {
    case .row:
        let large = CGSize(width: 1900, height: 900)
        try inEveryAppearance { appearance in
            try row("Changing appearance", appearance)
            window.setFrame(CGRect(origin: CGPoint(x: -20000, y: -20000), size: large), display: false)
            try row("A larger window", appearance, size: large)
            window.setContentSize(WorkspaceLayout.minimum)
            try row("Small again", appearance)

            // Rebuild the title bar as on leaving full screen, without taking over the display.
            let style = window.styleMask
            window.styleMask = .borderless
            try nextTurn("The title bar did not go away")
            window.styleMask = style
            try row("Restoring the title bar", appearance)
        }
        try row("Back to Dark", .dark)
        // Glow and Dark have the same margins. The row can fit before SwiftUI has drawn Dark again.
        try waitFor("The project’s name did not return to Dark") { try look() == usual }
    case .clicks:
        // Clicks, down to the corners. Above and beside them macOS resizes the window.
        try click("Develop")
        try shows(.develop, "Develop")
        let export = try place("Export")
        try click("Export", at: CGPoint(x: export.maxX - 6, y: export.minY + 1))
        try shows(.export, "The corner of Export")
        try waitFor("The project’s name looks broken on Export") { try look() == usual }
        // The projects and back, with everything as it was.
        guard let draft = lib.exportDraft else { throw Failure("Export has no choices") }
        (draft.customEdge, draft.kilobytes) = ("1234", "567")
        try click(forward)
        try waitFor("The project’s name on Export does not show the others") { projects.showsWall && view.contains(back) }
        guard projects.locked == nil, !projects.busy else { throw Failure("Export holds the project: \(projects.locked ?? "busy")") }
        try click(back)
        try shows(.export, "Back from the projects")
        guard lib.exportDraft === draft, draft.customEdge == "1234", draft.kilobytes == "567" else { throw Failure("The projects cost Export its choices") }
        // Not while it works. Then the name is a piece of the empty bar.
        lib.job = Task { try? await Task.sleep(for: .seconds(60)) }
        try waitFor("The project can be left behind a running export") { !enabled(forward, in: view) }
        try click(forward, asks: ["drag"])
        guard !projects.showsWall, try look() == usual else { throw Failure("A click behind a running export opens the projects or dims the name") }
        lib.job?.cancel()
        lib.job = nil
        lib.offeredCard = card
        let first = try place("Import")
        try click("Import", at: CGPoint(x: first.minX + 1, y: first.minY + 1))
        try shows(.importing, "The corner of Import")
        try waitFor("The project’s name looks broken on Import") { try look() == usual }
        try click("Develop")
        try shows(.develop, "Develop after Import")
        guard lib.sheet == nil else { throw Failure("Import stays open") }
        lib.show(.export)
        lib.cancelPresentation()
        try shows(.develop, "Escape")
        let library = try place("Library")
        lib.error = "A message"
        try waitFor("The message has no button") { view.contains("OK") }
        try waitFor("The project’s name ignores a message") { try look() != usual }
        try window.click(CGPoint(x: library.midX, y: library.midY))
        guard lib.page == .develop, lib.error != nil else { throw Failure("A click beside a message leaves Develop") }
        try click("OK")
        try waitFor("The message stays: \(view.labels)") { lib.error == nil && !view.contains("OK") }
        try usable(Page.allCases, "After a message")
        try click("Library")
        try shows(.library, "Library")
        lib.job = Task { try? await Task.sleep(for: .seconds(60)) }
        lib.unfinished = UnfinishedWork(left: 3, total: PhotoCount(files: 4, pairs: 0))
        try usable([.library, .develop, .export], "A running export")
        guard lib.exportProgress == 0.25 else { throw Failure("One of four photos fills \(lib.exportProgress ?? -1) of the line") }
        lib.job?.cancel()
        (lib.job, lib.unfinished) = (nil, nil)
        try usable(Page.allCases, "The end of an export")
    case .empty:
        // The empty middle, the wordmark in it and the lowest point.
        let empty = [CGPoint(x: 410, y: top - height / 2), CGPoint(x: 470, y: top - height + 1), CGPoint(x: 470, y: top - 6)], setting = WindowGrip.setting
        defer { WindowGrip.setting = setting }
        for (choice, action) in [("Maximize", ["zoom"]), ("Fill", ["zoom"]), (nil, ["zoom"]), ("Minimize", ["minimise"]), ("None", [])] as [(String?, [String])] {
            WindowGrip.setting = { choice }
            for point in empty {
                window.asked = []
                for count in 1...2 { try window.click(point, count: count) }
                guard window.asked == ["drag"] + action else { throw Failure("A click and a double-click at \(point) with \(choice ?? "nothing") set: \(window.asked)") }
            }
        }

        // The place of the project and of Back is the same.
        let projectName = try place(forward)
        try click(forward)
        try waitFor("The project’s name does not show the others") { projects.showsWall && view.contains(back) }
        guard try abs(place(back).minX - projectName.minX) < 0.5, view.contains("Projects"), !view.contains("Develop") else { throw Failure("The bar of the projects says \(view.labels)") }
        try click(back, at: CGPoint(x: projectName.minX + 8, y: projectName.midY))
        try waitFor("A second click does not go back") { !projects.showsWall && view.contains(forward) }

        // Nothing but the bar is ever under the window's buttons.
        func under(_ step: String, bar: Bool) throws {
            try waitFor("\(step) \(bar ? "hides" : "keeps") the bar") { view.contains("Develop") == bar }
            view.host.layoutSubtreeIfNeeded()
            for x in stride(from: 4.0, through: 80, by: 4) {
                let hit = window.contentView?.superview?.hitTest(CGPoint(x: x, y: top - height + 2))
                guard hit is WindowGrip.Grip else { throw Failure("\(step): \(hit.map { "\(type(of: $0))" } ?? "nothing") at \(x) under the window’s buttons") }
            }
        }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code),
                try window.handles(event, in: lib) else { throw Failure("Key \(code) does nothing") }
            try nextTurn("The key did nothing")
        }
        lib.keyboard.reachesAll = { false }
        try waitFor("The photo has no keyboard") { lib.keyboard.owner(slider: false, browsing: true) == .photo }
        try under("Grid", bar: true)
        try key(48, "\t")
        try under("Tab", bar: true)
        try key(48, "\u{19}", .shift)
        guard !lib.workspace.sidebar, !lib.workspace.strip else { throw Failure("Shift-Tab leaves panels") }
        try under("Shift-Tab", bar: true)
        try key(48, "\u{19}", .shift)
        try key(3, "f")
        try under("F", bar: false)
        try key(53, "\u{1b}")
        try under("Escape", bar: true)

        // Full screen has no buttons to keep clear, so F gives the photo everything.
        let screen = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1024, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
        lib.send(.full)
        let whole = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade)), in: screen)
        defer { whole.close() }
        try waitFor("F keeps a bar in full screen") {
            whole.host.layoutSubtreeIfNeeded()
            return !(screen.contentView?.hitTest(CGPoint(x: 500, y: 638)) is WindowGrip.Grip)
        }
        lib.send(.full)

        // Nothing to develop or export without a photo.
        let none = try SpokenView(MainView(projects: Projects(library: Library(project: Project.fixture(at: home.appending(path: "Empty")))), canvasShade: .constant(Style.canvasShade)),
                                  size: WorkspaceLayout.minimum)
        defer { none.close() }
        try usable([.importing, .library], "Opening an empty project", in: none)
    }
    return true
}
