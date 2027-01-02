import AppKit
@testable import Flowstate
@testable import Grain
import os

/// A small RAW of a scene without end, seen by a camera that turns in place.
func turningRAW(yaw: Double, pitch: Double = 0, scene: UInt64 = 1) throws -> Data {
    let width = 768, height = 512, focal = 700.0
    let ends = (cos(yaw), sin(yaw), cos(pitch), sin(pitch))
    func noise(_ x: Double, _ y: Double, _ seed: UInt64) -> Double {
        func corner(_ x: Int, _ y: Int) -> Double {
            var v = UInt64(bitPattern: Int64(x &* 73_856_093 ^ y &* 19_349_663)) ^ seed &* 0x9E37_79B9_7F4A_7C15
            v = (v ^ v >> 30) &* 0xBF58_476D_1CE4_E5B9
            v = (v ^ v >> 27) &* 0x94D0_49BB_1331_11EB
            return Double((v ^ v >> 31) >> 11) / Double(1 << 53)
        }
        let (u, v) = (floor(x), floor(y)), (i, j) = (Int(u), Int(v)), (a, b) = (x - u, y - v)
        return (corner(i, j) * (1 - a) + corner(i + 1, j) * a) * (1 - b) + (corner(i, j + 1) * (1 - a) + corner(i + 1, j + 1) * a) * b
    }
    var file = try greyDNG(0).dropLast(width * height * 2)
    for row in 0..<height {
        for column in 0..<width {
            let x = Double(column) - 383.5, y = Double(row) - 255.5
            let down = y * ends.2 - focal * ends.3, ahead = focal * ends.2 + y * ends.3
            let across = atan2(x, ahead) + atan2(ends.1, ends.0), lift = atan2(down, hypot(x, ahead))
            let light = noise(across * 40, lift * 40, scene) * 0.5 + noise(across * 110, lift * 110, scene + 9) * 0.5
            withUnsafeBytes(of: UInt16(1200 + light * light * 9000).littleEndian) { file.append(contentsOf: $0) }
        }
    }
    return Data(file)
}

/// The same RAW with what a camera writes about a shot. The directory moves behind the pixels.
/// A `shared` time belongs to two entries, so nobody can change just one of them.
func shot(_ raw: Data, shutter: UInt32, time: String, shared: Bool = false) -> Data {
    func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    func number(_ at: Int, _ size: Int) -> Int { raw[at..<at + size].reversed().reduce(0) { $0 << 8 | Int($1) } }
    func entry(_ tag: UInt16, _ type: UInt16, _ count: Int, _ value: Data) -> Data {
        bytes(tag) + bytes(type) + bytes(UInt32(count)) + value + Data(count: 4 - value.count)
    }
    var file = raw
    func keep(_ data: Data) -> Data {
        defer { file.append(data) }
        return bytes(UInt32(file.count))
    }
    let taken = keep(Data((time + "\0").utf8))
    let entries = [entry(33434, 5, 1, keep(bytes(UInt32(1)) + bytes(shutter))), entry(33437, 5, 1, keep(bytes(UInt32(8)) + bytes(UInt32(1)))),
                   entry(34855, 3, 1, bytes(UInt16(200))), entry(36867, 2, 20, taken)] + (shared ? [entry(36868, 2, 20, taken)] : [])
    let block = entry(34665, 4, 1, keep(bytes(UInt16(entries.count)) + entries.reduce(Data(), +) + Data(count: 4)))
    let start = number(4, 4) + 2, all = (0..<number(start - 2, 2)).map { raw.subdata(in: start + 12 * $0..<start + 12 * $0 + 12) }
    let after = all.firstIndex { Int($0[0]) | Int($0[1]) << 8 > 34665 } ?? all.count
    let directory = keep(bytes(UInt16(all.count + 1)) + (all[..<after] + [block] + all[after...]).reduce(Data(), +) + Data(count: 4))
    file.replaceSubrange(4..<8, with: directory)
    return file
}

enum PanoramaRun: String {
    case merge = "Panorama", trouble = "Panorama trouble", stops = "Panorama stops", limits = "Panorama limits"
    case drive = "Panorama drive", quitting = "Panorama quitting"
    case afterwards = "Panorama afterwards", retry = "Panorama retry", copies = "Panorama copies", time = "Panorama time"
}

private let panoramaFixtures = Result {
    try (0..<3).map { i in try turningRAW(yaw: Double(i) * 0.5, pitch: i == 1 ? 0.03 : 0) }
}

/// PANORAMA_PHOTOS and PANORAMA_PICTURES try real photos and keep what the window shows.
@MainActor func checkPanoramas(_ root: URL, _ run: PanoramaRun) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: run.rawValue), home = base.appending(path: "Home"), shoot = base.appending(path: "Shoot")
    for folder in [home, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let project = try Project.fixture(at: home)
    try project.save([])
    var list = ProjectList(home: home)
    _ = list.opened(project.file, identity: ProjectIdentity(at: project.file), bookmark: nil)
    for (i, frame) in try panoramaFixtures.get().enumerated() {
        var raw = frame
        if run == .limits || run == .time { raw = shot(raw, shutter: i == 1 ? 250 : 200, time: "2026:05:01 10:00:0\(i)") }
        try raw.write(to: shoot.appending(path: "turn-\(i).dng"))
    }
    for i in 0..<2 where run == .time {
        try shot(turningRAW(yaw: Double(i) * 0.5, scene: 7), shutter: 200, time: "2026:05:01 12:00:0\(i)", shared: true)
            .write(to: shoot.appending(path: "fixed-\(i).dng"))
    }
    if run == .trouble || run == .drive {
        try plainPicture(768, 512, white: 0.6).write(to: shoot.appending(path: "turn-1.jpg"))
    }
    if run == .trouble {
        try turningRAW(yaw: 0.2, scene: 7).write(to: shoot.appending(path: "other.dng"))
        try turningRAW(yaw: 0.7, scene: 7).write(to: shoot.appending(path: "other-2.dng"))
        try plainPicture(768, 512, white: 0.4).write(to: shoot.appending(path: "alone.jpg"))
        var camera = try turningRAW(yaw: 0.5)
        while let name = camera.prefix(1024).range(of: Data("Synthetic".utf8)) { camera.replaceSubrange(name, with: Data("Different".utf8)) }
        try camera.write(to: shoot.appending(path: "camera.dng"))
        try FileManager.default.copyItem(at: shoot.appending(path: "turn-0.dng"), to: shoot.appending(path: "twin.dng"))
    }
    let output = base.appending(path: "Panorama.txt")
    defer { if CommandLine.arguments.last == "panorama" { print((try? String(contentsOf: output, encoding: .utf8)) ?? "") } }
    try runInApp([run.rawValue], home: home, output: output, environment: ["PANORAMA_SHOOT": shoot.path])
    return true
}

