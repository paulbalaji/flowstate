import Foundation
import CryptoKit
import Grain
import GrainZig
import SwiftUI
import SQLite3

// Exercise the packaged executable and its native bridges without opening
// the user's projects, restoring windows or starting the import observers.
@_cdecl("sg_macos_check")
@MainActor public func checkMacHost() -> Int32 {
    do {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func saved() -> NSDictionary {
            CFPreferencesCopyMultiple(nil, "com.paulbalaji.flowstate" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        guard keepSettings(in: root) else { throw Failure("Cannot keep the settings of a test run apart") }
        let before = saved()
        UserDefaults.standard.set(5, forKey: "canvasShade")
        UserDefaults.standard.synchronize()
        guard NSDictionary(contentsOf: root.appending(path: "Settings.plist"))?["canvasShade"] as? Int == 5, saved() == before else {
            throw Failure("A test run saves its settings in the user's")
        }
        print("PASS a test run keeps its settings in its own folder")
        let library = try Library(catalogue: Catalogue(at: root))
        func key(_ input: String) throws {
            guard let action = WorkspaceShortcut.resolve(input, develop: library.develop,
                single: library.develop || library.loupe, cropping: library.cropTool),
                library.send(action) else { throw Failure("Unhandled key \(input)") }
        }
        try key("d")
        guard library.develop, !sg_mark_selection(library.workspace) else { throw Failure("Develop") }
        try key("r")
        guard library.cropTool, library.workspace.inspector else { throw Failure("Crop") }
        try key("w")
        guard library.sampling, !library.cropTool else { throw Failure("White balance") }
        try key("y")
        guard library.compare, library.send(.panels(all: true)),
              !library.workspace.strip, !library.workspace.sidebar else { throw Failure("Compare and panels") }
        try key("g")
        guard !library.develop, !library.sampling, !library.compare,
              sg_mark_selection(library.workspace), !library.send(.copy) else { throw Failure("Grid") }
        print("PASS packaged Zig workspace, macOS shortcuts and temporary SQLite catalogue")
        try checkImportConflicts(root)
        print("PASS all import conflicts reported and originals preserved")
        try checkBasicReset(root)
        print("PASS Basic group resets, Auto Sync, Undo and Redo")
        try checkOriginalTIFFSelection(root)
        print("PASS single-photo ProRAW, GR III, Leica Q3, Nikon ZR, 5D Mark IV and Sony α7 IV TIFF selection")
        try checkDetailReset(root)
        print("PASS explicit RAW detail resets, Auto Sync, Undo and Redo")
        try checkMixers(root)
        print("PASS Colour Mixer and B&W Mix targets, profile changes and resets")
        try checkAdobeProfiles(root)
        print("PASS Adobe profiles through V, Copy, Paste, Sync, Undo and Redo")
        try checkSettings(root)
        print("PASS named subsets, selective Copy, Paste, Sync and Previous across cameras, Undo and Redo")
        try checkCrop(root)
        print("PASS staged Crop, aspect swap, Cancel, Enter, selection, Auto Sync and Undo")
        try checkExposureMatch(root)
        print("PASS Match Total Exposures in Library and Develop, mixed cameras, skips and one-step Undo")
        try checkRelink(library.catalogue, root: root)
        print("PASS tracked folder review, cancellation and selection")
        print("PASS Locate Original preserves undo and redo across moves, reused paths and virtual copies")
        try checkFolders(root: root)
        print("PASS folder tree, scope filters, selection, verified moves and project isolation")
        print(try checkPointer() ? "PASS drag pointers across sliders, release, sheets, focus loss and removal" : "SKIP drag pointers · no macOS GUI session")
        // Each of these says what it found, so one run shows every failure.
        var failures = 0
        func check(_ name: String, _ body: () throws -> Bool) {
            do { print((try body() ? "PASS " : "SKIP ") + name) }
            catch { failures += 1; print("FAIL \(name) · \(error.localizedDescription)") }
        }
        check("presets for this photo, the selection and Auto Sync, and Undo") { try checkPresetReach(root) }
        check("Import copies from cards and sticks and says where the photos are") { try checkImportSafety() }
        check("dialogues keep the photos they were opened with") { try checkDialogueTargets(root) }
        check("Photographer filter while some photos have no name") { try checkCreditFilter(root) }
        check("marks for photos an export did not write") { try checkExportMarks(root) }
        check("panels and tabs outlive Crop and folding, and VoiceOver reaches the eye") { try checkPanelMemory(root) }
        check("small targets reach into the empty space around them") { try checkTargets() }
        // The figures belong to the normal greys, whatever this Mac has switched on.
        let contrast = Contrast.shared, increased = contrast.increased
        defer { contrast.increased = increased }
        contrast.increased = false
        try checkSliderRail()
        try checkSidebarGrid()
        print(try checkSidebarButtons() ? "PASS heading buttons and chevrons in the left panel reachable by VoiceOver" : "SKIP sidebar accessibility · no macOS GUI session")
        try checkTally(root)
        print("PASS slider drawing for untouched, slightly moved, coloured and disabled sliders")
        try checkContrast(root)
        print("PASS text contrast on every surface, including the filmstrip during export, also with Increase Contrast")
        try checkProfilePlates(root)
        print("PASS profile notice and badge use the photo plate")
        print(try checkSliderKeys(root))
        print(try checkPhotoDrags(root) ? "PASS curve and colour wheel drags stay with their photo and give the keyboard back" : "SKIP curve and wheel drags · no macOS GUI session")
        try checkPanelPreview()
        try checkImportMode()
        print("PASS panel eyes that always change the photo, and none where nothing would")
        print(try checkHeldPanel(root) ? "PASS held panel eyes through edits, Undo, view changes, other photos, windows and release" : "SKIP held panel eyes · no macOS GUI session")
        print(try checkMarkLabels() ? "PASS spoken labels for picks, rejects, imported crops and edits" : "SKIP spoken labels · no macOS GUI session")
        return failures == 0 ? 0 : 1
    } catch {
        print("FAIL \(error.localizedDescription)")
        return 1
    }
}

/// Read the pixels a photographer would. An edit shows in brightness and fill, never in another handle.
/// Names start and numbers, chevrons and buttons end on the same two lines in the narrowest left panel,
/// whatever kind of row they are in.
@MainActor private func checkSidebarGrid() throws {
    let width = 186.0
    func edges(_ view: some View, height: CGFloat) throws -> ClosedRange<Double> {
        let renderer = ImageRenderer(content: view.padding(.horizontal, Style.edge).frame(width: width, height: height).background(Color.panel))
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw Failure("No sidebar image.") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard bitmap.pixelsHigh == Int(height * 2) else { throw Failure("Sidebar row height") }
        let lit = (0..<bitmap.pixelsWide).filter { x in
            (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.32 }
        }
        guard let first = lit.first, let last = lit.last else { throw Failure("Empty sidebar row") }
        return Double(first) / 2...Double(last + 1) / 2
    }
    let long = "Going-to-the-Sun Road and Logan Pass, a name that never fits"
    let name = Style.edge + Style.indent, end = width - Style.edge
    // Letters and digits carry a little room of their own, so each edge has a point and a half of play.
    let rows = [SidebarRow(title: long, count: 8) {}, SidebarRow(title: long, count: 12_348) {},
                SidebarRow(title: long, count: 8, note: "Offline") {}, SidebarRow(title: long, count: 8, open: nil, inset: 0) {}]
    for row in rows {
        let found = try edges(row, height: Style.row)
        guard abs(found.lowerBound - name) < 1.5, abs(found.upperBound - end) < 1.5 else { throw Failure("Sidebar row edges \(found)") }
    }
    let deep = try edges(SidebarRow(title: long, count: 8, inset: 60) {}, height: Style.row)
    guard abs(deep.lowerBound - name - 60) < 1.5, abs(deep.upperBound - end) < 1.5 else { throw Failure("Deep folder edges \(deep)") }
    for symbol in ["chevron.right", "chevron.down"] {
        let found = try edges(SidebarRow(title: "", open: symbol == "chevron.down") {}, height: Style.row)
        guard found.lowerBound >= Style.edge - 0.5, found.upperBound <= name else { throw Failure("Row chevron edges \(found)") }
    }
    let heading = try edges(DisclosureMark(open: false).frame(maxWidth: .infinity, alignment: .trailing), height: Style.headerHeight)
    let plus = try edges(Button {} label: { Image(systemName: "plus") }.buttonStyle(HeadingButtonStyle(shown: true))
        .frame(maxWidth: .infinity, alignment: .trailing), height: Style.headerHeight)
    guard abs(heading.upperBound - end) <= 1.5, abs(plus.upperBound - end) <= 1.5 else { throw Failure("Heading edges \(heading) \(plus)") }
}

/// A heading button is drawn clear until the pointer or the keyboard is there. It must stay in the
/// accessibility tree all the same.
@MainActor private func checkSidebarButtons() throws -> Bool {
    let labels = try spokenLabels(SidebarGroup("Test group") { SidebarRow(title: "Row", count: 3, open: false) {} } actions: { shown in
        HeadingMenu(title: "Add something", shown: shown) { _ in EmptyView() }
    }.frame(width: 186), size: CGSize(width: 186, height: 60))
    guard let labels else { return false }
    guard ["Test group", "Add something", "Row", "Open Row"].allSatisfy(labels.contains) else { throw Failure("Sidebar labels: \(labels)") }
    return true
}

/// The numbers on the left follow flags, collections and undo.
@MainActor private func checkTally(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Tally"))
    var photos = try (0..<4).map { try workspacePhoto(root.appending(path: "tally-\($0).CR2"), bytes: Data([UInt8($0 == 3 ? 2 : $0)]), correctable: true) }
    photos[0].flag = .pick
    photos[1].albums = ["Best"]
    try catalogue.save(photos)
    let library = try Library(catalogue: catalogue)
    let undo = UndoManager()
    library.undo = undo
    guard library.tally[.all] == 4, library.tally[.picks] == 1, library.tally[.rejects] == 0, library.tally[.duplicates] == 2,
          library.tally[.album("Best")] == 1 else { throw Failure("Sidebar numbers \(library.tally)") }
    library.change([photos[0].id, photos[1].id]) { $0.flag = .reject; $0.albums = ["Best"] }
    guard library.tally[.picks] == 0, library.tally[.rejects] == 2, library.tally[.album("Best")] == 2 else { throw Failure("Sidebar numbers after a change") }
    undo.undo()
    guard library.tally[.picks] == 1, library.tally[.rejects] == 0, library.tally[.album("Best")] == 1 else { throw Failure("Sidebar numbers after undo") }
    // Only the smart collection may look selected while it is on show, and a changed filter ends that.
    library.filter.stars = 3
    library.saveFilter(named: "Three")
    library.recall(library.savedFilters[0])
    guard library.smartCollection?.name == "Three" else { throw Failure("Smart collection on show") }
    library.filter.stars = 4
    guard library.smartCollection == nil else { throw Failure("Changed smart collection") }
}

@MainActor private func checkSliderRail() throws {
    func draw(_ position: Double, edited: Bool, colors: [Color] = [], look: ControlLook = ControlLook()) throws -> (Double, Double) -> [Double] {
        let rail = SliderRail(position: position, neutral: 56, edited: edited, colors: colors, look: look).frame(width: 112, height: 20)
        let renderer = ImageRenderer(content: rail.background(Color.panel))
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw Failure("No slider image.") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard bitmap.pixelsWide == 224, bitmap.pixelsHigh == 40 else { throw Failure("Slider image size") }
        return { x, y in
            guard let colour = bitmap.colorAt(x: Int(x * 2), y: Int(y * 2))?.usingColorSpace(.sRGB) else { return [] }
            return [colour.redComponent, colour.greenComponent, colour.blueComponent].map { Double($0) }
        }
    }
    let middle = 10.0, mark = 17.5, shoulder = 6.0
    let rest = try draw(56, edited: false), nudged = try draw(56.2, edited: true), moved = try draw(86, edited: true)
    let colour = try draw(86, edited: true, colors: [.red, .blue]), disabled = try draw(86, edited: true, look: ControlLook(enabled: false))
    let hover = try draw(56, edited: false, look: ControlLook(hovering: true)), focused = try draw(56, edited: false, look: ControlLook(focused: true))
    let panel = rest(1, 1)[0]
    func dark(_ sample: [Double]) -> Bool { abs(sample[0] - panel) < 0.03 }
    // The point aims at the default mark without touching it, and the track is the same on both sides.
    guard rest(56, middle)[0] > panel + 0.3, rest(56, mark)[0] > panel + 0.3, rest(56, 14)[0] > panel + 0.3, dark(rest(56, 16.5)),
          abs(rest(70, middle)[0] - rest(30, middle)[0]) < 0.02, dark(rest(60, shoulder)) else { throw Failure("Untouched slider") }
    guard nudged(56, middle)[0] > rest(56, middle)[0] + 0.1 else { throw Failure("Slightly moved slider") }
    // Edited and untouched handles cover the same pixels to the same degree, with and without a coloured track.
    func outline(_ sample: (Double, Double) -> [Double]) -> [Double] {
        let handle = sample(56, shoulder)[0] - panel
        return stride(from: 3.0, to: 17, by: 0.5).flatMap { y in
            // On the track's own rows only as far as the gap reaches.
            let reach = y >= middle - 1 && y < middle + 1 ? 51.5...60.0 : 48.0...63.5
            return stride(from: reach.lowerBound, through: reach.upperBound, by: 0.5).map { x in (sample(x, y)[0] - panel) / handle }
        }
    }
    let plain = outline(rest)
    for other in [nudged, try draw(56, edited: false, colors: [.gray, .gray]), try draw(56, edited: true, colors: [.gray, .gray])] {
        guard zip(plain, outline(other)).allSatisfy({ abs($0 - $1) < 0.06 }) else { throw Failure("Handles with different outlines") }
    }
    // The gap is there on both sides, also where the fill or a coloured track arrives.
    for (sample, x) in [(rest, 56.0), (nudged, 56), (moved, 86), (colour, 86)] {
        guard dark(sample(x - 4.5, middle)), dark(sample(x + 4, middle)) else { throw Failure("Gap between handle and track") }
    }
    guard moved(70, middle)[0] > 0.65, moved(40, middle)[0] < 0.5, moved(86, middle)[0] > 0.65, moved(56, mark)[0] > panel + 0.3,
          dark(moved(56, 14)) else {
        throw Failure("Moved slider")
    }
    guard colour(2, middle)[0] > colour(2, middle)[2], colour(110, middle)[2] > colour(110, middle)[0], colour(56, mark)[0] > panel + 0.3
    else { throw Failure("Coloured slider") }
    guard disabled(70, middle)[0] < 0.45, disabled(86, middle)[0] < 0.45 else { throw Failure("Disabled slider") }
    // Hover grows without passing for an edit. Focus is a ring with a gap.
    guard abs(hover(56, middle)[0] - rest(56, middle)[0]) < 0.02, hover(60, shoulder)[0] > panel + 0.3 else { throw Failure("Slider under the pointer") }
    guard dark(focused(60.5, shoulder)), focused(62.5, shoulder)[0] > 0.7 else { throw Failure("Focused slider") }
    for sample in [rest(56, middle), rest(30, middle), moved(70, middle), disabled(86, middle), focused(62.5, shoulder)]
    where Set(sample.map { Int(($0 * 255).rounded()) }).count != 1 {
        throw Failure("Slider greys must be neutral")
    }
}

/// Folders are added in place, whatever was open before them.
private func checkImportMode() throws {
    var mode = ImportMode()
    guard !mode.copy else { throw Failure("Import copies by default") }
    mode.open(removable: false)
    guard !mode.copy else { throw Failure("Import copies photos from a folder") }
    mode.open(removable: true)
    guard mode.copy else { throw Failure("Import adds photos from a card without copying them") }
    mode.open(removable: false)
    guard !mode.copy else { throw Failure("Import still copies after going from a card to a folder") }
    mode.choose(copy: true)
    mode.open(removable: false)
    guard mode.copy else { throw Failure("Import forgets that copies of a folder were asked for") }
    mode.open(removable: true)
    mode.open(removable: false)
    guard mode.copy else { throw Failure("A card makes Import forget the choice for folders") }
    mode.choose(copy: false)
    mode.open(removable: true)
    mode.choose(copy: true)
    mode.open(removable: false)
    guard !mode.copy else { throw Failure("Copy on a card counts as a choice for folders") }
    print("PASS Import adds folders in place, copies cards and keeps a chosen Copy")
}

/// Holding a panel's eye must change the photo, or there must be no eye.
@MainActor private func checkPanelPreview() throws {
    var edits = Edits()
    let titles = ["Basic", "Tone Curve", EditGroup.mixer.title, EditGroup.grayMixer.title, "Colour Grading", "Calibration", "Detail",
                  "Lens Corrections", "Transform", "Grain", "Effects"]
    guard edits.lens, titles.allSatisfy({ withoutPanel($0, edits, correctable: false) == edits }) else { throw Failure("Panel eye on an untouched photo") }
    guard !withoutPanel("Lens Corrections", edits, correctable: true).lens else { throw Failure("Lens Corrections preview") }
    var adobe = edits
    adobe.profile = .adobeColor
    adobe.white = WhiteBalance(4000, 12)
    guard withoutPanel("Lens Corrections", adobe, correctable: true) == adobe,
          withoutPanel("Basic", adobe, correctable: true) == Edits() else { throw Failure("Adobe profile panel preview") }
    edits.lens = false
    guard withoutPanel("Lens Corrections", edits, correctable: true) == edits else { throw Failure("Lens Corrections eye while switched off") }
    edits.finishing = FinishingEdits()
    edits.finishing?.distortion = 20
    guard withoutPanel("Lens Corrections", edits, correctable: false).finishing?.distortion == 0 else { throw Failure("Manual lens preview") }
}

/// Whatever happens while an eye is held, the saved edits stay whole. Only the picture leaves the
/// panel out, and it ends by itself with the workspace, the photo, the window or the mouse button.
@MainActor private func checkHeldPanel(_ root: URL) throws -> Bool {
    let catalogue = try Catalogue(at: root.appending(path: "Held"))
    var first = try workspacePhoto(root.appending(path: "held-a.CR2"), bytes: Data([1]), correctable: true)
    first.edits.exposure = 0.5
    var second = try workspacePhoto(root.appending(path: "held-b.CR2"), bytes: Data([2]), correctable: true)
    second.edits.exposure = -1
    try catalogue.save([first, second])
    guard hasSession else { return false }
    _ = NSApplication.shared
    for panel in ["Lens Corrections", "Basic"] {
        let lib = try Library(catalogue: catalogue)
        let undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        lib.select(second)
        lib.send(.develop)
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.exposure])
        lib.cancelPresentation()
        lib.select(first)
        let original = lib.photos.map(\.edits)

        func hold(_ name: String) throws {
            lib.heldPanel = panel
            guard let active = lib.active, lib.heldPanel == panel, lib.previewPhoto(active).edits == active.edits,
                  lib.cropPreview(active).edits == withoutPanel(panel, active.edits, correctable: true),
                  lib.cropPreview(active).edits != active.edits else { throw Failure("Held eye before \(name)") }
        }
        /// Never clears the state by hand. The step has to.
        func ends(_ name: String, _ action: () throws -> Void) throws {
            try hold(name)
            try action()
            guard lib.heldPanel == nil, lib.photos.allSatisfy({ lib.cropPreview($0).edits == $0.edits }) else { throw Failure("Held eye after \(name)") }
        }
        func edit(_ name: String, _ action: () -> Void) throws {
            try hold(name)
            undo.beginUndoGrouping()
            action()
            undo.endUndoGrouping()
            guard let active = lib.active, lib.error == nil, lib.draft == nil, active.edits.lens,
                  lib.previewPhoto(active).edits == active.edits,
                  try catalogue.load().first(where: { $0.id == active.id })?.edits == active.edits else { throw Failure("Saved edits during \(name)") }
        }
        func release() throws {
            guard let up = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 0) else { throw Failure("No mouse event") }
            NSApp.sendEvent(up)
        }

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for (name, key) in [("E", WorkspaceShortcut.loupe), ("F", .full), ("Option-Tab", .panels(all: false)), ("G", .grid)] {
            try ends(name) { guard lib.send(key) else { throw Failure("Key \(name)") } }
            lib.send(.develop)
        }
        try ends("the mouse button", release)
        try ends("a second window") { SecondaryPreview().toggle(lib) }
        try ends("losing focus") { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }
        try ends("closing the window") { window.close() }
        try ends("choosing another photo") { lib.select(second) }
        try ends("stepping to another photo") { lib.step(-1) }
        guard lib.current == first.id, lib.photos.map(\.edits) == original else { throw Failure("Edits after an eye was held") }

        try edit("rotate") { lib.mark { $0.edits.turns = 1 } }
        guard lib.heldPanel == panel, lib.active?.edits.turns == 1 else { throw Failure("Rotation while an eye is held") }
        try ends("rotate and release", release)
        try edit("a slider step") {
            guard let active = lib.active else { return }
            var edits = lib.previewPhoto(active).edits
            edits.contrast = 1.2
            lib.commit(active, edits)
        }
        guard lib.heldPanel == panel, lib.active?.edits.turns == 1, lib.active?.edits.exposure == 0.5 else { throw Failure("Slider step while an eye is held") }
        try ends("Before") { lib.before = true }
        lib.before = false
        try edit("Paste") { lib.paste() }
        guard lib.active?.edits.exposure == -1 else { throw Failure("Paste while an eye is held") }
        for _ in 0..<3 {
            try hold("Undo")
            undo.undo()
        }
        guard try catalogue.load().map(\.edits) == original else { throw Failure("Undo while an eye is held") }
        try hold("Redo")
        undo.redo()
        guard lib.active?.edits.turns == 1 else { throw Failure("Redo while an eye is held") }
        undo.undo()
        try ends("Undo and release", release)
    }
    return true
}

