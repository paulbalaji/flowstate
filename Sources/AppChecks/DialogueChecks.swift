import AppKit
@testable import Flowstate
import Grain
import os
import SwiftUI

/// Every dialogue over the real workspace, with little in it or with a lot. Popovers and macOS's own panels size themselves.
@MainActor final class DialogueTour {
    struct Stop {
        let name: String
        let open: () throws -> Void
        /// Around a photo and beside a list of folders, space has a job.
        var working = false
    }

    let lib: Library, much: Bool, folder: URL
    /// The project that was updated has a window of its own.
    let main: Stage, updated: Stage
    private(set) var stage: Stage
    private(set) var stops = [Stop]()

    init(_ root: URL, much: Bool, count: Int = 160) throws {
        self.much = much
        folder = root.resolvingSymlinksInPath().appending(path: much ? "Much" : "Little", directoryHint: .isDirectory)
        let away = folder.appending(path: "Away"), moved = folder.appending(path: "Moved"), project = try Project.fixture(at: folder.appending(path: "Project"))
        let bytes = try plainPicture(480, 320, colour: .gray, middle: .white)
        var photos = [Photo]()
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        for i in 0..<(much ? count : 3) {
            let name = much ? "2026-04-20 A long name for a photograph from the harbour \(i).\(i == 3 ? "ARW" : "jpg")" : "frame-\(i).jpg"
            let url = folder.appending(path: name)
            // Only the first two are where the project expects them.
            if i < 2 { try bytes.write(to: url) } else { try Data("\(i)".utf8).write(to: moved.appending(path: name)) }
            let shot = CameraSettings.self, settings = #"{"serial":"\#(much ? i % 2 : 0)","focalLength":\#(much ? 10 + i : 35)}"#
            var photo = try workspacePhoto(i < 2 ? url : away.appending(path: name), bytes: i < 2 ? bytes : Data("\(i)".utf8),
                                           camera: much ? "NIKON ZR" : "", width: 480, height: 320, keywords: much ? (0..<8).map { "Keyword \(i + $0)" } : nil)
            photo.exif = try JSONDecoder().decode(shot, from: Data(settings.utf8))
            if much, i < 2 { photo.edits.exposure = Double(i) - 0.5 }
            photos.append(photo)
        }
        try project.save(photos)
        lib = try Library(project: project)
        lib.select(photos[0])
        lib.selectAll()
        main = try Stage(lib, whole: true)
        stage = main
        let old = try Project.fixture(at: folder.appending(path: "Old"))
        try old.save((0..<(much ? 14 : 1)).map { [folder] i in
            try workspacePhoto(folder.appending(path: "old-\(i).ARW"), bytes: Data([UInt8(i)]), camera: much ? "Camera with a long name \(i)" : "ILCE-7M4", version: 2)
        })
        updated = try Stage(Library(project: old), whole: true)
        lib.personal = PersonalPresets(root: folder.appending(path: "Presets"))
        stops = try plan()
    }

    func close() { main.close(); updated.close() }

    func resize(_ size: CGSize) { for stage in [main, updated] { stage.window.setContentSize(size) } }

    private func sheet(_ name: String, _ sheet: Sheet, working: Bool = false, then: @escaping () throws -> Void = {}) -> Stop {
        Stop(name: name, open: { [lib] in lib.sheet = sheet; try then() }, working: working)
    }