/// The project, its photos and what a person does with them.
@MainActor struct Shoot {
    let projects: Projects
    let stage: Stage
    let files: [URL]
    var lib: Library { stage.lib }
    var folder: URL { files[0].deletingLastPathComponent() }
    var trash: URL { Projects.home.appending(path: "Trash") }

    init(_ projects: Projects, _ files: [URL]) throws {
        (self.projects, self.files) = (projects, files)
        menuStep("Open workspace")
        try waitFor("No workspace") { !projects.busy && projects.library?.keyboard.view?.window != nil }
        let window = projects.library?.keyboard.view?.window
        window?.close()
        window?.contentView = nil
        stage = try Stage(projects: projects)
        let lib = stage.lib
        if lib.photos.isEmpty {
            lib.ingest(files, destination: nil, photographer: "")
            try waitFor("The photos were not added") { lib.job == nil && lib.photos.count == files.count }
            menuStep("Added \(files.count) photos")
        }
        if lib.page != .library { try stage.click("Library") }
    }

    func menu(_ title: String) throws {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        for menu in menus { menu.delegate?.menuNeedsUpdate?(menu) }
        guard let item = menus.flatMap(\.items).first(where: { $0.title == title }), let menu = item.menu else { throw Failure("No \(title) in the menus") }
        guard item.isEnabled else { throw Failure("\(title) is off for \(lib.selected.count) photos") }
        menu.performActionForItem(at: menu.index(of: item))
    }

    /// While the app looks at them itself, the menu only offers to stop that.
    func photo(_ name: String) throws -> Photo {
        guard let photo = lib.photos.first(where: { $0.name == name }) else { throw Failure("No \(name): \(lib.status) \(lib.error ?? "") \(try extra())") }
        return photo
    }

    /// What VoiceOver calls the photo, with its marks.
    private func cell(_ name: String) -> String? { stage.spoken.labels.first { $0.hasPrefix(name) } }

    func click(_ name: String, modifiers: NSEvent.ModifierFlags = []) throws {
        try waitFor("Grid does not show \(name): \(stage.spoken.labels)") { cell(name) != nil }
        if let label = cell(name) { try stage.click(label, modifiers: modifiers) }
    }

    func pick(_ names: [String]) throws {
        // A message that is still fading out takes the first click.
        let first = try photo(names[0]).id
        try waitFor("A click does not select \(names[0])") {
            try click(names[0])
            return lib.selected == [first]
        }
        for name in names.dropFirst() { try click(name, modifiers: .command) }
        guard lib.selected.count == names.count else { throw Failure("Selected \(lib.selected.count) instead of \(names)") }
    }

    func preview(_ names: [String]) throws {
        try pick(names)
        let start = ContinuousClock.now
        try menu("Merge to Panorama…")
        try waitFor("No preview of the panorama: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the panorama") }
        menuStep("Preview after \(start.duration(to: .now))")
    }

    func merge() throws {
        let start = ContinuousClock.now
        try stage.click("Merge")
        try waitFor("The merge did not end: \(lib.status)") { lib.job == nil }
        menuStep("Merged after \(start.duration(to: .now))")
    }

    /// Lets the first reads of photos through and holds the next one until `work` signals.
    func holding(_ free: Int, of file: String? = nil, _ work: (DispatchSemaphore, () -> Bool) throws -> Void) throws {
        // A look that the audit of the originals already takes is shared, and wouldn't count.
        try waitFor("The originals are still being checked") { !lib.checkingOriginals }
        let gate = DispatchSemaphore(value: 0), asked = OSAllocatedUnfairLock(initialState: 0), names = file.map { [$0] } ?? Set(files.map(\.lastPathComponent))
        PhotoBudget.asking = { url in
            guard names.contains(url.lastPathComponent) else { return }
            let turn = asked.withLock { $0 += 1; return $0 }
            if turn == free + 1 { gate.wait() }
        }
        defer { PhotoBudget.asking = { _ in }; gate.signal() }
        try work(gate) { asked.withLock { $0 } > free }
    }

    /// Everything in the folder that wasn't there at first, hidden files too.
    func extra() throws -> [String] {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).subtracting(files.map(\.lastPathComponent)).sorted()
    }

    /// What the window shows, in every appearance.
    func picture(_ name: String, in pictures: URL?) throws {
        guard let pictures else { return }
        let host = stage.spoken.host
        for appearance in WorkspaceAppearance.allCases {
            choose(appearance)
            for _ in 0..<3 { try nextTurn("The window did not follow") }
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("No picture") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: pictures.appending(path: "\(name)-\(appearance.rawValue).png"))
        }
        choose(nil)
    }

    func finished<T: Sendable>(_ failure: String, _ work: @escaping @MainActor () async throws -> T) throws -> T {
        var result: Result<T, Error>?
        Task { do { result = .success(try await work()) } catch { result = .failure(error) } }
        try waitFor(failure) { result != nil }
        guard let result else { throw Failure(failure) }
        return try result.get()
    }
}

