import AppKit
import os
@testable import Flowstate
@testable import Grain

/// The line beside the number of files, and the question before an export that might not fit.
/// The drive is made up, so no check mounts a disk image or fills a real one.
@MainActor func checkExportRoom(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "ExportRoom", directoryHint: .isDirectory)
    let out = base.appending(path: "Out", directoryHint: .isDirectory)
    try manager.createDirectory(at: out, withIntermediateDirectories: true)
    let free = OSAllocatedUnfairLock<Int64?>(initialState: 1_234_000_000_000), before = Library.driveRoom
    let hold = OSAllocatedUnfairLock<DispatchGroup?>(initialState: nil)
    let heldReads = OSAllocatedUnfairLock(initialState: 0)
    Library.driveRoom = { folder in
        await DriveRoom.read(folder) { _ in
            if let gate = hold.withLock({ $0 }) {
                heldReads.withLock { $0 += 1 }
                gate.wait()
                return nil
            }
            return free.withLock { $0.map { DriveRoom(free: $0, name: "Field") } }
        }
    }
    defer { Library.driveRoom = before }

    func finished<T: Sendable>(_ failure: String, _ work: @escaping @MainActor () async throws -> T) throws -> T {
        var result: Result<T, Error>?
        Task { do { result = .success(try await work()) } catch { result = .failure(error) } }
        try waitFor(failure) { result != nil }
        guard let result else { throw Failure(failure) }
        return try result.get()
    }
    let engine = Imaging(previews: base)
    func photo(_ name: String, _ bytes: Data) throws -> Photo {
        let url = base.appending(path: name)
        try bytes.write(to: url)
        return try finished("Cannot add \(name)") { try await engine.ingest(url) }
    }
    let one = try photo("one.jpg", plainPicture(768, 512, white: 0.4)), two = try photo("two.jpg", plainPicture(768, 512, white: 0.6))
    let raw = try photo("raw.dng", shot(greyDNG(6000), shutter: 100, time: "2026:04:20 05:12:09"))
    let sibling = try photo("raw.jpg", plainPicture(768, 512, white: 0.5))
    guard !raw.camera.isEmpty, !raw.capture.isEmpty, sibling.capture.isEmpty,
          var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sibling)) as? [String: Any] else {
        throw Failure("The split pair needs matching cameras and a missing JPEG capture time")
    }
    record["camera"] = raw.camera
    let undated = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
    let project = try Project.fixture(at: base.appending(path: "Project"))
    try project.save([one, two, raw, undated])
    let stage = try Stage(Library(project: project)), lib = stage.lib
    defer { stage.close(); lib.previousExport = nil }

    func files() throws -> [String] { try manager.contentsOfDirectory(atPath: out.path).sorted() }
    func clear() throws { for name in try files() { try manager.removeItem(at: out.appending(path: name)) } }
    var line: String { stage.spoken.texts.first { $0.contains("on Field") } ?? "nothing" }
    func shows(_ step: String, _ words: [String]) throws {
        try waitFor("\(step): the line says “\(line)”") { words.allSatisfy(line.contains) }
    }
    func drive(_ bytes: Int64?) {
        free.withLock { $0 = bytes }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil,
                                                   userInfo: [NSWorkspace.volumeURLUserInfoKey: URL(filePath: "/Volumes/No such drive")])
    }
    func plan(_ format: ExportFormat, _ conflict: ExportConflict = .skip, maxJPEGBytes: Int? = nil) throws {
        var options = ExportOptions()
        (options.format, options.conflict) = (format, conflict)
        options.maxJPEGBytes = maxJPEGBytes
        lib.exportDraft = nil // Escape keeps the settings of the last visit.
        lib.previousExport = try finished("No export plan") {
            try await lib.worker.prepareExport([one, two], project: lib.photos, folder: out, options: options).previous
        }
    }
    func open(_ title: String) throws {
        try stage.key(14, "e", [.command, .shift])
        try waitFor("No \(title): \(stage.spoken.labels)") {
            stage.spoken.all().contains { stage.spoken.label($0) == title && $0.value(forKey: "accessibilityEnabled") as? Bool == true }
        }
    }
    func asks(_ title: String, _ words: String) throws {
        try waitFor("No question “\(title)”: \(stage.spoken.texts), \(stage.state)") { lib.replacement != nil && stage.spoken.texts.contains(title) }
        let found = stage.spoken.texts.filter { $0.contains("on Field") }
        guard found.contains(where: { $0.hasPrefix(words) }) else { throw Failure("The question says \(found) instead of \(words)") }
    }
    func again() throws {
        try open("Export 2 photos")
        try stage.click("Export Again")
    }
    func wrote(_ step: String, _ names: [String]) throws {
        try waitFor("\(step) did not write \(names): \((try? files()) ?? []), \(stage.state)") {
            guard lib.job == nil, lib.replacement == nil else { return false }
            return try files() == names
        }
    }

    func whileReaderIsHeld(_ step: String, _ names: [String], _ start: () throws -> Void) throws {
        let gate = DispatchGroup(), previous = heldReads.withLock { $0 }
        gate.enter()
        hold.withLock { $0 = gate }
        let first = Task { await Library.driveRoom(out) }
        do {
            defer { hold.withLock { $0 = nil }; gate.leave() }
            try waitFor("\(step) did not start the capacity reader") { heldReads.withLock { $0 } > previous }
            let neighbour = Task { await Library.driveRoom(base) }
            defer { neighbour.cancel() }
            try start()
            try wrote(step, names)
            guard heldReads.withLock({ $0 }) == previous + 1 else { throw Failure("\(step) started another capacity read on the same drive") }
        }
        _ = try finished("\(step) did not finish the released capacity read") { await first.value }
    }

    // The missing capture time splits the pair. Skipping one name removes its share of the estimate.
    try plan(.jpeg, maxJPEGBytes: 1_000)
    lib.selected = [raw.id, undated.id]
    lib.current = undated.id
    try open("Export 2 photos")
    try shows("Two JPEGs from the split pair", ["About 2 KB, 1.2 TB free on Field"])
    guard stage.spoken.texts.contains("2 files") else { throw Failure("The split pair does not show two files") }
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left Export open") { lib.sheet == nil }
    try Data([1]).write(to: out.appending(path: "raw.jpg"))
    try open("Export 2 photos")
    try shows("One JPEG left after a name is skipped", ["About 1 KB, 1.2 TB free on Field"])
    guard stage.spoken.texts.contains("1 file") else { throw Failure("The one-JPEG estimate is beside \(stage.spoken.texts)") }
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left Export open") { lib.sheet == nil }
    try clear()

    // Two TIFFs of 768 × 512 px at 8 bytes a pixel. Taking one out halves the size, and Undo brings it back.
    try plan(.tiff)
    lib.selected = [one.id, two.id]
    lib.current = one.id
    try open("Export 2 photos")
    try shows("On opening", ["About 6.3 MB, 1.2 TB free on Field"])
    try stage.click("Remove from export")
    try shows("Without one photo", ["About 3.1 MB, 1.2 TB free on Field"])
    try stage.key(6, "z", .command)
    try shows("After Undo", ["About 6.3 MB, 1.2 TB free on Field"])
    // Renaming keeps the same count. Hold destination planning so the old estimate would stay visible.
    try stage.clickField("Filename prefix")
    do {
        let gate = DispatchGroup(), reading = OSAllocatedUnfairLock(initialState: false)
        gate.enter()
        let blocked = Task {
            try await PhotoBudget.reading(out) {
                reading.withLock { $0 = true }
                gate.wait()
            }
        }
        defer { gate.leave(); blocked.cancel() }
        try waitFor("Destination planning was not held") { reading.withLock { $0 } }
        try stage.key(17, "t")
        try waitFor("The old estimate survived a rename with the same number of files") {
            lib.exportDraft?.options.prefix == "t" && !stage.spoken.texts.contains { $0.hasPrefix("About 6.3 MB") }
        }
        // The first name returns before its plan does. The old size may be wrong by now, so it stays away.
        try stage.key(51, "\u{7f}")
        try waitFor("The prefix stayed") { lib.exportDraft?.options.prefix == "" }
        try nextTurn("No turn after the prefix was gone")
        guard !stage.spoken.texts.contains(where: { $0.hasPrefix("About 6.3 MB") }) else { throw Failure("An old estimate came back with the old prefix") }
        try stage.key(17, "t")
    }
    try shows("After renaming", ["About 6.3 MB, 1.2 TB free on Field"])
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left Export open") { lib.sheet == nil }

    // A JPEG on screen tells its own size.
    try plan(.jpeg)
    try open("Export 2 photos")
    try shows("For JPEGs", ["About ", "1.2 TB free on Field"])
    try waitFor("The photo on screen did not help the estimate") { lib.exportDraft?.drawn.isEmpty == false }

    // Another drive, or this one filling up, changes the line in place. Export still works and asks.
    drive(700)
    try shows("On a full drive", ["Needs about ", "Only 700 bytes free on Field."])
    try stage.click("Export 2 photos")
    try asks("Export anyway?", "Needs about ")
    try stage.key(53, "\u{1b}")
    guard lib.replacement == nil, lib.sheet == .export, lib.exportDraft != nil, try files().isEmpty else {
        throw Failure("Escape did not go back to Export: \(stage.state), \(try files())")
    }
    try stage.key(36, "\r")
    try asks("Export anyway?", "Needs about ")
    try stage.click("Export Anyway")
    try wrote("Export Anyway", ["one.jpg", "two.jpg"])

    // One question for everything there is to ask. A drive that filled up since the line was drawn counts.
    drive(1_234_000_000_000)
    try plan(.jpeg, .replace)
    try open("Export 2 photos")
    try shows("Before Replace", ["About ", "1.2 TB free on Field"])
    free.withLock { $0 = 700 }
    try stage.click("Export 2 photos")
    try asks("Replace existing files?", "Needs about ")
    try stage.key(53, "\u{1b}")
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left Export open") { lib.sheet == nil }

    // Export Again closes Export and asks above the photo.
    try clear()
    try plan(.jpeg)
    try again()
    try asks("Export anyway?", "Needs about ")
    try stage.key(53, "\u{1b}")
    guard lib.sheet == nil, lib.job == nil, try files().isEmpty else { throw Failure("Escape after Export Again wrote \(try files())") }
    drive(1_234_000_000_000)
    try again()
    try wrote("Export Again", ["one.jpg", "two.jpg"])

    try clear()
    try plan(.jpeg)
    try open("Export 2 photos")
    try shows("Before holding the Export capacity read", ["1.2 TB free on Field"])
    try whileReaderIsHeld("Export while the drive won't report capacity", ["one.jpg", "two.jpg"]) { try stage.click("Export 2 photos") }
    try clear()
    try whileReaderIsHeld("Export Again while the drive won't report capacity", ["one.jpg", "two.jpg"]) { try again() }

    // Try Again asks above its report, and Escape keeps the report. RAW copies have exact sizes.
    try clear()
    try plan(.raw)
    lib.selected = [raw.id]
    let bytes = try Data(contentsOf: raw.url)
    try open("Export 1 photo")
    try shows("For a RAW copy", ["1.2 TB free on Field"])
    guard !line.contains("bout") else { throw Failure("A copy has no estimate: \(line)") }
    try Data([3]).write(to: raw.url)
    try stage.click("Export 1 photo")
    try waitFor("The changed RAW did not fail: \(stage.state)") { lib.job == nil && lib.exportSummary?.retry != nil }
    try bytes.write(to: raw.url)
    lib.show(.export)
    drive(700)
    try waitFor("No Try Again: \(stage.spoken.labels)") { stage.spoken.contains("Try Again") }
    try stage.click("Try Again")
    try asks("Export anyway?", "Needs ")
    try stage.key(53, "\u{1b}")
    try waitFor("Escape lost the report: \(stage.state)") { lib.replacement == nil && lib.exportSummary?.retry != nil && stage.spoken.contains("Try Again") }
    try whileReaderIsHeld("Try Again while the drive won't report capacity", ["raw.dng"]) { try stage.click("Try Again") }
    return true
}
