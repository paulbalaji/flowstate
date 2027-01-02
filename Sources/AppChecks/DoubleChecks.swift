import AppKit
import UniformTypeIdentifiers
@testable import Flowstate
@testable import Grain
import os

enum DoubleRun: String, CaseIterable {
    case window = "Double", trouble = "Double trouble", afterwards = "Double afterwards"
    case pictures = "Double pictures", update = "Double update", refusals = "Double refusals"
    case sliversInFront = "Double slivers in front", sliversBehind = "Double slivers behind"
    case removal = "Double removal", follows = "Double follows", balance = "Double balance"
    case resolvedBalance = "Double resolved balance", quit = "Double quit", crash = "Double crash"
}

@MainActor private let doubleFixtures = Result {
    var files = try ["Couple", "Cove", "Swans"].enumerated().map { i, name in
        (name + ".dng", try turningRAW(yaw: 0.3 * Double(i), scene: UInt64(i + 1)))
    }
    files.append(("Wall.jpg", try plainPicture(768, 512, white: 0.4)))
    return files
}

private let sliverShapes = [1, 2, 13, 40].flatMap { short in
    [(name: "Wide \(short).jpg", width: 10_000, height: short),
     (name: "Tall \(short).jpg", width: short, height: 10_000)]
}

@MainActor private let sliverFixtures = Result {
    try sliverShapes.map { ($0.name, try plainPicture($0.width, $0.height, white: 0.4)) }
}

/// DOUBLE_PHOTOS and DOUBLE_PICTURES try real photos and keep what the window shows.
@MainActor func checkDoubles(_ root: URL, _ run: DoubleRun) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: run.rawValue), home = base.appending(path: "Home"), shoot = base.appending(path: "Shoot")
    for folder in [home, shoot] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let project = try Project.fixture(at: home)
    try project.save([])
    var list = ProjectList(home: home)
    _ = list.opened(project.file, identity: ProjectIdentity(at: project.file), bookmark: nil)
    let testsSlivers = run == .sliversInFront || run == .sliversBehind
    for (name, data) in try doubleFixtures.get() where !testsSlivers || name == "Couple.dng" {
        try data.write(to: shoot.appending(path: name))
    }
    if run == .pictures {
        try finishedPicture(4, .jpeg, orientation: 6, date: "2026:05:09 21:14:07").write(to: shoot.appending(path: "Shore.jpg"))
        try finishedPicture(5, .heic).write(to: shoot.appending(path: "Night.heic"))
        try finishedPicture(6, .tiff).write(to: shoot.appending(path: "Print.tif"))
    }
    // A single row of pixels
    if run == .refusals { try plainPicture(768, 1, white: 0.4).write(to: shoot.appending(path: "Line.jpg")) }
    if testsSlivers {
        for (name, data) in try sliverFixtures.get() { try data.write(to: shoot.appending(path: name)) }
    }
    let output = base.appending(path: "Double.txt")
    defer { if CommandLine.arguments.last == "double" { print((try? String(contentsOf: output, encoding: .utf8)) ?? "") } }
    if run == .crash { try crashWhileUpdating(base, home: home, shoot: shoot, output: output) }
    else { try runInApp([run.rawValue], home: home, output: output, environment: ["DOUBLE_SHOOT": shoot.path]) }
    return true
}

@MainActor func checkDouble(_ projects: Projects, _ run: DoubleRun) throws {
    let environment = ProcessInfo.processInfo.environment
    guard let folder = environment["DOUBLE_PHOTOS"] ?? environment["DOUBLE_SHOOT"] else { throw Failure("No photos") }
    let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
    let shoot = try Shoot(projects, files)
    defer { shoot.stage.close() }
    let pictures = environment["DOUBLE_PICTURES"].map { URL(fileURLWithPath: $0) }
    switch run {
    case .window: try useTheWindow(shoot, pictures: pictures)
    case .trouble: try meetTrouble(shoot)
    case .afterwards: try editTheResult(shoot)
    case .pictures: try usePictures(shoot)
    case .update: try updateIt(shoot)
    case .refusals: try refuseToWrite(shoot)
    case .sliversInFront: try showSlivers(shoot, inFront: true, pictures: pictures)
    case .sliversBehind: try showSlivers(shoot, inFront: false, pictures: pictures)
    case .removal: try removeCopy(shoot)
    case .follows: try followIt(shoot)
    case .balance: try followIt(shoot, balance: .afterUpdate)
    case .resolvedBalance: try followIt(shoot, balance: .beforeUpdate)
    case .quit: try quitWhileUpdating(shoot)
    case .crash: try crash(shoot, environment["DOUBLE_STEP"] ?? "")
    }
}