@MainActor func checkPanorama(_ projects: Projects, _ run: PanoramaRun) throws {
    let environment = ProcessInfo.processInfo.environment
    guard let folder = environment["PANORAMA_PHOTOS"] ?? environment["PANORAMA_SHOOT"] else { throw Failure("No photos") }
    let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
    let shoot = try Shoot(projects, files)
    defer { shoot.stage.close() }
    switch run {
    case .merge: try mergeTwice(shoot, pictures: environment["PANORAMA_PICTURES"].map { URL(fileURLWithPath: $0) })
    case .trouble: try rejectSelection(shoot)
    case .drive: try loseDrive(shoot)
    case .quitting: try quitDuringMerge(shoot)
    case .stops: try stopEverywhere(shoot)
    case .limits: try meetLimits(shoot)
    case .afterwards: try editPanorama(shoot)
    case .retry: try retryPanorama(shoot)
    case .copies: try turnAndCopy(shoot)
    case .time: try correctTimes(shoot)
    }
}

@MainActor private func mergeTwice(_ shoot: Shoot, pictures: URL?) throws {
    let stage = shoot.stage, lib = shoot.lib, files = shoot.files, names = files.map(\.lastPathComponent)
    let stem = files[0].deletingPathExtension().lastPathComponent
    let originals = try files.map { try Data(contentsOf: $0) }
    try shoot.preview(names)
    try shoot.picture("preview", in: pictures)
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left the window open") { lib.sheet == nil }
    guard try shoot.extra().isEmpty, lib.photos.count == files.count else { throw Failure("Cancel left \(try shoot.extra())") }

    // The second one gets a number. Neither touches the originals.
    for name in [stem + "-Panorama.dng", stem + "-Panorama-2.dng"] {
        try shoot.preview(names)
        try shoot.merge()
        let panorama = try shoot.photo(name), first = lib.photos[0]
        guard panorama.width > first.width, !panorama.hasEdits, panorama.digest.count == 64, panorama.dngDigest?.count == 64, lib.selected == [panorama.id],
              panorama.camera == first.camera, panorama.capture == first.capture else {
            throw Failure("\(name) has \(panorama.width) × \(panorama.height), edits \(panorama.hasEdits), camera “\(panorama.camera)” for “\(first.camera)”, time “\(panorama.capture)” for “\(first.capture)”, \(lib.selected.count) selected, digests \(panorama.digest) \(panorama.dngDigest ?? "none")")
        }
    }
    guard try shoot.extra() == [stem + "-Panorama-2.dng", stem + "-Panorama.dng"].sorted(), try files.map({ try Data(contentsOf: $0) }) == originals else {
        throw Failure("The folder has \(try shoot.extra()), or an original changed")
    }
    try stage.click("Develop")
    try waitFor("The panorama did not open in Develop: \(lib.error ?? "")") { lib.develop && stage.spoken.frame("Exposure").width > 0 }
    try shoot.picture("develop", in: pictures)
}

@MainActor private func rejectSelection(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib
    let raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], count = lib.photos.count
    for (names, sentence) in [(["turn-0.dng", "alone.jpg"], "alone.jpg isn’t a RAW photo. A panorama needs RAW photos."),
                              (["turn-1.dng", "turn-1.jpg"], "Choose at least two different photos."),
                              (["turn-0.dng", "twin.dng"], "Choose at least two different photos."),
                              (["turn-0.dng", "turn-1.dng", "camera.dng"], "camera.dng is from another camera. Choose photos from one camera."),
                              (["turn-0.dng", "turn-1.dng", "other.dng"], "other.dng doesn’t overlap enough with its neighbours. Leave it out, or add a photo between them."),
                              (raws + ["other.dng", "other-2.dng"], "This is more than one panorama. other.dng and other-2.dng belong together. Merge them on their own, or add a photo between them and the rest.")] {
        try shoot.pick(names)
        try shoot.menu("Merge to Panorama…")
        menuStep("Open for \(names)")
        try waitFor("Instead of “\(sentence)” the window says \(stage.spoken.texts)") { stage.spoken.texts.contains(sentence) }
        menuStep(sentence)
        try stage.click("Merge")
        guard lib.sheet == .panorama, lib.job == nil else { throw Failure("Merge works for \(names)") }
        try stage.click("Cancel")
        try waitFor("Cancel left the window open") { lib.sheet == nil }
        guard try shoot.extra().isEmpty, lib.photos.count == count, lib.job == nil else { throw Failure("A rejected selection left a file or a job") }
    }
}

