import AppKit
@testable import Flowstate
import Foundation
import Grain
import SwiftUI

/// A Mac that has never seen flowstate: no settings and a home that doesn't exist. `close` puts both back.
@MainActor final class NewMac {
    private let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"], keys = [ChosenAppearance.setting, AfterExport.converted], saved: [Any?]

    init(_ home: URL) throws {
        saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    func close() {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") }
        for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
    }
}

/// Every version so far leaves something behind, and each of these alone says that somebody has been here.
@MainActor func checkFirstOpen(_ root: URL) throws -> Bool {
    let defaults = UserDefaults.standard, manager = FileManager.default
    var wrong = [String]()
    func asks(_ name: String, _ expected: Bool = false, recents: [URL] = [], started: Bool = true, _ trace: (URL) throws -> Void) throws {
        // 0.1.0 had a folder of its own beside this one.
        let home = root.appending(path: "First open/\(name)/flowstate")
        let mac = try NewMac(home)
        defer { mac.close() }
        try trace(home)
        // A start reads the list and can move it, so it has to ask before.
        let found = started ? Projects().firstOpen : Projects.isFirstOpen(in: home, recents: recents)
        if found != expected { wrong.append(name) }
    }
    func write(_ text: String, _ file: URL) throws {
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    let away = URL(fileURLWithPath: "/Volumes/No such drive/Trip.flowstate")
    try asks("a new Mac", true) { _ in }
    try asks("the window of a start that was quit again", true) { _ in defaults.set("0 0 1320 830 0 0 1470 956 ", forKey: "NSWindow Frame first open") }
    defaults.removeObject(forKey: "NSWindow Frame first open")
    try asks("a catalogue of 0.1.0", started: false) { try write("", $0.deletingLastPathComponent().appending(path: "Silvergrain/Catalogue.sqlite")) }
    try asks("a catalogue of 0.2.0 to 0.6.0", started: false) { try write("", $0.appending(path: "Catalogue.sqlite")) }
    try asks("a list without projects, since 0.7.0") { try write(#"{"projects":[]}"#, $0.appending(path: "Projects/list.json")) }
    try asks("a damaged list") { try write("damaged", $0.appending(path: "Projects/list.json")) }
    try asks("a list that was put aside") { try write("damaged", $0.appending(path: "Projects/list damaged 1.json")) }
    try asks("a project on a drive that is away") { home in
        var list = ProjectList(home: home)
        _ = list.opened(away, identity: nil, bookmark: nil)
        guard ProjectList(home: home).records.count == 1 else { throw Failure("No list with a project on another drive") }
    }
    try asks("a recent project on a drive that is away", recents: [away], started: false) { _ in }
    try asks("any start since 0.9.0") { _ in defaults.set(true, forKey: AfterExport.converted) }
    try asks("an appearance chosen since 0.11.0") { _ in defaults.set(WorkspaceAppearance.glow.rawValue, forKey: ChosenAppearance.setting) }
    try asks("an explicit Dark") { _ in defaults.set(WorkspaceAppearance.dark.rawValue, forKey: ChosenAppearance.setting) }
    try asks("a folder that can’t be read", started: false) { home in
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: home.path)
    }
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appending(path: "First open/a folder that can’t be read/flowstate").path)
    guard wrong.isEmpty else { throw Failure("Wrong on a Mac with " + wrong.joined(separator: ", ")) }
    return true
}

/// Stands in for the panel of macOS, which would take the front window. Every one is cancelled, or its button is pressed once.
@MainActor final class PanelsAsked {
    static var names = [String](), confirmsNext = false
    /// What happens while the next one is open.
    static var meanwhile: (() -> Void)?
    private let method: Method, original: IMP

    init() throws {
        guard let method = class_getInstanceMethod(NSSavePanel.self, #selector(NSSavePanel.runModal)) else { throw Failure("No panel to stand in for") }
        let stand: @convention(block) (NSSavePanel) -> Int = { panel in
            MainActor.assumeIsolated {
                Self.names.append(panel.title + " " + panel.nameFieldStringValue)
                let (during, answer) = (Self.meanwhile, Self.confirmsNext ? NSApplication.ModalResponse.OK : .cancel)
                (Self.meanwhile, Self.confirmsNext) = (nil, false)
                during?()
                return answer.rawValue
            }
        }
        (Self.names, Self.meanwhile, Self.confirmsNext) = ([], nil, false)
        self.method = method
        original = method_setImplementation(method, imp_implementationWithBlock(stand))
    }

    func close() { method_setImplementation(method, original) }
}

/// Something dragged from Finder.
private final class Dragged: NSObject, NSDraggingInfo {
    let pasteboard = NSPasteboard.withUniqueName(), window: NSWindow
    var place = CGPoint.zero
    init(_ urls: [URL], over window: NSWindow) {
        self.window = window
        super.init()
        pasteboard.writeObjects(urls as [NSURL])
    }

    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { place }
    var draggedImageLocation: NSPoint { place }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

/// The first page with a mouse, a keyboard, VoiceOver and a drag from Finder. The window is as small as it gets.
@MainActor func checkFirstPage(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let home = root.appending(path: "First page/flowstate"), defaults = UserDefaults.standard
    let mac = try NewMac(home), panels = try PanelsAsked()
    defer {
        panels.close()
        mac.close()
    }
    let projects = Projects(), size = WorkspaceLayout.minimum
    let window = PointerWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
    let view = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade))
        .frame(width: size.width, height: size.height).environment(\.controlActiveState, .key), in: window)
    defer { view.close() }
    window.orderBack(nil)
    let names = WorkspaceAppearance.allCases.map(\.rawValue)
    func name(_ element: NSObject) -> String { view.read(element, "accessibilityTitle") as? String ?? view.label(element) }
    func radios() -> [NSObject] { view.all().filter { view.read($0, "accessibilityRole") as? String == "AXRadioButton" } }
    func chosen() -> [String] { radios().filter { (view.read($0, "accessibilityValue") as? NSNumber)?.intValue == 1 }.map(name) }
    func saved() -> String? { defaults.string(forKey: ChosenAppearance.setting) }
    func place(_ frame: CGRect) -> CGRect { window.convertFromScreen(frame) }
    func key(_ code: UInt16, _ text: String, times: Int = 1) throws {
        try queued((0..<times).map { _ in
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { throw Failure("No key event") }
            return event
        })
        try nextTurn("The key did nothing")
    }
    let photo = "Sunrise over Howe Ridge"
    try waitFor("No photo on the first page: \(view.labels)") { view.contains(photo) }
    guard !FileManager.default.fileExists(atPath: home.path), saved() == nil, defaults.object(forKey: AfterExport.converted) == nil else {
        throw Failure("The first page saves something before anyone has done anything")
    }
    guard radios().map(name) == names, chosen() == ["Dark"] else { throw Failure("VoiceOver reads \(radios().map(name)) with \(chosen()) chosen") }
    guard view.labels.filter({ $0 == "New Project…" }).count == 1, view.contains("Open Project…"), !view.contains("Open Other…"),
          view.texts.contains("Change it later in View → Appearance.") else { throw Failure("The first page says \(view.labels), \(view.texts)") }

    // Nothing leaves the window or lies on something else, in any of them.
    for look in names {
        guard let radio = radios().first(where: { name($0) == look }) else { throw Failure("No \(look)") }
        let frame = place(view.frame(of: radio)), before = view.frame(photo)
        try window.click(CGPoint(x: frame.maxX - 12, y: frame.midY))
        try waitFor("A click doesn’t choose \(look)") { saved() == look && chosen() == [look] }
        view.host.layoutSubtreeIfNeeded()
        if look == "Islands", view.frame(photo) == before { throw Failure("A click on Islands leaves the window as it was") }
        let all = radios().map { place(view.frame(of: $0)) } + ["New Project…", "Open Project…", photo].map { place(view.frame($0)) }
        guard all.allSatisfy({ $0.width > 40 && $0.height > 20 && CGRect(origin: .zero, size: size).contains($0) }) else { throw Failure("Outside the window in \(look): \(all)") }
        for (i, a) in all.enumerated() { for b in all[(i + 1)...] where a.insetBy(dx: 0.5, dy: 0.5).intersects(b) { throw Failure("\(a) lies on \(b) in \(look)") } }
    }
    for (i, look) in [(0, "Dark"), (3, "Glow")] {
        _ = radios()[i].perform(Selector(("accessibilityPerformPress")))
        try waitFor("VoiceOver can’t choose \(look)") { saved() == look && chosen() == [look] }
    }

    for (code, text, expected) in [(123, "\u{f702}", "Shell"), (126, "\u{f700}", "Islands"), (123, "\u{f702}", "Dark"), (123, "\u{f702}", "Dark"),
                                   (124, "\u{f703}", "Islands"), (125, "\u{f701}", "Shell"), (124, "\u{f703}", "Glow"), (124, "\u{f703}", "Glow")] as [(UInt16, String, String)] {
        try key(code, text)
        guard saved() == expected, chosen() == [expected] else { throw Failure("An arrow goes to \(chosen()) instead of \(expected)") }
    }
    try key(1, "s")
    guard !view.texts.contains(where: { $0.contains("Typed") }), chosen() == ["Glow"], PanelsAsked.names.isEmpty else { throw Failure("A letter does something: \(view.texts)") }

    // Without a click, Return still goes on from Dark, and that was the answer.
    defaults.removeObject(forKey: ChosenAppearance.setting)
    try waitFor("Nothing goes back to Dark") { chosen() == ["Dark"] }
    guard Projects().firstOpen else { throw Failure("Quitting without an answer doesn’t ask again") }
    try key(36, "\r")
    try waitFor("Return is not New Project…: \(PanelsAsked.names), keyboard with \(window.firstResponder.map { "\(type(of: $0))" } ?? "nobody")") { PanelsAsked.names.count == 1 }
    guard PanelsAsked.names[0].hasPrefix("New Project "), saved() == "Dark", !Projects().firstOpen else { throw Failure("Return asked for \(PanelsAsked.names) and left \(saved() ?? "nothing")") }
    // Two Returns before the panel opens. It opens once and is free again after Cancel.
    try key(36, "\r", times: 2)
    for _ in 0..<4 { try nextTurn("Nothing came after the panel") }
    guard PanelsAsked.names.count == 2 else { throw Failure("Two Returns ask for \(PanelsAsked.names.dropFirst())") }
    // Nobody gets a second one while it is open. Work goes on behind it.
    func clickNew() throws {
        view.host.layoutSubtreeIfNeeded()
        let button = place(view.frame("New Project…"))
        try window.click(CGPoint(x: button.midX, y: button.midY))
    }
    var behind: Error?
    PanelsAsked.meanwhile = {
        do {
            try clickNew()
            try key(36, "\r")
            projects.choose(create: false)
            try nextTurn("The main queue stands still behind a panel")
        } catch { behind = error }
    }
    try key(36, "\r")
    try waitFor("Return doesn’t ask again after Cancel") { PanelsAsked.names.count >= 3 }
    for _ in 0..<4 { try nextTurn("Nothing came after the panel") }
    if let behind { throw behind }
    guard PanelsAsked.names.count == 3 else { throw Failure("Behind a panel come \(PanelsAsked.names.dropFirst(3))") }
    // A project that can't be made there. Its error lets go, too.
    try FileManager.default.createDirectory(at: Projects.projectFolder.appending(path: Projects.suggestion([]) + ".flowstate"), withIntermediateDirectories: true)
    PanelsAsked.confirmsNext = true
    try key(36, "\r")
    try waitFor("No error from a project that can’t be made: \(PanelsAsked.names), \(projects.message ?? "no message")") { !projects.opening && projects.message != nil }
    try clickNew()
    try waitFor("New Project… doesn’t ask again after an error") { PanelsAsked.names.count == 5 }
    guard radios().count == 4 else { throw Failure("Cancelling the new project takes the appearances away") }

    // Tab goes around the page. Only then is there a ring. On the appearances the arrows and Return stay what they are.
    func ring(since before: Drawing) throws -> Bool {
        let tile = place(view.frame(of: radios()[0])), box = CGRect(x: tile.minX, y: size.height - tile.maxY, width: tile.width, height: tile.height)
        return try Drawing.window(view.host).marks(since: before, in: box.insetBy(dx: -5, dy: -5)).contains(box.insetBy(dx: -1.5, dy: -1.5))
    }
    let calm = try Drawing.window(view.host)
    var turns = 0
    repeat {
        turns += 1
        guard turns < 12 else {
            throw Failure("Tab never reaches the appearances. The keyboard is with \(window.firstResponder.map { "\(type(of: $0))" } ?? "nobody")")
        }
        try key(48, "\t")
    } while try !ring(since: calm)
    try key(124, "\u{f703}")
    guard chosen() == ["Islands"] else { throw Failure("An arrow after Tab goes to \(chosen())") }
    try key(36, "\r")
    try waitFor("Return on the appearances is not New Project…") { PanelsAsked.names.count == 6 }

    // A folder from Finder, on the panel, the photo, an appearance and the bar at the top.
    let folder = root.appending(path: "Lake", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let glow = place(view.frame(of: radios()[3]))
    func drop(_ urls: [URL], at point: CGPoint) throws {
        let drag = Dragged(urls, over: window)
        defer { drag.pasteboard.releaseGlobally() }
        drag.place = point
        func under(_ view: NSView) -> [NSView] { view.subviews.flatMap(under) + (view.registeredDraggedTypes.isEmpty || !view.convert(view.bounds, to: nil).contains(point) ? [] : [view]) }
        guard let taker = under(view.host).first, taker.draggingEntered(drag) != [], taker.prepareForDragOperation(drag) else { throw Failure("Nothing takes \(urls[0].lastPathComponent) at \(point)") }
        try waitFor("The photo doesn’t say that it takes \(urls[0].lastPathComponent)") { projects.dropping }
        guard taker.performDragOperation(drag) else { throw Failure("\(urls[0].lastPathComponent) is refused at \(point)") }
        taker.concludeDragOperation(drag)
    }
    for (i, point) in [CGPoint(x: 30, y: size.height - 120), CGPoint(x: size.width - 60, y: size.height - 120), CGPoint(x: glow.midX, y: glow.midY),
                       CGPoint(x: size.width / 2, y: size.height - 12)].enumerated() {
        try drop([folder], at: point)
        try waitFor("A folder at \(point) doesn’t start a project") { PanelsAsked.names.count == 7 + i }
        guard PanelsAsked.names[6 + i].hasPrefix("New Project Lake") else { throw Failure("A folder asks for \(PanelsAsked.names[6 + i])") }
    }

    // Whoever takes their last project off the list gets the same page without the question.
    var list = ProjectList(home: home)
    _ = list.opened(URL(fileURLWithPath: "/Volumes/No such drive/Trip.flowstate"), identity: nil, bookmark: nil)
    let later = Projects(), emptied = try SpokenView(MainView(projects: later, canvasShade: .constant(Style.canvasShade)), size: size)
    defer { emptied.close() }
    try waitFor("No project on the list") { !later.opening && emptied.labels.contains { $0.hasPrefix("Trip") } }
    later.remove(later.list.records[0])
    try waitFor("An emptied list shows \(emptied.labels)") {
        emptied.contains("New Project…") && emptied.contains("Undo") && !emptied.all().contains { emptied.read($0, "accessibilityRole") as? String == "AXRadioButton" }
    }

    // A project from Finder opens as it does from Open Project….
    let given = root.appending(path: "Given.flowstate"), asked = PanelsAsked.names.count
    _ = try Project.open(given, cache: home, create: true)
    defaults.removeObject(forKey: ChosenAppearance.setting)
    try drop([given], at: CGPoint(x: size.width - 60, y: size.height - 120))
    try waitFor("A dropped project doesn’t open: \(PanelsAsked.names.dropFirst(asked)), \(projects.message ?? "no message")") { !projects.opening && projects.title == "Given" }
    guard PanelsAsked.names.count == asked, saved() == "Dark" else { throw Failure("A dropped project asks for \(PanelsAsked.names.dropFirst(asked)) and leaves \(saved() ?? "nothing")") }
    return true
}
