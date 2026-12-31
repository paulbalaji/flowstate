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

/// PANORAMA_PHOTOS and PANORAMA_PICTURES try real photos and keep what the window shows.
@MainActor func checkPanoramas(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Panorama"), home = base.appending(path: "Home"), shoot = base.appending(path: "Shoot")
    for folder in [home, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let project = try Project.fixture(at: home)
    try project.save([])
    var list = ProjectList(home: home)
    _ = list.opened(project.file, identity: ProjectIdentity(at: project.file), bookmark: nil)
    for i in 0..<3 { try turningRAW(yaw: Double(i) * 0.5, pitch: i == 1 ? 0.03 : 0).write(to: shoot.appending(path: "turn-\(i).dng")) }
    try runInApp(["Panorama"], home: home, output: base.appending(path: "Panorama.txt"), environment: ["PANORAMA_SHOOT": shoot.path])
    return true
}

@MainActor func checkPanorama(_ projects: Projects) throws {
    menuStep("Open workspace")
    try waitFor("No workspace") { !projects.busy && projects.library?.keyboard.view?.window != nil }
    let window = projects.library?.keyboard.view?.window
    window?.close()
    window?.contentView = nil
    let stage = try Stage(projects: projects), lib = stage.lib
    defer { stage.close() }
    let environment = ProcessInfo.processInfo.environment
    guard let folder = environment["PANORAMA_PHOTOS"] ?? environment["PANORAMA_SHOOT"] else { throw Failure("No photos") }
    let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
    lib.ingest(files, destination: nil, photographer: "")
    try waitFor("The photos were not added") { lib.job == nil && lib.photos.count == files.count }
    func picture(_ name: String) throws {
        guard let out = environment["PANORAMA_PICTURES"] else { return }
        let host = stage.spoken.host
        for appearance in WorkspaceAppearance.allCases {
            choose(appearance)
            for _ in 0..<3 { try nextTurn("The window did not follow") }
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("No picture") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appending(path: "\(name)-\(appearance.rawValue).png"))
        }
        choose(nil)
    }
    func merge() throws {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        for menu in menus { menu.delegate?.menuNeedsUpdate?(menu) }
        guard let item = menus.flatMap(\.items).first(where: { $0.title == "Merge to Panorama…" }), let menu = item.menu else { throw Failure("No Merge to Panorama in the menu") }
        guard item.isEnabled else { throw Failure("Merge to Panorama is off for \(lib.selected.count) photos") }
        menu.performActionForItem(at: menu.index(of: item))
    }
    if lib.page != .library { try stage.click("Library") }
    let shoot = files[0].deletingLastPathComponent(), first = files[0].lastPathComponent, stem = files[0].deletingPathExtension().lastPathComponent
    let originals = try files.map { try Data(contentsOf: $0) }
    func saved() throws -> [String] {
        Set(try FileManager.default.contentsOfDirectory(atPath: shoot.path)).subtracting(files.map(\.lastPathComponent)).sorted()
    }
    func preview() throws {
        try stage.click(first)
        for file in files.dropFirst() { try stage.click(file.lastPathComponent, modifiers: .command) }
        guard lib.selected.count == files.count else { throw Failure("Selected \(lib.selected.count) photos") }
        let start = ContinuousClock.now
        try merge()
        try waitFor("No preview of the panorama: \(stage.spoken.labels)") { stage.spoken.contains("Preview of the panorama") }
        menuStep("Preview after \(start.duration(to: .now))")
    }
    try preview()
    try picture("preview")
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left the window open") { lib.sheet == nil }
    guard try saved().isEmpty, lib.photos.count == files.count else { throw Failure("Cancel left \(try saved())") }

    // The second one gets a number. Neither touches the originals.
    for name in [stem + "-Panorama.dng", stem + "-Panorama-2.dng"] {
        try preview()
        let start = ContinuousClock.now
        try stage.click("Merge")
        try waitFor("The panorama was not saved: \(lib.status) \(lib.error ?? "")") { lib.job == nil }
        menuStep("Merged after \(start.duration(to: .now))")
        guard let panorama = lib.photos.first(where: { $0.name == name }) else { throw Failure("No \(name): \(lib.status) \(lib.error ?? "") \(try saved())") }
        guard panorama.width > lib.photos[0].width, !panorama.hasEdits, panorama.digest.count == 64, lib.selected == [panorama.id],
              panorama.camera == lib.photos[0].camera, panorama.capture == lib.photos[0].capture else {
            throw Failure("\(name) has \(panorama.width) × \(panorama.height), edits \(panorama.hasEdits), camera “\(panorama.camera)” for “\(lib.photos[0].camera)”, time “\(panorama.capture)” for “\(lib.photos[0].capture)”, \(lib.selected.count) selected, digest \(panorama.digest)")
        }
    }
    guard try saved() == [stem + "-Panorama-2.dng", stem + "-Panorama.dng"].sorted(), try files.map({ try Data(contentsOf: $0) }) == originals else {
        throw Failure("The folder has \(try saved()), or an original changed")
    }
    try stage.click("Develop")
    try waitFor("The panorama did not open in Develop: \(lib.error ?? "")") { lib.develop && stage.spoken.frame("Exposure").width > 0 }
    try picture("develop")
}