@MainActor private func loseDrive(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, manager = FileManager.default
    let raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], count = lib.photos.count
    /// Nothing new in the folder or the project.
    func clean(_ step: String) throws {
        guard try shoot.extra().isEmpty, lib.photos.count == count, lib.job == nil else { throw Failure("\(step) left \(try shoot.extra()), \(lib.photos.count) photos") }
    }
    func fails(_ step: String, _ sentence: String) throws {
        guard let error = lib.error, error.hasPrefix(sentence) else { throw Failure("\(step) says \(lib.error ?? lib.status)") }
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the message") { lib.error == nil }
        try clean(step)
    }

    // A RAW stands for the JPEG taken with it.
    try shoot.preview(raws + ["turn-1.jpg"])
    guard stage.spoken.texts.contains(where: { $0.hasPrefix("3 photos · ") }) else { throw Failure("A JPEG counts twice: \(stage.spoken.texts)") }
    guard chmod(shoot.folder.path, 0o555) == 0 else { throw Failure("Cannot change permissions") }
    defer { chmod(shoot.folder.path, 0o755) }
    try shoot.merge()
    chmod(shoot.folder.path, 0o755)
    try fails("A folder without permission", "Can’t write to “Shoot” on “")

    // The drive goes away between the preview and Merge.
    try shoot.preview(raws)
    let away = shoot.folder.deletingLastPathComponent().appending(path: "Away"), gone = "turn-0.dng isn’t available. Reconnect its drive and try again."
    try manager.moveItem(at: shoot.folder, to: away)
    try shoot.merge()
    try manager.moveItem(at: away, to: shoot.folder)
    try fails("A drive that is gone", gone)

    // Or already while the originals are read. Without saved pictures there is no first look.
    let previews = try shoot.finished("No previews") { [lib] in await lib.viewer.previews }
    for saved in try manager.contentsOfDirectory(at: previews, includingPropertiesForKeys: nil) { try manager.removeItem(at: saved) }
    try shoot.pick(raws)
    menuStep("Picked photos without saved pictures")
    // Let the merged-file check through, then hold a selected original.
    try shoot.holding(1, of: raws[0]) { gate, held in
        try shoot.menu("Merge to Panorama…")
        try waitFor("While the originals are read the window says \(stage.spoken.texts)") { held() && stage.spoken.texts.contains("3 photos · Reading originals…") }
        guard !stage.spoken.contains("First look") else { throw Failure("A first look without saved pictures") }
        menuStep("Reading originals…")
        try manager.moveItem(at: shoot.folder, to: away)
        gate.signal()
        try waitFor("Without its photos the window says \(stage.spoken.texts)") { stage.spoken.texts.contains(gone) && stage.spoken.texts.contains("3 photos") }
        try manager.moveItem(at: away, to: shoot.folder)
    }
    try stage.click("Cancel")
    try waitFor("Cancel left the window open") { lib.sheet == nil }
    try clean(gone)

    // The drive fills up while the file grows.
    try shoot.preview(raws)
    MergedFile.room.withLock { $0 = 1_000_000 }
    defer { MergedFile.room.withLock { $0 = .max } }
    try shoot.merge()
    MergedFile.room.withLock { $0 = .max }
    guard lib.error?.hasSuffix(" is full. Free up space and try again. Originals are safe. No partial file was saved.") == true else {
        throw Failure("A full drive says \(lib.error ?? lib.status)")
    }
    try fails("A full drive", "")
}

@MainActor private func quitDuringMerge(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib
    let raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], count = lib.photos.count
    // Stop and Quit while the file is there but not finished.
    let quitting = Quitting()
    quitting.projects = shoot.projects
    func hold(_ then: () throws -> Void) throws {
        try shoot.preview(raws)
        let release = try shoot.finished("No reservation") { [lib] in await lib.viewer.startPhoto(lib.photos[0], .screen) }
        defer { release() }
        try stage.click("Merge")
        try waitFor("The merge did not start: \(lib.status)") { try stage.spoken.contains("Stop") && lib.status == "Merging 3 photos…" && !shoot.extra().isEmpty }
        guard lib.exportProgress == nil, lib.photos.count == count else { throw Failure("A merge looks like an export or shows a photo too early") }
        try then()
    }
    try hold {
        shoot.projects.showWall()
        guard shoot.projects.locked == "Finish merging before switching projects" else { throw Failure("Projects says \(shoot.projects.locked ?? "nothing")") }
        shoot.projects.closeWall()
        var question = ""
        quitting.ask = { question = $0.messageText; return false }
        guard quitting.applicationShouldTerminate(NSApp) == .terminateCancel, question == "Quit while merging?", lib.job != nil else { throw Failure("Quit asks “\(question)”") }
        try waitFor("Projects stayed open") { stage.spoken.contains("Stop") }
        try stage.click("Stop")
        try waitFor("Stop did not end the merge") { lib.job == nil }
    }
    try waitFor("Stop left \((try? shoot.extra()) ?? [])") { try shoot.extra().isEmpty }
    guard lib.status == "Cancelled", lib.error == nil else { throw Failure("Stop says \(lib.error ?? lib.status)") }
    guard lib.photos.count == count else { throw Failure("Stop left a photo in the project") }
    try hold {
        var answer: Bool?
        quitting.ask = { _ in true }
        quitting.end = { answer = $0 }
        guard quitting.applicationShouldTerminate(NSApp) == .terminateLater else { throw Failure("Quit did not wait for the merge") }
        try waitFor("Quit did not end the merge") { answer == true }
    }
    try waitFor("Quit left \((try? shoot.extra()) ?? [])") { try shoot.extra().isEmpty }
}