/// What VoiceOver finds in the marks around a photo.
@MainActor private func checkMarkLabels() throws -> Bool {
    let labels = try spokenLabels(HStack {
        FlagMark(flag: .pick)
        FlagMark(flag: .reject)
        Glyph(.crop, label: "Imported crop")
        Glyph(.adjust, label: "Developed")
        Glyph(.grid)
    }, size: CGSize(width: 200, height: 40))
    guard let labels else { return false }
    guard labels == ["Picked", "Rejected", "Imported crop", "Developed"] else { throw Failure("Labels on photo marks: \(labels)") }
    return true
}

/// What VoiceOver finds in a view, or nil without a GUI session.
@MainActor private func spokenLabels(_ view: some View, size: CGSize) throws -> [String]? {
    guard hasSession else { return nil }
    let spoken = try SpokenView(view, size: size)
    defer { spoken.close() }
    return spoken.labels
}

@MainActor private func checkContrast(_ root: URL) throws {
    func luminance(_ colour: Color) -> Double {
        let resolved = colour.resolve(in: EnvironmentValues())
        return 0.2126 * Double(resolved.linearRed) + 0.7152 * Double(resolved.linearGreen) + 0.0722 * Double(resolved.linearBlue)
    }
    func ratio(_ text: Color, _ surface: Color) -> Double {
        let pair = [luminance(text), luminance(surface)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
    let contrast = Contrast.shared
    defer { contrast.increased = false }
    // White is for photographs.
    guard ratio(.active, .panel) < 13, luminance(.activeFill) < luminance(.active) else { throw Failure("Interface greys too bright") }
    for increased in [false, true] {
        contrast.increased = increased
        try checkFilmstrip(root, ratio: ratio)
        let pairs: [(Color, [Color])] = [
            (.quietInk, [.well, .panel, .control]),
            (.restInk, [.well, .panel, .control, .controlHover, .selected]),
            (.ink, [.well, .panel, .control, .controlHover, .selected]),
            (.active, [.panel, .selected, .mount]), (.warning, [.well, .panel]), (.danger, [.well, .panel])
        ]
        // Marks and lines that carry meaning need three to one. The reject mark lies on the mount of a selected photo.
        for (name, mark, surface) in [("Reject mark on the current photo", Color.mountedDanger, Color.mount), ("Reject mark on a selected photo", .mountedDanger, .selected),
                                      ("Slider track", .rail, .panel), ("Slider track under the pointer", .railHover, .panel)] where ratio(mark, surface) < 3 {
            throw Failure("\(name) below 3 to 1")
        }
        guard luminance(.railHover) > luminance(.rail), luminance(.rail) < luminance(.quietInk) else { throw Failure("Slider track too bright") }
        for (text, surfaces) in pairs where surfaces.contains(where: { ratio(text, $0) < 4.5 }) {
            throw Failure("Text contrast below 4.5 to 1")
        }
    }
    contrast.increased = false
    // An inactive control must not pass for one that is only untouched.
    let usable = ratio(.restInk, .panel), inactive = ratio(.disabledInk, .panel)
    contrast.increased = true
    guard ratio(.restInk, .panel) > usable, usable >= 6, usable > 2.5 * inactive else { throw Failure("Increase Contrast or disabled text") }
}

private final class PointerWindow: NSWindow {
    var key = true
    var mouse = CGPoint(x: -10, y: -10)
    override var isKeyWindow: Bool { key }
    override var mouseLocationOutsideOfEventStream: NSPoint { mouse }
}

// The window is never shown. It only says where the mouse is and whether it is active.
/// Windows need somebody logged in at the screen.
private var hasSession: Bool { CGSessionCopyCurrentDictionary() != nil }

@MainActor private func checkPointer() throws -> Bool {
    guard hasSession else { return false }
    _ = NSApplication.shared
    let window = PointerWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40), styleMask: .borderless,
                               backing: .buffered, defer: false)
    func add(_ y: CGFloat) -> PointerView {
        let view = PointerView()
        view.frame = CGRect(x: 0, y: y, width: 80, height: 20)
        window.contentView?.addSubview(view)
        return view
    }
    func expect(_ cursor: NSCursor, _ step: String) throws {
        guard NSCursor.current === cursor else { throw Failure("Pointer after \(step)") }
    }
    let first = add(0), second = add(20), away = window.mouse, event = NSEvent()
    NSCursor.arrow.set()
    first.show(.resizeLeftRight, held: false)
    second.show(.resizeLeftRight, held: false)
    try expect(.arrow, "a view appeared away from the mouse")

    window.mouse = CGPoint(x: 40, y: 10)
    first.mouseEntered(with: event)
    try expect(.resizeLeftRight, "entering a slider")
    window.mouse = CGPoint(x: 40, y: 30)
    second.mouseEntered(with: event)
    first.mouseExited(with: event)
    try expect(.resizeLeftRight, "a late exit from the slider before")
    window.mouse = away
    second.mouseExited(with: event)
    try expect(.arrow, "leaving a slider")

    first.show(.closedHand, held: true)
    first.mouseExited(with: event)
    try expect(.closedHand, "dragging outside")
    window.mouse = CGPoint(x: 40, y: 30)
    second.mouseEntered(with: event)
    try expect(.closedHand, "dragging over another slider")
    window.mouse = away
    first.show(.openHand, held: false)
    try expect(.arrow, "release")

    first.show(.closedHand, held: true)
    first.show(nil, held: false)
    try expect(.arrow, "a sheet disabled the drag")

    first.show(.closedHand, held: true)
    window.key = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    try expect(.arrow, "the window lost focus in a drag")
    first.mouseMoved(with: event)
    try expect(.arrow, "a move in an inactive window")
    window.key = true
    first.mouseMoved(with: event)
    try expect(.closedHand, "the drag resumed")
    first.removeFromSuperview()
    try expect(.arrow, "the view went away in a drag")
    return true
}

func workspacePhoto(_ url: URL, bytes: Data, camera: String = "", width: Int = 1, height: Int = 1, correctable: Bool = false, iso: Double? = nil) throws -> Photo {
    var record: [String: Any] = [
        "url": url.absoluteString, "digest": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
        "width": width, "height": height, "camera": camera, "lens": "", "capture": "2026:04:20 05:12:09", "settings": "",
        "tags": [], "focus": 0, "correctable": correctable, "flag": "none", "rating": 0, "photographer": "",
        "albums": ["Set"], "edits": try JSONSerialization.jsonObject(with: JSONEncoder().encode(Edits()))
    ]
    if let iso { record["exif"] = ["iso": iso] }
    return try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
}