    private func plan() throws -> [Stop] {
        var stops = [
            sheet("Shooting Statistics", .statistics) { [stage] in try waitFor("No statistics") { stage.spoken.contains("Done") && stage.spoken.texts.contains { $0.hasSuffix(" mm") } } },
            sheet("New Collection", .album), sheet("New Smart Collection", .smart), sheet("New Snapshot", .snapshot), sheet("Remove Photo", .removePhoto),
            sheet("Credit and Keywords", .credit),
            sheet("Adjust Capture Time", .time),
            sheet("Adjust Capture Time, Shared events", .time) { [stage] in
                let view = stage.spoken
                for value in ["Offset", "Set reference", "Shared events"] {
                    try waitFor("Change did not reach \(value)") {
                        view.all().contains { view.label($0) == "Change" && view.read($0, "accessibilityValue") as? String == value }
                    }
                    if value != "Shared events" { try view.nudge("Change") }
                }
            },
            sheet("Copy Settings", .copySettings), sheet("Sync Settings", .syncSettings), sheet("Save Preset", .savePreset),
            sheet("Guides", .perspective, working: true),
            sheet("Lightroom import, reading", .classicImport),
            sheet("Find Originals", .findOriginals, working: true),
            Stop(name: "Possible moves", open: { [self] in
                (lib.possibleMoves, lib.trackedFolders, lib.reviewingMoves) = (Array(lib.photos.dropFirst(2)), [folder.appending(path: "Moved")], true)
                lib.sheet = .findOriginals
                try waitFor("No moves: \(stage.spoken.texts.suffix(12))") { stage.spoken.texts.contains { $0.hasPrefix("Matches") } }
            }),
            Stop(name: "Error", open: { [lib, much] in
                lib.error = much ? (1...60).map { "Photo \($0).jpg could not be read from the drive." }.joined(separator: " ") : "Cannot read this photo."
            })
        ]
        let out = folder.appending(path: "Out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let written = try (0..<(much ? 40 : 1)).map { i in
            let name = "Exported \(i).jpg", bytes = Data("Exported \(i)".utf8)
            for place in [folder, out] { try bytes.write(to: place.appending(path: name)) }
            return try workspacePhoto(folder.appending(path: name), bytes: bytes)
        }
        stops.append(Stop(name: "Replace existing files", open: { [lib] in
            var options = ExportOptions()
            options.conflict = .replace
            lib.replacement = try result("Files to replace") { [options] in try await lib.worker.prepareExport(written, project: written, folder: out, options: options) }
        }))
        // The second photo has the same picture, so it's as likely as the first.
        let export = folder.appending(path: "Export.jpg")
        try plainPicture(480, 320, colour: much ? .gray : .red, middle: much ? .white : .blue).write(to: export)
        stops.append(Stop(name: much ? "Exported edit, matches" : "Exported edit, no match", open: { [lib] in
            guard lib.findOriginal(export) else { throw Failure("No search") }
            try waitFor("No answer") { lib.originalSearch != nil }
        }, working: true))
        let base = folder.appending(path: "Classic"), many = much
        let classic = try classicFixture(base, count: much ? 9 : 1, edits: many ? """
          INSERT INTO AgLibraryFolderStack VALUES(1);INSERT INTO AgLibraryKeywordImage VALUES(1);INSERT INTO AgLibraryIPTC VALUES('A caption');
          INSERT INTO Adobe_libraryImageDevelopSnapshot VALUES(1);INSERT INTO Adobe_libraryImageDevelopHistoryStep VALUES(1);
          INSERT INTO AgLibraryRootFolder VALUES(2,'/Volumes/A drive that is away/');INSERT INTO AgLibraryFolder VALUES(2,2,'DCIM/');
          INSERT INTO AgLibraryFile VALUES(90,2,'away','jpg');
          INSERT INTO Adobe_images VALUES(90,'90',90,NULL,3,1,'Red','2026-04-20T05:10:00',24,16,'AB',NULL);
          """ : "")
        stops.append(Stop(name: "Lightroom import", open: { [lib] in
            lib.reviewClassic(classic)
            try waitFor("The catalogue was not read") { lib.job == nil }
            guard lib.classicPlan != nil else { throw Failure("Nothing to import: \(lib.error ?? "")") }
        }))
        return stops
    }

    /// Where the dialogue is in the window, from the top left.
    var place: CGRect {
        let frames = stage.spoken.all().filter { stage.spoken.read($0, "accessibilityIdentifier") as? String == "dialogue" }.map(stage.spoken.frame(of:))
        guard let frame = frames.first else { return .null }
        let inside = stage.window.convertFromScreen(frame)
        return CGRect(x: inside.minX, y: stage.spoken.host.bounds.height - inside.maxY, width: inside.width, height: inside.height)
    }

    func visit(_ stop: Stop, _ look: () throws -> Void) throws {
        try stop.open()
        try waitFor("\(stop.name) does not open") { lib.presenting && !place.isNull }
        try settle()
        try look()
        lib.error = nil
        lib.cancelPresentation()
        try waitFor("\(stop.name) stays open") { !lib.presenting && place.isNull }
    }