@MainActor private func stopEverywhere(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, raws = shoot.files.map(\.lastPathComponent), center = NotificationCenter.default
    func clean(_ step: String) throws {
        try waitFor("\(step) left \((try? shoot.extra()) ?? []), \(PhotoBudget.counts)") {
            try shoot.extra().isEmpty && lib.job == nil && lib.photos.count == raws.count && PhotoBudget.counts.running == 0
        }
        guard lib.error == nil else { throw Failure("\(step) says \(lib.error ?? "")") }
        menuStep(step)
    }
    func close() throws {
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the window open") { lib.sheet == nil }
    }

    // Visit each read in arrival order before the preview, then try again at once.
    try shoot.pick(raws)
    var reads = 0, more = true
    while more {
        try shoot.holding(reads) { gate, held in
            try shoot.menu("Merge to Panorama…")
            try waitFor("No preview, and read \(reads + 1) did not start: \(stage.spoken.texts)") { held() || stage.spoken.contains("Preview of the panorama") }
            more = held()
            try close()
            gate.signal()
            guard more else { return }
            try shoot.menu("Merge to Panorama…")
            try waitFor("No second preview after read \(reads + 1): \(stage.spoken.texts)") { stage.spoken.contains("Preview of the panorama") }
            try close()
        }
        try clean("Cancel at read \(reads + 1)")
        if more { reads += 1 }
    }
    // Fewer would mean that the hook missed some.
    guard reads >= 4 * raws.count else { throw Failure("A preview read its \(raws.count) photos only \(reads) times") }
    // Each photo is first checked for availability, then read into the partial file.
    let ordered = Panorama.shots(lib.photos).map(\.name)
    for read in 0..<2 * raws.count {
        let phase = read / raws.count, name = ordered[read % raws.count]
        try shoot.preview(raws)
        try shoot.holding(phase, of: name) { gate, held in
            try stage.click("Merge")
            try waitFor("Read \(read + 1) of the merge did not start: \(lib.status)") { held() }
            guard try shoot.extra().isEmpty == (phase == 0) else { throw Failure("At read \(read + 1) of \(name) the folder has \(try shoot.extra())") }

            // Another merge has to wait.
            if case .success = Result(catching: { try shoot.menu("Merge to Panorama…") }) { throw Failure("Two merges can run in one project") }
            try stage.click("Stop")
            gate.signal()
            try waitFor("Stop did not end the merge") { lib.job == nil }
        }
        try clean("Stop at read \(read + 1)")
    }
    // At 24 moments, also while pixels are written.
    let shots = Panorama.shots(lib.photos), folder = shoot.folder
    let merges = try shoot.finished("Stopped merges did not end") { [lib] in
        let panorama = try await lib.viewer.panorama(lib.viewer.sketch(shots))
        // Longer than a merge takes. The first one that ends by itself says how long that is.
        var whole = Duration.seconds(10), stopped = 0, merges = 0
        while stopped < 24 {
            let start = ContinuousClock.now, moment = whole * stopped / 24
            let merge = Task { (try await lib.viewer.merge(panorama, avoiding: []), start.duration(to: .now)) }
            try await Task.sleep(for: moment)
            merge.cancel()
            merges += 1
            guard merges < 48 else { throw Failure("Only \(stopped) of \(merges) merges stopped") }
            do {
                let (file, time) = try await merge.value
                try FileManager.default.removeItem(at: file.url)
                whole = min(whole * 23 / 24, time)
            } catch is CancellationError { stopped += 1 }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !raws.contains($0) }
            guard left.isEmpty else { throw Failure("Stop after \(moment) of \(whole) left \(left)") }
        }
        return merges
    }
    menuStep("Stopped 24 of \(merges) merges")

    // Work in another app disturbs neither the preview nor the merge.
    try shoot.menu("Merge to Panorama…")
    center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
    try waitFor("No preview behind another app") { stage.spoken.contains("Preview of the panorama") }
    try stage.click("Merge")
    center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
    center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
    try waitFor("The merge did not end") { lib.job == nil }
    guard try shoot.extra() == ["turn-0-Panorama.dng"], lib.error == nil else { throw Failure("Another app left \(try shoot.extra()): \(lib.error ?? lib.status)") }

    // Stop once it's finished: to the Trash, unless somebody has put something else in its place or nobody can look.
    let manager = FileManager.default, name = "turn-0-Panorama-2.dng", file = folder.appending(path: name)
    let whole = try Data(contentsOf: folder.appending(path: "turn-0-Panorama.dng")), other = Data("somebody’s".utf8)
    for (turn, (what, sentence)) in [("nothing", "is in the Trash."), ("nothing, after giving up on the drive,", "is in the Trash."), ("another file", "may still be in the folder."), ("no way in", "may still be in the folder.")].enumerated() {
        try shoot.preview(raws)
        try shoot.holding(0, of: name) { gate, held in
            try stage.click("Merge")
            try waitFor("Nobody read the finished panorama: \(lib.status)") { held() }
            if what == "another file" { try other.write(to: file, options: .atomic) }
            if what == "no way in" { chmod(folder.path, 0) }
            defer { chmod(folder.path, 0o755) }
            if turn == 1 { lib.abandonJob() } else { try stage.click("Stop") }
            // The drive is still reading it. Nobody waits for that, and nobody hears how it ends.
            try waitFor("Stop did not end the merge") { lib.job == nil }
            gate.signal()
        }
        try shoot.finished("The read did not end") { while await PhotoBudget.outstanding(file) > 0 { try await Task.sleep(for: .milliseconds(10)) } }
        try waitFor("Stop with \(what) in place says \(lib.error ?? lib.status)") { lib.status == "Cancelled. \(name) \(sentence)" }
        guard lib.error == nil, try !(lib.photos + lib.project.savedPhotos()).contains(where: { $0.name == name }) else { throw Failure("Stop with \(what) in place says \(lib.error ?? "nothing") and left a row") }
        let thrown = try manager.contentsOfDirectory(at: shoot.trash, includingPropertiesForKeys: nil)
        guard try thrown.map({ try Data(contentsOf: $0) }) == Array(repeating: whole, count: min(turn + 1, 2)), (try? Data(contentsOf: file)) == (turn < 2 ? nil : what == "another file" ? other : whole) else {
            throw Failure("Stop with \(what) in place left \(try shoot.extra()) and \(thrown.count) in the Trash")
        }
        if turn > 1 { try manager.removeItem(at: file) }
        menuStep("Stop with \(what) in place")
    }

    // Stop gives up on a silent drive. Its late answer says nothing about the next merge, which was cancelled too.
    let drive = DispatchGroup(), silent = OSAllocatedUnfairLock(initialState: Set([name])), asked = OSAllocatedUnfairLock(initialState: [String]())
    drive.enter()
    PhotoBudget.asking = { url in
        guard silent.withLock({ $0.contains(url.lastPathComponent) }) else { return }
        asked.withLock { $0.append(url.lastPathComponent) }
        drive.wait()
    }
    var answered = false
    func answer() { if !answered { drive.leave() }; answered = true }
    defer { answer(); PhotoBudget.asking = { _ in } }
    try shoot.preview(raws)
    try stage.click("Merge")
    try waitFor("Nobody waits for the drive: \(lib.status)") { asked.withLock { $0 } == [name] }
    lib.abandonJob()
    try waitFor("Nobody looks for the panorama again") { asked.withLock { $0 } == [name, name] }
    guard lib.status == "Cancelled" else { throw Failure("Giving up on the drive says \(lib.error ?? lib.status)") }
    try shoot.preview(raws)
    silent.withLock { $0.formUnion(raws) }
    try stage.click("Merge")
    try waitFor("The next merge does not read: \(lib.status)") { asked.withLock { $0.count } > 2 }
    try stage.click("Stop")
    try waitFor("Stop did not end the next merge") { lib.job == nil }
    answer()
    try waitFor("The drive answers, and the panorama isn’t in the Trash") { try manager.contentsOfDirectory(atPath: shoot.trash.path).count == 3 }
    try shoot.finished("No time has passed") { try await Task.sleep(for: .milliseconds(200)) }
    guard lib.status == "Cancelled", lib.error == nil, try shoot.extra() == ["turn-0-Panorama.dng"] else { throw Failure("After the next merge was cancelled: \(lib.error ?? lib.status), \(try shoot.extra())") }
    menuStep("A late answer")
}