/// A developed photo in another format.
private func finishedPicture(_ scene: UInt64, _ type: UTType, orientation: Int = 1, date: String? = nil) throws -> Data {
    let image = try EngineFrame(turningRAW(yaw: 0, scene: scene)).image(.rawDefaults, edge: 0, geometryOnly: false), data = NSMutableData()
    guard let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: Imaging.rgb,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("No context") }
    canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    var tags: [CFString: Any] = [kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 1]
    if let date { tags[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: date, kCGImagePropertyExifISOSpeedRatings: [320]] }
    guard let drawn = canvas.makeImage(), let file = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw Failure("No \(type)") }
    CGImageDestinationAddImage(file, drawn, tags as CFDictionary)
    guard CGImageDestinationFinalize(file) else { throw Failure("No \(type)") }
    return data as Data
}

extension Shoot {
    var session: DoubleSession {
        get throws {
            guard let session = lib.double else { throw Failure("The window is closed: \(lib.error ?? lib.status)") }
            return session
        }
    }

    /// The first name is the current photo.
    func double(_ names: [String], clicking: Bool = true) throws {
        if clicking { try pick(names) }
        let frame = try photo(names[0]).id
        _ = lib.select(Set(try names.map { try photo($0).id }), current: frame)
        try nextTurn("The menu follows the selection")
        let start = ContinuousClock.now
        try menu("Merge to Double Exposure…")
        try waitFor("No picture of the double exposure: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the double exposure") }
        guard try session.frame.id == frame else { throw Failure("\(try session.frame.name) gives the frame instead of \(names[0])") }
        menuStep("Double exposure of \(names) after \(start.duration(to: .now))")
    }

    /// The picture comes from every pixel of both originals.
    func settled() throws { try waitFor("The picture never settles") { try session.finished } }

    /// Merge or Update is on in the window a moment after its picture is there.
    func allowed() throws {
        let names = ["Merge", "Update"]
        try waitFor("Merge stays off: \(stage.spoken.texts)") {
            try session.ready && stage.spoken.all().contains { names.contains(stage.spoken.label($0)) && $0.value(forKey: "accessibilityEnabled") as? Bool == true }
        }
    }

    func confirm() throws {
        try allowed()
        try stage.key(36, "\r")
    }

    func closed(_ step: String) throws { try waitFor("\(step) left the window open") { lib.sheet == nil && lib.double == nil } }

    func place(_ name: String) throws -> CGRect {
        let frame = stage.window.convertFromScreen(stage.spoken.frame(name))
        guard frame.width > 0 else { throw Failure("Nothing on screen is called \(name): \(stage.spoken.labels)") }
        return frame
    }

    /// Down, along these steps and up. `held` runs before the release.
    func drag(from: CGPoint, _ steps: [CGSize], modifiers: NSEvent.ModifierFlags = [], held: () throws -> Void = {}) throws {
        stage.window.passDoubleClickTime()
        try stage.window.send(.leftMouseDown, at: from, modifiers: modifiers)
        var end = from
        for step in steps {
            end = CGPoint(x: end.x + step.width, y: end.y + step.height)
            try stage.window.send(.leftMouseDragged, at: end, modifiers: modifiers)
            try nextTurn("The drag did not arrive")
        }
        try held()
        try stage.window.send(.leftMouseUp, at: end, modifiers: modifiers)
        try nextTurn("The release did not arrive")
    }

    func scroll(_ by: Int32, at point: CGPoint) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: by, wheel2: 0, wheel3: 0) else { throw Failure("No scroll") }
        let screen = stage.window.convertPoint(toScreen: point)
        event.location = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.height ?? 0) - screen.y)
        event.setIntegerValueField(CGEventField(rawValue: 51) ?? .mouseEventWindowUnderMousePointer, value: Int64(stage.window.windowNumber))
        guard let scroll = NSEvent(cgEvent: event), let view = stage.window.contentView?.hitTest(point) else { throw Failure("No scroll") }
        view.scrollWheel(with: scroll)
        try nextTurn("The scroll did not arrive")
    }
}

/// Photos of a few pixels by ten thousand, in front or behind.
@MainActor private func showSlivers(_ shoot: Shoot, inFront: Bool, pictures: URL?) throws {
    let stage = shoot.stage, lib = shoot.lib, window = stage.window.contentLayoutRect
    for shape in sliverShapes where inFront || min(shape.width, shape.height) > 1 {
        let pair = inFront ? ["Couple.dng", shape.name] : [shape.name, "Couple.dng"]
        try shoot.double(pair, clicking: false)
        try shoot.settled()
        let picture = try shoot.place("Preview of the double exposure")
        guard let image = try shoot.session.shown?.image, image.width > 0, image.height > 0, try shoot.session.ready, window.insetBy(dx: -1, dy: -1).contains(picture) else {
            throw Failure("\(pair) shows \(picture) in \(window), \(try shoot.session.problem)")
        }
        try shoot.drag(from: CGPoint(x: picture.midX, y: picture.midY), [CGSize(width: 40, height: 25)]) {
            guard try shoot.session.outlined else { throw Failure("\(pair) doesn’t move") }
            try shoot.picture("double " + pair.joined(separator: " "), in: pictures)
        }
        try shoot.settled()
        try stage.key(53, "\u{1b}")
        try shoot.closed("Escape")
    }
    let saves = inFront ? [("Wide 2", "Tall 1", false)] : [("Wide 2", "Couple", true), ("Tall 40", "Wide 13", true)]
    for (frame, second, sandwich) in saves {
        let names = [frame + ".jpg", second == "Couple" ? "Couple.dng" : second + ".jpg"]
        try shoot.double(names, clicking: false)
        if sandwich {
            try stage.click("Sandwich")
            try waitFor("No sandwich of \(names): \(stage.spoken.texts)") { stage.spoken.contains("Preview of the sandwich") }
        }
        try shoot.confirm()
        try waitFor("The merge did not end: \(lib.status)") { lib.sheet == nil && lib.job == nil }
        let size = try shoot.photo(frame + ".jpg").uprightSize
        guard let made = lib.active, made.name == "\(frame)-\(second).dng", made.recipe?.sandwich == sandwich, made.uprightSize == size, lib.error == nil else { throw Failure("\(frame) with \(second): \(lib.error ?? lib.status)") }
    }
}

