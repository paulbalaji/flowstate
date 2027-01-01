import AppKit
@testable import Flowstate
import Foundation
import Grain
import SwiftUI

/// As in Settings. Windows that are open follow at once. Nil goes back to a new user's.
@MainActor func choose(_ appearance: WorkspaceAppearance?) { UserDefaults.standard.set(appearance?.rawValue, forKey: ChosenAppearance.setting) }

/// The same in Dark, Islands, Shell and Glow, for what is drawn differently in each. One run says what is wrong in all of them.
@MainActor func inEveryAppearance(_ body: (WorkspaceAppearance) throws -> Void) throws {
    defer { choose(nil) }
    var failures = [String]()
    for appearance in WorkspaceAppearance.allCases {
        choose(appearance)
        do { try body(appearance) } catch { failures.append("\(appearance.rawValue): \(error.localizedDescription)") }
    }
    guard failures.isEmpty else { throw Failure(failures.joined(separator: "\n")) }
}

/// Two pixels per point on every Mac, or thin letters would look too faint on one without a Retina screen.
private final class FineWindow: PointerWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

/// What System Settings says, whatever this Mac has switched on, and the light that the photo throws on the panels.
@MainActor @Observable private final class Surroundings {
    enum Option: String, CaseIterable { case none = "no option", solid = "Reduce Transparency", strong = "Increase Contrast" }
    var option = Option.none { didSet { Contrast.shared.increased = option == .strong } }
    @ObservationIgnored private let before = Contrast.shared.increased
    @ObservationIgnored var light: WorkspaceStill?
    @ObservationIgnored var lostLight = false

    func restore() { Contrast.shared.increased = before }

    struct Modifier: ViewModifier {
        let around: Surroundings
        func body(content: Content) -> some View {
            content.environment(\._accessibilityReduceTransparency, around.option == .solid)
                .environment(\._colorSchemeContrast, around.option == .strong ? .increased : .standard)
        }
    }

    struct Light: View {
        let around: Surroundings
        @Environment(WorkspaceStill.self) private var still
        var body: some View {
            Color.clear.onAppear { around.light = still }
                .onChange(of: still.sample == nil) { _, missing in if missing { around.lostLight = true } }
        }
    }
}

extension Drawing {
    /// What a window shows now, at two pixels per point.
    @MainActor static func window(_ host: NSView) throws -> Drawing {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 2), pixelsHigh: Int(host.bounds.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw Failure("No drawing at two pixels per point") }
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { throw Failure("No drawing") }
        return try Drawing(image)
    }

    /// The stretches of a row with something drawn on them, in points.
    func columns(in place: CGRect) -> [ClosedRange<CGFloat>] {
        let rows = Int(place.minY * 2)..<Int(place.maxY * 2)
        var count = [Int: Int]()
        for y in rows { for x in Int(place.minX * 2)..<Int(place.maxX * 2) { count[colour((y * width + x) * 4), default: 0] += 1 } }
        guard let behind = count.max(by: { $0.value < $1.value })?.key else { return [] }
        var found = [ClosedRange<CGFloat>]()
        for x in Int(place.minX * 2)..<Int(place.maxX * 2) where rows.contains(where: { Self.contrast(colour(($0 * width + x) * 4), behind) > 1.5 }) {
            let at = CGFloat(x) / 2
            // Letters stand closer together.
            if let last = found.last, at - last.upperBound < 5 { found[found.count - 1] = last.lowerBound...at + 0.5 } else { found.append(at...at + 0.5) }
        }
        return found
    }

    /// Where something came or went that stands out three to one from what was there.
    func marks(since other: Drawing, in place: CGRect) -> CGRect {
        var found = CGRect.null
        for y in max(0, Int(place.minY * 2))..<min(height, Int(place.maxY * 2)) { for x in max(0, Int(place.minX * 2))..<min(width, Int(place.maxX * 2)) {
            let i = (y * width + x) * 4
            if Self.contrast(colour(i), other.colour(i)) >= 3 { found = found.union(CGRect(x: Double(x) / 2, y: Double(y) / 2, width: 0.5, height: 0.5)) }
        } }
        return found
    }
}