@MainActor private func meetLimits(_ shoot: Shoot) throws {
    let lib = shoot.lib, shots = Panorama.shots(lib.photos), read = OSAllocatedUnfairLock(initialState: 0)
    // A Mac that can't open the result says so before it reads a photo.
    PhotoBudget.transferred = { bytes in read.withLock { $0 += bytes } }
    defer { PhotoBudget.transferred = nil }
    do {
        _ = try shoot.finished("No answer about the size") { [lib] in
            let small = Imaging(previews: await lib.viewer.previews, memory: 16 << 20)
            return try await small.panorama(small.sketch(shots))
        }
        throw Failure("A panorama that is too large has a preview")
    } catch let error where error.localizedDescription.hasPrefix("This panorama would have about ") {}
    guard read.withLock({ $0 }) == 0 else { throw Failure("\(read.withLock { $0 }) bytes of photos were read before the size was refused") }

    // Two windows with the same photos.
    let files = try shoot.finished("Two merges did not end") { [lib] in
        let one = try await lib.viewer.panorama(lib.viewer.sketch(shots)), two = try await lib.viewer.panorama(lib.viewer.sketch(shots))
        async let first = lib.viewer.merge(one, avoiding: []), second = lib.viewer.merge(two, avoiding: [])
        return try await [first.url, second.url]
    }
    guard read.withLock({ $0 }) > 0 else { throw Failure("Nobody counts what is read") }
    guard try shoot.extra() == ["turn-0-Panorama-2.dng", "turn-0-Panorama.dng"], try Data(contentsOf: files[0]) == Data(contentsOf: files[1]) else {
        throw Failure("Two merges at once made \(try shoot.extra())")
    }

    // One of the shots had another shutter speed.
    let joined = try shoot.finished("Cannot add the panorama") { [lib] in try await lib.viewer.ingest(files[0]) }
    let first = shots[0].cameraSettings, all = joined.cameraSettings
    guard first.shutter == 1 / 200, all.shutter == nil, all.iso == 200, all.aperture == 8, joined.capture == "2026:05:01 10:00:00" else {
        throw Failure("The panorama says \(joined.capture), \(all.display) for \(first.display)")
    }
    // Library shows what is left and no empty or made-up value for the rest.
    lib.ingest([files[0]], destination: nil, photographer: "")
    try waitFor("The panorama was not added") { lib.job == nil && lib.photos.count == shots.count + 1 }
    try shoot.click(files[0].lastPathComponent)
    func said() -> [String] { shoot.stage.spoken.labels.filter { $0.hasPrefix("Histogram, ") } }
    try waitFor("Library says \(said()) for \(all.display)") { said() == ["Histogram, " + all.display] }
    menuStep("\(said()[0]), of a photo \(first.display)")
}