@MainActor private func useTheWindow(_ shoot: Shoot, pictures: URL?) throws {
    let stage = shoot.stage, lib = shoot.lib, count = lib.photos.count
    let raws = shoot.files.filter { $0.pathExtension != "jpg" }.prefix(3), names = raws.map(\.lastPathComponent)
    let stem = raws.prefix(2).map { $0.deletingPathExtension().lastPathComponent }.joined(separator: "-")
    let originals = try shoot.files.map { try Data(contentsOf: $0) }
    func expect(_ holds: Bool, _ failure: @autoclosure () throws -> String) throws { if !holds { throw Failure(try failure()) } }

    // One photo makes none.
    try shoot.pick([names[0]])
    if case .success = Result(catching: { try shoot.menu("Merge to Double Exposure…") }) { throw Failure("The menu is on for one photo") }

    // The current photo gives the frame, wherever it stands.
    try shoot.double([names[1], names[0], names[2]])
    try expect(shoot.session.second.name == names[0], "\(try shoot.session.second.name) lies over it")
    try stage.key(53, "\u{1b}")
    try shoot.closed("Escape")

    try shoot.double(names)
    let session = try shoot.session
    try expect(session.second.name == names[1] && session.share == 70 && session.place.fills && stage.spoken.texts.contains("70") && stage.spoken.texts.contains("30"),
               "It starts with \(session.second.name), \(session.share), \(session.place)")
    try expect(stage.spoken.contains("Drag to move \(raws[1].deletingPathExtension().lastPathComponent), scroll to size it"), "No hint: \(stage.spoken.texts)")

    try shoot.settled()
    try shoot.picture("double-filled", in: pictures)
    menuStep("At rest")

    // The slider, by hand.
    let rail = try shoot.place("How much of the first photo"), knob = { (value: Double) in
        CGPoint(x: rail.minX + DoubleSession.scale.layout(100 - value, width: rail.width).centre, y: rail.midY)
    }
    try shoot.drag(from: knob(70), [CGSize(width: 3, height: 0), CGSize(width: knob(40).x - knob(70).x - 3, height: 0)])
    try expect(abs(session.share - 40) < 2, "A drag to 40 set \(session.share)")
    try shoot.drag(from: knob(session.share), [CGSize(width: 3, height: 0), CGSize(width: 400, height: 0)])
    try expect(session.share == 10, "The right end is \(session.share)")
    try shoot.drag(from: knob(10), [CGSize(width: -3, height: 0), CGSize(width: knob(50.8).x - knob(10).x + 3, height: 0)])
    try expect(session.share == 50, "Close to the middle it rests at \(session.share)")
    stage.window.passDoubleClickTime()
    for count in 1...2 { try stage.window.click(knob(30), count: count) }
    try expect(session.share == 70, "A double-click sets \(session.share)")
    try shoot.drag(from: knob(70), [CGSize(width: -20, height: 0)]) {
        try expect(session.share > 72, "The drag did not arrive")
        try stage.key(53, "\u{1b}")
        try expect(lib.sheet == .double && session.share == 70, "Escape during a drag leaves \(session.share), \(String(describing: lib.sheet))")
    }
    try expect(session.share == 70 && !session.held, "After Escape the drag goes on")

    menuStep("The slider")

    // The second photo, by hand.
    let picture = try shoot.place("Preview of the double exposure"), middle = CGPoint(x: picture.midX, y: picture.midY)
    try shoot.drag(from: middle, [CGSize(width: 2, height: 0)])
    try expect(session.place.fills, "A click moves the photo")
    try shoot.drag(from: middle, [CGSize(width: 30, height: 0), CGSize(width: picture.width / 4 - 30, height: -picture.height / 5)]) {
        try expect(session.outlined, "No line shows where the photo ends")
        for (code, letter) in [(UInt16(7), "x"), (124, "\u{f703}"), (36, "\r")] { _ = try? stage.sendKey(code, letter) }
        try expect(session.frame.name == names[0] && session.second.name == names[1] && lib.job == nil, "A key works during a drag")
    }
    let moved = session.place
    try expect(abs(moved.x - 0.25) < 0.02 && abs(moved.y - 0.2) < 0.02, "Dragged to \(moved)")
    try shoot.drag(from: middle, [CGSize(width: -80, height: 30)]) {
        try expect(session.place != moved, "The drag did not arrive")
        try stage.key(53, "\u{1b}")
    }
    try expect(session.place == moved && lib.sheet == .double, "Escape leaves the photo at \(session.place) instead of \(moved)")
    try shoot.scroll(50, at: middle)
    try expect(session.place.size > 1.1, "Scrolling up gives \(session.place)")
    let large = session.place
    try shoot.settled()
    try shoot.picture("double-moved", in: pictures)
    menuStep("Moved and sized")

    // The other kind takes over the amount and the place, and back again.
    let added = session.shown?.image
    try stage.click("Sandwich")
    try waitFor("No picture of the sandwich: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the sandwich") && session.shown?.image !== added }
    try expect(session.kind == .sandwich && session.share == 70 && session.place == large, "Sandwich gives \(session.kind), \(session.share), \(session.place)")
    try shoot.picture("double-sandwich", in: pictures)
    try stage.click("Double Exposure")
    try waitFor("No way back to the double exposure") { stage.spoken.contains("Preview of the double exposure") }
    try expect(session.kind == .double && session.place == large, "Back at \(session.kind), \(session.place)")

    menuStep("Sandwich and back")

    // Every pair keeps its place. X trades the two, twice is as before.
    _ = try stage.sendKey(124, "\u{f703}")
    try expect(session.second.name == names[2] && !session.ready, "Merge is on before \(names[2]) is in the picture")
    try waitFor("Merge stays off for \(names[2])") { session.ready }
    try expect(session.place.fills, "The next photo is \(session.second.name) at \(session.place)")
    try stage.key(124, "\u{f703}")
    try expect(session.second.name == names[2], "The row goes on after its end")
    try stage.key(123, "\u{f702}")
    try expect(session.second.name == names[1] && session.place == large, "Back at \(session.second.name) its place is \(session.place)")
    try stage.key(7, "x")
    try expect(session.frame.name == names[1] && session.second.name == names[0] && session.share == 70 && session.place.fills, "X gives \(session.frame.name), \(session.place)")
    try expect(session.partners.map(\.name) == [names[0], names[2]], "After X the row shows \(session.partners.map(\.name))")
    try stage.click("Swap")
    try expect(session.frame.name == names[0] && session.place == large, "Swapped twice gives \(session.frame.name), \(session.place)")
    try stage.click(names[2])
    try expect(session.second.name == names[2], "A click chose \(session.second.name)")
    try stage.key(123, "\u{f702}")
    try stage.click("Fill Frame")
    try expect(session.place.fills && !stage.spoken.contains("Fill Frame"), "Fill Frame leaves \(session.place)")
    try shoot.scroll(-50, at: middle)
    stage.window.passDoubleClickTime()
    for count in 1...2 { try stage.window.click(middle, count: count) }
    try expect(session.place.fills, "A double-click leaves \(session.place)")

    // Out in the middle and in again at the side it stays within reach of a drag.
    for _ in 0..<12 { try shoot.scroll(-60, at: middle) }
    try expect(session.place.size == 0.1, "As small as it gets is \(session.place)")
    for _ in 0..<24 { try shoot.scroll(60, at: CGPoint(x: middle.x + 0.4 * picture.width, y: middle.y)) }
    try expect(session.place.size == 6 && abs(session.place.x) <= 1.5, "As large as it gets is \(session.place)")
    try shoot.settled()
    try waitFor("The largest second photo has no picture: \(session.problem)") { session.shown.map { $0.edge.width > 5 } ?? false }
    try stage.click("Fill Frame")
    try waitFor("Merge stays off after Fill Frame: \(session.problem)") { session.shown.map { abs($0.edge.width - session.extent.width) < 0.001 } ?? false && session.problem.isEmpty }

    // Escape and a click beside the window write nothing.
    try stage.key(53, "\u{1b}")
    try shoot.closed("Escape")
    try shoot.double(names)
    try expect(shoot.session.share == 70, "The next window starts at \(try shoot.session.share)")
    try stage.window.click(CGPoint(x: 6, y: 300))
    try shoot.closed("A click beside it")
    try expect(try shoot.extra().isEmpty && lib.photos.count == count, "Cancel left \(try shoot.extra())")

    // The file is what the window showed, and the originals stay as they are.
    for (name, kind) in [(stem + ".dng", DoubleExposure.Kind.double), (stem + "-2.dng", .sandwich)] {
        try shoot.double(names)
        let now = try shoot.session
        try stage.click(kind.rawValue)
        try waitFor("No picture of the \(kind)") { stage.spoken.contains(kind == .double ? "Preview of the double exposure" : "Preview of the sandwich") }
        let picture = try shoot.place(kind == .double ? "Preview of the double exposure" : "Preview of the sandwich"), middle = CGPoint(x: picture.midX, y: picture.midY)
        try shoot.drag(from: middle, [CGSize(width: 10, height: 0), CGSize(width: picture.width / 5, height: 20)])
        try shoot.scroll(-30, at: middle)
        // As large as Develop keeps its own picture of the file.
        now.edge = 2048
        try shoot.settled()
        guard let shown = now.shown?.image else { throw Failure("No picture: \(now.problem)") }
        let start = ContinuousClock.now
        try shoot.confirm()
        try shoot.closed("Return")
        try waitFor("The merge did not end: \(lib.status)") { lib.job == nil }
        menuStep("Merged after \(start.duration(to: .now))")
        let made = try shoot.photo(name), first = try shoot.photo(names[0])
        try expect(lib.status == "Saved \(name)" && lib.selected == [made.id] && lib.active?.id == made.id && !made.hasEdits && made.digest.count == 64
                   && made.uprightSize == first.uprightSize && made.capture == first.displayCapture,
                   "\(name): \(lib.error ?? lib.status), \(made.width) × \(made.height), “\(made.capture)” for “\(first.displayCapture)”")
        let file = try EngineFrame(Data(contentsOf: made.url)).preview(made.edits).image(made.edits, edge: 0, geometryOnly: false)
        let far = try farthest(shown, file)
        try expect(far <= 1, "\(name) differs from the window by \(far) of 255")
        menuStep("\(name) differs from the window by \(far) of 255")
    }
    try expect(try shoot.extra() == [stem + "-2.dng", stem + ".dng"], "The folder has \(try shoot.extra())")
    try expect(try shoot.files.map { try Data(contentsOf: $0) } == originals, "An original changed")
}

