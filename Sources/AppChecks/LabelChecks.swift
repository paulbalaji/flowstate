import AppKit
@testable import Flowstate
import Grain
import GrainZig
import SwiftUI

/// VoiceOver gives the full string even when SwiftUI draws only a part of it.
/// Compare that string with the space it actually got in the window.
@MainActor func checkLabels(_ root: URL, appearance: WorkspaceAppearance) throws -> Bool {
    choose(appearance)
    defer { choose(nil) }
    let folder = root.appending(path: "Labels " + appearance.rawValue)
    let lib = try localLibrary(folder)
    let projects = Projects(library: lib)
    let screen = CGRect(x: -20000, y: -20000, width: 1024, height: 768)
    let window = BarWindow(contentRect: CGRect(origin: screen.origin, size: WorkspaceLayout.minimum),
                           styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    let view = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade)), in: window)
    defer { lib.stopMonitoring(); view.close() }
    window.setFrame(CGRect(origin: screen.origin, size: WorkspaceLayout.minimum), display: false)
    window.orderBack(nil)
    try waitFor("Presets did not finish loading") { !lib.scanning }
    var problems = [String]()
    func draw(_ scene: String, buttons: [String] = [], grid: Bool = false, loupe: Bool = false, panel: Bool = false) throws {
        try nextTurn("No layout for " + scene)
        let host = view.host
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("Cannot draw " + scene) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        // The row for omitted edits sits between the settings and the buttons.
        let footer = scene == Sheet.savePreset.rawValue ? view.frame("Cancel").maxY + 28 : nil
        var missing = Set(buttons)
        var sort = false
        var menus = [String: CGRect]()
        var visible = [(String, CGRect)]()
        func check(_ text: String, _ frame: CGRect, padding: CGFloat, font: NSFont) {
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            let large = scene == "Projects" || scene == Sheet.statistics.rawValue && text.first?.isNumber == true
            if frame.width + 1 < width + padding || frame.height > (large ? 36 : 26) {
                problems.append("\(scene) “\(text)” needs \(ceil(width + padding)) pt on one line, got \(frame.size)")
            }
        }
        for item in view.all() {
            guard let role = view.read(item, "accessibilityRole") as? String,
                  let frame = (view.read(item, "accessibilityFrame") as? NSValue)?.rectValue else { continue }
            let label = view.label(item)
            if role == "AXCheckBox", let footer, frame.minY < footer {
                problems.append("Save Preset clips " + label)
            }
            if role == "AXButton", missing.remove(label) != nil {
                let font = NSFont.systemFont(ofSize: Style.body, weight: panel ? .medium : .regular)
                check(label, frame, padding: grid || loupe ? 0 : panel ? 16 : 22, font: font)
                if !window.frame.contains(frame) { problems.append("\(scene) cuts off \(label) \(window.convertFromScreen(frame))") }
            }
            guard role == "AXStaticText", let text = view.read(item, "accessibilityValue") as? String else { continue }
            // SwiftUI can expose a menu as its spoken title and all its actions
            // superimposed in one group. Only the menu itself is on screen.
            if view.read(item, "accessibilityIdentifier") as? String == "maskMenuTitle",
               let parent = view.read(item, "accessibilityParent") as? NSObject,
               view.read(parent, "accessibilityRole") as? String == "AXGroup" {
                menus[text] = view.frame(of: parent)
                continue
            }
            if lib.dialogue != nil || lib.asking {
                let shown = frame.intersection(window.frame)
                if !shown.isEmpty && !text.isEmpty {
                    for (other, area) in visible where !area.intersection(shown).isEmpty {
                        problems.append("\(scene) overlaps “\(text)” and “\(other)”")
                    }
                    visible.append((text, shown))
                }
            }
            if text == "Sort" { sort = true }
            // Paths can shorten in the middle. Sentences and summaries may wrap.
            if lib.replacement?.replacements.contains(text) != true, text != "Choose a folder on the left or drop one here",
               !text.contains("\n"), !text.contains("/"), !text.contains(". "), !text.hasSuffix("."), !text.contains(" · ") {
                check(text, frame, padding: 0, font: .systemFont(ofSize: text == "Sort" ? Style.body : Style.small))
            }
        }
        if scene == "Masks" {
            for combine in MaskCombine.allCases {
                let spoken = combine.selectionLabel
                // The word, 16 pt icon and 4 pt gap must fit the label.
                // Only the whole menu group includes the two 5 pt outer insets.
                let group = menus[spoken]
                check(combine.name, group ?? view.frame(spoken), padding: group == nil ? 20 : 30, font: .systemFont(ofSize: Style.small))
            }
        }
        if grid || loupe {
            if grid && !sort { missing.insert("Sort") }
            let layout = WorkspaceLayout(size: window.frame.size, leftVisible: true, rightVisible: true)
            for key in ["Grid", "Right panel", loupe ? "200%" : "Thumbnail size"] {
                let frame = window.convertFromScreen(view.frame(key))
                if frame.isEmpty || frame.minX < layout.left + appearance.frame.side || frame.maxX > window.frame.width - layout.right - appearance.frame.side {
                    problems.append("\(scene) clips \(key)")
                }
            }
        }
        if !missing.isEmpty { problems.append("\(scene) missing \(missing.sorted())") }
    }
    lib.selectAll()
    lib.show(.library)
    lib.personal = PersonalPresets(root: folder.appending(path: "Presets"))
    let xmp = #"<r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="0.2"/></r:RDF>"#
    let preset = try Preset(url: folder.appending(path: "Winter.xmp"), data: Data(xmp.utf8), source: SG_XMP)
    for size in [WorkspaceLayout.minimum, WorkspaceLayout.initialSize(available: screen.size), CGSize(width: 1100, height: 700)] {
        window.setContentSize(size)
        lib.presets = []
        try draw("Grid \(size.width)", buttons: ["Compare"], grid: true)
        lib.presets = [preset]
        try draw("Grid with Try \(size.width)", buttons: ["Try", "Compare"], grid: true)
        lib.send(.loupe)
        try draw("Loupe with Try \(size.width)", buttons: ["Try", "Compare", "Before", "Fit", "100%", "200%"], loupe: true)
        lib.send(.grid)
    }
    window.setContentSize(WorkspaceLayout.minimum)
    lib.show(.develop)
    try draw("Develop", buttons: ["Sync…", "Previous", "Reset"], panel: true)
    lib.change {
        $0.edits.masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","components":[{"id":"top","shape":{"linear":{"start":[0.5,0.1],"end":[0.5,0.55]}}}]}]}"#)
    }
    lib.send(.mask)
    try draw("Masks")
    guard let scroll = lib.keyboard.rows.allObjects.first(where: { $0.window === window })?.enclosingScrollView else {
        throw Failure("No scrolling mask controls")
    }
    let clip = scroll.contentView
    let bottom = window.convertToScreen(clip.convert(clip.bounds, to: nil)).minY
    for key in ["Masks, Amount", "Masks, Exposure", "Limit to", "Masks, Temp", "Masks, Tint", "Masks, Contrast"] {
        let frame = view.frame(key)
        if frame.isEmpty || frame.minY < bottom { problems.append("Masks clips " + key) }
    }
    let next = view.frame("Masks, Highlights")
    if next.minY < bottom && next.maxY > bottom + 2 { problems.append("Masks clips Highlights by \(bottom - next.minY)") }
    guard let histogram = view.labels.first(where: { $0.hasPrefix("Histogram,") }) else { throw Failure("No histogram in Masks") }
    try view.press(histogram)
    try waitFor("The histogram did not open") {
        view.all().contains { view.label($0) == histogram && view.read($0, "accessibilityValue") as? String == "Expanded" }
    }
    try nextTurn("No layout for the open histogram")
    view.host.layoutSubtreeIfNeeded()
    let edge = window.convertToScreen(clip.convert(clip.bounds, to: nil)).minY
    let limit = view.frame("Limit to")
    if limit.isEmpty || limit.minY < edge { problems.append("Masks clips Limit to by \(edge - limit.minY) with the histogram open") }
    try view.press(histogram)
    lib.send(.finishTool)
    for sheet in Sheet.allCases {
        lib.sheet = sheet
        switch sheet {
        case .ingest:
            guard let draft = lib.importDraft else { throw Failure("No import") }
            draft.roots = [folder]
            draft.source = folder
            draft.importing.choose(copy: true)
            draft.second = folder.appending(path: "Second drive/Glacier backup")
            try draw("Import", buttons: ["Second copy…"])
        case .export:
            try draw("Export", buttons: ["Save as…"])
        case .savePreset, .copySettings, .syncSettings:
            try draw(sheet.rawValue, buttons: ["Check all", "Check none", "Modified", "Cancel"])
        case .statistics:
            try draw(sheet.rawValue, buttons: ["Done"])
        case .double:
            // It lives on the two photos it was opened with.
            lib.sheet = nil
            lib.selectAll()
            lib.beginDouble()
            try draw(sheet.rawValue, buttons: ["Cancel", "Merge"])
        default:
            try draw(sheet.rawValue, buttons: ["Cancel"])
        }
        lib.sheet = nil
    }
    let out = folder.appending(path: "Exports")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let stem = String(repeating: "A long filename ", count: 6) + "01"
    let pair = try ["dng", "jpg"].map { ext in
        var photo = try workspacePhoto(folder.appending(path: stem + "." + ext), bytes: Data([1]), camera: "Test Camera")
        photo.edits.exposure = 1
        return photo
    }
    for replacing in [false, true] {
        if replacing { try Data([2]).write(to: out.appending(path: stem + ".jpg")) }
        lib.replacement = try result("Paired export") {
            var options = ExportOptions()
            options.conflict = .replace
            return try await lib.worker.prepareExport(pair, project: pair, folder: out, options: options)
        }
        try draw("Paired export", buttons: ["Cancel", replacing ? "Replace" : "Export JPEGs"])
        guard view.texts.contains("RAW edits skipped for 1 photo"),
              view.texts.contains(where: { $0.hasPrefix("Both files have edits") }),
              !replacing || view.texts.contains(stem + ".jpg") else { throw Failure("Missing paired export warning") }
        lib.replacement = nil
    }
    lib.error = "Cannot read this photo."
    try draw("Error")
    lib.error = nil
    projects.showWall()
    try waitFor("No project list") { projects.showsWall }
    try draw("Projects", buttons: ["New Project…", "Open Project…"])
    guard problems.isEmpty else { throw Failure(appearance.rawValue + ": " + problems.joined(separator: "; ")) }
    return true
}

