import AppKit
@testable import Flowstate
import Grain
import SwiftUI

// Typing can hide the system pointer. SwiftUI then ignores moves sent to our window.
// The Core Graphics query is unavailable as a direct Swift import.
@MainActor func pointerVisibleForHover() throws -> Bool {
    guard let graphics = CFBundleGetBundleWithIdentifier("com.apple.CoreGraphics" as CFString),
          let query = CFBundleGetFunctionPointerForName(graphics, "CGCursorIsVisible" as CFString) else {
        throw Failure("Cannot check pointer visibility")
    }
    let visible = unsafeBitCast(query, to: (@convention(c) () -> Int32).self)
    let deadline = ContinuousClock.now + .seconds(20)
    try waitFor("pointer visibility") { visible() != 0 || .now >= deadline }
    return visible() != 0
}

@MainActor @Observable final class Front { var state = ControlActiveState.key }

/// The wall as the app shows it, in a window that comes to the front and leaves it.
struct FrontWall: View {
    let projects: Projects, front: Front
    var body: some View {
        MainView(projects: projects, canvasShade: .constant(Style.canvasShade)).environment(\.controlActiveState, front.state)
    }
}

/// More photos of a project under the pointer: which ones, when nothing may move, and that nothing goes on afterwards.
@MainActor func checkOtherPhotos(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let home = root.appending(path: "Other photos"), previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
    let (pace, quiet) = (OtherPhotos.pace, OtherPhotos.quiet)
    defer { (OtherPhotos.pace, OtherPhotos.quiet) = (pace, quiet) }
    (OtherPhotos.pace, OtherPhotos.quiet) = (0.05, { false })

    // Thirty photos in thirty colours, a minute apart and a third of them upright.
    let previews = home.appending(path: "Previews"), names = ["Lake", "Night Sky", "Harbour", "Orchard", "Ridge"]
    let files = names.map { home.appending(path: $0 + ".flowstate") }
    try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
    let photos = try (0..<30).map { i in
        var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(workspacePhoto(home.appending(path: "\(i).jpg"), bytes: Data([UInt8(i)])))) as? [String: Any] ?? [:]
        record["capture"] = String(format: "2026:04:20 05:%02d:09", i * 2)
        let photo = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
        let (width, height) = i % 3 == 0 ? (400, 600) : (600, 400)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let destination = CGImageDestinationCreateWithURL(previews.appending(path: Imaging.key(photo, "grid").file!) as CFURL, "public.jpeg" as CFString, 1, nil) else { throw Failure("No thumbnail") }
        let step = [0.05, 0.5, 0.95]
        context.setFillColor(CGColor(srgbRed: step[i % 3], green: step[i / 3 % 3], blue: step[i / 9 % 3], alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Not one colour all over, so that no two look alike.
        context.setFillColor(CGColor(gray: i % 2 == 0 ? 1 : 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width * (i % 7 + 1) / 10, height: height / 3))
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure("No thumbnail") }
        return photo
    }
    for (i, file) in files.enumerated() { try Project.open(file, cache: home, create: true).save(i == 0 ? photos : [photos[i]]) }

    let projects = Projects(), front = Front()
    // Two pixels in the corner of the screen, because a window outside it doesn’t scroll.
    let window = PointerWindow(contentRect: CGRect(x: 2 - 820, y: 2 - 532, width: 820, height: 532), styleMask: .borderless, backing: .buffered, defer: false)
    let view = try SpokenView(FrontWall(projects: projects, front: front).frame(width: 820, height: 532), in: window)
    defer { view.close() }
    window.orderBack(nil)
    func open(_ i: Int) throws {
        projects.open(files[i])
        try waitFor("Cannot open \(names[i])") { !projects.opening && projects.title == names[i] }
        try drawn { projects.shown() }
    }
    func drawn(_ act: () -> Void) throws {
        act()
        var ended = false
        Task { await projects.drawing?.value; ended = true }
        try waitFor("The picture isn’t finished") { ended }
    }
    // Lake comes second, so it is in the first row.
    for i in [2, 3, 4, 0, 1] { try open(i) }
    guard let lake = projects.list.records.first(where: { $0.name == "Lake" })?.id, let picture = projects.list[lake]?.picture else { throw Failure("Lake has no picture") }
    let file = projects.list.extras(lake)
    let saved = try Data(contentsOf: file)
    guard saved.count > 10_000, !FileManager.default.fileExists(atPath: projects.list.extras(projects.current!).path) else { throw Failure("One photo has \(saved.count) bytes of others") }
    guard let extras = ProjectExtras(file, of: picture), ProjectExtras(file, of: "another") == nil else { throw Failure("Other photos for the wrong picture") }
    guard extras.turns().count == 12 else { throw Failure("\(extras.turns().count) turns") }

    func tile() throws -> CGRect {
        guard let label = view.labels.first(where: { $0.hasPrefix("Lake, ") }) else { throw Failure("No Lake: \(view.labels)") }
        return window.convertFromScreen(view.frame(label))
    }
    func rest() throws { let tile = try tile(); try window.point(CGPoint(x: tile.midX, y: tile.midY)) }
    let away = CGPoint(x: 3, y: 60)
    func pixels() throws -> Data {
        view.host.layoutSubtreeIfNeeded()
        // The picture alone. The plate under it answers the pointer at once.
        let tile = try tile(), area = view.host.convert(CGRect(x: tile.minX + 10, y: tile.minY + 60, width: tile.width - 20, height: tile.height - 72), from: nil)
        guard let bitmap = view.host.bitmapImageRepForCachingDisplay(in: area) else { throw Failure("No picture of the tile") }
        view.host.cacheDisplay(in: area, to: bitmap)
        guard let bytes = bitmap.bitmapData else { throw Failure("No picture of the tile") }
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
    func pause(_ seconds: Double) throws {
        var over = false
        Task { try? await Task.sleep(for: .seconds(seconds)); over = true }
        try waitFor("No pause") { over }
    }
    func showWall() throws {
        try window.point(away)
        try drawn { projects.showWall() }
        try waitFor("No projects") { projects.showsWall && (try? tile()) != nil }
        // The picture is read behind the screen.
        try pause(0.2)
    }
    func still(_ why: String) throws {
        let before = OtherPhotos.turns, picture = try pixels()
        try rest()
        try pause(0.4)
        guard OtherPhotos.turns == before else { throw Failure("Photos take turns \(why)") }
        guard try pixels() == picture else { throw Failure("The picture changes \(why)") }
        try window.point(away)
        try waitFor("Something goes on after \(why)") { OtherPhotos.running == 0 }
    }
    /// Starts and stays until a few photos have changed.
    func starts(_ step: String, turns: Int = 3) throws {
        let before = OtherPhotos.turns
        try rest()
        try waitFor("Nothing takes turns \(step)") { OtherPhotos.turns >= before + turns }
    }

    try showWall()
    let usual = try pixels()
    let before = OtherPhotos.turns
    try rest()
    try waitFor("After \(OtherPhotos.turns - before) of twelve turns \(OtherPhotos.running) go on, the pointer at \(window.mouse) on \((try? tile()) ?? .zero), \(projects.places[lake].map { "\($0)" } ?? "nowhere")") { OtherPhotos.turns == before + 12 && OtherPhotos.running == 0 }
    try waitFor("Nothing changed") { try pixels() != usual }
    try pause(0.3)
    guard OtherPhotos.turns == before + 12 else { throw Failure("More than twelve turns") }
    try window.point(away)
    try waitFor("The saved picture doesn’t come back") { try pixels() == usual }

    try starts("again")
    try window.point(away)
    try waitFor("The pointer has gone and something goes on") { try OtherPhotos.running == 0 && pixels() == usual }

    OtherPhotos.quiet = { true }
    try still("with Reduce Motion or in Low Power Mode")
    OtherPhotos.quiet = { false }
    try starts("before Low Power Mode")
    OtherPhotos.quiet = { true }
    try waitFor("Low Power Mode doesn’t stop the photos") { try OtherPhotos.running == 0 && pixels() == usual }
    OtherPhotos.quiet = { false }
    try window.point(away)
    front.state = .inactive
    try pause(0.1)
    try still("in an inactive window")
    front.state = .key
    try starts("in front again")
    front.state = .inactive
    try waitFor("Another window in front doesn’t stop the photos") { try OtherPhotos.running == 0 && pixels() == usual }
    front.state = .key
    try window.point(away)
    try starts("before the menu")
    NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
    try waitFor("A menu doesn’t stop the photos") { try OtherPhotos.running == 0 && pixels() == usual }
    let menu = OtherPhotos.turns
    try pause(0.3)
    guard OtherPhotos.turns == menu else { throw Failure("Photos take turns behind a menu") }
    NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: nil)
    try window.point(away)

    // The keyboard moves the outline alone.
    func keys(_ view: NSView) -> WorkspaceKeys.KeyView? { view as? WorkspaceKeys.KeyView ?? view.subviews.lazy.compactMap(keys).first }
    let quietly = OtherPhotos.turns
    for _ in 0..<4 {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124), window.contentView.flatMap(keys)?.handle?(event) == true else { throw Failure("→ does nothing") }
        try pause(0.1)
    }
    guard OtherPhotos.turns == quietly, OtherPhotos.running == 0 else { throw Failure("Photos take turns for the arrow keys") }

    // Scrolling, as the wheel does it.
    func scrolls(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
    guard let scroll = scrolls(view.host).first, (scroll.documentView?.frame.height ?? 0) > scroll.contentView.bounds.height + 60 else { throw Failure("Nothing to scroll") }
    func wheel(_ by: Int32) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: by, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)) else { throw Failure("No scroll") }
        scroll.scrollWheel(with: event)
        try nextTurn("No scroll")
        view.host.layoutSubtreeIfNeeded()
    }
    func top() throws {
        try wheel(2000)
        try waitFor("The projects don’t scroll back") { scroll.contentView.bounds.minY <= 0 }
        try pause(0.3)
    }
    try top()
    // The steps of the wheel have to follow each other faster than a rest.
    OtherPhotos.pace = 0.5
    try starts("before scrolling")
    guard try pixels() != usual else { throw Failure("Nothing fades in before scrolling") }
    try wheel(-6)
    try waitFor("Another photo stays while the projects scroll") { try pixels() == usual }
    for attempt in 1...3 {
        try top()
        try starts("again before scrolling")
        let scrolled = OtherPhotos.turns
        var previous = ContinuousClock.now, longest = Duration.zero
        for i in 0..<40 {
            try wheel(i % 2 == 0 ? -6 : 6)
            try pause(0.01)
            let now = ContinuousClock.now
            longest = max(longest, previous.duration(to: now))
            previous = now
            // One turn can already be on its way. After a rest the app may start again.
            if longest < OtherPhotos.rest, OtherPhotos.turns > scrolled + 1 {
                throw Failure("\(OtherPhotos.turns - scrolled) turns while scrolling, longest gap \(longest)")
            }
        }
        if longest < OtherPhotos.rest {
            try waitFor("Nothing takes turns after scrolling") { OtherPhotos.turns > scrolled + 3 }
            break
        }
        print("Wheel attempt \(attempt), longest gap \(longest), rest \(OtherPhotos.rest)")
        guard attempt < 3 else { throw Failure("this Mac is too slow to keep scrolling for 40 steps") }
        try window.point(away)
    }
    OtherPhotos.pace = 0.05
    // Lake scrolls away under a pointer that stays where it is and sends nothing.
    try top()
    try starts("before it scrolls away")
    // Only so far that some of it can still be seen, or the wall takes it away.
    try wheel(-Int32(tile().height * 0.6))
    try waitFor("The projects don’t scroll away") { try !tile().contains(window.mouse) }
    try waitFor("Something goes on away from the pointer") { OtherPhotos.running == 0 }
    let gone = OtherPhotos.turns
    try pause(0.4)
    guard OtherPhotos.turns == gone else { throw Failure("\(OtherPhotos.turns - gone) turns away from the pointer") }
    try top()
    try waitFor("Nothing takes turns back under the pointer") { OtherPhotos.turns > gone }

    // A click opens at once, and the screen leaves nothing behind.
    let place = try tile()
    try window.click(CGPoint(x: place.midX, y: place.midY))
    try waitFor("A click during it doesn’t open the project") { !projects.opening && !projects.showsWall && projects.title == "Lake" }
    try waitFor("Something goes on after the screen closed") { OtherPhotos.running == 0 }
    try drawn { projects.shown() }

    // The same photos: the file isn't written again.
    func stamp() throws -> Int { try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int ?? 0 }
    let first = try stamp()
    try showWall()
    guard try stamp() == first else { throw Failure("The same other photos are written again") }
    projects.closeWall()
    // Rejected or removed and quitting at once, then the screen with every project.
    guard let library = projects.library else { throw Failure("No project") }
    let changes: [(String, (Photo) -> Void)] = [
        ("rejected", { photo in library.change([photo.id]) { $0.flag = .reject } }),
        ("removed", { library.select($0); library.askToRemove(); library.confirmRemoval() })
    ]
    for (what, change) in changes {
        let there = try Data(contentsOf: file)
        guard let one = library.photos.first(where: { there.range(of: Data($0.digest.utf8)) != nil }) else { throw Failure("No other photo") }
        change(one)
        try waitFor("The photo wasn’t \(what)") { !library.photos.contains { $0.id == one.id && $0.flag != .reject } }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        guard !FileManager.default.fileExists(atPath: file.path) else { throw Failure("A \(what) photo turns up again after quitting") }
        try showWall()
        guard let new = try? Data(contentsOf: file), new.range(of: Data(one.digest.utf8)) == nil else { throw Failure("A \(what) photo still takes turns") }
        projects.closeWall()
    }

    // From now on Lake is not the open project, so nothing renews its file.
    try open(1)
    try showWall()
    let good = try Data(contentsOf: file)
    var damaged = good
    damaged[good.count / 2] ^= 1
    for (state, data) in [("from a damaged file", damaged), ("from half a file", good.prefix(good.count / 2)), ("from an empty file", Data()), ("without a file", nil)] as [(String, Data?)] {
        if let data { try data.write(to: file) } else { try FileManager.default.removeItem(at: file) }
        try still(state)
    }
    try good.write(to: file)
    let last = try pixels()
    // Fewer photos are left, and not all of them fit.
    try starts("from the file as it was", turns: 1)
    try window.point(away)
    try waitFor("The saved picture doesn’t come back") { try pixels() == last }
    try FileManager.default.removeItem(at: files[0])
    projects.look()
    try waitFor("A missing file isn’t named") { view.labels.contains { $0.contains("Project file not found") } }
    try still("for a project that can’t be opened")
    projects.remove(projects.list[lake]!)
    projects.closeWall()
    guard !FileManager.default.fileExists(atPath: file.path) else { throw Failure("The other photos of a removed project stay") }
    return true
}