/// How far two pictures of one size are apart in all but a thousandth of their pixels.
func farthest(_ a: CGImage, _ b: CGImage) throws -> Int {
    func bytes(_ image: CGImage) throws -> [UInt8] {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("No context") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let data = context.data else { throw Failure("No pixels") }
        return Array(UnsafeRawBufferPointer(start: data, count: image.width * image.height * 4))
    }
    guard a.width == b.width, a.height == b.height else { throw Failure("\(a.width) × \(a.height) and \(b.width) × \(b.height)") }
    var counts = [Int](repeating: 0, count: 256), left = a.width * a.height * 4 / 1000
    for (x, y) in zip(try bytes(a), try bytes(b)) { counts[abs(Int(x) - Int(y))] += 1 }
    return counts.indices.reversed().first { left -= counts[$0]; return left < 0 } ?? 0
}

@MainActor private func meetTrouble(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, manager = FileManager.default, pair = ["Couple.dng", "Cove.dng"], count = lib.photos.count
    func clean(_ step: String) throws {
        guard try shoot.extra().isEmpty, lib.photos.count == count, lib.job == nil else { throw Failure("\(step) left \(try shoot.extra()), \(lib.photos.count) photos") }
        menuStep(step)
    }
    func fails(_ step: String, _ sentence: String) throws {
        guard let error = lib.error, error.contains(sentence) else { throw Failure("\(step) says \(lib.error ?? lib.status)") }
        try stage.key(53, "\u{1b}")
        try waitFor("Escape left the message") { lib.error == nil }
        try clean(step)
    }
    func merge() throws {
        try stage.click("Merge")
        try waitFor("The merge did not end: \(lib.status)") { lib.job == nil }
    }

    // Somebody steps on while an original is being read for the finished picture. It doesn't stay in memory as a third.
    try shoot.double(["Couple.dng", "Cove.dng", "Swans.dng", "Wall.jpg"])
    try shoot.settled()
    try stage.key(124, "\u{f703}")
    let swans = try shoot.photo("Swans.dng").id
    try waitFor("Swans.dng never lay over it") { try shoot.session.shown?.photos.last == swans }
    // What is read from now on waits until its gate opens.
    let gates = ["Swans.dng": DispatchSemaphore(value: 0), "Wall.jpg": DispatchSemaphore(value: 0)], asked = OSAllocatedUnfairLock(initialState: Set<String>())
    PhotoBudget.asking = { url in
        guard let gate = gates[url.lastPathComponent] else { return }
        asked.withLock { _ = $0.insert(url.lastPathComponent) }
        gate.wait()
        gate.signal()
    }
    defer { PhotoBudget.asking = { _ in }; for gate in gates.values { gate.signal() } }
    try waitFor("Nobody read Swans.dng for the finished picture") { asked.withLock { $0.contains("Swans.dng") } }
    try stage.key(124, "\u{f703}")
    try waitFor("Nobody read Wall.jpg") { asked.withLock { $0.contains("Wall.jpg") } }
    gates["Swans.dng"]?.signal()
    let start = ContinuousClock.now
    try waitFor("The clock stands") { start.duration(to: .now) > .milliseconds(500) }
    gates["Wall.jpg"]?.signal()
    try shoot.settled()
    guard try shoot.session.second.name == "Wall.jpg", try shoot.session.originals.count == 2 else { throw Failure("\(try shoot.session.originals.count) originals wait for \(try shoot.session.second.name)") }
    PhotoBudget.asking = { _ in }
    try stage.click("Cancel")
    try shoot.closed("Cancel")

    // A photo that can't be read says why. The next one works again.
    let wall = try shoot.photo("Wall.jpg").url, bytes = try Data(contentsOf: wall)
    try bytes.dropLast(9).write(to: wall)
    try shoot.double(["Couple.dng", "Swans.dng", "Wall.jpg"])
    let sentence = Failure.changedOriginal.localizedDescription
    try stage.key(124, "\u{f703}")
    try waitFor("Instead of “\(sentence)” the window says \(stage.spoken.texts)") { stage.spoken.texts.contains(sentence) }
    try stage.key(36, "\r")
    try stage.click("Merge")
    guard lib.sheet == .double, lib.job == nil else { throw Failure("Merge works without the photo") }
    try stage.key(123, "\u{f702}")
    try waitFor("The picture did not come back: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the double exposure") }
    try stage.click("Cancel")
    try shoot.closed("Cancel")
    try bytes.write(to: wall)
    try clean("A photo that another app changed")

    // Nobody may write there.
    try shoot.double(pair)
    guard chmod(shoot.folder.path, 0o555) == 0 else { throw Failure("Cannot change permissions") }
    defer { chmod(shoot.folder.path, 0o755) }
    try merge()
    chmod(shoot.folder.path, 0o755)
    try fails("A folder without permission", "Can’t write to “Shoot” on “")

    // The drive goes away while the window is open. The window still shows both, Merge says what is missing.
    try shoot.double(pair)
    let away = shoot.folder.deletingLastPathComponent().appending(path: "Away")
    try manager.moveItem(at: shoot.folder, to: away)
    try merge()
    try manager.moveItem(at: away, to: shoot.folder)
    try fails("A drive that is gone", "Couple.dng isn’t available. Reconnect its drive and try again.")

    // The drive fills up while the file grows.
    try shoot.double(pair)
    MergedFile.room.withLock { $0 = 1_000_000 }
    defer { MergedFile.room.withLock { $0 = .max } }
    try merge()
    MergedFile.room.withLock { $0 = .max }
    try fails("A full drive", " is full. Free up space and try again. Originals are safe. No partial file was saved.")

    // Stop and Quit while the file is there but not finished.
    let quitting = Quitting()
    quitting.projects = shoot.projects
    let foreign = try shoot.photo("Swans.dng")
    func hold(_ then: () throws -> Void) throws {
        try shoot.double(pair)
        try shoot.settled()
        // Let the availability check through, then hold the second original's read.
        try shoot.holding(1, of: pair[1]) { gate, held in
            // A read from elsewhere in the workspace can arrive before Merge.
            _ = try shoot.finished("The unrelated photo was not read") { try await EngineQueue.stamp(foreign) }
            try stage.click("Merge")
            try waitFor("The merge did not reach the second photo: \(lib.status), \((try? shoot.extra()) ?? [])") {
                try held() && shoot.extra().contains { name in
                    guard name.hasSuffix(".partial") else { return false }
                    let size = try shoot.folder.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize
                    return (size ?? 0) > 0
                }
            }
            guard lib.status == "Merging 2 photos…", lib.photos.count == count else { throw Failure("While merging: \(lib.status), \(try shoot.extra())") }
            try then()
            gate.signal()
        }
    }
    try hold {
        try stage.click("Stop")
    }
    try waitFor("Stop left \((try? shoot.extra()) ?? [])") { try shoot.extra().isEmpty && lib.job == nil }
    guard lib.status == "Cancelled", lib.error == nil else { throw Failure("Stop says \(lib.error ?? lib.status)") }
    try clean("Stop")
    // Once it's finished it goes to the Trash, unless somebody has put another file in its place.
    let name = "Couple-Cove.dng", file = shoot.folder.appending(path: name), other = Data("somebody’s".utf8)
    for swapped in [false, true] {
        try shoot.double(pair)
        try shoot.holding(0, of: name) { gate, held in
            try stage.click("Merge")
            try waitFor("Nobody read the finished double exposure: \(lib.status)") { held() }
            if swapped { try other.write(to: file, options: .atomic) }
            try stage.click("Stop")
            try waitFor("Stop did not end the merge") { lib.job == nil }
            gate.signal()
        }
        guard lib.status == "Cancelled. \(name) \(swapped ? "may still be in the folder." : "is in the Trash.")", lib.error == nil, (try? Data(contentsOf: file)) == (swapped ? other : nil),
              try manager.contentsOfDirectory(atPath: shoot.trash.path).count == 1 else { throw Failure("Stop with \(swapped ? "another" : "the finished") file there says \(lib.error ?? lib.status)") }
    }
    try manager.removeItem(at: file)
    try clean("Stop with another file in place")
    var answer: Bool?
    try hold {
        quitting.ask = { _ in true }
        quitting.end = { answer = $0 }
        guard quitting.applicationShouldTerminate(NSApp) == .terminateLater else { throw Failure("Quit did not wait for the merge") }
    }
    try waitFor("Quit did not end the merge") { answer == true }
    try waitFor("Quit left \((try? shoot.extra()) ?? [])") { try shoot.extra().isEmpty }
}