@MainActor private func checkImportConflicts(_ root: URL) throws {
    let folder = root.appending(path: "Copies")
    let catalogue = try Catalogue(at: folder)
    let files = (1...7).map { root.appending(path: "conflict-\($0).jpg") }
    let originals = try files.map { file in
        let target = folder.appending(path: file.lastPathComponent)
        try Data([1]).write(to: file)
        try Data([2]).write(to: target)
        return try workspacePhoto(target, bytes: Data([2]))
    }
    try catalogue.save(originals)
    let lib = try Library(catalogue: catalogue)
    func runImport() {
        lib.ingest(files, destination: folder, photographer: "")
        let end = Date(timeIntervalSinceNow: 10)
        while lib.job != nil, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    }
    let failures = files.map { "\($0.path) · Another catalogue entry already uses this destination." }
    runImport()
    guard lib.job == nil, lib.status.contains("7 photos failed"),
          lib.error?.components(separatedBy: "\n") == [lib.status] + failures,
          try originals.allSatisfy({ try Data(contentsOf: $0.url) == Data([2]) }) else {
        throw Failure("Import hid a conflict or changed an existing copy")
    }
    lib.cancelPresentation()
    disconnectAfterFirst(lib, name: files[0].lastPathComponent)
    runImport()
    guard lib.job == nil, lib.status.contains("1 photo failed"), lib.status.contains("Cancelled"),
          lib.error?.components(separatedBy: "\n") == ["Card disconnected.", lib.status, failures[0]] else {
        throw Failure("Card removal lost the first import conflict")
    }
}

// Observation fires just before progress advances to the next file.
@MainActor private func disconnectAfterFirst(_ lib: Library, name: String) {
    _ = withObservationTracking { lib.status } onChange: {
        MainActor.assumeIsolated {
            if lib.status.hasSuffix(name) {
                lib.job?.cancel()
                lib.error = "Card disconnected."
            } else { disconnectAfterFirst(lib, name: name) }
        }
    }
}

@MainActor private func checkCrop(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Crop"))
    var first = try workspacePhoto(root.appending(path: "crop-a.jpg"), bytes: Data([1]))
    first.edits.crop = .classic
    var second = try workspacePhoto(root.appending(path: "crop-b.jpg"), bytes: Data([2]))
    second.edits.crop = .portrait
    second.edits.centerY = 0.3
    second.edits.turns = 2
    second.edits.exposure = -1
    var imported = try workspacePhoto(root.appending(path: "crop-c.jpg"), bytes: Data([3]))
    imported.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 5)
    let original = [first, second, imported].map(\.edits)
    try catalogue.save([first, second, imported])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(first)
    lib.send(.develop)
    func key(_ input: String) throws {
        guard let action = WorkspaceShortcut.resolve(input, develop: lib.develop, single: true, cropping: lib.cropTool),
              lib.send(action) else { throw Failure("Unhandled crop key \(input)") }
    }

    try key("r")
    try key("x")
    guard lib.cropTool, lib.cropPreview(first).edits.crop == .classicPortrait, lib.active?.flag == Flag.none,
          lib.photos.map(\.edits) == original else { throw Failure("Crop swap escaped staging") }
    try key("\u{1b}")
    guard !lib.cropTool, lib.cropEdits == first.edits, !undo.canUndo else { throw Failure("Cancel changed crop") }

    try key("r")
    try key("x")
    lib.select(second)
    try key("\r")
    guard !lib.cropTool, lib.photos.map(\.edits) == original, !undo.canUndo else { throw Failure("Redirected pending crop") }
    lib.select(imported)
    try key("r")
    try key("x")
    guard !lib.canSwapCropAspect, lib.cropEdits == imported.edits, lib.cropEdits.framing != nil else {
        throw Failure("Swap replaced imported framing")
    }
    try key("\r")
    guard !undo.canUndo, try catalogue.load().map(\.edits) == original else { throw Failure("Unchanged crop committed") }

    lib.select(first)
    undo.groupsByEvent = false
    for accept in [false, true] {
        try key("r")
        try key("x")
        let active = lib.photos[0]
        var tone = active.edits
        tone.exposure = accept ? 1 : 0.5
        undo.beginUndoGrouping()
        lib.commit(active, tone)
        undo.endUndoGrouping()
        guard lib.cropPreview(lib.photos[0]).edits.exposure == tone.exposure else { throw Failure("Stale crop preview") }
        if accept {
            undo.beginUndoGrouping()
            try key("\r")
            undo.endUndoGrouping()
            tone.crop = .classicPortrait
        } else {
            try key("\u{1b}")
        }
        guard !lib.cropTool, lib.active?.edits == tone else { throw Failure("Crop overwrote a tone edit") }
    }
    undo.undo()
    guard lib.active?.edits.exposure == 1, lib.active?.edits.crop == .classic else { throw Failure("Enter crop Undo") }
    undo.removeAllActions()
    lib.selected = [first.id, second.id]
    lib.autoSync = true
    let prior = lib.photos.map(\.edits)
    try key("r")
    try key("x")
    lib.cropEdits.centerX = 0.8
    undo.beginUndoGrouping()
    try key("r")
    undo.endUndoGrouping()
    var expected = prior
    for i in 0...1 {
        expected[i].crop = .classicPortrait
        expected[i].centerX = 0.8
    }
    guard !lib.cropTool, lib.photos.map(\.edits) == expected, try catalogue.load().map(\.edits) == expected else {
        throw Failure("Crop Auto Sync changed unrelated fields")
    }
    undo.undo()
    guard !undo.canUndo, try catalogue.load().map(\.edits) == prior else { throw Failure("Crop Auto Sync Undo") }
}

@MainActor private func checkExposureMatch(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Exposure"))
    var items = try (0..<6).map { i in
        var p = try workspacePhoto(root.appending(path: "shot-\(i).jpg"), bytes: Data([UInt8(i)]),
                                   camera: i < 2 ? "A" : "B")
        var metadata = p.cameraSettings
        metadata.aperture = 4
        metadata.shutter = 1.0 / 100
        metadata.iso = 100
        p.exif = metadata
        p.edits.exposure = -0.5
        return p
    }
    items[0].exif?.shutter = 1.0 / 200
    items[0].edits.crop = .portrait
    items[1].edits.exposure = 0.35 // Active photo is not first in import order.
    items[2].exif?.iso = 400
    items[2].edits.tint = 17
    items[2].rating = 4
    items[3].exif?.aperture = nil
    items[4].exif?.shutter = 1.0 / 6400
    try catalogue.save(items)
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(items[1])
    lib.matchTotalExposures()
    guard !undo.canUndo, !lib.hasRecipients else { throw Failure("Matched a single photo") }
    let selection = Set(items.dropLast().map(\.id))
    lib.selected = selection
    lib.current = items[3].id
    lib.matchTotalExposures()
    guard !undo.canUndo, lib.status.contains("Active photo") else { throw Failure("Matched without reference EXIF") }
    lib.current = items[1].id
    var expected = items.map(\.edits)
    expected[0].exposure = 1.35
    expected[2].exposure = -1.65
    for view in [WorkspaceShortcut.grid, .loupe, .develop] {
        lib.send(view)
        lib.autoSync = lib.develop
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        lib.matchTotalExposures()
        undo.endUndoGrouping()
        guard lib.photos.map(\.edits) == expected, try catalogue.load().map(\.edits) == expected,
              lib.status == "Exposure · 2 changed · 1 missing EXIF · 1 outside ±5 EV",
              lib.photos[2].rating == 4, lib.selected == selection, lib.current == items[1].id else {
            throw Failure("Exposure match changed unrelated settings or missed a recipient")
        }
        undo.groupsByEvent = true
        lib.matchTotalExposures()
        guard undo.groupingLevel == 0 else { throw Failure("Repeated exposure match added an undo step") }
        undo.undo()
        guard try catalogue.load().map(\.edits) == items.map(\.edits), !undo.canUndo else {
            throw Failure("Exposure match Undo")
        }
        undo.redo()
        guard try catalogue.load().map(\.edits) == expected else { throw Failure("Exposure match Redo") }
        undo.undo()
    }
}

@MainActor private func checkOriginalTIFFSelection(_ root: URL) throws {
    let camera = "iPhone 18 Pro"
    let dng = try workspacePhoto(root.appending(path: "phone.DNG"), bytes: Data([4]), camera: camera)
    var first = try workspacePhoto(dng.url, bytes: Data([4]), camera: camera, width: 8064, height: 6048)
    first.edits.exposure = 1
    let jpeg = try workspacePhoto(root.appending(path: "phone.jpg"), bytes: Data([5]), camera: camera, width: 6048, height: 8064)
    guard first.proRAWCandidate, !dng.proRAWCandidate, dng.profileCamera == nil,
          !jpeg.proRAWCandidate else {
        throw Failure("ProRAW camera, dimensions or extension")
    }
    let catalogue = try Catalogue(at: root.appending(path: "ProRAW"))
    let ricoh = try workspacePhoto(root.appending(path: "ricoh.DNG"), bytes: Data([6]), camera: "RICOH GR III       ")
    let other = try workspacePhoto(root.appending(path: "other.DNG"), bytes: Data([7]), camera: "RICOH GR IIIx")
    var nikon = try workspacePhoto(root.appending(path: "nikon.NEF"), bytes: Data([8]), camera: "NIKON ZR")
    guard nikon.profileCamera == nil else { throw Failure("Missing ZR ISO") }
    var exif = nikon.cameraSettings
    exif.iso = 401
    nikon.exif = exif
    guard nikon.profileCamera == nil else { throw Failure("Unsupported ZR ISO") }
    nikon.exif?.iso = 400
    var leica = try workspacePhoto(root.appending(path: "leica.DNG"), bytes: Data([9]), camera: "LEICA Q3",
                                   width: 9520, height: 6336)
    guard leica.profileCamera == nil else { throw Failure("Missing Q3 ISO") }
    leica.exif = leica.cameraSettings
    for iso in [99.0, 50001] {
        leica.exif?.iso = iso
        guard leica.profileCamera == nil else { throw Failure("Unsupported Q3 ISO") }
    }
    leica.exif?.iso = 6400
    var alternate = try workspacePhoto(root.appending(path: "alternate.DNG"), bytes: Data([10]), camera: "LEICA Q3 43",
                                       width: 9520, height: 6336)
    alternate.exif = leica.exif
    guard alternate.profileCamera == nil else { throw Failure("Q3 43 selected for Q3 export") }
    let model = "Canon EOS 5D Mark IV"
    var canon = try workspacePhoto(root.appending(path: "canon.CR2"), bytes: Data([11]), camera: model)
    guard canon.profileCamera == nil else { throw Failure("Missing 5D Mark IV ISO") }
    canon.exif = canon.cameraSettings
    for iso in [99.0, 6401] {
        canon.exif?.iso = iso
        guard canon.profileCamera == nil else { throw Failure("Unsupported 5D Mark IV ISO") }
    }
    canon.exif?.iso = 3200
    var previous = try workspacePhoto(root.appending(path: "previous.CR2"), bytes: Data([12]), camera: "Canon EOS 5D Mark III")
    previous.exif = canon.exif
    guard previous.profileCamera == nil else { throw Failure("5D Mark III selected for 5D Mark IV export") }
    var converted = try workspacePhoto(root.appending(path: "converted.DNG"), bytes: Data([13]), camera: model)
    converted.exif = canon.exif
    guard converted.profileCamera == nil else { throw Failure("Converted DNG selected for 5D Mark IV export") }
    var sony = try workspacePhoto(root.appending(path: "sony.ARW"), bytes: Data([14]), camera: "ILCE-7M4",
                                  width: 7008, height: 4672)
    guard sony.profileCamera == nil else { throw Failure("Missing Sony α7 IV ISO") }
    sony.exif = sony.cameraSettings
    for iso in [99.0, 6401] {
        sony.exif?.iso = iso
        guard sony.profileCamera == nil else { throw Failure("Unsupported Sony α7 IV ISO \(iso)") }
    }
    sony.exif?.iso = 6400
    guard sony.profileCamera == .a7iv else { throw Failure("Sony α7 IV selection at ISO 6400") }
    sony.exif?.iso = 250
    var otherSony = try workspacePhoto(root.appending(path: "other.ARW"), bytes: Data([15]), camera: "ILCE-7RM4",
                                       width: 7008, height: 4672)
    otherSony.exif = sony.exif
    guard otherSony.profileCamera == nil else { throw Failure("α7R IV selected for α7 IV export") }
    var sonyDNG = try workspacePhoto(root.appending(path: "sony.DNG"), bytes: Data([16]), camera: "ILCE-7M4",
                                       width: 7008, height: 4672)
    sonyDNG.exif = sony.exif
    guard sonyDNG.profileCamera == nil else { throw Failure("DNG selected for Sony ARW export") }
    let r6Model = "Canon EOS R6 Mark III"
    var r6 = try workspacePhoto(root.appending(path: "r6.DNG"), bytes: Data([17]), camera: r6Model,
                                width: 6960, height: 4640)
    guard r6.profileCamera == nil else { throw Failure("Missing R6 Mark III ISO") }
    r6.exif = r6.cameraSettings
    r6.exif?.iso = 6401
    guard r6.profileCamera == nil else { throw Failure("Unsupported R6 Mark III ISO") }
    r6.exif?.iso = 200
    var cr3 = try workspacePhoto(root.appending(path: "r6.CR3"), bytes: Data([18]), camera: r6Model,
                                 width: 6960, height: 4640)
    cr3.exif = r6.exif
    cr3.exif?.iso = 99
    guard cr3.profileCamera == nil else { throw Failure("Unsupported R6 Mark III CR3 ISO") }
    cr3.exif?.iso = 6400
    try catalogue.save([first, jpeg, ricoh, other, nikon, leica, canon, sony, r6, cr3])
    let lib = try Library(catalogue: catalogue)
    for photo in [cr3, r6] {
        lib.select(photo)
        guard lib.profileSelection?.id == photo.id, lib.profileSelection?.profileCamera == .r6,
              lib.proRAWSelection == nil else { throw Failure("R6 Mark III \(photo.format) selection") }
    }
    lib.select(sony)
    guard lib.profileSelection?.id == sony.id, lib.profileSelection?.profileCamera == .a7iv,
          lib.proRAWSelection == nil else { throw Failure("Sony α7 IV selection at ISO 250") }
    lib.select(canon)
    guard lib.profileSelection?.id == canon.id, lib.profileSelection?.profileCamera == .canon5d4,
          lib.proRAWSelection == nil else { throw Failure("5D Mark IV selection") }
    lib.select(leica)
    guard lib.profileSelection?.id == leica.id, lib.profileSelection?.profileCamera == .q3,
          lib.proRAWSelection == nil else { throw Failure("Leica Q3 selection") }
    lib.select(nikon)
    guard lib.profileSelection?.id == nikon.id, lib.profileSelection?.profileCamera == .zr,
          lib.proRAWSelection == nil else { throw Failure("Nikon ZR selection") }
    lib.selected.insert(ricoh.id)
    guard lib.profileSelection == nil else { throw Failure("Mixed camera selection") }
    lib.select(ricoh)
    guard lib.profileSelection?.profileCamera == .gr3 else { throw Failure("Ricoh export command") }
    guard lib.profileSelection?.id == ricoh.id, lib.proRAWSelection == nil else { throw Failure("GR III selection") }
    lib.selected.insert(other.id)
    guard lib.profileSelection == nil else { throw Failure("Multiple GR III selection") }
    lib.select(other)
    guard lib.profileSelection == nil else { throw Failure("GR IIIx selected for GR III export") }
    lib.select(first)
    guard lib.profileSelection?.id == first.id, lib.profileSelection?.profileCamera == .iphone,
          lib.proRAWSelection?.id == first.id else { throw Failure("iPhone TIFF selection") }
    lib.selected.insert(jpeg.id)
    guard lib.profileSelection == nil, lib.proRAWSelection == nil else { throw Failure("Multiple iPhone selection") }
    lib.select(jpeg)
    guard lib.profileSelection == nil, lib.proRAWSelection == nil else { throw Failure("JPEG selected for iPhone export") }
}