    /// Last, because it's open from the start and closes for good.
    func visitUpdate(_ look: (Stop) throws -> Void) throws {
        stage = updated
        defer { stage = main }
        guard updated.lib.upgrade != nil else { throw Failure("Nothing was updated") }
        try settle()
        try look(Stop(name: "Project updated", open: {}))
    }

    /// Until two turns leave it in one place.
    func settle() throws {
        var last = CGRect.null, turns = 0
        try waitFor("The dialogue keeps moving") {
            let now = place
            (last, turns) = (now, now == last ? turns + 1 : 0)
            return turns > 2
        }
    }

    func draw() throws -> Drawing {
        let host = stage.spoken.host, place = place.integral
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: place) else { throw Failure("Cannot draw a dialogue") }
        host.cacheDisplay(in: place, to: bitmap)
        guard let image = bitmap.cgImage else { throw Failure("No drawing") }
        return try Drawing(image)
    }
}

extension SpokenView {
    /// One step on or back, as VoiceOver does it.
    func nudge(_ name: String, back: Bool = false) throws {
        let action = Selector((back ? "accessibilityPerformDecrement" : "accessibilityPerformIncrement"))
        guard let target = all().first(where: { label($0) == name && $0.responds(to: action) }), target.perform(action) != nil else {
            throw Failure("Cannot change \(name)")
        }
        try nextTurn("\(name) did not change")
    }

    /// Texts with a number of photos or files that have less room than they need. VoiceOver reads the whole text even where a part
    /// is cut off, so this compares it with its place. Without a size it takes the smallest font, which never complains for nothing.
    func cutCounts(size: CGFloat = Style.small) -> [String] {
        let font = NSFont.figures(size)
        return all().compactMap { item in
            guard read(item, "accessibilityRole") as? String == "AXStaticText", let text = read(item, "accessibilityValue") as? String,
                  text.contains(/\d (photos?|files?)\b/) || text.contains(/\d in$/) else { return nil }
            let place = frame(of: item), lines = max(1, (place.height / 15).rounded(.down))
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            return place.width > 0 && place.width * lines + 1 < width ? "\(text) needs \(Int(width)) pt and has \(Int(place.width)) × \(Int(lines))" : nil
        }
    }
}

extension Drawing {
    /// The share of the height, or of the width, that the longest empty stretch takes. Empty is one colour from side to side, without the edge.
    func emptiest(upright: Bool = true) -> Double {
        let (long, wide) = upright ? (height, width) : (width, height), edge = 8
        return pixels.withUnsafeBytes { bytes in
            var run = 0, best = 0, last: UInt32?
            for line in stride(from: 0, to: long, by: 2) {
                func colour(_ i: Int) -> UInt32 { bytes.loadUnaligned(fromByteOffset: (upright ? line * width + i : i * width + line) * 4, as: UInt32.self) }
                let first = colour(edge), plain = stride(from: edge, to: wide - edge, by: 3).allSatisfy { colour($0) == first } ? first : nil
                run = plain != nil && plain == last ? run + 2 : 0
                last = plain
                best = max(best, run)
            }
            return Double(best) / Double(max(1, long))
        }
    }
}

extension DialogueTour {
    /// How much of its height may be one empty stretch.
    static let room = 0.25

    func faults(_ stop: Stop) throws -> [String] {
        let place = place, window = CGRect(origin: .zero, size: stage.spoken.host.bounds.size), name = "\(stop.name), \(much ? "with a lot" : "with little")"
        var faults = [String]()
        if !window.insetBy(dx: 7, dy: 7).contains(place) { faults.append("\(name) reaches past the window: \(place) in \(window.size)") }
        for button in stage.spoken.all() where stage.spoken.read(button, "accessibilityRole") as? String == "AXButton" {
            let title = stage.spoken.label(button)
            guard ["Done", "Cancel", "Save", "Sync", "Copy", "Apply", "OK", "Continue", "Replace", "Export", "Keep Editing"].contains(title) else { continue }
            let frame = stage.window.convertFromScreen(stage.spoken.frame(of: button))
            let inside = CGRect(x: frame.minX, y: window.height - frame.maxY, width: frame.width, height: frame.height)
            if inside.isEmpty || !place.insetBy(dx: -1, dy: -1).contains(inside) { faults.append("\(name) cuts off \(title)") }
        }
        if stop.name == "Find Originals" {
            let labels = stage.spoken.labels
            if !labels.contains("Go to folder") || !labels.contains(where: { $0.hasPrefix("Select current folder, ") }) {
                faults.append("Find Originals has the wrong folder labels")
            }
        }
        if stop.name == "Replace existing files", !stage.spoken.texts.contains(much ? "40 in" : "1 in") {
            faults.append("\(name) does not show the count separately from the folder")
        }
        faults += stage.spoken.cutCounts().map { "\(name) cuts off a count: \($0)" }
        if !stop.working {
            let empty = try draw().emptiest()
            if empty > Self.room { faults.append("\(name) is \(Int(place.height)) points high and \(Int(empty * 100))% of that is empty") }
        }
        return faults
    }
}