@MainActor private func editTheResult(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib, pair = ["Couple.dng", "Cove.dng"], name = "Couple-Cove.dng"
    func merge(_ names: [String]) throws -> Photo {
        try shoot.double(names)
        try shoot.confirm()
        try waitFor("The merge did not end: \(lib.status)") { lib.sheet == nil && lib.job == nil }
        guard let made = lib.active, lib.error == nil, !names.contains(made.name) else { throw Failure("Merge says \(lib.error ?? lib.status)") }
        return made
    }
    // Edits of the two stay with them, quarter turns count.
    lib.change([try shoot.photo(pair[0]).id], editsOnly: true) { $0.edits.exposure = 1 }
    lib.autoSync = true
    let made = try merge(pair)
    func exposures() -> [Double] { (pair + [name]).map { name in lib.photos.first { $0.name == name }?.edits.exposure ?? -1 } }
    guard made.name == name, !made.hasEdits, exposures() == [1, 0, 0] else { throw Failure("Merge changed edits: \(exposures())") }
    guard made.rendering == Rendering() else { throw Failure("It starts as a photo of version \(made.renderingVersion)") }
    // Both had their colour noise reduced before they met, so there it starts at 0.
    func quiet(_ step: String) throws {
        let noise = (pair + [name]).map { name in lib.photos.first { $0.name == name }?.edits.finishing?.chroma ?? -1 }
        guard noise == [25, 25, 0] else { throw Failure("\(step) leaves Colour Noise at \(noise)") }
    }
    try quiet("Merge")
    try stage.key(6, "z", .command)
    try nextTurn("Undo")
    guard FileManager.default.fileExists(atPath: made.url.path), lib.photos.contains(where: { $0.id == made.id }) else { throw Failure("Undo removed the double exposure") }
    lib.change([try shoot.photo(pair[0]).id], editsOnly: true) { $0.edits.exposure = 1 }

    // Copy, Auto Sync and Sync work as with any photo.
    try shoot.pick([pair[0]])
    try shoot.menu("Copy Settings…")
    try waitFor("Copy Settings did not show Copy for \(lib.active?.name ?? "no photo")") {
        lib.sheet == .copySettings && stage.spoken.frame("Copy").width > 0
    }
    try stage.click("Copy")
    try waitFor("Copy Settings did not finish") { lib.sheet == nil && lib.canPaste }
    try shoot.click(name)
    try shoot.menu("Paste Settings")
    try waitFor("Paste did not reach it") { exposures() == [1, 0, 1] }
    try quiet("Paste")
    lib.autoSync = false
    try shoot.pick([name, pair[1]])
    _ = lib.select(lib.selected, current: made.id)
    try stage.click("Develop")
    try waitFor("No Sync") { stage.spoken.contains("Sync…") }
    try stage.click("Sync…")
    try stage.click("Modified")
    try stage.click("Sync")
    try waitFor("Sync sent \(exposures())") { exposures() == [1, 1, 1] }
    try quiet("Sync")

    // A snapshot, a virtual copy and another profile.
    _ = lib.select([made.id])
    lib.beginSnapshot()
    try waitFor("No window for the snapshot") { lib.sheet == .snapshot }
    lib.saveSnapshot("Before")
    lib.change([made.id], editsOnly: true) { $0.edits.exposure = -1; $0.edits.profile = .mono }
    try waitFor("It does not open in Develop: \(lib.error ?? "")") { stage.spoken.frame("Exposure").width > 0 }
    guard let saved = try shoot.photo(name).snapshots?.first else { throw Failure("No snapshot") }
    lib.applySnapshot(saved)
    try waitFor("The snapshot gives \(exposures())") { try exposures() == [1, 1, 1] && shoot.photo(name).edits.profile == .colour }
    try quiet("A snapshot")
    lib.change([made.id], editsOnly: true) { $0.edits.finishing?.chroma = 60 }
    guard try shoot.photo(name).hasEdits else { throw Failure("Colour Noise is no edit") }
    try stage.click("Reset")
    try waitFor("Reset leaves \(exposures())") { try exposures() == [1, 1, 0] && !shoot.photo(name).hasEdits }
    try quiet("Reset")
    // Before, Copy and a new preset start from the same place.
    let plain = try shoot.photo(name)
    guard plain.edits == plain.initialEdits, plain.copyGroups.isEmpty, plain.presetGroups.isEmpty else { throw Failure("After Reset \(plain.copyGroups) and \(plain.presetGroups) count as changed") }
    try stage.click("Library")

    // An upright frame, a virtual copy over its own original, and a double exposure in another one.
    try shoot.pick(["Swans.dng"])
    try stage.key(30, "]", .command)
    try waitFor("The photo did not turn") { lib.photos.first { $0.name == "Swans.dng" }?.edits.turns == 1 }
    let upright = try merge(["Swans.dng", name])
    guard upright.name == "Swans-Couple-Cove.dng", upright.height > upright.width, upright.edits.turns == 0 else { throw Failure("\(upright.name) is \(upright.width) × \(upright.height)") }
    try shoot.pick([pair[0]])
    try shoot.menu("Create Virtual Copy")
    guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
    let original = try shoot.photo(pair[0])
    _ = lib.select([original.id, copy.id], current: original.id)
    try nextTurn("The menu follows the selection")
    try shoot.menu("Merge to Double Exposure…")
    try waitFor("No picture with a virtual copy: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the double exposure") }
    try shoot.confirm()
    try waitFor("The merge did not end: \(lib.status)") { lib.sheet == nil && lib.job == nil }
    guard lib.active?.name == "Couple-Couple.dng", lib.error == nil else { throw Failure("A photo over itself says \(lib.error ?? lib.status)") }

    // It is no part of a panorama.
    try shoot.pick([name, pair[0]])
    try shoot.menu("Merge to Panorama…")
    try waitFor("A panorama of it says \(stage.spoken.texts)") { stage.spoken.texts.contains("\(name) is already a double exposure. Choose at least two single photos.") }
}