@MainActor private func editPanorama(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, manager = FileManager.default
    let raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], name = "turn-0-Panorama.dng"
    lib.change([try shoot.photo(raws[0]).id], editsOnly: true) { $0.edits.exposure = 1 }
    lib.autoSync = true
    try shoot.preview(raws)
    guard stage.spoken.texts.contains(where: { $0.hasSuffix(" · Starts without their edits") }) else { throw Failure("The window hides that edits stay behind: \(stage.spoken.texts)") }
    try shoot.merge()
    func exposures() -> [Double] { (raws + [name]).map { name in lib.photos.first { $0.name == name }?.edits.exposure ?? -1 } }
    guard exposures() == [1, 0, 0, 0], try !shoot.photo(name).hasEdits else { throw Failure("Merge changed edits: \(exposures())") }

    // Undo belongs to edits. It never deletes a file.
    try stage.key(6, "z", .command)
    try nextTurn("Undo")
    guard manager.fileExists(atPath: shoot.folder.appending(path: name).path), lib.photos.count == 4 else { throw Failure("Undo removed the panorama") }
    lib.change([try shoot.photo(raws[0]).id], editsOnly: true) { $0.edits.exposure = 1 }

    try shoot.click(raws[0])
    try shoot.menu("Copy Settings…")
    try waitFor("No Copy button") { lib.sheet == .copySettings && stage.spoken.frame("Copy").width > 0 }
    try stage.click("Copy")
    try shoot.click(name)
    try shoot.menu("Paste Settings")
    try waitFor("Paste did not reach the panorama") { exposures() == [1, 0, 0, 1] }

    // Auto Sync from the panorama to a photo beside it.
    try shoot.pick([name, raws[2]])
    try stage.click("Develop")
    try waitFor("No Exposure") { stage.spoken.frame("Exposure").width > 0 }
    let frame = stage.window.convertFromScreen(stage.spoken.frame("Exposure"))
    try stage.window.click(CGPoint(x: frame.maxX - 18, y: frame.midY))
    try waitFor("No number field") { stage.window.firstResponder is NSTextView }
    try stage.key(19, "2")
    try stage.key(36, "\r")
    try waitFor("Auto Sync sent \(exposures())") { exposures() == [1, 0, 2, 2] }
    try stage.click("Library")

    // Sync goes both ways.
    lib.autoSync = false
    for (source, target) in [(raws[1], name), (name, raws[1])] {
        let exposure = source == name ? 1.5 : -1.5
        lib.change([try shoot.photo(source).id], editsOnly: true) { $0.edits.exposure = exposure }
        try shoot.pick([source, target])
        _ = lib.select(lib.selected, current: try shoot.photo(source).id)
        try stage.click("Develop")
        try waitFor("No Sync") { stage.spoken.contains("Sync…") }
        try stage.click("Sync…")
        try waitFor("No Sync settings") { lib.sheet == .syncSettings && stage.spoken.frame("Modified").width > 0 }
        try stage.click("Modified")
        try stage.click("Sync")
        try waitFor("Sync from \(source) sent \(exposures())") { try shoot.photo(target).edits.exposure == exposure }
        try stage.click("Library")
    }
}

@MainActor private func retryPanorama(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, manager = FileManager.default
    let raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], name = "turn-0-Panorama.dng"
    try shoot.preview(raws)
    try shoot.merge()
    lib.change([try shoot.photo(name).id], editsOnly: true) { $0.edits.exposure = -1.5 }

    // A panorama among its photos stays out.
    try shoot.preview(raws + [name])
    guard stage.spoken.texts.contains(where: { $0.hasPrefix("3 photos · ") }) else { throw Failure("A panorama joins its own photos: \(stage.spoken.texts)") }
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left the window open") { lib.sheet == nil }
    try shoot.pick([raws[0], name])
    try shoot.menu("Merge to Panorama…")
    try waitFor("A panorama and a photo: \(stage.spoken.texts)") { stage.spoken.texts.contains("\(name) is already a panorama. Choose at least two single photos.") }
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left the window open") { lib.sheet == nil }

    // Another app changes what the file says about itself. It stays the same panorama.
    let panorama = try shoot.photo(name), out = shoot.folder.deletingLastPathComponent().appending(path: "Out")
    try manager.createDirectory(at: out, withIntermediateDirectories: true)
    var bytes = try Data(contentsOf: panorama.url)
    guard let software = bytes.prefix(4096).range(of: Data("flowstate\0".utf8)) else { throw Failure("No software name in the panorama") }
    bytes.replaceSubrange(software, with: Data("elsewhere\0".utf8))
    try manager.removeItem(at: panorama.url)
    let options = ExportOptions()
    let batch = try shoot.finished("No export plan") { [lib] in
        try await lib.worker.prepareExport([panorama], project: lib.photos, folder: out, options: options, journal: Project.Journal(lib.project)) { try FileManager.default.removeItem(at: $0) }
    }
    lib.export(batch)
    try waitFor("Export did not finish") { lib.job == nil }
    lib.show(.export)
    try waitFor("No report for the missing panorama") { stage.spoken.contains("Show in Library") }
    try stage.click("Show in Library")
    try waitFor("Still checking") { !lib.checkingOriginals }
    try bytes.write(to: panorama.url, options: .atomic)
    try pressCheckOriginals(lib, using: shoot.menu)
    try waitFor("Check Originals did not accept the panorama: \(lib.originalIssues)") {
        !lib.checkingOriginals && lib.originalIssues[panorama.url] == nil
            && lib.photos.contains { $0.id == panorama.id && $0.digest != panorama.digest && $0.dngDigest == panorama.dngDigest }
    }
    try stage.click("Export incomplete")
    try waitFor("No Try Again") { stage.spoken.contains("Try Again") }
    try stage.click("Try Again")
    try waitFor("Try Again did not finish") { lib.job == nil }
    let written = try manager.contentsOfDirectory(atPath: out.path)
    guard written == ["turn-0-Panorama.jpg"] else { throw Failure("Try Again wrote \(written): \(lib.error ?? lib.status)") }
}