/// Little in a usual window shows space without a use. A lot in the smallest one shows what no longer fits.
@MainActor func checkDialogueSizes(_ root: URL, much: Bool) throws -> Bool {
    var faults = [String]()
    let tour = try DialogueTour(root.appending(path: "Dialogue sizes"), much: much, count: 40)
    defer { tour.close() }
    tour.resize(much ? WorkspaceLayout.minimum : CGSize(width: 1100, height: 830))
    for stop in tour.stops { try tour.visit(stop) { faults += try tour.faults(stop) } }
    try tour.visitUpdate { faults += try tour.faults($0) }
    guard faults.isEmpty else { throw Failure(faults.joined(separator: "; ")) }
    return true
}

/// What changes in an open dialogue moves its lower edge and nothing under the pointer.
@MainActor func checkDialogueStays(_ root: URL) throws -> Bool {
    let tour = try DialogueTour(root.appending(path: "Dialogue stays"), much: true, count: 60)
    defer { tour.close() }
    tour.resize(CGSize(width: 1100, height: 830))
    let stage = tour.stage
    func stop(_ name: String) throws -> DialogueTour.Stop {
        guard let stop = tour.stops.first(where: { $0.name == name }) else { throw Failure("No stop \(name)") }
        return stop
    }
    /// Does it and looks at every turn until `done`. Gives back the heights on the way.
    func watch(_ what: String, _ control: String?, _ act: () throws -> Void, until done: () -> Bool) throws -> [CGFloat] {
        func frame() -> CGRect { control.map(stage.spoken.frame) ?? .zero }
        let before = tour.place, held = frame()
        guard control == nil || !held.isEmpty else { throw Failure("No \(control ?? "") in \(what)") }
        var heights = [before.height]
        func look() throws {
            let now = tour.place
            guard now.minY == before.minY, now.minX == before.minX, now.width == before.width else { throw Failure("\(what) moved from \(before) to \(now)") }
            guard frame() == held else { throw Failure("\(control ?? "") moved in \(what), from \(held) to \(frame())") }
            if heights.last != now.height { heights.append(now.height) }
        }
        try act()
        try waitFor("\(what) did not change") { try look(); return done() }
        try tour.settle()
        try look()
        return heights
    }

    try tour.visit(stop("Shooting Statistics")) {
        // From sixty focal lengths to one unknown aperture and back.
        for back in [false, true] {
            let heights = try watch("Shooting Statistics", "Group by", { try stage.spoken.nudge("Group by", back: back) }) {
                stage.spoken.texts.contains { $0.hasSuffix(" mm") } == back
            }
            guard heights.count <= 2 else { throw Failure("Shooting Statistics flickers through \(heights)") }
        }
    }
    try tour.visit(stop("Adjust Capture Time")) {
        for _ in 0..<3 { _ = try watch("Adjust Capture Time", "Change", { try stage.spoken.nudge("Change") }) { true } }
    }
    try tour.visit(stop("Sync Settings")) {
        let warning = "White Balance will skip 1 photo."
        guard !stage.spoken.texts.contains(warning) else { throw Failure("The warning shows too early") }
        for (control, shown) in [("White Balance", true), ("Check none", false), ("Check all", true)] {
            let heights = try watch("Sync Settings", control, { try stage.click(control) }) { stage.spoken.texts.contains(warning) == shown }
            guard heights.count == 1 else { throw Failure("Sync Settings changes its height through \(heights)") }
        }
    }
    try tour.visit(stop("Possible moves")) {
        let heights = try watch("Find Originals", nil, { try stage.click("Check again") }) { stage.spoken.contains("Check again") }
        guard heights.count == 1 else { throw Failure("Find Originals changes its height through \(heights) while it searches") }
    }
    return true
}