/// The real workspace with a white, a very colourful and a black photo, which light the panels in Shell and Glow. Words need 4.5 to 1,
/// the labels of sliders 7 to 1 and symbols 3 to 1.
@MainActor private final class Pictured {
    let stage: Stage, lib: Library, photos: [Photo], folder: URL, around = Surroundings()
    /// Muted, with a bright middle. It's the first to lose its colour when Glow gets weaker.
    let dusk: Photo
    var host: NSView { stage.spoken.host }
    private(set) var failures = [String](), current = WorkspaceAppearance.dark
    /// The slider that + and − move has its label on a plate.
    var targeted: String?

    init(_ root: URL) throws {
        folder = root.appending(path: "Pictures")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        photos = try [("white", NSColor(white: 1, alpha: 1)), ("orange", NSColor(red: 1, green: 0.45, blue: 0, alpha: 1)), ("black", NSColor(white: 0, alpha: 1))].map { [folder] name, colour in
            let data = try plainPicture(600, 400, colour: colour), url = folder.appending(path: name + ".jpg")
            try data.write(to: url)
            var photo = try workspacePhoto(url, bytes: data, width: 600, height: 400)
            photo.rating = 3
            return photo
        }
        let muted = try plainPicture(600, 400, colour: NSColor(red: 0.2, green: 0.26, blue: 0.36, alpha: 1), middle: .white), last = folder.appending(path: "dusk.jpg")
        try muted.write(to: last)
        dusk = try workspacePhoto(last, bytes: muted, width: 600, height: 400)
        let project = try Project.fixture(at: root.appending(path: "Project"))
        try project.save(photos + [dusk])
        lib = try Library(project: project)
        around.option = .none
        let projects = Projects(library: lib)
        // The app's Window requests dark even on a Mac in Light. Native controls follow the window.
        let window = FineWindow(height: 1200)
        window.appearance = NSAppearance(named: .darkAqua)
        stage = try Stage(lib, in: window, BelowTopBar(projects: projects) { [lib, around] _ in
            Workspace(lib: lib, projects: projects, canvasShade: .constant(Style.canvasShade)).modifier(CardMonitor(lib: lib))
                .background(Surroundings.Light(around: around))
        }.environment(\.controlActiveState, .key).modifier(Surroundings.Modifier(around: around)))
        lib.select(photos[0])
    }

    func close() {
        stage.close()
        around.restore()
        choose(nil)
    }

    /// One run says what is wrong in all of them.
    func inEach(_ page: String, in appearances: [WorkspaceAppearance] = WorkspaceAppearance.allCases, _ body: () throws -> Void) throws {
        for appearance in appearances {
            choose(appearance)
            current = appearance
            try nextTurn("The window did not follow")
            do { try body() } catch { failures.append("\(error.localizedDescription) in \(current.rawValue), \(page)") }
        }
    }

    func passed() throws -> Bool {
        guard failures.isEmpty else { throw Failure(failures.joined(separator: "\n")) }
        return true
    }

    /// Once the light of this photo is on the panels. Import has its own.
    func draw() throws -> Drawing {
        if around.option == .none, current == .shell || current == .glow {
            let photo = lib.page == .importing ? nil : lib.current
            try waitFor("There is no light from the photo") {
                guard let sample = around.light?.sample else { return false }
                return sample.photo == photo && sample.appearance == current
            }
        }
        for _ in 0..<2 { try nextTurn("The window did not follow") }
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds), bitmap.pixelsWide == Int(host.bounds.width * 2) else { throw Failure("No drawing at two pixels per point") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { throw Failure("No drawing") }
        return try Drawing(image)
    }

    private func box(_ element: NSObject) -> CGRect { (stage.spoken.read(element, "accessibilityFrame") as? NSValue).map { place($0.rectValue) } ?? .zero }

    private func place(_ frame: CGRect) -> CGRect {
        let found = stage.window.convertFromScreen(frame)
        return CGRect(x: found.minX, y: host.bounds.height - found.maxY, width: found.width, height: found.height)
    }