@MainActor func checkExportPrefix(_ root: URL) throws -> Bool {
    let lib = try localLibrary(root.appending(path: "Export prefix"))
    lib.show(.library)
    let stage = try Stage(lib, whole: true)
    defer { stage.close() }
    try nextTurn("No Library")
    try stage.sendKey(14, "e", [.command, .shift])
    stage.window.contentView?.layoutSubtreeIfNeeded()
    // Aim now. Looking up the field again after Export asks for the keyboard
    // would give SwiftUI a chance to finish moving focus before the click.
    try stage.aimField("Filename prefix")
    var click: Result<Void, Error>?
    DispatchQueue.main.async {
        click = Result {
            try stage.clickAimedField()
            try stage.sendKey(13, "w")
        }
    }
    try waitFor("No click in the prefix") { click != nil }
    try click?.get()
    try nextTurn("No redraw")
    stage.window.contentView?.layoutSubtreeIfNeeded()
    guard stage.typed == "w" else { throw Failure("Export lost the first letter or the cursor: \(stage.state)") }
    return true
}

/// Type before SwiftUI can give the new field a turn to take the keyboard.
@MainActor func checkExportName(_ root: URL) throws -> Bool {
    let lib = try localLibrary(root.appending(path: "Export name"))
    lib.show(.library)
    let stage = try Stage(lib, whole: true)
    defer { stage.close() }
    try stage.click("Export")
    try waitFor("No export presets") { stage.spoken.contains("Save as…") }
    try stage.click("Save as…")
    NSApp.sendEvent(try stage.keyEvent(17, "t"))
    NSApp.sendEvent(try stage.keyEvent(1, "s"))
    try waitFor("Export lost the first letters") { stage.typed == "ts" }
    NSApp.sendEvent(try stage.keyEvent(53, "\u{1B}"))
    try waitFor("Escape did not cancel just the name") { lib.page == .export && stage.spoken.contains("Save as…") }
    NSApp.sendEvent(try stage.keyEvent(53, "\u{1B}"))
    try waitFor("A second Escape did not close Export") { lib.page == .library }
    return true
}
