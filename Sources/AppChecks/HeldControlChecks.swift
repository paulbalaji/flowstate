@testable import Flowstate
import FlowstateCommand
import Grain
import GrainZig
import SwiftUI

/// How a drag can end while the button is still down.
private enum Ending: String, CaseIterable {
    case release, sync, escape, undo, focus, photo, drive, quit, copy, export
    /// The button comes up without a word to the window: after Quit and Keep Exporting, or for any other reason.
    case stay, lost
    /// The rule for every control. The others call the drag off.
    var keeps: Bool { ![.escape, .undo, .focus].contains(self) }
}

/// Each number in the edits with the path that leads to it. Glows and masks go by what Auto Sync knows them by, not by their place in the list.
private func leaves(_ edits: Edits) throws -> [String: String] {
    var found = [String: String]()
    func walk(_ value: Any, _ path: String) {
        switch value {
        case let fields as [String: Any]:
            for (key, field) in fields { walk(field, path.isEmpty ? key : path + "." + key) }
        case let items as [Any]:
            for (i, item) in items.enumerated() {
                let fields = item as? [String: Any], name = fields?["style"] ?? fields?["id"]
                walk(item, path + "[" + (name.map { "\($0)" } ?? String(i)) + "]")
            }
        case let text as String where text.hasPrefix("{"):
            if let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) { walk(inner, path) } else { found[path] = text }
        default: found[path] = "\(value)"
        }
    }
    walk(try JSONSerialization.jsonObject(with: JSONEncoder().encode(edits)), "")
    return found
}

private func changes(_ before: Edits, _ after: Edits) throws -> [String: String] {
    let old = try leaves(before), new = try leaves(after)
    var found = [String: String]()
    for key in Set(old.keys).union(new.keys) where old[key] != new[key] { found[key] = new[key] ?? "none" }
    return found
}

/// Something the pointer can hold: a slider from the panels, or a drag on the photo, a curve or a wheel.
@MainActor private struct Control {
    let name: String
    let from, to: CGPoint
    var row: SliderRow.Place?
    /// Part of the panels, and not of a tool on the photo.
    var panel = true
    /// What the slider shows, for those that change a tool and not the photo.
    var value: () -> String = { "" }
    /// One step up or down with VoiceOver.
    var voice: ((_ up: Bool) -> Void)?
}