    /// The words and symbols that can be used or read now, without what is scrolled out of sight.
    private func written() -> [(name: String, place: CGRect, least: Double, everywhere: Bool)] {
        var found = [(name: String, place: CGRect, least: Double, everywhere: Bool)]()
        let spoken = stage.spoken
        func collect(_ element: NSObject, in shown: CGRect) {
            let box = box(element), role = spoken.read(element, "accessibilityRole") as? String
            let seen = role == "AXScrollArea" ? shown.intersection(box) : shown
            (spoken.read(element, "accessibilityChildren") as? [NSObject])?.forEach { collect($0, in: seen) }
            let name = spoken.label(element), words = name + (spoken.read(element, "accessibilityValue") as? String ?? "")
            guard box.width > 4, (5..<30).contains(box.height), !words.isEmpty, shown.contains(box),
                  // A swatch shows its own colour.
                  !name.hasSuffix(" overlay"),
                  !element.responds(to: Selector(("isAccessibilityEnabled"))) || element.value(forKey: "accessibilityEnabled") as? Bool != false else { return }
            switch role {
            case "AXSlider":
                // Its label, if it has one. Dark keeps it quieter.
                guard lib.develop, lib.page == .library, box.minX > host.bounds.midX else { return }
                found.append((words, CGRect(x: box.minX, y: box.minY, width: Style.axis - 7, height: box.height), current == .dark || name == targeted ? 4.5 : 7, name != targeted))
            // Plain text is a value, not a label. A field has an edge around it.
            case "AXStaticText": found.append((words, box, 4.5, name.isEmpty))
            case "AXTextField": found.append((words, box, 4.5, false))
            default: found.append((words, box, 3, false))
            }
        }
        collect(host, in: host.bounds)
        return found
    }

    func read(_ page: String, more than: Int = 10, on photos: [Photo]? = nil) throws {
        // Dark and Islands have the same panels around every photo, and so has every appearance without transparency.
        let all = photos ?? ((current == .shell || current == .glow) && around.option == .none ? self.photos : [self.photos[0]])
        for photo in all {
            if lib.current != photo.id { lib.select(photo) }
            let drawing = try draw(), places = written()
            guard places.count > than else { throw Failure("Only \(places.count) things to read") }
            for (name, place, least, everywhere) in places {
                let found = drawing.contrast(in: place, everywhere: everywhere)
                // Some buttons only show under the pointer.
                if found < least, everywhere || found > 1.2 {
                    failures.append(String(format: "%.2f to 1 in \(current.rawValue) on \(photo.name), \(around.option.rawValue), \(page): \(name)", found))
                }
            }
        }
        if lib.current != self.photos[0].id { lib.select(self.photos[0]) }
    }

    /// Glow is there for the colours of the photo. The panel on the left has the most room for them.
    func coloured(_ page: String) throws {
        guard current == .glow else { return }
        let found = try draw().colour(in: CGRect(x: 0, y: 300, width: 220, height: 500))
        if found < 5 { failures.append(String(format: "The panel has a colour of only %.1f in Glow, \(page)", found)) }
    }

    /// The keyboard goes somewhere. A ring has to come around it, whole on all four sides.
    func focus(_ name: String, ring: Bool = true, _ move: () throws -> Void) throws {
        let before = try draw(), frame = place(stage.spoken.frame(name))
        guard frame.width > 0 else { throw Failure("No \(name)") }
        try move()
        let found = try draw().marks(since: before, in: frame.insetBy(dx: -5, dy: -5))
        if ring ? !found.contains(frame.insetBy(dx: -1.5, dy: -1.5)) : found.isNull {
            failures.append("Nothing around \(name) says that it has the keyboard in \(current.rawValue): \(found) for \(frame)")
        }
    }

    private var dark = [String: [CGRect]]()

