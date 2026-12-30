import AppKit
@testable import Flowstate
import Foundation
import Grain
import SwiftUI

/// As in Settings. Windows that are open follow at once.
@MainActor func choose(_ appearance: WorkspaceAppearance) { UserDefaults.standard.set(appearance.rawValue, forKey: ChosenAppearance.setting) }

/// The same in Dark, Islands, Shell and Glow, for what is drawn differently in each. One run says what is wrong in all of them.
@MainActor func inEveryAppearance(_ body: (WorkspaceAppearance) throws -> Void) throws {
    defer { UserDefaults.standard.removeObject(forKey: ChosenAppearance.setting) }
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
        var body: some View { Color.clear.onAppear { around.light = still } }
    }
}

private extension Drawing {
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
        let catalogue = try Catalogue.fixture(at: root.appending(path: "Project"))
        try catalogue.save(photos)
        lib = try Library(catalogue: catalogue)
        around.option = .none
        let projects = Projects(library: lib)
        stage = try Stage(lib, in: FineWindow(height: 1200), BelowTopBar(projects: projects) { [lib, around] _ in
            Workspace(lib: lib, projects: projects, canvasShade: .constant(Style.canvasShade)).modifier(CardMonitor(lib: lib))
                .background(Surroundings.Light(around: around))
        }.environment(\.controlActiveState, .key).modifier(Surroundings.Modifier(around: around)))
        lib.select(photos[0])
    }

    func close() {
        stage.close()
        around.restore()
        UserDefaults.standard.removeObject(forKey: ChosenAppearance.setting)
    }

    /// One run says what is wrong in all of them.
    func inEach(_ page: String, _ body: () throws -> Void) throws {
        for appearance in WorkspaceAppearance.allCases {
            choose(appearance)
            current = appearance
            try nextTurn("The window did not follow")
            let began = ContinuousClock.now; defer { print("  \(page) \(appearance.rawValue) \(began.duration(to: .now))") } // TEMP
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
        if let dump = ProcessInfo.processInfo.environment["FOUR_DUMP"] { shots += 1; try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dump)/\(shots)-\(current.rawValue)-\(around.option.rawValue)-\(lib.active?.name ?? "").png")) } // TEMP
        return try Drawing(image)
    }
    private var shots = 0 // TEMP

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
                if found < least, found > 1.2 {
                    failures.append(String(format: "%.2f to 1 in \(current.rawValue) on \(photo.name), \(around.option.rawValue), \(page): \(name)", found))
                }
            }
        }
        if lib.current != self.photos[0].id { lib.select(self.photos[0]) }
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

/// The panels of every page, also with the two options of System Settings that take their transparency away.
@MainActor func checkAppearancePanels(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let seen = try Pictured(root.appending(path: "Appearance panels")), lib = seen.lib, stage = seen.stage, window = stage.window
    defer { seen.close() }
    try seen.inEach("Library") {
        try seen.sameLayout("Library")
        try seen.read("Library")
        try seen.focus("Search photos") { try stage.clickField("Search photos") }
        try window.click(CGPoint(x: seen.host.bounds.midX, y: 200))
        try waitFor("The search field keeps the keyboard") { !(window.firstResponder is NSTextView) }
    }
    lib.send(.develop)
    try waitFor("No histogram") { stage.spoken.contains("RGB histogram of current preview") }
    try seen.inEach("Develop") {
        try seen.sameLayout("Develop")
        try seen.read("Develop")
    }
    for photo in seen.photos.reversed() {
        lib.select(photo)
        try paint(lib)
    }
    try waitFor("No Masks panel") { stage.spoken.contains("Masks") }
    for option in Surroundings.Option.allCases {
        seen.around.option = option
        try seen.inEach("Masks") {
            guard stage.spoken.contains("Masks") else { throw Failure("The Masks panel closed") }
            try seen.read("Masks")
            guard option == .none else { return }
            seen.targeted = "Masking, Exposure"
            try seen.focus("Masking, Exposure", ring: false) {
                let box = window.convertFromScreen(stage.spoken.frame("Masking, Exposure"))
                try window.click(CGPoint(x: box.minX + 40, y: box.midY))
            }
            lib.keyboard.focusPhoto()
        }
    }
    return try seen.passed()
}

/// Import, Export and the dialogues, which lie on their own light. White is the hardest photo for them.
@MainActor func checkAppearanceDialogues(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let seen = try Pictured(root.appending(path: "Appearance dialogues")), lib = seen.lib, stage = seen.stage, white = [seen.photos[0]]
    defer { seen.close() }
    for sheet in Sheet.allCases {
        // Two are pages, two look like another one, and one needs a catalogue from Lightroom.
        if [.ingest, .export, .rename, .renamePreset, .syncSettings, .classicImport].contains(sheet) { continue }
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
    try seen.inEach("An error") {
        lib.error = "The photo could not be read."
        try waitFor("No error") { stage.spoken.contains("OK") }
        try seen.focus("OK") { NSApp.sendEvent(try stage.keyEvent(48, "\t")) }
        try seen.read("An error", more: 1, on: white)
        lib.cancelPresentation()
    }
    lib.exportSelection()
    try seen.inEach("Export") { try seen.read("Export") }
    // A card with two new photos and one that is already in the project.
    let card = seen.folder.appending(path: "DCIM"), picture = try Data(contentsOf: seen.photos[0].url)
    try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
    for i in 0...2 { try (picture + Data(repeating: 0, count: i)).write(to: card.appending(path: "\(i).jpg")) }
    do { try stage.open(seen.folder, "Import 2 photos") } catch { print("IMPORT", stage.spoken.labels.suffix(40), stage.spoken.texts.suffix(20)); throw error } // TEMP
    try seen.inEach("Import") { try seen.read("Import", on: white) }
    return try seen.passed()
}