@MainActor private func checkDetailReset(_ root: URL) throws {
    let file = root.appending(path: "DisableDetail.xmp")
    let xml = """
    <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
        c:Sharpness="0" c:LuminanceSmoothing="0" c:ColorNoiseReduction="0"/>
    </r:RDF>
    """
    try Data(xml.utf8).write(to: file)
    guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("Detail preset") }
    var first = try workspacePhoto(root.appending(path: "detail-a.dng"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "detail-b.nef"), bytes: Data([2]))
    let jpeg = try workspacePhoto(root.appending(path: "detail-c.jpg"), bytes: Data([3]))
    preset.apply(to: &first)
    preset.apply(to: &second)
    second.edits.exposure = 1
    let catalogue = try Catalogue(at: root.appending(path: "Detail"))
    try catalogue.save([first, second, jpeg])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(first)
    lib.selected = [first.id, second.id, jpeg.id]
    lib.send(.develop)
    lib.autoSync = true
    let binding = Binding<FinishingEdits>(get: { lib.active?.edits.finishing ?? FinishingEdits() }, set: { value in
        guard let photo = lib.active else { return }
        var edits = photo.edits
        edits.finishing = value == FinishingEdits() ? nil : value
        lib.commit(photo, edits)
    })
    let controls: [(WritableKeyPath<FinishingEdits, Double>, EditGroup)] = [
        (\.sharpen, .sharpening), (\.luminance, .luminanceNoise), (\.chroma, .colorNoise)
    ]
    var remaining = Set(controls.map { $0.1 })
    guard first.edits.modifiedGroups == remaining else { throw Failure("Missing explicit RAW overrides") }
    for (key, group) in controls {
        func slider() -> DevelopSlider {
            DetailPanel(value: binding, lib: lib, photo: first).amount(group.title, key)
        }
        let before = lib.photos.map(\.edits)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let changed = slider().resetValue()
        undo.endUndoGrouping()
        remaining.remove(group)
        let after = lib.photos.map(\.edits)
        guard changed, lib.active?.edits.modifiedGroups == remaining,
              lib.photos.first(where: { $0.id == second.id })?.edits.modifiedGroups == remaining.union([.exposure]),
              lib.photos.first(where: { $0.id == jpeg.id })?.edits == jpeg.edits else {
            throw Failure("Auto Sync reset of \(group.title)")
        }
        undo.groupsByEvent = true
        guard !slider().resetValue(), undo.groupingLevel == 0 else { throw Failure("Repeated detail reset") }
        undo.undo()
        guard lib.photos.map(\.edits) == before else { throw Failure("Undo detail reset") }
        undo.redo()
        guard lib.photos.map(\.edits) == after else { throw Failure("Redo detail reset") }
    }
}

@MainActor private func checkBasicReset(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Basic"))
    var first = try workspacePhoto(root.appending(path: "first.jpg"), bytes: Data([1]))
    first.edits.exposure = 1
    first.edits.tint = 20
    first.edits.vibrance = 0.15
    var second = try workspacePhoto(root.appending(path: "second.jpg"), bytes: Data([2]))
    second.edits.basic = BasicEdits()
    second.edits.basic?.shadows = 40
    second.edits.basic?.clarity = 12
    second.edits.basic?.profile = .mono
    second.edits.vibrance = 0.25
    second.edits.saturation = 0.8
    second.edits.warmth = 500
    try catalogue.save([first, second])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.select(first)
    lib.selected = [first.id, second.id]
    lib.send(.develop)
    func reset(_ group: BasicGroup) {
        undo.beginUndoGrouping()
        lib.resetBasic(group)
        undo.endUndoGrouping()
    }
    reset(.tone)
    guard lib.active?.edits.exposure == 0, lib.active?.edits.tint == 20,
          lib.photos.first(where: { $0.id == second.id })?.edits == second.edits else {
        throw Failure("Tone reset affected the wrong controls or recipients")
    }
    // The active photo is neutral now. Only the second photo should change.
    lib.autoSync = true
    let prior = lib.photos.map(\.edits)
    reset(.tone)
    var expected = second.edits
    expected.basic?.shadows = 0
    let after = lib.photos.map(\.edits)
    guard lib.photos.first(where: { $0.id == second.id })?.edits == expected,
          lib.history[first.id]?.count == 1, try catalogue.load().map(\.edits) == after else {
        throw Failure("Auto Sync missed a secondary-only Tone adjustment")
    }
    // An explicit empty group would itself add an undo step.
    undo.groupsByEvent = true
    lib.resetBasic(.tone)
    guard undo.groupingLevel == 0 else { throw Failure("Neutral reset registered a change") }
    undo.undo()
    guard lib.photos.map(\.edits) == prior else { throw Failure("No-op reset added an undo step") }
    undo.redo()
    guard lib.photos.map(\.edits) == after else { throw Failure("Group reset redo") }
    // Both photos now have different Presence adjustments.
    undo.groupsByEvent = false
    reset(.presence)
    expected.basic?.clarity = 0
    guard lib.active?.edits.vibrance == nil, lib.active?.edits.basic == nil, lib.active?.edits.tint == 20,
          lib.photos.first(where: { $0.id == second.id })?.edits == expected else {
        throw Failure("Presence reset must preserve hidden Monochrome controls on each recipient")
    }
    undo.undo()
    guard lib.photos.map(\.edits) == after else { throw Failure("One undo must restore both photos") }
    lib.send(.grid)
    lib.send(.loupe)
    undo.beginUndoGrouping()
    lib.commit(first, Edits(), reset: true)
    undo.endUndoGrouping()
    guard !lib.autoSync, try catalogue.load().map(\.edits) == [Edits(), after[1]] else {
        throw Failure("Reset outside Develop changed a second photo")
    }
    let resetPhotos = lib.photos.map(\.edits)
    var writer: OpaquePointer?
    defer { sqlite3_close(writer) }
    guard sqlite3_open(root.appending(path: "Basic/Catalogue.sqlite").path, &writer) == SQLITE_OK else {
        throw Failure("Cannot open test writer")
    }
    for redo in [false, true] {
        guard sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock test catalogue") }
        let before = lib.photos.map(\.edits)
        if redo { undo.redo() } else { undo.undo() }
        guard lib.error == "database is locked", lib.photos.map(\.edits) == before,
              sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Locked edit changed photos") }
        lib.cancelPresentation()
        if redo { undo.redo() } else { undo.undo() }
        guard lib.error == nil, try catalogue.load().map(\.edits) == (redo ? resetPhotos : after) else {
            throw Failure("Failed Undo or Redo lost its retry")
        }
    }
    // The keyboard still reaches Undo while the error is showing.
    for redo in [false, true] {
        guard sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock test catalogue") }
        for _ in 1...2 { if redo { undo.redo() } else { undo.undo() } }
        guard sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot unlock test catalogue") }
        lib.cancelPresentation()
        for _ in 1...2 { if redo { undo.redo() } else { undo.undo() } }
        guard lib.error == nil, try catalogue.load().map(\.edits) == (redo ? resetPhotos : prior) else {
            throw Failure("Repeated Undo or Redo lost a step")
        }
    }
}

@MainActor private func checkMixers(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Mixers"))
    let first = try workspacePhoto(root.appending(path: "colour.jpg"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "mono.jpg"), bytes: Data([2]))
    second.edits.basic = BasicEdits()
    second.edits.basic?.profile = .mono
    try catalogue.save([first, second])
    let lib = try Library(catalogue: catalogue)
    lib.select(first)
    lib.send(.develop)
    let colour = Inspector(lib: lib, photo: first).colourEdits
    let scale = SliderScale(-100...100, digits: 0)
    let hsl = AdjustmentTarget(name: "Colour Mixer/Colour Mixer Luminance/Blue",
                               value: colour.mixer.channel("Blue").luminance, scale: scale)
    let gray = AdjustmentTarget(name: "B&W Mix/Blue", value: colour.grayBand("Blue"), scale: scale)
    func step(_ target: AdjustmentTarget, _ direction: Int) {
        target.available(in: lib)?.step(direction, coarse: false, fine: false, in: lib)
    }
    step(hsl, 1)
    lib.monochrome()
    guard hsl.available(in: lib) == nil else { throw Failure("Hidden HSL target in Monochrome") }
    gray.value.wrappedValue = 12
    lib.monochrome()
    guard lib.active?.edits.basic?.profile == .mono, lib.draft?.edits.colour?.grayMixer == ["Blue": 12] else {
        throw Failure("Switching profiles interrupted a B&W Mix drag")
    }
    lib.draft = nil
    step(gray, -1)
    lib.monochrome()
    guard gray.available(in: lib) == nil, hsl.available(in: lib) != nil,
          lib.active?.edits.colour?.mixer["Blue"]?.luminance == 5,
          lib.active?.edits.colour?.grayMixer == ["Blue": -5] else {
        throw Failure("Switching profiles lost a mixer or enabled a hidden target")
    }
    let saved = lib.photos[0].edits
    lib.select(second)
    step(gray, 1)
    guard lib.active?.edits.colour?.grayMixer == ["Blue": 5] else { throw Failure("Stale B&W Mix binding") }
    step(gray, -1)
    guard try catalogue.load().map(\.edits) == [saved, second.edits] else {
        throw Failure("B&W Mix reset left a neutral record or changed another photo")
    }
}

// The header of a compressed Sony α7 IV file, from the Zig reader's own tests,
// and an empty picture of the right length. Develop can use it up to ISO 250.
private func compressedARW(_ url: URL, iso: Int) throws -> Photo {
    let packed = """
    8/TUYuBgYGBgY/jHwMLACGSBMD8jEwMrkI4AYgEgmxNIxwGxECMzXI0XI0T9AiCR2Q5hZzDAQLC/XyQDg6ePs6uuua8JSId6B0TvLwZkIAK3Fwyg5jdI
    A5lQdoAQAwMzlP2/HuhSKFu5gYFBFMk9Mkjs3iZmBiYgzQSEfU2MQBtAEkCPFEDUgOQEgGyQeAVQQBDJL2JI9opDxRlmfGcUKIaobwAKCBdzgNkdQLb8
    MRaweROAbAUoewaQLXsM6mZ7oH1QM/ng/l7Az6HwQG+GFdiJIAgykOUOKw9QDhQfCcAQcAC6QGxQhQ8DM+3Dx6QA4U7TAg4GRSC9gQkWAAoM1AUA
    """
    guard let data = Data(base64Encoded: packed, options: .ignoreUnknownCharacters) else { throw Failure("Fixture") }
    var header = try (data as NSData).decompressed(using: .zlib) as Data
    header.replaceSubrange(114..<116, with: [UInt8(iso & 255), UInt8(iso >> 8)])
    try header.write(to: url)
    let file = try FileHandle(forWritingTo: url)
    try file.truncate(atOffset: UInt64(header.count + 7040 * 4688))
    try file.close()
    return try workspacePhoto(url, bytes: Data(url.lastPathComponent.utf8), camera: "ILCE-7M4", iso: Double(iso))
}