    /// Everything in the panel on the right stands where it does in Dark. Only the space around a panel moves its right edge in.
    func sameLayout(_ page: String) throws {
        let drawing = try draw(), left = host.bounds.width - WorkspaceLayout(size: host.bounds.size, leftVisible: true, rightVisible: true).right
        var found = [String: [CGRect]]()
        for element in stage.spoken.all() {
            let box = box(element), role = stage.spoken.read(element, "accessibilityRole") as? String ?? "", label = stage.spoken.label(element)
            // The path of a folder is cut off where the panel ends.
            guard box.minX >= left - 0.5, box.width > 0, box.height > 0, !label.isEmpty, !label.contains("/") else { continue }
            found[role + " " + label, default: []].append(CGRect(x: box.minX, y: 0, width: box.width, height: 0))
            // The label, the rail with its handle, and the number as they are drawn.
            if role == "AXSlider" { found["drawn " + label, default: []] += drawing.columns(in: box).map { CGRect(x: $0.lowerBound, y: 0, width: $0.upperBound - $0.lowerBound, height: 0) } }
        }
        guard found.count > 15 else { throw Failure("Only \(found.count) things in the panel") }
        if page == "Develop", found["drawn Grain, Roughness"]?.isEmpty != false {
            throw Failure("The drawing does not reach the last Grain slider")
        }
        guard current != .dark else { return dark = found }
        let edge = current.frame.edge, missing = Set(dark.keys).subtracting(found.keys)
        guard missing.count < 3 else { throw Failure("Not in the panel: \(missing.sorted())") }
        for (name, places) in found.sorted(by: { $0.key < $1.key }) {
            guard let known = dark[name] else { continue }
            // A letter in another grey can start half a point later.
            let slack = name.hasPrefix("drawn") ? 1.0 : 0.1
            func fits(_ a: CGFloat, _ b: CGFloat) -> Bool { (-slack...edge + slack).contains(b - a) }
            if known.count != places.count || !zip(places, known).allSatisfy({ fits($0.minX, $1.minX) && fits($0.maxX, $1.maxX) }) {
                failures.append("\(name) stands at \(places.map { ($0.minX, $0.maxX) }) in \(current.rawValue) and at \(known.map { ($0.minX, $0.maxX) }) in Dark, \(page)")
            }
        }
    }
}

@MainActor func checkLightRecovery() throws -> Bool {
    try result("Light after a failed thumbnail") {
        let window = CGRect(x: 0, y: 0, width: 160, height: 100)
        guard let image = ImageRenderer(content: Color.white.frame(width: 32, height: 32)).cgImage else { throw Failure("No thumbnail") }
        var reads = 0
        let light = await WorkspaceLight.load(size: window.size, stage: window, shell: true) {
            reads += 1
            if reads == 1 { throw Failure("Thumbnail unavailable") }
            return [image]
        }
        guard light != nil, reads == 2 else { throw Failure("Expected light on the second read, got \(reads) attempts") }
        reads = 0
        let missing = await WorkspaceLight.load(size: window.size, stage: window, shell: true) {
            reads += 1
            return []
        }
        guard missing == nil, reads == 2 else { throw Failure("Missing photo read \(reads) times") }
        return true
    }
}