@MainActor private func turnAndCopy(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], name = "turn-0-Panorama.dng"
    try shoot.preview(raws)
    try shoot.merge()

    // Photos turned by hand say which way is up.
    lib.autoSync = false
    try stage.click("Library")
    try shoot.pick(raws)
    try stage.key(30, "]", .command)
    try waitFor("The photos did not turn") { raws.allSatisfy { name in lib.photos.first { $0.name == name }?.edits.turns == 1 } }
    try shoot.preview(raws)
    try shoot.merge()
    let upright = try shoot.photo(name), turned = try shoot.photo("turn-0-Panorama-2.dng")
    guard upright.width > upright.height * 3 / 2, turned.height > turned.width * 3 / 2 else {
        throw Failure("Turned photos made \(turned.width) × \(turned.height) instead of a turned \(upright.width) × \(upright.height)")
    }

    // A virtual copy is the same shot. A panorama can have one too.
    for file in [raws[0], name] {
        try shoot.pick([file])
        try shoot.menu("Create Virtual Copy")
        guard let copy = lib.active, copy.virtualCopy != nil, copy.name == file else { throw Failure("No virtual copy of \(file)") }
        lib.change([copy.id], editsOnly: true) { $0.edits.exposure = 3 }
        guard lib.photos.first(where: { $0.name == file && $0.virtualCopy == nil })?.edits.exposure != 3 else { throw Failure("A copy changed \(file)") }
        menuStep("Virtual copy of \(file)")
        _ = lib.select(Set(lib.photos.filter { raws.contains($0.name) || $0.id == copy.id }.map(\.id)))
        try nextTurn("The menu follows the selection")
        try shoot.menu("Merge to Panorama…")
        try waitFor("No preview with a virtual copy of \(file): \(stage.spoken.texts)") { stage.spoken.contains("Preview of the panorama") }
        guard stage.spoken.texts.contains(where: { $0.hasPrefix("3 photos · ") }) else { throw Failure("A virtual copy counts twice: \(stage.spoken.texts)") }
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the window open") { lib.sheet == nil }
    }
}

@MainActor private func correctTimes(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, raws = ["turn-0.dng", "turn-1.dng", "turn-2.dng"], name = "turn-0-Panorama.dng"
    let originals = try raws.map { try Data(contentsOf: shoot.folder.appending(path: $0)) }, corrected = "2026:05:01 11:00:00"
    /// Adds the 60 minutes that Adjust Capture Time suggests.
    func adjust(_ names: [String]) throws {
        try shoot.pick(names)
        let before = try names.map { try shoot.photo($0).displayCapture }
        guard let shown = lib.active?.displayCapture else { throw Failure("No active photo") }
        try stage.click(CaptureLabel.text(shown))
        try waitFor("Adjust Capture Time did not open") { lib.sheet == .time && stage.spoken.contains("Save") }
        try stage.click("Save")
        try waitFor("The times of \(names) did not change") { try lib.sheet == nil && zip(names, before).allSatisfy { try shoot.photo($0).displayCapture != $1 } }
    }
    func check(_ step: String, _ photos: [Photo]) throws {
        let file = shoot.folder.appending(path: name)
        let read = try shoot.finished("Cannot read the panorama") { [lib] in try await lib.viewer.ingest(file).capture }
        let tags = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let said = (tags?[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String
        let shown = photos.first { $0.name == name }?.displayCapture
        guard shown == corrected, read == corrected, said == corrected else {
            throw Failure("\(step): Library says \(shown ?? "nothing"), the file \(read) and \(said ?? "nothing")")
        }
        menuStep("\(step): \(corrected)")
    }

    try adjust(raws)
    guard try raws.map({ try shoot.photo($0).displayCapture }) == ["2026:05:01 11:00:00", "2026:05:01 11:00:01", "2026:05:01 11:00:02"] else { throw Failure("The clock moved by something else") }
    try shoot.preview(raws)
    try shoot.merge()
    try check("Merge", lib.photos)
    guard lib.status == "Saved \(name)", stage.spoken.contains("1 May 2026, 11:00:00") else { throw Failure("Library says \(lib.status), \(stage.spoken.texts)") }
    try check("Restart", Library(project: lib.project.afterSaves()).photos)

    // Another app changes what the file says about itself.
    let panorama = try shoot.photo(name)
    var bytes = try Data(contentsOf: panorama.url)
    guard let software = bytes.prefix(4096).range(of: Data("flowstate\0".utf8)) else { throw Failure("No software name in the panorama") }
    bytes.replaceSubrange(software, with: Data("elsewhere\0".utf8))
    try bytes.write(to: panorama.url, options: .atomic)
    try pressCheckOriginals(lib, using: shoot.menu)
    try waitFor("Check Originals did not accept the panorama: \(lib.originalIssues)") { try !lib.checkingOriginals && shoot.photo(name).digest != panorama.digest }
    try check("Check Originals", lib.photos)
    try check("Restart after Check Originals", Library(project: lib.project.afterSaves()).photos)

    // A turned copy with an earlier time doesn't replace its photo.
    try shoot.pick([raws[0]])
    try shoot.menu("Create Virtual Copy")
    guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
    lib.change([copy.id]) { $0.edits.turns = 1; TimeCorrection.shift(seconds: -7200).apply(to: &$0) }
    guard let now = lib.active, now.displayCapture < corrected, now.edits.turns == 1 else { throw Failure("The copy did not change") }
    _ = lib.select(Set(lib.photos.filter { raws.contains($0.name) }.map(\.id)))
    try nextTurn("The menu follows the selection")
    try shoot.menu("Merge to Panorama…")
    try waitFor("No preview with a virtual copy: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the panorama") }
    try shoot.merge()
    let second = try shoot.photo("turn-0-Panorama-2.dng")
    guard second.width > second.height, second.capture == corrected else { throw Failure("With a virtual copy: \(second.width) × \(second.height), \(second.capture)") }
    guard try raws.map({ try Data(contentsOf: shoot.folder.appending(path: $0)) }) == originals else { throw Failure("An original changed") }

    // A file that keeps its time in an odd way can't be corrected, and nobody hides that.
    let odd = ["fixed-0.dng", "fixed-1.dng"]
    try adjust(odd)
    try shoot.preview(odd)
    try shoot.merge()
    guard lib.status == "Saved fixed-0-Panorama.dng. Couldn’t update the capture time.", try shoot.photo("fixed-0-Panorama.dng").capture == "2026:05:01 12:00:00" else {
        throw Failure("A time that can’t change says \(lib.error ?? lib.status)")
    }
}