@MainActor private func checkAdobeProfiles(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Profiles"))
    let first = try compressedARW(root.appending(path: "a.arw"), iso: 200)
    let second = try compressedARW(root.appending(path: "b.arw"), iso: 200)
    let jpeg = try workspacePhoto(root.appending(path: "c.jpg"), bytes: Data([3]))
    // The camera and ISO fit, but not for a compressed file.
    let high = try compressedARW(root.appending(path: "d.arw"), iso: 800)
    let away = try workspacePhoto(root.appending(path: "away.arw"), bytes: Data([5]), camera: "ILCE-7M4", iso: 200)
    try catalogue.save([first, second, jpeg, high, away])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    func profiles() -> [Profile] {
        [first, second, jpeg].compactMap { photo in lib.photos.first { $0.id == photo.id }?.edits.profile }
    }
    func grouped(_ action: () -> Void) {
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }
    // A change to an Adobe profile waits for the originals.
    func asked(_ action: () -> Void, meanwhile: () -> Void = {}) throws {
        undo.groupsByEvent = true
        let known = lib.photos.map(\.edits)
        action()
        guard lib.photos.map(\.edits) == known else { throw Failure("Changed before the originals were asked") }
        meanwhile()
        let now = lib.photos.map(\.edits), end = Date(timeIntervalSinceNow: 10)
        lib.status = ""
        while lib.status.isEmpty, lib.photos.map(\.edits) == now, Date() < end {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    guard !lib.profiles(for: jpeg).contains(where: \.usesEngine),
          lib.profiles(for: first).contains(.adobeColor) == (Library.lightroomResources != nil) else {
        throw Failure("Adobe profiles offered to the wrong photo")
    }
    lib.select(first)
    lib.send(.develop)
    guard lib.engineRequest == nil else { throw Failure("Standard asked for an Adobe profile") }
    // Without Lightroom on this Mac no photo can change to an Adobe profile.
    let available = Library.lightroomResources != nil
    let action = { lib.change([first.id]) { $0.edits.profile = .adobeColor } }
    guard available else {
        grouped(action)
        guard profiles() == [.standard, .standard, .standard], lib.status == "Adobe Color isn’t available for 1 photo" else {
            throw Failure("Adobe Color without Lightroom")
        }
        print("SKIPPED Adobe profiles in the workspace. Lightroom Classic is not installed.")
        return
    }
    try asked(action, meanwhile: { lib.change([first.id]) { $0.edits.exposure = 1 } })
    guard profiles() == [.standard, .standard, .standard], lib.active?.edits.exposure == 1,
          lib.status == "The photos changed. Try again." else { throw Failure("An edit was lost while the originals were asked") }
    grouped { lib.change([first.id]) { $0.edits.exposure = 0 } }
    // A slider held down since before the answer, let go after it.
    try asked(action, meanwhile: {
        lib.draft = lib.active
        lib.draft?.edits.exposure = 0.5
    })
    guard profiles() == [.standard, .standard, .standard], lib.status == "The photos changed. Try again.",
          let held = lib.draft else { throw Failure("A profile change during a drag") }
    grouped { lib.commit(held, held.edits) }
    guard lib.active?.edits.exposure == 0.5 else { throw Failure("A drag was lost while the originals were asked") }
    grouped { lib.change([first.id]) { $0.edits.exposure = 0 } }
    try asked(action)
    guard lib.engineRequest != nil else { throw Failure("Adobe Color was not loaded") }
    grouped { lib.monochrome() }
    guard profiles() == [.adobeMonochrome, .standard, .standard] else { throw Failure("V changed the renderer") }
    grouped { lib.monochrome() }
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.profile])
    lib.selected = Set(lib.photos.map(\.id))
    lib.beginSettings(.syncSettings)
    try asked { lib.confirmSettings([.profile]) }
    // The high ISO file and the JPEG cannot use it, and the offline one cannot say.
    guard lib.status == "Adobe Color isn’t available for 2 photos · Adobe Color not applied to 1 offline photo",
          lib.photos.first(where: { $0.id == high.id })?.edits == high.edits,
          lib.photos.first(where: { $0.id == away.id })?.edits == away.edits else {
        throw Failure("Sync to files that cannot use Adobe Color: \(lib.status)")
    }
    let synced: [Profile] = [.adobeColor, .adobeColor, .standard]
    guard profiles() == synced, try catalogue.load().filter({ $0.edits.profile == .adobeColor }).count == 2 else {
        throw Failure("Sync Adobe Color")
    }
    undo.undo()
    guard profiles() == [.adobeColor, .standard, .standard] else { throw Failure("Undo Adobe Color") }
    undo.redo()
    guard profiles() == synced else { throw Failure("Redo Adobe Color") }
    undo.undo()
    lib.select(second)
    // An earlier answer does not count once the drive is gone.
    let parked = second.url.appendingPathExtension("away")
    try FileManager.default.moveItem(at: second.url, to: parked)
    try asked { lib.paste() }
    guard profiles() == [.adobeColor, .standard, .standard],
          lib.status == "Adobe Color not applied to 1 offline photo" else { throw Failure("Paste to a photo that went offline: \(lib.status)") }
    try FileManager.default.moveItem(at: parked, to: second.url)
    try asked { lib.paste() }
    guard profiles() == synced else { throw Failure("Paste Adobe Color") }
    // The photo that cannot use the profile keeps everything that goes with it.
    grouped { lib.change([first.id]) { $0.edits.white = WhiteBalance(4000, 12) } }
    grouped { lib.change([jpeg.id]) { $0.edits.warmth = 700 } }
    lib.select(first)
    lib.beginSettings(.copySettings)
    lib.confirmSettings(Set(EditGroup.allCases))
    lib.selected = [first.id, second.id, jpeg.id]
    grouped { lib.syncImmediately() }
    func edits(_ photo: Photo) -> Edits? { lib.photos.first { $0.id == photo.id }?.edits }
    guard profiles() == synced, edits(second)?.white == WhiteBalance(4000, 12), edits(jpeg)?.warmth == 700,
          edits(jpeg)?.white == nil, lib.status == "Adobe Color isn’t available for 1 photo" else {
        throw Failure("Sync over a photo without Adobe profiles")
    }
}

@MainActor private func checkSettings(_ root: URL) throws {
    let project = root.appending(path: "Settings.flowstate")
    let suite = root.appending(path: "Subsets").path
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("Temporary subset preferences") }
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["Legacy": ["whiteBalance", "unknownField"], "Malformed": 42], forKey: SettingsSubsets.key)
    var other = SettingsSubsets(defaults: defaults)
    var subsets = SettingsSubsets(defaults: defaults)
    subsets.save([.exposure], as: "  Light ")
    subsets.save([.crop], as: "LIGHT")
    subsets.save([.grain], as: "  ")
    subsets.save([], as: "Empty")
    subsets.rename("Legacy", to: "Light")
    subsets.rename("Absent", to: "Missing")
    guard subsets.names == ["Legacy", "Light"], subsets.groups(named: "Light") == [.exposure],
          subsets.groups(named: "Absent").isEmpty else { throw Failure("Invalid subset name or overwrite") }
    other.save([.grain], as: "Texture")
    subsets.rename("Legacy", to: "Colour")
    guard subsets.groups(named: "Texture") == [.grain] else { throw Failure("Rename lost a concurrent save") }
    other.delete("Texture")
    let stored = defaults.dictionary(forKey: SettingsSubsets.key)
    guard stored?["Light"] as? [String] == ["exposure"],
          stored?["Colour"] as? [String] == ["whiteBalance", "unknownField"],
          stored?["Malformed"] as? Int == 42, stored?.count == 3 else {
        throw Failure("Subset changes lost fields or overwrote another picker")
    }
    var source = try workspacePhoto(root.appending(path: "a.jpg"), bytes: Data([1]), camera: "A")
    source.edits.exposure = 1
    source.edits.tint = 12
    source.edits.crop = .square
    var target = try workspacePhoto(root.appending(path: "b.jpg"), bytes: Data([2]), camera: "B")
    target.edits.crop = .portrait
    target.rating = 3
    var sibling = try workspacePhoto(root.appending(path: "c.jpg"), bytes: Data([3]), camera: "A")
    sibling.edits.warmth = 250
    try Catalogue.project(project, cache: root, create: true).save([source, target, sibling])
    let catalogue = try Catalogue.project(project, cache: root)
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    func checkBatch(_ action: () -> Void, expected: [Edits]) throws {
        let prior = lib.photos.map(\.edits), selection = lib.selected, current = lib.current
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
        undo.groupsByEvent = true
        action()
        guard undo.groupingLevel == 0, lib.photos.map(\.edits) == expected,
              lib.selected == selection, lib.current == current else { throw Failure("Batch targeting or no-op") }
        undo.undo()
        guard lib.photos.map(\.edits) == prior, try catalogue.load().map(\.edits) == prior else {
            throw Failure("Batch Undo")
        }
        undo.redo()
        guard lib.photos.map(\.edits) == expected, try catalogue.load().map(\.edits) == expected,
              lib.photos.map(\.rating) == [0, 3, 0] else { throw Failure("Batch Redo") }
    }

    lib.select(source)
    lib.send(.develop)
    lib.beginSettings(.copySettings)
    subsets = SettingsSubsets(defaults: defaults)
    lib.confirmSettings(subsets.groups(named: "Light"))
    subsets.delete("Light")
    let reopened = SettingsSubsets(defaults: defaults)
    guard reopened.names == ["Colour"], reopened.groups(named: "Colour") == [.whiteBalance] else {
        throw Failure("Subset recall or deletion")
    }
    lib.selected = [target.id, sibling.id]
    lib.beginSettings(.syncSettings)
    guard lib.sheet == nil else { throw Failure("Unselected source offered for Sync") }
    lib.selected = [source.id, target.id, sibling.id]
    lib.beginSettings(.syncSettings)
    lib.subsetAction = .name(original: "Colour")
    lib.cancelPresentation()
    guard lib.sheet == .syncSettings, lib.subsetAction == nil else { throw Failure("Cancel subset rename") }
    lib.cancelPresentation()
    lib.confirmSettings(reopened.groups(named: "Colour"))
    guard lib.previousPhoto == nil, lib.copyGroups == [.exposure], !undo.canUndo else { throw Failure("Cancel Sync") }
    lib.beginSettings(.syncSettings)
    lib.selected.remove(sibling.id)
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.sheet == nil, !undo.canUndo else { throw Failure("Sync redirected to new targets") }
    lib.cancelPresentation()
    lib.selected.insert(sibling.id)
    var b = target.edits, c = sibling.edits
    b.tint = 12
    c.tint = 12
    c.warmth = 0
    try checkBatch({
        lib.beginSettings(.syncSettings)
        lib.confirmSettings(reopened.groups(named: "Colour"))
    }, expected: [source.edits, b, c])
    guard lib.copyGroups == [.whiteBalance], lib.sheet == nil else { throw Failure("Remember Sync choices") }
    undo.undo()
    // Immediate Sync reads the active photo and last confirmed selection of
    // fields, independent of both the clipboard and a cancelled picker.
    lib.current = sibling.id
    lib.beginSettings(.syncSettings)
    lib.cancelPresentation()
    var fromSibling = source.edits, second = target.edits
    fromSibling.warmth = 250
    fromSibling.tint = nil
    second.warmth = 250
    try checkBatch(lib.syncImmediately, expected: [fromSibling, second, sibling.edits])
    guard lib.sheet == nil, lib.copied?.groups == [.exposure] else { throw Failure("Immediate Sync clipboard") }
    undo.undo()
    lib.select(source)
    lib.selected = [source.id, target.id, sibling.id]
    try checkBatch(lib.syncImmediately, expected: [source.edits, b, c])
    lib.select(target)
    lib.selected.insert(sibling.id)
    b.exposure = 1
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    undo.undo()
    lib.autoSync = true
    c.exposure = 1
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    undo.undo()
    lib.autoSync = false
    lib.send(.grid)
    let gridEdits = lib.photos.map(\.edits)
    lib.syncImmediately()
    guard lib.photos.map(\.edits) == gridEdits else { throw Failure("Immediate Sync outside Develop") }
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    lib.select(sibling)
    lib.select(source)
    lib.send(.develop)
    lib.select(source)
    guard lib.previousPhoto?.id == target.id else { throw Failure("Previous counted Grid or repeated views") }
    try checkBatch(lib.applyPrevious, expected: [b, b, c])
    lib.selected.insert(target.id)
    lib.beginSettings(.copySettings)
    lib.current = target.id
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.copied?.groups == [.exposure] else { throw Failure("Copy changed source") }
    lib.cancelPresentation()
    lib.select(source)
    lib.beginSettings(.copySettings)
    undo.undo()
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.copied?.groups == [.exposure] else { throw Failure("Copy accepted stale edits") }
}