/// The first page brings its own photo, which lights the panels before there is a project. Every word stays readable, on the smallest window too.
@MainActor func checkFirstPageAppearance(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let mac = try NewMac(root.appending(path: "First page appearance/flowstate"))
    defer { mac.close() }
    let around = Surroundings(), projects = Projects()
    let window = FineWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1320, height: 830), styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .darkAqua)
    around.option = .none
    defer { around.restore() }
    let view = try SpokenView(MainView(projects: projects, canvasShade: .constant(Style.canvasShade))
        .environment(\.controlActiveState, .key).modifier(Surroundings.Modifier(around: around)), in: window)
    defer { view.close() }
    window.orderBack(nil)
    try waitFor("No photo on the first page: \(view.labels)") { view.contains("Sunrise over Howe Ridge") }
    try waitFor("The four pictures show no photo") {
        let drawing = try Drawing.window(view.host)
        return view.all().filter { view.read($0, "accessibilityRole") as? String == "AXRadioButton" }.allSatisfy {
            let tile = window.convertFromScreen(view.frame(of: $0))
            return drawing.colour(in: CGRect(x: tile.minX + 55, y: 830 - tile.midY - 10, width: 40, height: 20)) > 20
        }
    }
    var failures = [String]()
    for size in [CGSize(width: 1320, height: 830), WorkspaceLayout.minimum] {
        window.setContentSize(size)
        // The options change the same things at every size.
        for option in size == WorkspaceLayout.minimum ? Surroundings.Option.allCases : [.none] { for look in WorkspaceAppearance.allCases {
            let state = "\(look.rawValue), \(option.rawValue), \(Int(size.width)) wide"
            around.option = option
            choose(look)
            func place(_ element: NSObject) -> CGRect {
                let found = window.convertFromScreen(view.frame(of: element))
                return CGRect(x: found.minX, y: size.height - found.maxY, width: found.width, height: found.height)
            }
            // Above the logo and beside the photo, where the panel has nothing but its light.
            let bare = CGRect(x: WorkspaceLayout(size: size, leftVisible: false, rightVisible: true).right - 50, y: 60, width: 40, height: 20), lit = look == .glow && option == .none
            var drawing = try Drawing.window(view.host)
            do {
                try waitFor("The panel has a colour of \(drawing.colour(in: bare)) in \(state)") {
                    drawing = try Drawing.window(view.host)
                    return lit ? drawing.colour(in: bare) >= 5 : drawing.colour(in: bare) < 3
                }
            } catch { failures.append(error.localizedDescription) }
            var words = [(String, CGRect)](), heights = Set<CGFloat>()
            for element in view.all() {
                let box = place(element), name = view.label(element)
                switch view.read(element, "accessibilityRole") as? String {
                case "AXStaticText", "AXHeading": words.append((view.read(element, "accessibilityValue") as? String ?? name, box))
                case "AXButton" where name.hasSuffix("Project…"): words.append((name, box))
                case "AXRadioButton":
                    heights.insert(box.height)
                    let picture = WorkspaceLayout(size: size, leftVisible: false, rightVisible: true).stripCell.height * 1.6 + 13
                    words.append((view.read(element, "accessibilityHelp") as? String ?? "", CGRect(x: box.minX + picture, y: box.minY + 4, width: box.width - picture - 4, height: box.height - 8)))
                default: break
                }
            }
            if heights.count != 1 { failures.append("A third line of words makes some tiles higher in \(state): \(heights)") }
            guard words.count >= 9 else { throw Failure("Only \(words.map(\.0)) to read in \(state)") }
            if words.contains(where: { $0.0 == "Light off for readability" }) == (option == .none) { failures.append("Glow says the wrong thing in \(state)") }
            for (name, box) in words {
                let found = drawing.contrast(in: box)
                if found < 4.5 { failures.append(String(format: "%.2f to 1 in \(state): \(name)", found)) }
                if !CGRect(origin: .zero, size: size).contains(box) { failures.append("\(name) leaves the window in \(state): \(box)") }
            }
        } }
    }
    guard failures.isEmpty else { throw Failure(failures.joined(separator: "\n")) }
    return true
}

@MainActor func checkLibraryAppearance(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let seen = try Pictured(root.appending(path: "Library appearance")), stage = seen.stage, window = stage.window
    defer { seen.close() }
    try seen.inEach("Library") {
        try seen.sameLayout("Library")
        seen.around.lostLight = false
        try seen.read("Library")
        guard !seen.around.lostLight else { throw Failure("The panels went grey between photos") }
        try seen.focus("Search photos") { try stage.clickField("Search photos") }
        try window.click(CGPoint(x: seen.host.bounds.midX, y: 200))
        try waitFor("The search field keeps the keyboard") { !(window.firstResponder is NSTextView) }
    }
    return try seen.passed()
}

@MainActor func checkDevelopAppearance(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let seen = try Pictured(root.appending(path: "Develop appearance"))
    defer { seen.close() }
    // Leave room for three rows of profile tiles above the sliders.
    // The last Grain row must be visible in all four drawings.
    seen.stage.window.setContentSize(CGSize(width: 1320, height: 1400))
    seen.lib.send(.develop)
    try waitFor("No histogram") { seen.stage.spoken.contains("RGB histogram of current preview") }
    try seen.inEach("Develop") {
        try seen.sameLayout("Develop")
        try seen.read("Develop")
        seen.lib.select(seen.dusk)
        try seen.coloured("Develop")
        seen.lib.select(seen.photos[0])
    }
    return try seen.passed()
}