/// Without input there is nothing more to draw. A view that keeps changing itself keeps the Mac busy.
@MainActor private func rest(_ view: SpokenView, _ name: String, most: Int = .max) throws {
    let start = view.layouts()
    var last = -1, waits = 0
    while view.layouts() != last {
        last = view.layouts()
        waits += 1
        guard waits < 40 else { throw Failure("\(name) never comes to rest: \(last - start) layouts without input") }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    guard last - start <= most else { throw Failure("\(name) comes to rest only after \(last - start) layouts") }
    if waits > 4 { print("  \(name) comes to rest after \(last - start) layouts") }
}

/// Makes the window as high as it takes for the content to just miss fitting, with and without a scroll bar beside it.
@MainActor private func squeeze(_ view: SpokenView, _ scroll: NSScrollView, _ name: String) throws {
    guard let window = view.host.window, let content = scroll.documentView else { return }
    let size = window.frame.size
    for short in [8.0, -9] {
        let missing = content.frame.height - scroll.contentView.bounds.height - short
        window.setContentSize(CGSize(width: size.width, height: window.frame.height + missing))
        try rest(view, "\(name) in a window that is slightly too low")
    }
    window.setContentSize(size)
    try rest(view, name)
}

/// Whether scroll bars are permanent. AppKit only asks the settings when it starts.
@MainActor private enum ScrollBars {
    static var permanent = true
    static func set(_ permanent: Bool) {
        self.permanent = permanent
        let style: @convention(block) (AnyObject) -> Int = { _ in MainActor.assumeIsolated { (Self.permanent ? NSScroller.Style.legacy : .overlay).rawValue } }
        let method = class_getClassMethod(NSScroller.self, #selector(getter: NSScroller.preferredScrollerStyle))
        if let method { method_setImplementation(method, imp_implementationWithBlock(style)) }
        NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }
}

/// Where the table is and what has failed so far, so that a wait that never ends can say both.
@MainActor private final class Trail {
    var place = "opening the workspace", step = ""
    var failures = [String]()
}

@MainActor func checkHeldControls(_ root: URL, recipes: Bool = false) throws -> String {
    let trail = Trail()
    ScrollBars.set(true)
    do { return try holdEverything(root, trail, recipes: recipes) } catch {
        let place = trail.step.isEmpty ? trail.place : trail.place + ", " + trail.step
        throw Failure((["\(place): \(error.localizedDescription)"] + trail.failures).joined(separator: "\n"))
    }
}

/// Puts every slider the panels show, and the drags on the photo, through the same endings. The sliders come
/// from the panels, so a new one is part of this without being named here.
@MainActor private func holdEverything(_ root: URL, _ trail: Trail, recipes: Bool) throws -> String {
    guard hasSession else { return "SKIP held controls · no macOS GUI session" }
    let part = try part()
    let lib = try localLibrary(root.appending(path: "Held controls"), raw: true)
    lib.keyboard.inspectValues = recipes
    let projects = Projects(library: lib)
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1000, height: 1400), styleMask: .borderless,
                               backing: .buffered, defer: false)
    let spoken = try SpokenView(Workspace(lib: lib, projects: projects, canvasShade: .constant(Style.canvasShade)), in: window)
    window.orderBack(nil)
    defer { spoken.close() }
    try waitFor("No workspace key monitor") { lib.keyboard.view?.handle != nil }
    let first = lib.photos[0], second = lib.photos[1], raw = lib.photos[2], away = first.url.appendingPathExtension("away")
    let undo = UndoManager()

    func update() throws {
        try nextTurn("The workspace did not process the previous event")
        spoken.host.layoutSubtreeIfNeeded()
    }
    /// The key monitor first, then the menu, as in the app.
    func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], repeating: Bool = false, menu: () -> Void = {}) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: repeating, keyCode: code) else { throw Failure("No key event") }
        if try !window.handles(event, in: lib) {
            menu()
            window.sendEvent(event)
        }
        try update()
    }
    func undoKey(repeating: Bool = false) throws { try key(6, "z", .command, repeating: repeating) { undo.undo() } }
    func redoKey() throws { try key(6, "z", [.command, .shift]) { undo.redo() } }

    /// The view that draws the photo in Develop, once it has a picture, and the close-up too if that's open.
    func drawing() throws -> PhotoSurface {
        try waitFor("The photo was never drawn") { lib.developSurface?.ready != nil && closeUpDrawn() }
        guard let surface = lib.developSurface else { throw Failure("Nothing draws the photo") }
        return surface
    }
    func closeUpDrawn() -> Bool { !lib.inspecting || spoken.contains("Close-up, \(lib.active?.name ?? "")") }
    /// A new view starts empty, so an edit never gets one. While a drag is held, the photo and the close-up keep a picture too.
    func keeps(_ surface: PhotoSurface, held: Bool = true) throws {
        guard lib.developSurface === surface, surface.window === window else { throw Failure("the photo gets a new view and goes blank") }
        guard !held || surface.ready != nil else { throw Failure("the photo goes blank") }
        guard !held || closeUpDrawn() else { throw Failure("the close-up goes blank") }
    }

    // MARK: What there is to hold

    func sliders() throws -> [Control] {
        let elements: [(element: NSObject, frame: CGRect)] = spoken.all().compactMap { element in
            guard !spoken.label(element).isEmpty, let frame = (spoken.read(element, "accessibilityFrame") as? NSValue)?.rectValue,
                  frame.width > 40, frame.height < 30 else { return nil }
            return (element, frame)
        }
        return try lib.keyboard.rows.allObjects.filter { $0.window != nil }.compactMap { row in
            let place = window.convertToScreen(row.convert(row.bounds, to: nil))
            guard place.width > 0 else { return nil }
            guard let found = elements.first(where: { place.insetBy(dx: -10, dy: -2).contains($0.frame) }) else {
                throw Failure("A slider at \(place) has no name for VoiceOver")
            }
            let size = SliderScale.row, named = row.bounds.height > size.rail_height + 1
            let shift = named ? (size.label_width - size.field_width) / 2 : 0
            let middle = window.convertPoint(fromScreen: CGPoint(x: place.midX + shift, y: place.midY))
            return Control(name: spoken.label(found.element), from: middle, to: CGPoint(x: middle.x + 24, y: middle.y), row: row, value: {
                spoken.read(found.element, "accessibilityValue").map { "\($0)" } ?? ""
            }, voice: { _ = found.element.perform(Selector(("accessibilityPerform" + ($0 ? "Increment" : "Decrement")))) })
        }.sorted { ($1.from.y, $0.from.x) < ($0.from.y, $1.from.x) }
    }
    let press = Selector(("accessibilityPerformPress"))
    func headings() -> [(name: String, closed: Bool, element: NSObject)] {
        spoken.all().compactMap { element in
            guard let value = spoken.read(element, "accessibilityValue") as? String, element.responds(to: press),
                  value.hasPrefix("Collapsed") || value.hasPrefix("Expanded") else { return nil }
            return (spoken.label(element), value.hasPrefix("Collapsed"), element)
        }
    }

    // MARK: Two photos that differ in everything

    try update()
    // The first photo brightens for a moment, and a window off the screen lays out as fast as the Mac can meanwhile.
    try rest(spoken, "The opened workspace")
    // Bars that fade away leave the panels the whole width, and a change counts while the app runs.
    func panelWidth(permanent: Bool) throws -> CGFloat {
        ScrollBars.set(permanent)
        try rest(spoken, "The workspace with other scroll bars", most: 60)
        return lib.keyboard.rows.allObjects.first { $0.window != nil }?.bounds.width ?? 0
    }
    if !lib.develop { lib.send(.develop) }
    try update()
    let whole = try panelWidth(permanent: false), beside = try panelWidth(permanent: true)
    let room = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    guard whole - beside == room, try panelWidth(permanent: false) == whole, try panelWidth(permanent: true) == beside else {
        throw Failure("The panels are \(whole) points wide, or \(beside) beside a permanent scroll bar of \(room)")
    }
    lib.undo = undo
    lib.panels.mixer = "All"
    for (photo, styles) in [(first, [1, 3]), (second, [3, 4])] {
        var glows = sg_glow_list()
        for style in styles { _ = sg_glow_edit(&glows, 0, UInt32(SG_GLOW_ADD), UInt32(style)) }
        lib.change([photo.id]) {
            $0.edits.glow = GlowList(glows)
            $0.edits.profile = .film(Film(photo.id == first.id ? .n1 : .s2))
            $0.edits.framing = CropFraming(rect: photo.id == first.id ? [0.1, 0.1, 0.8, 0.8] : [0.2, 0.2, 0.9, 0.9], angle: 0)
        }
    }
    lib.selectedGlow = 3
    try update()
    // One panel at a time keeps the window quick.
    let panels = headings().map(\.name)
    var settles = true // The part that a panel belongs to checks that it comes to rest.
    func develop(_ panel: String) throws {
        if !lib.develop { lib.send(.develop) }
        if lib.toolOpen || lib.masking { lib.send(.finishTool) }
        for name in panels { lib.panels.open[name] = name == panel }
        try update()
        // Detail folds its fine points, and Lens Corrections starts on its other tab.
        for heading in headings() where heading.closed && !panels.contains(heading.name) { _ = heading.element.perform(press) }
        if spoken.contains("Manual") { try spoken.press("Manual") }
        if !lib.inspecting { lib.send(.closeUp) }
        if settles { try rest(spoken, panel) }
        try update()
    }
    typealias Scene = (name: String, open: () throws -> Void, drags: () throws -> [Control])
    var scenes: [Scene] = panels.map { panel in
        (panel, { try develop(panel) }, {
            // The plot is above the first slider and its handles, a wheel above its own slider.
            guard let start = try sliders().first(where: { $0.name.hasPrefix(panel) })?.from else { return [] }
            @MainActor func held(_ name: String, up: CGFloat) -> Control {
                let from = CGPoint(x: start.x, y: start.y + up)
                return Control(name: name, from: from, to: CGPoint(x: from.x + 10, y: from.y + 14))
            }
            switch panel {
            case "Tone Curve": return [held("The curve", up: 170), held("The handles of the curve", up: 17)]
            case "Colour Grading": return [held("A colour wheel", up: 50)]
            default: return []
            }
        })
    }
    for tab in ["Shadows", "Midtones", "Highlights", "Global"] {
        scenes.append(("Colour Grading " + tab, {
            lib.panels.grading = tab
            try develop("Colour Grading")
        }, { [] }))
    }
    // Seconds on GitHub, only to share the work out evenly. Anything else counts as 5.
    let seconds = ["Basic": 33, "Colour Mixer": 34, "Crop": 27, "Tone Curve": 32, "A repair": 22, "Histogram, ": 16, "Heal": 11, "Detail": 11]
    /// Each scene goes to the part with the least so far, in the order of the list, which still grows. The last part has the
    /// masks: a brush and a gradient go with Masks, which tries their endings.
    func mine(_ scene: Scene) -> Bool {
        var load = [Int](repeating: 0, count: part.count)
        load[part.count - 1] += 95
        let masks = ["Masks", "Brush", "A gradient"]
        if masks.contains(scene.name) { return part.index == part.count - 1 }
        for name in scenes.map(\.name) where !masks.contains(name) {
            let least = load.firstIndex(of: load.min()!)!
            if name == scene.name { return part.index == least }
            load[least] += seconds[name] ?? 5
        }
        preconditionFailure("\(scene.name) is not in the list")
    }
    // Use the rows Develop actually shows. Bring up the parent amounts first
    // and double-click them last so that the detail sliders stay enabled.
    guard let setup = lib.active?.edits else { throw Failure("No starting photo") }
    lib.change([first.id]) { $0.edits = $0.initialEdits }
    for scene in scenes where mine(scene) {
        trail.place = "returning \(scene.name) to its start"
        if scene.name == "Glow" { lib.change([first.id]) { $0.edits.glow = setup.glow } }
        if scene.name == "Basic" { lib.change([first.id]) { $0.edits.profile = setup.profile } }
        try scene.open()
        var moved = [Control]()
        // Some amounts start at their lower limit. Try up after down, once the parent has enabled its rows.
        for up in [false, true] {
            for slider in try sliders() where !moved.contains(where: { $0.name == slider.name }) {
                _ = try lib.project.afterSaves()
                if !up && slider.row?.enabled != true { continue }
                try waitFor("\(slider.name) disabled at \(slider.value())") { slider.row?.enabled == true }
                let start = slider.value(), before = lib.active?.edits
                slider.voice?(up)
                let deadline = ContinuousClock.now + .milliseconds(500)
                try update()
                try waitFor(slider.name) {
                    (lib.active?.edits != before && slider.value() != start) || .now >= deadline
                }
                if lib.active?.edits != before && slider.value() != start {
                    moved.append(slider)
                } else if up || lib.active?.edits != before {
                    throw Failure("\(slider.name) did not move from \(start), enabled \(slider.row?.enabled == true), now \(slider.value())")
                }
            }
        }
        _ = try lib.project.afterSaves()
        let missed = Set(try sliders().map(\.name)).subtracting(moved.map(\.name))
        guard missed.isEmpty else { throw Failure("Never moved: \(missed)") }
        guard moved.isEmpty || lib.active?.developed == true else { throw Failure("Missing Develop mark for \(scene.name)") }
        for slider in moved.reversed() {
            try window.click(slider.from)
            try window.click(slider.from, count: 2)
        }
        if scene.name == "Glow" {
            try spoken.press("Delete Motion")
            try update()
            try spoken.press("Delete Bloom")
            try update()
        }
        if scene.name == "Basic" {
            try spoken.press("Colour")
            try update()
        }
        guard lib.active?.developed == false else { throw Failure("Develop mark after resetting \(scene.name)") }
    }
    lib.change([first.id]) { $0.edits = setup }
    lib.selectedGlow = 3
    lib.panels.grading = "Three-way"
    try update()
    for photo in [second, first] {
        lib.select(photo)
        for scene in scenes {
            settles = mine(scene)
            trail.place = "setting up \(scene.name) on photo \(photo.id == first.id ? 1 : 2)"
            try scene.open()
            if settles, photo.id == second.id, let scroll = lib.keyboard.rows.allObjects.first(where: { $0.window != nil })?.enclosingScrollView {
                try squeeze(spoken, scroll, scene.name)
            }
            var left = try sliders().map(\.name)
            // Some work only once another one is up, a vignette's Highlights only when its Amount is below zero.
            for direction in [1, 1, -1, -1, -1, 1] where !left.isEmpty {
                for slider in try sliders() where slider.row?.enabled == true && (direction < 0 || left.contains(slider.name)) {
                    // Setup steps every slider in one turn, faster than the window can acknowledge saves.
                    if lib.project.saves.paused { _ = try lib.project.afterSaves() }
                    slider.row?.step(direction, photo.id == second.id, false)
                    left.removeAll { $0 == slider.name }
                }
                _ = try lib.project.afterSaves()
                try update()
            }
            guard left.isEmpty else { throw Failure("Never enabled: \(left)") }
        }
        lib.panels.grading = "Three-way"
    }
    settles = true
    trail.place = "setting up repairs and masks"
    lib.select(second)
    try repair(lib, at: 0.7, mode: "clone")
    lib.select(first)
    try repair(lib, at: 0.4, mode: "heal")
    for (photo, sync) in [(second, false), (first, true)] {
        lib.select(photo)
        lib.selected = Set(lib.photos.map(\.id))
        lib.autoSync = sync
        if !sync { lib.selected = [photo.id] }
        try drawRadial(lib)
        lib.masks.release()
        lib.send(.finishTool)
    }
    lib.autoSync = false
    lib.change([raw.id]) { $0.edits = lib.photos[0].edits }
    lib.select(second)
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.exposure])
    lib.select(first)
    try update()
    undo.removeAllActions()

    // MARK: The tools

    let layout = WorkspaceLayout(size: spoken.host.bounds.size, leftVisible: true, rightVisible: true)
    let centre = CGPoint(x: layout.left + layout.canvas / 2, y: spoken.host.bounds.height / 2)
    func drag(_ name: String, _ from: CGPoint, _ dx: CGFloat, _ dy: CGFloat) -> Control {
        Control(name: name, from: from, to: CGPoint(x: from.x + dx, y: from.y + dy), panel: false)
    }
    func tool(_ action: WorkspaceShortcut, _ open: () -> Bool) throws {
        if !lib.develop { lib.send(.develop) }
        if lib.toolOpen || lib.masking { lib.send(.finishTool) }
        lib.send(action)
        try update()
        guard open() else { throw Failure("A tool did not open") }
    }
    scenes += [
        ("A repair", {
            try tool(.heal) { lib.healing }
            (lib.heal.selected, lib.heal.showSpots) = (0, true)
        }, { [] }),
        ("Heal", {
            try tool(.heal) { lib.healing }
        }, { [drag("Painting a repair", centre, 20, 10)] }),
        ("Crop", {
            try tool(.crop) { lib.cropTool }
            try waitFor("No crop frame") { lib.crop.frame != nil }
        }, { [drag("Moving a crop", centre, 20, 10), drag("Turning a crop", CGPoint(x: centre.x, y: spoken.host.bounds.height - 120), 40, 0)] }),
        ("Masks", { try tool(.mask) { lib.masking } }, { [] }),
        ("Brush", {
            try tool(.mask) { lib.masking }
            lib.masks.armBrush()
            try update()
        }, { [drag("A brush stroke", centre, 30, 20)] }),
        ("A gradient", { try tool(.gradient(radial: false)) { lib.masks.pending != nil } }, { [drag("Drawing a gradient", centre, 30, 60)] })
    ]

    if recipes {
        var checked = Set<String>()
        var checks = 0
        let parents: [EditControl] = [.sharpen, .luminanceNoise, .colourNoise, .grain, .lensVignette, .vignette]
        func photo() throws -> Photo {
            guard let active = lib.active else { throw Failure("No photo in Develop.") }
            return lib.cropTool ? lib.cropPreview(active) : lib.previewPhoto(active)
        }
        func panelValues() throws {
            func rows() -> [SliderRow.Place] {
                lib.keyboard.rows.allObjects.filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor && ($0.enabled || $0.bounds.width == 0) }
            }
            func number(_ key: String) throws -> SliderRow.Number {
                guard let slider = rows().lazy.flatMap(\.numbers).first(where: { $0.key == key }) else { throw Failure("Missing live binding for \(key).") }
                return slider
            }
            let raw = try photo().isRaw
            let asShot = raw ? lib.active.flatMap { lib.engineFrame(lib.previewPhoto($0))?.asShotWhite } : nil
            while let candidate = rows().lazy.flatMap(\.numbers).first(where: {
                let key = raw && $0.control == .rawTint ? "RAW tint" : $0.key
                return !checked.contains(key) && !$0.key.contains("*") && $0.control.slider.group != "Masks"
            }) {
                let name = candidate.key
                let key = raw && candidate.control == .rawTint ? "RAW tint" : name
                checked.insert(key)
                guard let numbers = try EditValues.panelValues(name, photo(), asShot: asShot) else { continue }
                for value in numbers {
                    trail.step = "\(key) at \(value)"
                    let before = try photo()
                    try number(name).write(value)
                    try update()
                    try EditValues.checkPanelValue(name, control: candidate.control, value: value, before: before,
                                                 actual: photo().edits, asShot: asShot)
                    checks += 1
                }
                // The low, high and reset writes above leave the dependent rows asleep.
                if parents.contains(candidate.control) {
                    try number(name).write(candidate.control == .vignette ? -25 : 25)
                    try update()
                }
            }
            _ = try lib.project.afterSaves()
        }
        settles = false
        lib.select(first)
        lib.change([first.id]) { $0.edits.profile = .film(Film(.n1)) }
        for scene in scenes where scene.name != "Heal" && scene.name != "A repair" {
            trail.place = scene.name
            try scene.open()
            try panelValues()
            if scene.name == "Tone Curve" {
                for mode in CurveMode.allCases where mode != .region {
                    try spoken.press(mode.rawValue + " curve")
                    try update()
                    try panelValues()
                }
            } else if scene.name == "Crop" {
                try spoken.press("Rotate right")
                try update()
                let turned = try photo()
                guard turned.edits.turns != first.edits.turns else { throw Failure("Rotate did not reach the crop record.") }
                try EditValues.checkPanelRecord(turned.edits, raw: false)
                checked.remove("angle")
                try panelValues()
            } else if scene.name == "Masks" {
                guard let mask = lib.masks.selected else { throw Failure("No mask selected.") }
                let before = try photo().edits
                try rowsMaskAmount().write(mask.amount == 25 ? 75 : 25)
                try update()
                let after = try photo().edits
                guard before.masks != after.masks else { throw Failure("Amount did not reach the mask record.") }
                try EditValues.checkPanelRecord(after, raw: false)
            }
        }
        func rowsMaskAmount() throws -> SliderRow.Number {
            guard let amount = lib.keyboard.rows.allObjects.filter({ $0.enabled && $0.window != nil })
                .flatMap(\.numbers).first(where: { $0.control == .maskAmount }) else { throw Failure("No Mask Amount binding.") }
            return amount
        }
        trail.place = "B&W Mix"
        lib.change([first.id]) { $0.edits.profile = .mono }
        try develop(EditGroup.grayMixer.title)
        try panelValues()
        let wanted = try EditValues.panelKeys(photo(), asShot: nil).union(["temp", "RAW tint"])
        trail.place = "RAW Basic"
        guard let raw = lib.photos.first(where: \.isRaw) else { throw Failure("No RAW in the fixture.") }
        lib.select(raw)
        try develop("Basic")
        try waitFor("No RAW white balance") { lib.active.flatMap { lib.engineFrame(lib.previewPhoto($0))?.asShotWhite } != nil }
        try panelValues()
        let missing = wanted.subtracting(checked)
        guard missing.isEmpty else { throw Failure("No live binding for " + missing.sorted().joined(separator: ", ")) }
        return "PASS \(checks) low, high and reset writes through \(wanted.count) Develop bindings, with Crop, Rotate and Mask Amount"
    }

    // MARK: One control, one ending

    var cells = 0
    func shown() -> Edits { lib.current == first.id ? lib.cropPreview(lib.photos[0]).edits : lib.photos[0].edits }
    /// An edit that is finished and stays, whatever happens to the drag after it.
    var finished = [Edits]()
    func edit() throws {
        finished = lib.photos.map(\.edits)
        lib.change([first.id]) { $0.edits.exposure += $0.edits.exposure < 2 ? 0.5 : -0.5 }
        try update()
    }
    func kind(of control: Control, _ before: Edits) throws -> String {
        if !control.panel { return control.name }
        if lib.stagedMasks != nil { return "masks" }
        if lib.heal.staged != nil { return "repairs" }
        if lib.cropTool { return "crop" }
        return lib.draft != nil ? "photo" : "tool"
    }
    func run(_ control: Control, _ ending: Ending) throws -> String {
        let before = lib.photos.map(\.edits), start = control.value()
        if ending == .sync {
            lib.selected = [first.id, second.id]
            lib.autoSync = true
        }
        // The photo and the tool on it are drawn in the background.
        if !control.panel {
            try waitFor("Nothing to hold") {
                let view = window.contentView?.hitTest(control.from)
                return view is CropPointerView || view is HealInput.SpotView || view is MaskMarksView
            }
        }
        let silent = ending == .stay || ending == .lost
        // Every ending starts with the same press and drag. Waiting for the picture once or twice per control is enough.
        let surface = ending == .release || ending == .sync ? try drawing() : nil
        trail.step = "after the press"
        try window.send(.leftMouseDown, at: control.from)
        // What a tool is set to stays, so the next drag goes to the other side.
        var end = control.to
        try window.send(.leftMouseDragged, at: end)
        try update()
        if control.row != nil, control.value() == start {
            end.x -= 2 * (end.x - control.from.x)
            try window.send(.leftMouseDragged, at: end)
            try update()
        }
        let held = shown(), turned = control.value(), found = try kind(of: control, before[0])
        guard lib.holdingDrag else { throw Failure("does not start") }
        guard !control.panel || held != before[0] || turned != start else { throw Failure("changes nothing") }
        trail.step = "while held"
        if let surface { try keeps(surface) }
        switch ending {
        case .release, .sync: break
        case .escape:
            try key(53, "\u{1b}")
            try update()
            // On screen at once, not only when the button comes up.
            guard shown() == before[0] else { throw Failure("Escape leaves the drag on screen: \(try changes(before[0], shown()))") }
        case .undo:
            try undoKey()
            try undoKey(repeating: true)
        case .focus:
            window.key = false
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        case .photo: lib.select(second)
        case .drive:
            try FileManager.default.moveItem(at: first.url, to: away)
            lib.showOriginalIssues([first.url: .offline])
        case .quit:
            var left = false
            try key(12, "q", .command) { left = requestQuit(projects) }
            guard left else { throw Failure("⌘Q does not reach the menu") }
        case .copy:
            lib.beginSettings(.copySettings)
            lib.confirmSettings(Set(EditGroup.allCases))
        // A held slider takes every key. On the photo, switch pages with the actual shortcut.
        case .export where !control.panel: try key(14, "e", [.command, .shift])
        case .export: lib.sheet = .export
        case .stay:
            var export: CheckedContinuation<Void, Never>?
            lib.run { await withCheckedContinuation { export = $0 } }
            try waitFor("No export") { export != nil }
            lib.unfinished = UnfinishedWork(left: 1, total: PhotoCount(files: 1, pairs: 0))
            let quitting = Quitting()
            quitting.projects = projects
            quitting.ask = { _ in
                window.loseRelease()
                return false
            }
            var asked = false
            try key(12, "q", .command) { asked = quitting.applicationShouldTerminate(NSApp) == .terminateCancel }
            export?.resume()
            try waitFor("The export did not end") { lib.job == nil }
            guard asked else { throw Failure("Quit does not ask about the export") }
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        case .lost: window.loseRelease()
        }
        if silent {
            // The next key already does what it says, as an Undo step of its own.
            trail.step = "a rating after it"
            let rating = lib.photos[0].rating
            try key(20, "3")
            guard lib.photos[0].rating == 3, rating != 3 else { throw Failure("the photo's keys do nothing") }
            try undoKey()
            guard lib.photos[0].rating == rating else { throw Failure("Undo of the rating") }
        } else if ending != .release, ending != .sync {
            try update()
            try window.send(.leftMouseDragged, at: CGPoint(x: end.x + 6, y: end.y + 2))
        }
        trail.step = "after the button came up"
        if !silent { try window.send(.leftMouseUp, at: end) }
        try update()
        if let surface { try keeps(surface, held: false) }
        if ending == .drive {
            let now = lib.photos.map(\.edits)
            lib.paste()
            guard lib.originalOffline, lib.photos.map(\.edits) == now else { throw Failure("a new edit starts without the original") }
        }

        let exported = lib.sheet == .export ? lib.selection.first : nil
        // A drag on the photo goes on while another app is in front, or ends as Export opens.
        let canvas = !control.panel
        let kept: Bool
        if ending != .export { kept = ending.keeps || canvas && ending == .focus }
        else if canvas || lib.cropTool { kept = lib.photos[0].edits != before[0] }
        else { kept = held != before[0] && shown() == held }
        if lib.presenting { lib.cancelPresentation() }
        if ending == .drive {
            try FileManager.default.moveItem(at: away, to: first.url)
            lib.showOriginalIssues([:])
        }
        window.key = true
        if control.row?.window != nil, lib.current == first.id, control.value() != (kept ? turned : start) {
            throw Failure("the slider shows \(control.value()) instead of \(kept ? turned : start)")
        }
        if lib.cropTool { lib.send(.finishTool) }
        lib.autoSync = false
        if lib.current != first.id || lib.selected != [first.id] { lib.select(first) }
        try update()
        let after = lib.photos.map(\.edits)
        guard lib.draft == nil, lib.stagedMasks == nil, lib.heal.staged == nil, !lib.masks.sliding, !lib.holdingDrag else { throw Failure("something stays staged") }
        guard try lib.project.savedPhotos().map(\.edits) == after else { throw Failure("the catalogue differs from the screen") }
        // A brush or a new gradient only becomes an edit on release.
        guard kept && (canvas || lib.photos[0].id == first.id && control.name.hasPrefix("Crop")) ? after[0] != before[0] : after[0] == (kept ? held : before[0]) else {
            throw Failure(kept ? "the drag is lost: \(try changes(held, after[0])) from \(try changes(after[0], held))" : "the drag is saved: \(try changes(before[0], after[0]))")
        }
        if ending == .copy, lib.copied?.source.edits != after[0] { throw Failure("Copy took something else") }
        if ending == .export, exported?.id != first.id || exported?.edits != after[0] {
            throw Failure("Export missed the photo or its final edit")
        }
        let sent = ending == .sync ? try changes(before[0], after[0]).filter { !$0.key.hasPrefix("repairs") } : [:]
        let there = try leaves(after[1]), others = try changes(before[1], after[1])
        guard sent.allSatisfy({ there[$0.key] == $0.value || $0.key.hasPrefix("framing") }), others.keys.allSatisfy({ sent[$0] != nil || $0.hasPrefix("framing") && sent["framing.angle"] != nil }) else {
            throw Failure("Auto Sync sent \(sent) and changed \(others)")
        }
        // One step for a kept drag, none for the others. Either way the edit before it is next.
        trail.step = "Undo after it"
        if after != before {
            try undoKey()
            guard lib.photos.map(\.edits) == before else { throw Failure("one Undo does not take back the drag alone") }
            if ending == .release {
                try redoKey()
                guard lib.photos.map(\.edits) == after else { throw Failure("Redo") }
                try undoKey()
            }
        } else if ending == .escape { return found } // A step too many turns up in the next cell.
        // Once a step too many would have turned up here for one control, the next has the same.
        if ending == .sync, seen.contains(found) { return found }
        try undoKey()
        guard lib.photos.map(\.edits) == finished else { throw Failure("Undo does not reach the edit before the drag") }
        try redoKey()
        guard lib.photos.map(\.edits) == before else { throw Failure("Redo of the edit before the drag") }
        return found
    }

    /// A RAW goes its own way from the slider to the screen.
    func holdOnRAW(_ scene: Scene) throws {
        lib.select(raw)
        defer { lib.select(first) }
        try scene.open()
        for slider in try sliders() where slider.row?.enabled == true {
            trail.place = "\(slider.name) on a RAW"
            let before = lib.photos.map(\.edits), surface = try drawing()
            do {
                try window.send(.leftMouseDown, at: slider.from)
                for x in [slider.to.x, 2 * slider.from.x - slider.to.x] {
                    try window.send(.leftMouseDragged, at: CGPoint(x: x, y: slider.to.y))
                    try update()
                    try keeps(surface)
                }
                try window.send(.leftMouseUp, at: slider.from)
                try update()
                try keeps(surface, held: false)
            } catch {
                trail.failures.append("\(trail.place): \(error.localizedDescription)")
                lib.cancelHeldDrag()
                try window.send(.leftMouseUp, at: slider.from)
                try update()
            }
            if lib.photos.map(\.edits) != before { try undoKey() }
        }
    }
    /// What changes the profile in one go, and back with Undo. The same view draws every picture, and none is left over from before.
    func changeProfile() throws {
        trail.place = "the profile"
        func follows(_ what: String) throws {
            try waitFor("\(what): the photo does not follow") {
                let shown = lib.developSurface?.ready?.request.picture
                return shown?.id == lib.current && shown?.edits == lib.active?.edits
            }
        }
        var edits = Edits()
        edits.profile = .film(Film(.s2))
        let preset = try lib.personal.store.save(name: "Held film", folder: "Checks", edits: edits, groups: [.profile])
        func click() throws {
            let tile = spoken.frame("Vivid")
            try window.click(window.convertPoint(fromScreen: CGPoint(x: tile.midX, y: tile.midY)))
        }
        let surface = try drawing(), photos = lib.photos.map(\.edits)
        let steps: [(name: String, act: () throws -> Void)] = [
            ("A click on a film", click), ("V", { try key(9, "v") }), ("A preset", { lib.apply(preset) }),
            ("Reset", { try key(15, "r", [.command, .shift]) { lib.send(.reset) } }),
            ("A click with Auto Sync", { lib.selected = [first.id, second.id]; lib.autoSync = true; try click() })
        ]
        for step in steps {
            for (name, act) in [step, ("Undo after " + step.name, { try undoKey() })] {
                let before = lib.active?.edits.profile
                try act()
                try update()
                guard lib.active?.edits.profile != before else { throw Failure("\(name) does not change the profile") }
                do { try keeps(surface, held: false) } catch { trail.failures.append("\(name): \(error.localizedDescription)") }
                try follows(name)
            }
            guard lib.photos.map(\.edits) == photos else { throw Failure("Undo after \(step.name) leaves an edit") }
        }
        lib.autoSync = false
        for photo in [second, raw, first] {
            lib.select(photo)
            try follows("Another photo")
        }
        for name in ["Before", "After"] {
            try key(42, "\\")
            guard lib.before == (name == "Before") else { throw Failure("\(name) does not open") }
        }
        try follows("After")
    }

    var seen = Set<String>(), done = Set<String>()
    for scene in scenes where mine(scene) {
        trail.place = "opening \(scene.name)"
        let earlier = (cells, ContinuousClock.now)
        try scene.open()
        try edit()
        func look() throws -> [Control] { try sliders() + scene.drags() }
        var controls = try look()
        // Not a list from the start: a control can bring others with it, such as those of an armed brush.
        while let name = controls.map(\.name).first(where: { !done.contains($0) }) {
            done.insert(name)
            // A tool can close with the drag, an armed brush with another edit, and a gradient is armed for one only.
            func current() throws -> Control {
                if controls.first(where: { $0.name == name })?.row?.window == nil {
                    try scene.open()
                    controls = try look()
                }
                guard let control = controls.first(where: { $0.name == name }) else { throw Failure("\(name) is gone") }
                return control
            }
            func attempt(_ ending: Ending) throws -> String? {
                let control = try current()
                cells += 1
                trail.place = "\(name), \(ending.rawValue)"
                defer { trail.step = "" }
                do { return try run(control, ending) } catch {
                    trail.failures.append("\(trail.place), \(trail.step): \(error.localizedDescription)")
                    trail.step = "starting again after a failure"
                    // Start again from a clean state, so that one fault is reported once.
                    if FileManager.default.fileExists(atPath: away.path) { try? FileManager.default.moveItem(at: away, to: first.url) }
                    lib.showOriginalIssues([:])
                    if lib.presenting { lib.cancelPresentation() }
                    lib.cancelHeldDrag()
                    try? window.send(.leftMouseUp, at: control.to)
                    window.key = true
                    lib.autoSync = false
                    lib.select(first)
                    for (photo, edits) in zip([first, second], finished) { lib.change([photo.id]) { $0.edits = edits } }
                    undo.removeAllActions()
                    try scene.open()
                    controls = try look()
                    try edit()
                    return nil
                }
            }
            // Every control is let go of with Auto Sync on. The other endings follow once for each place that holds
            // an unfinished edit, and Escape for everything that is not part of the photo, which has no such place,
            // and for every curve and wheel.
            guard let found = try attempt(.sync) else { continue }
            let new = seen.insert(found).inserted
            if new || found == "tool" || controls.contains(where: { $0.name == name && $0.panel && $0.row == nil }) { _ = try attempt(.escape) }
            if new {
                if let control = controls.first(where: { $0.name == name }), let voice = control.voice, control.row?.window != nil {
                    let before = control.value()
                    for up in [true, false] where control.value() == before {
                        voice(up)
                        try update()
                    }
                    if control.value() == before { trail.failures.append("\(name) does not move with VoiceOver") }
                    if found != "tool" { try undoKey() }
                    try edit()
                    // The keyboard goes to the slider with a click on its name, and there is no menu for an arrow.
                    let control = try current()
                    if let row = control.row {
                        let start = control.value()
                        try window.clickName(row, name, in: lib)
                        for (code, text) in [(UInt16(126), "\u{f700}"), (125, "\u{f701}")] where control.value() == start {
                            try key(code, text)
                        }
                        if control.value() == start { trail.failures.append("\(name) does not move with the arrow keys after a click on its name") }
                        if found != "tool" { try undoKey() }
                        try edit()
                    }
                }
                for ending in Ending.allCases where ![.sync, .escape].contains(ending) {
                    // The tools on the photo keep what is drawn whatever comes next.
                    if ending == .stay || ending == .lost, controls.first(where: { $0.name == name })?.panel != true { continue }
                    _ = try attempt(ending)
                }
            }
        }
        if scene.name == "Basic" { try changeProfile() }
        try holdOnRAW(scene)
        print("  \(scene.name): \(cells - earlier.0) endings in \(earlier.1.duration(to: .now).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))")
    }
    trail.place = "\(trail.failures.count) of \(cells) endings"
    guard trail.failures.isEmpty else { throw Failure("failed") }
    return "PASS \(done.count) controls end a held drag as they should, \(cells) endings for \(seen.sorted().joined(separator: ", "))"
}