/// A JPEG, a HEIC and a TIFF have no camera light any more. They get it back from how they look.
@MainActor private func usePictures(_ shoot: Shoot) throws {
    let stage = shoot.stage, lib = shoot.lib
    func merge(_ name: String) throws -> Photo {
        try shoot.confirm()
        try waitFor("The merge did not end: \(lib.status)") { lib.sheet == nil && lib.job == nil }
        guard let made = lib.active, made.name == name, lib.error == nil else { throw Failure("\(name) says \(lib.error ?? lib.status)") }
        return made
    }
    // The hint is there as a whole or not at all, also in the narrow window of an upright photo.
    let wide = stage.window.contentLayoutRect.size, hint = { (name: String) in "Drag to move \(name), scroll to size it" }
    let all = ["Shore.jpg", "Couple.dng", "Swans.dng", "Wall.jpg", "Night.heic", "Print.tif"]
    for size in [WorkspaceLayout.minimum, wide] {
        stage.window.setContentSize(size)
        for count in [2, 3, 6] {
            // Not all of them are on screen in the narrow window.
            try shoot.double(Array(all.prefix(count)), clicking: false)
            let text = hint(try shoot.session.second.url.deletingPathExtension().lastPathComponent), shown = stage.spoken.contains(text) ? stage.spoken.frame(text).width : 0
            guard shown == 0 || shown >= DoubleSheet.width(text, .systemFont(ofSize: Style.body)) - 3 else { throw Failure("With \(count) photos the hint is cut to \(shown) points") }
            menuStep("With \(count) photos in \(size) the hint is \(shown) points wide")
            try stage.click("Cancel")
            try shoot.closed("Cancel")
        }
    }
    // The JPEG lies on its side in the file. It gives the frame and the time.
    try shoot.double(["Shore.jpg", "Couple.dng"])
    let shore = try shoot.photo("Shore.jpg"), over = try merge("Shore-Couple.dng")
    guard over.height > over.width, over.width == shore.height, over.height == shore.width, over.capture == "2026:05:09 21:14:07",
          over.edits.turns == 0, over.cameraSettings.iso == nil else { throw Failure("\(over.width) × \(over.height), \(over.capture), \(over.cameraSettings)") }
    try shoot.double(["Couple.dng", "Night.heic", "Print.tif"])
    guard try shoot.session.second.name == "Night.heic" else { throw Failure("\(try shoot.session.second.name) comes first") }
    let lying = try shoot.session.size(shore)
    guard lying.height > lying.width else { throw Failure("Until it's read a photo that the camera turned has the shape \(lying)") }
    _ = try stage.sendKey(124, "\u{f703}")
    guard try shoot.session.second.name == "Print.tif", try !shoot.session.ready else { throw Failure("The arrow key chose \(try shoot.session.second.name)") }
    _ = try merge("Couple-Print.dng")
    try shoot.double(["Night.heic", "Couple.dng"])
    _ = try merge("Night-Couple.dng")

    // Over itself it looks as it did.
    try shoot.pick(["Shore.jpg"])
    try shoot.menu("Create Virtual Copy")
    guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
    _ = lib.select([shore.id, copy.id], current: shore.id)
    try nextTurn("The menu follows the selection")
    try shoot.menu("Merge to Double Exposure…")
    try waitFor("No picture with a virtual copy: \(stage.spoken.texts)") { stage.spoken.contains("Preview of the double exposure") }
    let twice = try merge("Shore-Shore.dng")
    let alone = try shoot.finished("No picture of the JPEG") { [viewer = lib.viewer] in try await viewer.reducedOriginal(shore) }
    let far = try farthest(alone, EngineFrame(Data(contentsOf: twice.url)).preview(.rawDefaults).image(.rawDefaults, edge: 0, geometryOnly: false))
    menuStep("A JPEG over itself differs by \(far) of 255")
    guard far <= 6 else { throw Failure("A JPEG over itself differs by \(far) of 255") }
}