@MainActor private func checkRelink(_ catalogue: Catalogue, root: URL) throws {
    let missing = root.appending(path: "missing.dng")
    let moved = root.appending(path: "renamed.dng").resolvingSymlinksInPath()
    let final = root.appending(path: "final.dng").resolvingSymlinksInPath()
    let data = Data("synthetic original".utf8)
    try data.write(to: moved)
    let master = try workspacePhoto(missing, bytes: data)
    let capture = master.capture
    var copy = master
    copy.virtualCopy = "proof"
    var duplicate = try workspacePhoto(root.appending(path: "second/missing.dng"), bytes: data)
    duplicate.rating = 2
    let other = try workspacePhoto(root.appending(path: "other.dng"), bytes: Data("other".utf8))
    try catalogue.save([master, copy, duplicate, other])
    let watched = duplicate.url.deletingLastPathComponent()
    try catalogue.saveTrackedFolders([watched])
    let library = try Library(catalogue: catalogue)
    let undo = UndoManager()
    library.undo = undo
    let initialSelection = library.selected
    library.newPhotos = [moved]
    library.reviewNewPhotos()
    let grid = ImportSelection()
    grid.review(library.reviewAdditions, folderCount: 1)
    guard library.sheet == .ingest, grid.selectedFiles == [moved] else { throw Failure("Review new photos") }
    library.cancelPresentation()
    library.locateFolder(watched)
    guard library.sheet == .findOriginals, library.locatingFolder == watched, !library.reviewingMoves else {
        throw Failure("Locate Folder opened the wrong review")
    }
    library.cancelPresentation()
    guard library.locatingFolder == nil, try catalogue.trackedFolders() == [watched] else {
        throw Failure("Cancelling Locate Folder changed the watch")
    }
    library.possibleMoves = [master]
    library.reviewMoves()
    guard library.sheet == .findOriginals, library.reviewingMoves, library.reviewAdditions.isEmpty else {
        throw Failure("Review possible moves")
    }
    library.cancelPresentation()
    guard !library.reviewingMoves, library.selected == initialSelection, !undo.canUndo else {
        throw Failure("Cancelled folder review changed the workspace")
    }
    library.showOriginalIssues([missing: .offline, other.url: .changed])
    library.scope = .unavailable
    guard library.unavailableCount == 3, library.visible.map(\.id) == [master.id, copy.id, other.id],
          library.issue(for: copy) == .offline, library.issue(for: duplicate) == nil, !undo.canUndo else {
        throw Failure("Unavailable filter lost family identity")
    }
    let before = [copy, other].map(library.revision)
    library.showOriginalIssues([missing: .offline])
    guard library.revision(for: copy) == before[0], library.revision(for: other) != before[1] else {
        throw Failure("Only a returning original should redraw its previews")
    }
    library.scope = .album("Set")
    library.select(copy, modifiers: .command)
    undo.groupsByEvent = false
    func edit(_ ids: Set<String>, _ action: @escaping (inout Photo) -> Void) {
        undo.beginUndoGrouping()
        library.change(ids, action)
        undo.endUndoGrouping()
    }
    edit([other.id]) { $0.rating = 5 }
    edit([master.id, copy.id, duplicate.id]) { $0.albums.insert("Batch") }
    edit([master.id]) { TimeCorrection.shift(seconds: 60).apply(to: &$0) }
    edit([copy.id]) { $0.edits.exposure = 1 }
    library.scope = .unavailable
    let family = try catalogue.relink(copy, to: moved)
    library.applyRelinks([missing: family])
    guard library.unavailableCount == 0, library.scope == .all, undo.canUndo, library.selected == Set(family.map(\.id)),
          library.selection.count == 2, library.selection.allSatisfy({ $0.url == moved }),
          let active = library.active, active.virtualCopy == "proof", active.edits.exposure == 1,
          library.history[active.id] == [Edits()], library.history[copy.id] == nil else {
        throw Failure("Stale workspace after relink")
    }

    // A different row with identical bytes now occupies the master's first path.
    try data.write(to: missing)
    library.applyRelinks([duplicate.url: try catalogue.relink(duplicate, to: missing)])
    library.ordering = .rating
    undo.undo()
    guard undo.canRedo, library.active?.edits.exposure == 0 else { throw Failure("Undo after first move") }
    try FileManager.default.moveItem(at: moved, to: final)
    let wrong = root.appending(path: "wrong.dng")
    try Data("mismatched bytes".utf8).write(to: wrong)
    guard (try? catalogue.relink(active, to: wrong)) == nil, undo.canUndo, undo.canRedo else {
        throw Failure("Failed move changed the catalogue or history")
    }
    library.applyRelinks([moved: try catalogue.relink(active, to: final)])

    // Check both memory and SQLite after each operation. A stale snapshot can
    // otherwise appear to work until the next launch or recreate a missing row.
    func check(_ step: Int) throws {
        let batch = step >= 2
        for rows in [library.photos, try catalogue.load()] {
            guard library.error == nil, rows.map(\.url) == [final, final, missing, other.url],
                  rows.map(\.virtualCopy) == [nil, "proof", nil, nil],
                  rows.map(\.rating) == [0, 0, 2, step >= 1 ? 5 : 0],
                  rows.map({ $0.albums.contains("Batch") }) == [batch, batch, batch, false],
                  rows.map(\.displayCapture) == [step >= 3 ? "2026:04:20 05:13:09" : capture, capture, capture, capture],
                  rows.map(\.edits.exposure) == [0, step >= 4 ? 1 : 0, 0, 0],
                  library.current == rows[1].id, library.selected == [rows[0].id, rows[1].id]
            else { throw Failure("Relinked undo state at step \(step)") }
        }
    }
    try check(3)
    guard undo.canRedo else { throw Failure("Second move discarded pending redo") }
    undo.redo()
    try check(4)
    for step in (0..<4).reversed() { undo.undo(); try check(step) }
    guard !undo.canUndo else { throw Failure("Relink registered a path undo") }
    for step in 1...4 { undo.redo(); try check(step) }
    undo.undo()
    guard undo.canUndo, undo.canRedo else { throw Failure("Expected both histories before project switch") }

    // The batch transaction is exercised in FolderRecoveryChecks. Apply two
    // committed families together here with a virtual copy active and Redo pending.
    library.select(other, modifiers: .command)
    guard let proof = library.photos.first(where: { $0.virtualCopy == "proof" }) else {
        throw Failure("Missing proof before batch update")
    }
    library.current = proof.id
    let archive = root.appending(path: "archive.dng").resolvingSymlinksInPath()
    let extra = root.appending(path: "extra.dng").resolvingSymlinksInPath()
    try FileManager.default.moveItem(at: final, to: archive)
    try Data("other".utf8).write(to: extra)
    let history = library.history[proof.id]
    library.applyRelinks([final: try catalogue.relink(proof, to: archive),
                          other.url: try catalogue.relink(other, to: extra)])
    guard let activeCopy = library.active, activeCopy.url == archive, activeCopy.virtualCopy == "proof",
          library.selected == [archive.path, activeCopy.id, extra.path],
          history != nil, library.history[activeCopy.id] == history, library.history[proof.id] == nil else {
        throw Failure("Batch recovery lost selection or Develop history")
    }
    undo.redo()
    guard library.active?.edits.exposure == 1,
          try catalogue.load().map(\.url) == [archive, archive, missing, extra] else {
        throw Failure("Batch Redo restored stale paths")
    }
    undo.undo()

    let home = root.appending(path: "isolated")
    let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) }
        else { unsetenv("FLOWSTATE_HOME") }
    }
    let projects = Projects(library: library)
    library.scope = .folder(archive.deletingLastPathComponent().path)
    library.includeSubfolders = false
    if hasSession { library.heldPanel = "Basic" }
    projects.open(nil)
    guard library.heldPanel == nil else { throw Failure("Held eye escaped the project") }
    guard let next = projects.library, next.photos.isEmpty, !undo.canUndo, !undo.canRedo else {
        throw Failure("Relink history escaped the project")
    }
    guard next.scope == .all, next.includeSubfolders, next.folderRows.isEmpty, next.selected.isEmpty else {
        throw Failure("Folder browser state escaped the project")
    }
}

@MainActor private final class DragState {
    var curves = CurveEdits(), wheel = ColourControl(), finished = 0, returned = 0
}