/// Also with the two options of System Settings that take the transparency away.
@MainActor func checkMaskAppearance(_ root: URL, transparent: Bool, in appearances: [WorkspaceAppearance]) throws -> Bool {
    guard hasSession else { return false }
    let folder = root.appending(path: transparent ? "Masks " + appearances.map(\.rawValue).joined() : "Solid mask panels")
    let seen = try Pictured(folder), lib = seen.lib, stage = seen.stage, window = stage.window
    defer { seen.close() }
    lib.send(.develop)
    try waitFor("No histogram") { stage.spoken.contains("RGB histogram of current preview") }
    for photo in seen.photos.reversed() {
        lib.select(photo)
        try paint(lib)
    }
    try waitFor("No Masks panel") { stage.spoken.contains("Masks") }
    for option in Surroundings.Option.allCases where (option == .none) == transparent {
        seen.around.option = option
        try seen.inEach("Masks", in: appearances) {
            guard stage.spoken.contains("Masks") else { throw Failure("The Masks panel closed") }
            guard stage.spoken.contains("Limit to") else { throw Failure("The mask limit has no name") }
            try seen.read("Masks")
            guard option == .none else { return }
            seen.targeted = "Masks, Exposure"
            try seen.focus("Masks, Exposure", ring: false) {
                let box = window.convertFromScreen(stage.spoken.frame("Masks, Exposure"))
                try window.click(CGPoint(x: box.minX + 40, y: box.midY))
            }
            lib.keyboard.focusPhoto()
        }
    }
    return try seen.passed()
}

/// Dialogues lie on their own light. White is the hardest photo for them.
@MainActor func checkAppearanceDialogues(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let seen = try Pictured(root.appending(path: "Appearance dialogues")), lib = seen.lib, stage = seen.stage, white = [seen.photos[0]]
    defer { seen.close() }
    // One with plain words and one with fields. checkLabels opens them all.
    for sheet in [Sheet.removePhoto, .savePreset] {
        lib.sheet = sheet
        try waitFor("\(sheet.rawValue) does not open") { lib.dialogue == sheet }
        if sheet == .savePreset { try stage.someoneHasKeys(after: "Save Preset") }
        try seen.inEach(sheet.rawValue) {
            try seen.read(sheet.rawValue, more: 3, on: white)
            guard sheet == .savePreset else { return }
            try seen.focus("Preset folder") { try stage.clickField("Preset folder") }
            try seen.focus("Preset name") { try stage.clickField("Preset name") }
        }
        lib.cancelPresentation()
        try waitFor("\(sheet.rawValue) stays open") { lib.dialogue == nil }
    }
    return try seen.passed()
}

@MainActor func checkImportExportAppearance(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let seen = try Pictured(root.appending(path: "Import and Export appearance")), stage = seen.stage
    defer { seen.close() }
    seen.lib.exportSelection()
    try seen.inEach("Export") { try seen.read("Export") }
    // Shell takes its light from the first, Glow from the selection.
    let card = seen.folder.appending(path: "DCIM"), orange = NSColor(red: 1, green: 0.45, blue: 0, alpha: 1)
    let pictures = try [.white, orange, orange].map { try plainPicture(600, 400, colour: $0) }
    try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
    let names = (0..<8).map { "Long filename with a frame number 000\($0).jpg" }
    for (i, name) in names.enumerated() {
        let picture = pictures[i % pictures.count] + Data(repeating: 0, count: i)
        try picture.write(to: card.appending(path: name))
    }
    try stage.open(seen.folder, "Import 8 photos")
    try seen.inEach("Import") {
        try seen.read("Import", on: [seen.photos[0]])
        try seen.coloured("Import")
    }
    for size in [CGSize(width: 1100, height: 700), CGSize(width: 1280, height: 800), CGSize(width: 1440, height: 900), CGSize(width: 1900, height: 1080)] {
        stage.window.setContentSize(size)
        var columns: Int? = size.width == 1100 ? 3 : nil
        try seen.inEach("Import at \(Int(size.width))") {
            stage.window.contentView?.layoutSubtreeIfNeeded()
            let tiles = stage.spoken.all().filter { names.contains(stage.spoken.label($0)) }.map { stage.spoken.frame(of: $0) }
            guard tiles.count == names.count else { throw Failure("Missing full filenames in Import") }
            let count = tiles.count { !$0.isEmpty && $0.minY == tiles[0].minY }
            guard count > 0, columns == nil || count == columns else {
                throw Failure("Found \(count) Import columns, expected \(columns ?? 3)")
            }
            columns = count
        }
    }
    return try seen.passed()
}

