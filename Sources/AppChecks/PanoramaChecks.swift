import AppKit
@testable import Flowstate
@testable import Grain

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

enum PanoramaRun: String { case merge = "Panorama", trouble = "Panorama trouble", afterwards = "Panorama afterwards" }

/// PANORAMA_PHOTOS and PANORAMA_PICTURES try real photos and keep what the window shows.
@MainActor func checkPanoramas(_ root: URL, _ run: PanoramaRun) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: run.rawValue), home = base.appending(path: "Home"), shoot = base.appending(path: "Shoot")
    for folder in [home, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let project = try Project.fixture(at: home)
    try project.save([])
    var list = ProjectList(home: home)
    _ = list.opened(project.file, identity: ProjectIdentity(at: project.file), bookmark: nil)
    for i in 0..<3 { try turningRAW(yaw: Double(i) * 0.5, pitch: i == 1 ? 0.03 : 0).write(to: shoot.appending(path: "turn-\(i).dng")) }
    if run == .trouble {
        try turningRAW(yaw: 0.2, scene: 7).write(to: shoot.appending(path: "other.dng"))
        try plainPicture(768, 512, white: 0.4).write(to: shoot.appending(path: "alone.jpg"))
        try plainPicture(768, 512, white: 0.6).write(to: shoot.appending(path: "turn-1.jpg"))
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
@MainActor private struct PanoramaShoot {
    let projects: Projects
    let stage: Stage
    let files: [URL]
    var lib: Library { stage.lib }
    var folder: URL { files[0].deletingLastPathComponent() }

    init(_ projects: Projects, _ files: [URL]) throws {
        (self.projects, self.files) = (projects, files)
        menuStep("Open workspace")
        try waitFor("No workspace") { !projects.busy && projects.library?.keyboard.view?.window != nil }
        let window = projects.library?.keyboard.view?.window
        window?.close()
        window?.contentView = nil
        stage = try Stage(projects: projects)
        let lib = stage.lib
        lib.ingest(files, destination: nil, photographer: "")
        try waitFor("The photos were not added") { lib.job == nil && lib.photos.count == files.count }
        menuStep("Added \(files.count) photos")
        if lib.page != .library { try stage.click("Library") }
    }

    func menu(_ title: String) throws {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        for menu in menus { menu.delegate?.menuNeedsUpdate?(menu) }
        guard let item = menus.flatMap(\.items).first(where: { $0.title == title }), let menu = item.menu else { throw Failure("No \(title) in the menus") }
        guard item.isEnabled else { throw Failure("\(title) is off for \(lib.selected.count) photos") }
        menu.performActionForItem(at: menu.index(of: item))
    }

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

    /// Everything in the folder that wasn't there at first, hidden files too.
    func extra() throws -> [String] {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)).subtracting(files.map(\.lastPathComponent)).sorted()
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
    let shoot = try PanoramaShoot(projects, files)
    defer { shoot.stage.close() }
    switch run {
    case .merge: try mergeTwice(shoot, pictures: environment["PANORAMA_PICTURES"].map { URL(fileURLWithPath: $0) })
    case .trouble: try meetTrouble(shoot)
    case .afterwards: try editAndExport(shoot)
    }
}

@MainActor private func mergeTwice(_ shoot: PanoramaShoot, pictures: URL?) throws {
    let stage = shoot.stage, lib = shoot.lib, files = shoot.files, names = files.map(\.lastPathComponent)
    func picture(_ name: String) throws {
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
    let stem = files[0].deletingPathExtension().lastPathComponent
    let originals = try files.map { try Data(contentsOf: $0) }
    try shoot.preview(names)
    try picture("preview")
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
    try picture("develop")
}

@MainActor private func meetTrouble(_ shoot: PanoramaShoot) throws {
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

    for (names, sentence) in [(["turn-0.dng", "alone.jpg"], "alone.jpg isn’t a RAW photo. A panorama needs RAW photos."),
                              (["turn-1.dng", "turn-1.jpg"], "Choose at least two different photos."),
                              (["turn-0.dng", "twin.dng"], "Choose at least two different photos."),
                              (["turn-0.dng", "turn-1.dng", "camera.dng"], "camera.dng is from another camera. Choose photos from one camera."),
                              (["turn-0.dng", "turn-1.dng", "other.dng"], "other.dng doesn’t overlap enough with the other photos.")] {
        try shoot.pick(names)
        try shoot.menu("Merge to Panorama…")
        menuStep("Open for \(names)")
        try waitFor("Instead of “\(sentence)” the window says \(stage.spoken.texts)") { stage.spoken.texts.contains(sentence) }
        menuStep(sentence)
        try stage.click("Merge")
        guard lib.sheet == .panorama, lib.job == nil else { throw Failure("Merge works for \(names)") }
        try stage.click("Cancel")
        try waitFor("Cancel left the window open") { lib.sheet == nil }
        try clean(sentence)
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
    let away = shoot.folder.deletingLastPathComponent().appending(path: "Away")
    try manager.moveItem(at: shoot.folder, to: away)
    try shoot.merge()
    try manager.moveItem(at: away, to: shoot.folder)
    try fails("A drive that is gone", "turn-0.dng isn’t available. Reconnect its drive and try again.")

    // The system refuses the space, as a full drive does.
    try shoot.preview(raws)
    signal(SIGXFSZ, SIG_IGN)
    var usual = rlimit()
    getrlimit(RLIMIT_FSIZE, &usual)
    var small = rlimit(rlim_cur: 1_000_000, rlim_max: usual.rlim_max)
    guard setrlimit(RLIMIT_FSIZE, &small) == 0 else { throw Failure("Cannot limit files") }
    defer { setrlimit(RLIMIT_FSIZE, &usual) }
    try shoot.merge()
    setrlimit(RLIMIT_FSIZE, &usual)
    try fails("A file that finds no room", "")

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
    try clean("Stop")
    try hold {
        var answer: Bool?
        quitting.ask = { _ in true }
        quitting.end = { answer = $0 }
        guard quitting.applicationShouldTerminate(NSApp) == .terminateLater else { throw Failure("Quit did not wait for the merge") }
        try waitFor("Quit did not end the merge") { answer == true }
    }
    try waitFor("Quit left \((try? shoot.extra()) ?? [])") { try shoot.extra().isEmpty }
}

@MainActor private func editAndExport(_ shoot: PanoramaShoot) throws {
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
    try shoot.menu("Check Originals")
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
}