/// Real mouse events on the curve, its handles and a colour wheel.
@MainActor private func checkPhotoDrags(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let catalogue = try Catalogue(at: root.appending(path: "PhotoDrags"))
    let photo = try workspacePhoto(root.appending(path: "drag.jpg"), bytes: Data([1]))
    try catalogue.save([photo])
    let lib = try Library(catalogue: catalogue)
    let state = DragState()
    let width = 284.0
    let curve = CurvePanel(value: Binding(get: { state.curves }, set: { state.curves = $0 }), lib: lib, photo: photo)
    let grade = GradeWheel(label: "Midtones", size: 120, showRail: false, control: Binding(get: { state.wheel }, set: { state.wheel = $0 }))

    func check(_ name: String, _ view: some View, _ spot: (CGSize) -> CGPoint, _ value: () -> [Double]) throws {
        state.finished = 0; state.returned = 0
        let host = NSHostingView(rootView: AnyView(view.frame(width: width).environment(lib)
            .environment(\.finishEdit) { state.finished += 1 }.environment(\.focusPhoto) { state.returned += 1 }))
        let size = host.fittingSize
        let window = PointerWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size), styleMask: .borderless,
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        func mouse(_ type: NSEvent.EventType, _ dx: Double, _ dy: Double) throws {
            let start = spot(size)
            window.mouse = host.convert(CGPoint(x: start.x + dx, y: start.y + dy), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: window.mouse, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { throw Failure("No mouse event") }
            window.sendEvent(event)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        let untouched = value()
        try mouse(.leftMouseDown, 0, 0)
        try mouse(.leftMouseDragged, 14, -14)
        guard lib.keyboard.drag != nil, value() != untouched else { throw Failure("\(name) drag does not hold the keyboard") }
        try mouse(.leftMouseUp, 14, -14)
        guard lib.keyboard.drag == nil, state.finished == 1, state.returned == 1 else { throw Failure("\(name) drag keeps the keyboard") }
        // What a change of photo does while the button is still down.
        try mouse(.leftMouseDown, 0, 0)
        try mouse(.leftMouseDragged, 8, -8)
        lib.keyboard.drag = nil
        let left = value()
        try mouse(.leftMouseDragged, 20, -20)
        try mouse(.leftMouseUp, 20, -20)
        guard value() == left, state.finished == 1, state.returned == 1 else { throw Failure("\(name) drag went on after the photo changed") }
        // Esc while the button is down.
        try mouse(.leftMouseDown, 0, 0)
        try mouse(.leftMouseDragged, 8, -8)
        lib.cancelSlider(holdingKeys: true)
        let cancelled = value()
        try mouse(.leftMouseDragged, 20, -20)
        guard lib.keyboard.drag != nil else { throw Failure("\(name) gives the keys back before the button comes up") }
        try mouse(.leftMouseUp, 20, -20)
        guard value() == cancelled, state.finished == 1, state.returned == 1 else { throw Failure("\(name) drag went on after Esc") }
        // And the next press works again.
        try mouse(.leftMouseDown, 0, 0)
        try mouse(.leftMouseUp, 0, 0)
        guard state.finished == 2, lib.keyboard.drag == nil else { throw Failure("\(name) is stuck after an interrupted drag") }
    }

    // Below the plot come the handles, a gap and four sliders.
    let below: Double = 4 * Double(SliderScale.row.label_height) + 5
    // Whole statements, since older compilers give up on the arithmetic inside a closure in a call.
    func plot(_ size: CGSize) -> CGPoint {
        let height = Double(size.height)
        let y = height - below - 17 - width / 2
        return CGPoint(x: width / 2 + 10, y: y)
    }
    func handles(_ size: CGSize) -> CGPoint {
        let height = Double(size.height)
        let y = height - below - 7
        return CGPoint(x: width / 2, y: y)
    }
    func wheel(_ size: CGSize) -> CGPoint {
        let y = Double(size.height) - 68
        return CGPoint(x: width / 2 + 5, y: y)
    }
    try check("Curve", curve, plot) { [state.curves.highlights, state.curves.lights, state.curves.darks, state.curves.shadows] }
    try check("Curve handle", curve, handles) { [state.curves.shadowSplit, state.curves.midtoneSplit, state.curves.highlightSplit] }
    try check("Colour wheel", grade, wheel) { [state.wheel.hue, state.wheel.saturation] }
    return true
}

/// Use the real workspace key monitor and key loop. This window never takes focus from another app.
@MainActor private func checkSliderKeys(_ root: URL) throws -> String {
    guard hasSession else { return "SKIP slider keys · no macOS GUI session" }
    _ = NSApplication.shared
    let catalogue = try Catalogue(at: root.appending(path: "SliderKeys"))
    let photos = try (0...2).map {
        try workspacePhoto(root.appending(path: "slider-\($0).jpg"), bytes: Data([UInt8($0)]), camera: $0 == 1 ? "XP5" : "")
    }
    try catalogue.save(photos)
    let lib = try Library(catalogue: catalogue)
    lib.send(.develop)
    let host = NSHostingView(rootView: Workspace(lib: lib, projects: Projects(library: lib), canvasShade: .constant(Style.canvasShade)))
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: 830), styleMask: .borderless,
                               backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderBack(nil)
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
    window.recalculateKeyViewLoop()
    func monitor(_ view: NSView) -> WorkspaceKeys.KeyView? {
        if let keys = view as? WorkspaceKeys.KeyView { return keys }
        for child in view.subviews {
            if let keys = monitor(child) { return keys }
        }
        return nil
    }
    guard let keys = monitor(host) else { throw Failure("No workspace key monitor") }
    func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { throw Failure("No key event") }
        if window.firstResponder is NSTextView || keys.handle?(event) != true { window.sendEvent(event) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        window.mouse = host.convert(point, to: nil)
        guard let event = NSEvent.mouseEvent(with: type, location: window.mouse, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { throw Failure("No mouse event") }
        window.sendEvent(event)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    // A field appears in the next update, later on a busy Mac.
    func editor(_ missing: String) throws -> NSTextView {
        for _ in 0..<100 where !(window.firstResponder is NSTextView) { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        guard let editor = window.firstResponder as? NSTextView else { throw Failure(missing) }
        return editor
    }
    let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
    var failures = [String]()
    // On the photo Tab and Shift-Tab hide panels, and the same key brings them back.
    let tab: [(key: String, flags: NSEvent.ModifierFlags)] = [("\u{19}", .shift), ("\t", [])]
    func panels() -> [Bool] { [lib.workspace.sidebar, lib.workspace.inspector, lib.workspace.header, lib.workspace.strip] }
    let shown = [true, true, true, true]
    func hides(_ step: String, _ flags: NSEvent.ModifierFlags = []) throws {
        for (key, shift) in tab {
            try press(48, key, flags.union(shift))
            let hidden = panels()
            try press(48, key, flags.union(shift))
            guard hidden == [false, false, shift.isEmpty, shift.isEmpty], panels() == shown else {
                throw Failure("\(shift.isEmpty ? "Tab" : "Shift-Tab") \(step) shows \(hidden), then \(panels())")
            }
        }
    }
    func toPhoto() {
        lib.send(.grid)
        lib.send(.develop)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    lib.keyboard.reachesAll = { false }
    toPhoto()
    try hides("on the photo")
    try hides("with Option on the photo", .option)
    for (key, shift) in tab {
        toPhoto()
        lib.keyboard.reachesAll = { true }
        try hides("with Option and Keyboard navigation", .option)
        try press(48, key, shift)
        // A control has the keyboard now, so Tab moves on without the setting too.
        lib.keyboard.reachesAll = { false }
        let left = panels()
        try press(48, key, shift)
        guard left == shown, panels() == shown else { throw Failure("\(shift.isEmpty ? "Tab" : "Shift-Tab") did not leave the photo") }
    }

    // Tab goes round in circles before macOS 26, as the README says.
    guard #available(macOS 26, *) else {
        return "PASS Tab hides panels\nKNOWN PROBLEM on this macOS: Tab does not reach every slider. The other slider keys were not checked."
    }

    // Find Exposure by its effect. Back on the photo Tab hides the panels, which ends the lap.
    var stops = 0, sliders = 0
    while stops < 200, panels() == shown {
        let before = lib.active?.edits
        try press(126, "\u{f700}", arrow)
        if lib.active?.edits.exposure != 0 { break }
        stops += 1
        if lib.active?.edits != before { sliders += 1 }
        try press(48, "\t")
    }
    guard lib.current == photos[0].id, lib.active?.edits.exposure == 0.1 else {
        throw Failure("Tab did not reach Exposure. Exposure \(lib.active?.edits.exposure ?? .nan), \(stops) stops, \(sliders) sliders, panels \(panels())")
    }
    let reached = lib.active?.edits
    try press(48, "\u{19}", .shift)
    try press(126, "\u{f700}", arrow)
    guard lib.active?.edits != reached, lib.active?.edits.exposure == 0.1 else { throw Failure("Shift-Tab did not go back from Exposure") }
    try press(125, "\u{f701}", arrow)
    try press(48, "\t")
    try press(125, "\u{f701}", arrow)
    guard lib.active?.edits.exposure == 0 else { throw Failure("Tab did not return to Exposure") }
    // Temp, Tint and Exposure lead the panel.
    func focusable(_ view: NSView) -> [CGRect] {
        (view.acceptsFirstResponder ? [view.convert(view.bounds, to: host)] : []) + view.subviews.flatMap(focusable)
    }
    let rows = focusable(host).filter { $0.minX > host.bounds.midX && $0.width > 200 && $0.height < 30 }.sorted { $0.minY < $1.minY }
    guard rows.count > 2 else { throw Failure("No sliders to focus") }
    let frame = rows[2]
    // Option-Tab hides the focused slider too, so the photo takes the keyboard.
    try hides("with Option on a slider", .option)
    try hides("after Option-Tab on a slider")
    let row = SliderScale.row
    let thumb = CGPoint(x: frame.midX + (row.label_width - row.field_width) / 2, y: frame.midY)
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseUp, thumb)
    try press(126, "\u{f700}", arrow)
    if lib.active?.edits.exposure != 0.1 || lib.draft != nil { failures.append("Thumb click lost keyboard adjustment") }
    try press(49, " ")
    guard lib.workspace.zoom else { throw Failure("Space did not zoom with a focused slider") }
    let edited = lib.photos.map(\.edits)
    try press(35, "P", .shift)
    try press(124, "\u{f703}", arrow)
    guard lib.photos[0].flag == .pick, lib.current == photos[2].id, lib.photos.map(\.edits) == edited else {
        throw Failure("Arrow edited another photo after Shift-P")
    }

    // Start with canvas focus. A key must neither navigate nor nudge the slider during a drag.
    lib.select(photos[0])
    lib.selected = [photos[0].id, photos[1].id]
    lib.autoSync = true
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    let moved = CGPoint(x: thumb.x + 20, y: thumb.y)
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseDragged, moved)
    guard let draft = lib.draft, draft.id == photos[0].id, draft.edits.exposure != edited[0].exposure else {
        throw Failure("Exposure drag did not start")
    }
    try press(124, "\u{f703}", arrow)
    try press(23, "5")
    if lib.current != photos[0].id || lib.draft?.edits != draft.edits || lib.photos.contains(where: { $0.rating != 0 }) {
        failures.append("Photo keys interrupted the drag")
    }
    // Another source can still change the photo. Keep both selected for Auto Sync.
    lib.current = photos[1].id
    lib.selected = [photos[0].id, photos[1].id]
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    let end = CGPoint(x: moved.x + 12, y: moved.y)
    try mouse(.leftMouseDragged, end)
    let resumed = lib.draft != nil
    try mouse(.leftMouseUp, end)
    if resumed || lib.draft != nil || lib.photos.map(\.edits) != edited { failures.append("Drag crossed photos with Auto Sync") }

    // A fresh drag still commits to the pair and releases the arrows.
    try mouse(.leftMouseDown, thumb)
    try mouse(.leftMouseDragged, moved)
    try mouse(.leftMouseUp, CGPoint(x: host.bounds.maxX + 8, y: moved.y))
    let synced = lib.photos.map(\.edits)
    try press(124, "\u{f703}", arrow)
    if synced[0].exposure == edited[0].exposure || synced[1].exposure == edited[1].exposure ||
        synced[2] != edited[2] || lib.current != photos[2].id || lib.photos.map(\.edits) != synced {
        failures.append("Auto Sync or Right after release")
    }

    let interruptions: [(String, () throws -> Void)] = [
        ("Escape", {
            try press(53, "\u{1b}")
            try press(23, "5")
        }),
        ("sheet", { lib.sheet = .statistics }),
        ("deactivation", {
            window.key = false
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        }),
        ("slider removal", { lib.send(.grid) })
    ]
    for (name, interrupt) in interruptions {
        lib.select(photos[0])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let before = lib.photos.map(\.edits)
        let rating = lib.photos[0].rating
        try mouse(.leftMouseDown, thumb)
        try mouse(.leftMouseDragged, moved)
        guard let preview = lib.draft, preview.edits != before[0] else { throw Failure("No draft before \(name)") }
        try press(6, "z", .command)
        guard lib.draft?.edits == preview.edits, lib.photos.map(\.edits) == before else { throw Failure("Undo interrupted drag") }
        try interrupt()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let cancelled = lib.draft == nil
        try mouse(.leftMouseDragged, end)
        try mouse(.leftMouseUp, end)
        window.key = true
        if lib.presenting { lib.cancelPresentation() }
        if !lib.develop { lib.send(.develop) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        try press(124, "\u{f703}", arrow)
        if !cancelled || lib.draft != nil || lib.photos.map(\.edits) != before || lib.current != photos[1].id || lib.photos[0].rating != rating {
            failures.append("Unfinished drag or lost navigation after \(name)")
        }
    }

    // An entry that resigns to the window should leave the photo ready for Space.
    let number = CGPoint(x: frame.maxX - 18, y: frame.midY)
    try mouse(.leftMouseDown, number)
    try mouse(.leftMouseUp, number)
    _ = try editor("No numeric entry")
    window.makeFirstResponder(nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    lib.select(photos[2])
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    let zoom = lib.workspace.zoom
    try press(49, " ")
    if lib.workspace.zoom == zoom { failures.append("Lost Space after numeric entry") }

    // A typed number belongs to the photos it was typed for, whatever is chosen before Return.
    for sync in [false, true] {
        lib.select(photos[0])
        if sync { lib.selected = [photos[0].id, photos[1].id] }
        lib.autoSync = sync
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let before = lib.photos.map(\.edits.exposure), typed = sync ? 2.5 : 1.5
        try mouse(.leftMouseDown, number)
        try mouse(.leftMouseUp, number)
        let editor = try editor("No numeric entry")
        editor.insertText(String(typed), replacementRange: editor.selectedRange())
        // An import that adds photos meanwhile leaves the typing alone.
        lib.refresh()
        guard window.firstResponder === editor else { throw Failure("A refresh ends the numeric entry") }
        lib.select(photos[2])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        try press(36, "\r")
        let after = lib.photos.map(\.edits.exposure)
        if after != [typed, sync ? typed : before[1], before[2]] || lib.current != photos[2].id || lib.selected != [photos[2].id] {
            failures.append("Typed number with Auto Sync \(sync ? "on" : "off") went from \(before) to \(after)")
        }
    }

    let layout = WorkspaceLayout(size: host.bounds.size, leftVisible: true, rightVisible: true)
    // Search lives in the Library, below the navigator and its heading.
    lib.send(.grid)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    let search = CGPoint(x: layout.left / 2, y: layout.header + Style.headerHeight + layout.navigator + Style.groupGap + 12)
    try mouse(.leftMouseDown, search)
    try mouse(.leftMouseUp, search)
    _ = try editor("Search did not start")
    try press(7, "x")
    guard lib.current == photos[1].id, lib.filter.search == "x" else { throw Failure("Search did not exclude the active photo") }
    let match = lib.active
    try press(35, "p")
    try press(23, "5")
    if lib.filter.search != "xp5" || lib.active?.flag != match?.flag || lib.active?.rating != match?.rating {
        failures.append("Search typed a flag or rating")
    }
    try press(7, "x")
    try press(35, "p")
    if lib.current != nil || lib.develop || lib.filter.search != "xp5xp" || !(window.firstResponder is NSTextView) {
        failures.append("Search lost focus on the last match")
    }
    try press(48, "\t")
    if panels() != shown { failures.append("Tab in Search hides panels") }
    if !failures.isEmpty { throw Failure(failures.joined(separator: ", ")) }
    return "PASS live search, typed numbers, slider focus, Space, culling and interrupted Auto Sync drags"
}

/// Sample both ends of the caption, including the frame number which has its own ink.
@MainActor private func checkFilmstrip(_ root: URL, ratio: (Color, Color) -> Double) throws {
    var photo = try workspacePhoto(root.appending(path: "rated.jpg"), bytes: Data())
    photo.rating = 5
    // The reject mark as drawn, on the mount and beside it.
    var rejected = photo
    (rejected.flag, rejected.rating) = (.reject, 0)
    for (current, surface) in [(true, Color.mount), (false, .selected)] {
        let cell = FilmstripCell(engine: Imaging(previews: root), photo: rejected, issue: nil, number: 8, current: current, selected: true, side: 100, originalRevision: 0)
        let renderer = ImageRenderer(content: cell.background(Color.well))
        renderer.scale = 3
        guard let image = renderer.cgImage else { throw Failure("No filmstrip image") }
        let pixels = NSBitmapImageRep(cgImage: image)
        var best = 0.0
        for y in (image.height - 54)..<image.height {
            for x in 0..<image.width {
                guard let ink = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), ink.redComponent > ink.greenComponent + 0.15 else { continue }
                best = max(best, ratio(Color(nsColor: ink), surface))
            }
        }
        guard best >= 3 else { throw Failure(String(format: "Reject mark at %.2f to 1", best)) }
    }
    let viewer = Imaging(previews: root)
    for (current, selected, surface) in [(true, true, Color.mount), (false, true, .selected), (false, false, .well)] {
        for export in [nil, ExportMark.waiting, .unfinished] {
            let cell = FilmstripCell(engine: viewer, photo: photo, issue: nil, number: 88, current: current, selected: selected,
                                     side: 100, originalRevision: 0, export: export)
            let renderer = ImageRenderer(content: cell.background(Color.well))
            renderer.scale = 3
            guard let image = renderer.cgImage else { throw Failure("No filmstrip image") }
            let pixels = NSBitmapImageRep(cgImage: image)
            let half = image.width / 2
            caption: for start in [0, half] {
                for y in (image.height - Int(18 * renderer.scale))..<image.height {
                    for x in start..<(start + half) {
                        if let ink = pixels.colorAt(x: x, y: y), ratio(Color(nsColor: ink), surface) >= 4.5 { continue caption }
                    }
                }
                throw Failure("Filmstrip text contrast below 4.5 to 1")
            }
        }
    }
}

/// Compare with the shared plate under the Mac's actual Reduce Transparency setting.
@MainActor private func checkProfilePlates(_ root: URL) throws {
    func opacity(_ content: some View, inset: Int = 0) throws -> CGFloat {
        guard let image = ImageRenderer(content: content).cgImage,
              image.width > inset, image.height > inset,
              let corner = NSBitmapImageRep(cgImage: image).colorAt(x: inset, y: inset) else { throw Failure("No profile plate") }
        return corner.alphaComponent
    }
    let catalogue = try Catalogue(at: root.appending(path: "ProfilePlate"))
    var photo = try workspacePhoto(root.appending(path: "offline.dng"), bytes: Data())
    photo.edits.profile = .adobeColor
    try catalogue.save([photo])
    let lib = try Library(catalogue: catalogue)
    lib.send(.develop)
    let load = Task { await lib.prepareEngine() }
    defer { load.cancel() }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    let plate = try opacity(Color.clear.frame(width: 8, height: 8).photoPlate())
    guard try opacity(EngineNote(lib: lib), inset: 9) == plate, try opacity(FrameView.profileBadge) == plate else {
        throw Failure("Profile notice or badge ignores the photo plate")
    }
}

@MainActor private func checkPresetReach(_ root: URL) throws -> Bool {
    let file = root.appending(path: "Reach.xmp")
    try Data(#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Exposure2012="+1.00"/></rdf:RDF></x:xmpmeta>"#.utf8).write(to: file)
    guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("No preset") }
    let catalogue = try Catalogue(at: root.appending(path: "Reach"))
    let photos = try (0...2).map { try workspacePhoto(root.appending(path: "reach-\($0).jpg"), bytes: Data([UInt8($0)])) }
    try catalogue.save(photos)
    for sync in [false, true] {
        let lib = try Library(catalogue: catalogue)
        let undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        lib.send(.develop)
        lib.select(photos[0])
        lib.selected = Set(photos[0...1].map(\.id))
        lib.autoSync = sync
        func apply(_ targets: Set<String>?, _ expected: [Double], _ name: String) throws {
            undo.beginUndoGrouping()
            lib.apply(preset, to: targets)
            undo.endUndoGrouping()
            guard lib.photos.map(\.edits.exposure) == expected else { throw Failure("\(name) with Auto Sync \(sync ? "on" : "off") changed \(lib.photos.map(\.edits.exposure))") }
            guard lib.inUse(preset) else { throw Failure("The row of a preset in use is dark") }
            undo.undo()
            guard lib.photos.allSatisfy({ $0.edits.exposure == 0 }), !lib.inUse(preset) else { throw Failure("The row stays lit after Undo") }
            undo.redo()
            guard lib.inUse(preset) else { throw Failure("The row stays dark after Redo") }
            undo.undo()
            guard let photo = lib.active else { throw Failure("No photo") }
            var edits = photo.edits
            edits.exposure = 0.3
            undo.beginUndoGrouping()
            lib.commit(photo, edits)
            undo.endUndoGrouping()
            guard !lib.inUse(preset) else { throw Failure("A slider lights the row of an undone preset") }
            undo.undo()
        }
        try apply([photos[0].id], [1, 0, 0], "Apply to This Photo")
        try apply(lib.selected, [1, 1, 0], "Apply to 2 Photos")
        try apply(nil, sync ? [1, 1, 0] : [1, 0, 0], "A click")
    }
    return true
}

private func checkImportSafety() throws -> Bool {
    // A stick, a card, a card that says nothing about itself, and an external drive or a folder on this Mac.
    guard CardImport.leaves(removable: true, camera: false), CardImport.leaves(removable: true, camera: true),
          CardImport.leaves(removable: false, camera: true), !CardImport.leaves(removable: false, camera: false),
          CardImport.removable(containing: FileManager.default.temporaryDirectory) == nil else { throw Failure("Which media leave the Mac") }
    var mode = ImportMode()
    mode.open(removable: true)
    guard mode.copy, !mode.staysOnCard else { throw Failure("A card does not start on Copy") }
    mode.choose(copy: false)
    guard mode.staysOnCard else { throw Failure("Add on a card does not say that the photos stay there") }
    mode.open(removable: true)
    guard mode.copy else { throw Failure("Add on one card carries over to the next") }
    mode.choose(copy: false)
    mode.open(removable: true, review: true)
    guard mode.copy else { throw Failure("Reviewing a tracked folder on a card does not start on Copy") }
    mode.open(removable: false, review: true)
    guard !mode.copy, !mode.staysOnCard else { throw Failure("Reviewing a tracked folder on this Mac does not start on Add") }
    let shoot = URL(filePath: "/Shoots/Harbour", directoryHint: .isDirectory)
    for (receipt, text) in [
        (ImportReceipt(added: 12, folder: nil, cancelled: false), "12 photos added. The files stay where they are."),
        (ImportReceipt(added: 1, folder: nil, cancelled: false), "1 photo added. The file stays where it is."),
        (ImportReceipt(added: 12, folder: shoot, cancelled: false), "12 photos copied to Harbour."),
        (ImportReceipt(added: 5, skipped: 1, failed: 2, folder: shoot, cancelled: true),
         "Cancelled. 5 photos copied to Harbour. 1 photo already in the catalogue. 2 photos failed."),
        (ImportReceipt(folder: nil, cancelled: true), "Cancelled. No photos added.")
    ] where receipt.text != text { throw Failure("Import says \(receipt.text)") }
    let card = URL(filePath: "/Volumes/EOS", directoryHint: .isDirectory)
    let files = ["/Volumes/EOS/DCIM/1.jpg", "/Volumes/EOS/DCIM/2.jpg", "/Volumes/EOS 2/3.jpg", "/Pictures/4.jpg"].map { URL(filePath: $0) }
    let added = ImportReceipt.disconnected(card, (files, false)), copied = ImportReceipt.disconnected(card, (files, true))
    guard added.contains("2 photos added so far. The files are still on the card") else { throw Failure("After a card and a disk it says \(added)") }
    guard copied.contains("4 photos copied"), !ImportReceipt.disconnected(card, ([files[3]], false)).contains("so far"),
          !ImportReceipt.disconnected(card, nil).contains("so far") else { throw Failure("What a disconnected card says") }
    return true
}

@MainActor private func checkDialogueTargets(_ root: URL) throws -> Bool {
    let shoot = root.appending(path: "Dialogue"), nested = shoot.appending(path: "Nested")
    var top = try workspacePhoto(shoot.appending(path: "top.jpg"), bytes: Data([1])), below = try workspacePhoto(nested.appending(path: "below.jpg"), bytes: Data([2]))
    (top.photographer, below.photographer) = ("Sam", "Alex")
    let catalogue = try Catalogue(at: root.appending(path: "Dialogues"))
    try catalogue.save([top, below])
    let lib = try Library(catalogue: catalogue)
    guard let place = lib.folderRows.first(where: { $0.path.hasSuffix("/Dialogue") })?.path ?? lib.folderRows.first?.path else { throw Failure("No folder") }
    lib.scope = .folder(place)
    lib.select(below)
    lib.sheet = .credit
    let dialogue = hasSession ? try SpokenView(Dialog(lib: lib, sheet: .credit), size: CGSize(width: 700, height: 500)) : nil
    defer { dialogue?.close() }
    lib.showSubfolders(false)
    guard lib.includeSubfolders, lib.current == below.id else { throw Failure("Show Photos in Subfolders works behind a dialogue") }
    // Something else changes what is on show, such as an import that finishes.
    lib.includeSubfolders = false
    guard lib.current == top.id else { throw Failure("The selection did not move") }
    guard lib.sheetSelection.map(\.id) == [below.id], lib.sheetSource?.id == below.id else { throw Failure("The dialogue took over another photo") }
    if let dialogue, !dialogue.texts.contains("1 photo") { throw Failure("The dialogue does not count its photos: \(dialogue.texts)") }
    if let dialogue { try dialogue.press("Save") } else { lib.sheet = nil }
    guard lib.sheet == nil, lib.photos.map(\.photographer) == ["Sam", "Alex"] else { throw Failure("The credit went to \(lib.photos.map(\.photographer))") }
    // Renaming touches the collection, not the selection.
    if hasSession {
        lib.scope = .album("Set")
        lib.sheet = .rename
        let rename = try SpokenView(Dialog(lib: lib, sheet: .rename), size: CGSize(width: 700, height: 500))
        defer { rename.close() }
        guard rename.contains("Save"), !rename.texts.contains(where: { $0.hasSuffix(" photos") }) else { throw Failure("Rename counts photos: \(rename.texts)") }
        lib.sheet = nil
        lib.scope = .folder(place)
    }
    lib.showSubfolders(true)
    guard lib.includeSubfolders, lib.sheetSelection.isEmpty else { throw Failure("Show Photos in Subfolders after the dialogue") }
    return true
}

@MainActor private func checkCreditFilter(_ root: URL) throws -> Bool {
    let catalogue = try Catalogue(at: root.appending(path: "Credits"))
    var named = try workspacePhoto(root.appending(path: "credit-a.jpg"), bytes: Data([1]))
    var other = try workspacePhoto(root.appending(path: "credit-b.jpg"), bytes: Data([2]))
    try catalogue.save([named, other])
    guard try !Library(catalogue: catalogue).creditsDiffer else { throw Failure("A filter without any photographer") }
    named.photographer = "Alex"
    try catalogue.save([named, other])
    guard try Library(catalogue: catalogue).creditsDiffer else { throw Failure("No filter for one photographer and photos without a name") }
    other.photographer = "Alex"
    try catalogue.save([named, other])
    guard try !Library(catalogue: catalogue).creditsDiffer else { throw Failure("A filter with nothing to tell apart") }
    return true
}

@MainActor private func checkExportMarks(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Exports"), originals = root.appending(path: "Originals")
    for place in [folder, originals] { try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false) }
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 16, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else { throw Failure("No JPEG") }
    let photos = try ["one", "two"].map { try workspacePhoto(originals.appending(path: $0 + ".jpg"), bytes: jpeg, width: 24, height: 16) }
    try jpeg.write(to: photos[0].url)   // The other original is missing.
    let catalogue = try Catalogue(at: root.appending(path: "Marks"))
    try catalogue.save(photos)
    let lib = try Library(catalogue: catalogue)
    func finish() throws {
        for _ in 0..<200 where lib.job != nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        guard lib.job == nil else { throw Failure("Export did not end") }
        lib.error = nil
    }
    lib.selected = Set(photos.map(\.id))
    lib.export(to: folder, options: ExportOptions())
    try finish()
    guard lib.exporting == [photos[1].id: .unfinished] else { throw Failure("After a failure \(lib.exporting)") }
    lib.export(to: folder, options: ExportOptions())
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
    for _ in 0..<200 where lib.exporting.count < 2 && lib.job != nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.0005)) }
    lib.job?.cancel()
    try finish()
    guard !lib.exporting.isEmpty, lib.exporting.values.allSatisfy({ $0 == .unfinished }) else { throw Failure("After Cancel \(lib.exporting)") }

    // One photo, two files. The RAW copy succeeds and the JPEG cannot be rendered.
    let raw = try workspacePhoto(originals.appending(path: "three.dng"), bytes: Data([1, 2, 3]))
    try Data([1, 2, 3]).write(to: raw.url)
    let both = try Library(catalogue: { let store = try Catalogue(at: root.appending(path: "Both")); try store.save([raw]); return store }())
    both.selected = [raw.id]
    var options = ExportOptions()
    options.format = .both
    both.export(to: folder, options: options)
    for _ in 0..<200 where both.job != nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    guard FileManager.default.fileExists(atPath: folder.appending(path: "three.dng").path), both.exporting == [raw.id: .unfinished] else {
        throw Failure("A RAW copy hides the JPEG that failed: \(both.exporting) \(both.status)")
    }

    // Waiting and rejected are both dim. They must not look the same.
    func draw(_ flag: Flag, _ mark: ExportMark?) throws -> [UInt8] {
        var photo = photos[0]
        photo.flag = flag
        let renderer = ImageRenderer(content: FilmstripCell(engine: lib.viewer, photo: photo, issue: nil, number: 1, current: false, selected: false,
                                                            side: 100, originalRevision: 0, export: mark).background(Color.well))
        guard let image = renderer.cgImage else { throw Failure("No filmstrip image") }
        let bitmap = NSBitmapImageRep(cgImage: image)
        return (20..<60).flatMap { y in (30..<70).map { x in UInt8((bitmap.colorAt(x: x, y: y)?.brightnessComponent ?? 0) * 255) } }
    }
    guard try draw(.none, .waiting) != draw(.reject, nil), try draw(.none, .waiting) != draw(.none, nil) else { throw Failure("Waiting looks like rejected") }
    return true
}