/// Another appearance in the middle of something. Nothing is lost, done twice or let go.
@MainActor func checkAppearanceSwitch(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let others = WorkspaceAppearance.allCases.filter { $0 != .dark }, folder = root.appending(path: "Appearance switch")
    let lib = try localLibrary(folder, count: 4), stage = try Stage(lib), window = stage.window
    defer { stage.close(); choose(nil) }
    lib.personal = PersonalPresets(root: folder.appending(path: "Presets"))

    // A slider that is held. The first drag shows what it does without a switch.
    var expected: Double?
    for (photo, appearance) in zip(lib.photos, [nil] + others.map(Optional.some)) {
        choose(nil)
        lib.select(photo)
        try waitFor("No Exposure") { stage.spoken.frame("Exposure").width > 0 }
        try nextTurn("The panel did not follow")
        let box = window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
        let thumb = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
        let to = CGPoint(x: thumb.x + 24, y: thumb.y)
        try window.send(.leftMouseDown, at: thumb)
        try window.send(.leftMouseDragged, at: to)
        guard let held = lib.draft?.edits.exposure, held != 0 else { throw Failure("Exposure did not move, \(stage.state)") }
        if let appearance {
            choose(appearance)
            for _ in 0..<3 { try nextTurn("The window did not follow") }
            guard lib.holdingDrag, lib.draft?.edits.exposure == held else { throw Failure("\(appearance.rawValue) lets go of Exposure or moves it from \(held) to \(String(describing: lib.draft?.edits.exposure))") }
        }
        try window.send(.leftMouseUp, at: to)
        let saved = try lib.project.afterSaves().savedPhotos().first { $0.id == photo.id }?.edits.exposure
        guard !lib.holdingDrag, saved == held, saved == expected ?? held else { throw Failure("After \(appearance?.rawValue ?? "no switch") Exposure is saved as \(String(describing: saved)), not \(expected ?? held)") }
        expected = saved
        lib.undo?.undo()
        guard lib.active?.edits == photo.edits, lib.active?.id == photo.id else { throw Failure("One Undo does not take back the drag after \(appearance?.rawValue ?? "no switch")") }
    }

    // Half of a name.
    choose(nil)
    lib.beginPreset()
    try stage.someoneHasKeys(after: "Save Preset")
    try stage.write("S")
    for (appearance, letter) in zip(others, "and") {
        let before = stage.typed
        choose(appearance)
        for _ in 0..<3 { try nextTurn("The window did not follow") }
        guard lib.dialogue == .savePreset, stage.typed == before else { throw Failure("\(appearance.rawValue) turns “\(before ?? "")” into “\(stage.typed ?? "no field")”") }
        try stage.write(String(letter))
    }
    try stage.click("Check all")
    try stage.click("Save")
    try waitFor("The preset is not saved as Sand") { lib.personal.presets.map(\.name) == ["Sand"] && lib.dialogue == nil }
    return true
}

@MainActor func checkAppearanceExport(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let folder = root.appending(path: "Appearance during export")
    choose(.glow)
    defer { choose(nil) }
    let lib = try localLibrary(folder, count: 8), stage = try Stage(lib)
    defer { stage.close() }

    let out = folder.appending(path: "Exports")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
    lib.selected = Set(lib.photos.map(\.id))
    var options = ExportOptions()
    options.format = .tiff
    lib.export(try result("Export plan") { [options] in try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: out, options: options) })
    // Redrawing on every turn can keep the main actor from even starting the export.
    let choices = WorkspaceAppearance.allCases
    var switches = 0
    try waitFor("The export did not end") {
        guard lib.job != nil else { return true }
        if !lib.exporting.isEmpty, switches < choices.count {
            choose(choices[switches])
            switches += 1
        }
        return false
    }
    let files = try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
    guard switches > 1, lib.exportSummary?.groups.isEmpty != false, files == lib.photos.map({ $0.url.deletingPathExtension().lastPathComponent + ".tif" }).sorted() else {
        throw Failure("After \(switches) switches the export wrote \(files): \(lib.exportSummary?.details ?? [])")
    }
    return true
}