/// However long the name of a folder is, the count beside it stays whole.
@MainActor func checkLongNames(_ root: URL) throws -> Bool {
    let base = root.resolvingSymlinksInPath().appending(path: "Long names"), name = String(repeating: "A week at the harbour ", count: 4).prefix(85) + "s"
    let folder = base.appending(path: String(name), directoryHint: .isDirectory), project = try Project.fixture(at: base.appending(path: "Project"))
    try project.save(["one.dng", "one.jpg"].map { try workspacePhoto(folder.appending(path: $0), bytes: Data($0.utf8)) })
    let stage = try Stage(Library(project: project), whole: true), lib = stage.lib
    defer { stage.close() }
    lib.scope = .folder(folder.path)
    try waitFor("The folder is empty") { lib.statisticsPhotos.count == 2 }
    lib.sheet = .statistics
    for size in [WorkspaceLayout.minimum, CGSize(width: 1100, height: 830), CGSize(width: 1500, height: 950)] {
        stage.window.setContentSize(size)
        try waitFor("No count at \(size)") { stage.spoken.texts.contains { $0.hasSuffix("1 photo, 2 files") } }
        try nextTurn("No layout at \(size)")
        let cut = stage.spoken.cutCounts()
        guard cut.isEmpty else { throw Failure("At \(size) \(cut)") }
        guard stage.spoken.texts.contains(where: { $0.hasPrefix(name) }) else { throw Failure("The folder has no name at \(size)") }
    }
    return true
}

/// Shooting Statistics never shows the rows of one choice below the name of another, and says that it's counting.
@MainActor func checkStatisticsWait(_ root: URL) throws -> Bool {
    let photos = try (0..<3).map { i in
        var photo = try workspacePhoto(root.appending(path: "wait-\(i).jpg"), bytes: Data([UInt8(i)]))
        photo.exif = try JSONDecoder().decode(CameraSettings.self, from: Data(#"{"focalLength":\#(35 + i)}"#.utf8))
        return photo
    }
    let held = OSAllocatedUnfairLock(initialState: true)
    func hold(_ on: Bool) { held.withLock { $0 = on } }
    let sheet = StatisticsSheet(photos: photos, scope: "All photos", dismiss: {}, count: { photos, field in
        while held.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
        return ShootingStats(photos, by: field)
    })
    // Check the first layout, before even a slow count shows its spinner. Give VoiceOver
    // the workspace behind it to find even if the whole dialogue is missing.
    var size = WorkspaceLayout.minimum
    size.height -= TopBar.height
    let view = try SpokenView(Button("Workspace") {}.frame(width: size.width, height: size.height).overlay { sheet }, size: size)
    defer { hold(false); view.close() }
    var place: CGRect { view.all().first { view.read($0, "accessibilityIdentifier") as? String == "dialogue" }.map(view.frame(of:)) ?? .zero }
    var lengths: [String] { view.texts.filter { $0.hasSuffix(" mm") } }
    var turning: Bool { !view.views(NSProgressIndicator.self).isEmpty }

    let done = view.frame("Done")
    guard !done.isEmpty, place.contains(done) else { throw Failure("Cannot close Shooting Statistics while it opens: \(done) in \(place)") }
    try waitFor("Nothing says that the photos are being counted: \(view.texts)") { view.texts.contains("Counting photos…") && view.contains("Done") && turning }
    hold(false)
    try waitFor("No numbers, only \(view.texts), spinner \(turning)") { lengths.count == 3 && !turning }
    let open = place
    hold(true)
    try view.nudge("Group by")
    guard lengths.isEmpty else { throw Failure("\(lengths) stand below Aperture") }
    try waitFor("Nothing turns while the photos are counted again") { turning }
    guard place == open, lengths.isEmpty else { throw Failure("The window went from \(open) to \(place) with \(lengths) while it waits") }
    hold(false)
    try waitFor("No rows for Aperture") { view.texts.contains("Not recorded") && !turning }
    return true
}