/// The right panel as VoiceOver meets it.
@MainActor private func checkPanelMemory(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let catalogue = try Catalogue(at: root.appending(path: "Memory"))
    var photo = try workspacePhoto(root.appending(path: "memory.jpg"), bytes: Data([1]))
    photo.edits.exposure = 1
    try catalogue.save([photo])
    let lib = try Library(catalogue: catalogue)
    lib.send(.develop)
    let panel = try SpokenView(PanelHost(lib: lib).environment(lib), size: CGSize(width: 300, height: 1600))
    defer { panel.close() }
    func sees(_ label: String) -> Bool { panel.contains(label) }
    try panel.press("Colour Mixer")
    guard sees("Hue"), sees("Aqua") else { throw Failure("Colour Mixer did not open: \(panel.labels)") }
    try panel.press("Luminance")
    guard panel.isSelected("Luminance") else { throw Failure("Luminance was not chosen") }
    try panel.press("Colour Grading")
    try panel.press("Global")
    try panel.press("Basic")
    guard !sees("Exposure") else { throw Failure("Basic did not close") }
    func remembered(_ when: String) throws {
        guard !sees("Exposure"), panel.isSelected("Luminance"), !panel.isSelected("Three-way"), sees("Three-way") else { throw Failure("Panels forgotten after \(when)") }
    }
    lib.send(.crop)
    panel.settle()
    guard !sees("Colour Mixer") else { throw Failure("Crop did not open") }
    lib.send(.crop)
    panel.settle()
    try remembered("Crop")
    for title in ["Colour Mixer", "Colour Grading"] { try panel.press(title); try panel.press(title) }
    try remembered("folding")

    try panel.press("Preview without Basic")
    guard lib.heldPanel == "Basic", sees("Preview without Basic") else { throw Failure("The eye does nothing for VoiceOver") }
    // Whatever arrives next, the press lasts until the next one.
    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
        NSApp.sendEvent(event)
    }
    guard lib.heldPanel == "Basic" else { throw Failure("The eye closes by itself") }
    try panel.press("Preview without Basic")
    guard lib.heldPanel == nil else { throw Failure("A second press does not end the preview") }
    return true
}

private struct PanelHost: View {
    let lib: Library
    var body: some View { if let photo = lib.active { Inspector(lib: lib, photo: photo) } }
}

@MainActor private func checkTargets() throws -> Bool {
    guard hasSession else { return false }
    let row = try SpokenView(SidebarRow(title: "Row", open: false, action: {}).padding(.horizontal, Style.edge), size: CGSize(width: 186, height: 40))
    defer { row.close() }
    guard row.frame("Open Row").width >= 24 else { throw Failure("Chevron target \(row.frame("Open Row"))") }
    let key = try SpokenView(Button("Key") {}.buttonStyle(ToolButtonStyle(width: 19, height: 18, reach: 3)), size: CGSize(width: 60, height: 60))
    defer { key.close() }
    guard key.frame("Key").width >= 24, key.frame("Key").height >= 24 else { throw Failure("Clipping target \(key.frame("Key"))") }
    return true
}

/// Holds a view in a window that is never shown, so VoiceOver's own calls can be made on it.
@MainActor private final class SpokenView {
    private let window: NSWindow
    private let host: NSView

    init(_ view: some View, size: CGSize) throws {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view)
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // SwiftUI builds its accessibility tree only once somebody asks for it.
        NSApplication.shared.perform(Selector(("accessibilitySetValue:forAttribute:")), with: true, with: "AXEnhancedUserInterface")
        settle()
    }

    func close() { window.close() }
    func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3)) }

    // SwiftUI's elements answer these calls without declaring the protocol.
    private func all() -> [NSObject] {
        var found = [NSObject]()
        func collect(_ element: NSObject) {
            found.append(element)
            (read(element, "accessibilityChildren") as? [NSObject])?.forEach(collect)
        }
        collect(host)
        return found
    }

    private func read(_ element: NSObject, _ name: String) -> Any? {
        element.responds(to: Selector((name))) ? element.value(forKey: name) : nil
    }

    private func label(_ element: NSObject) -> String { read(element, "accessibilityLabel") as? String ?? "" }

    var labels: [String] { all().map(label).filter { !$0.isEmpty } }
    /// Plain text is a value, not a label.
    var texts: [String] { all().compactMap { read($0, "accessibilityValue") as? String } }
    func contains(_ name: String) -> Bool { all().contains { label($0) == name } }
    func frame(_ name: String) -> CGRect { all().first { label($0) == name }.flatMap { read($0, "accessibilityFrame") as? NSValue }?.rectValue ?? .zero }
    func isSelected(_ name: String) -> Bool {
        all().contains { label($0) == name && $0.responds(to: Selector(("isAccessibilitySelected"))) && $0.value(forKey: "accessibilitySelected") as? Bool == true }
    }
    func press(_ name: String) throws {
        let action = Selector(("accessibilityPerformPress"))
        guard let target = all().first(where: { label($0) == name && $0.responds(to: action) }), target.perform(action) != nil else {
            throw Failure("VoiceOver cannot press \(name)")
        }
        settle()
    }
}
