import AppKit
import Grain
import Metal
import os
import QuartzCore
import Flowstate

// Measure the real app window from input to the frame that shows the result.
// The parent makes a disposable catalogue. A child process runs the app on it
// with its own home folder, so preferences, presets and catalogues stay untouched.
private let deadline = 60.0
private let stripPhotos = 260
/// The window takes the front, so run only once nobody has touched the Mac for this long, and stop when somebody does.
private let quietTime = 300.0
@MainActor private var untouched: Bool {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) >= quietTime
}

@main @MainActor enum WindowBench {
    static func main() async {
        reportCrashesHere()
        do {
            if let root = ProcessInfo.processInfo.environment["FLOWSTATE_TIMING_ROOT"] {
                try measure(URL(fileURLWithPath: root))
            } else {
                try await prepare(CommandLine.arguments.dropFirst().first ?? "", CommandLine.arguments.dropFirst(2).map { URL(fileURLWithPath: $0) })
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func prepare(_ part: String, _ files: [URL]) async throws {
        guard part == "raw" ? files.count == 2 : ["browse", "edit", "panels"].contains(part) && files.count >= 4 else {
            throw Failure("Usage: timing -- raw RAW RAW or browse|edit|panels PHOTO PHOTO PHOTO PHOTO [...]")
        }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: "flowstate-timing-" + UUID().uuidString)
        let home = root.appending(path: "home"), originals = root.appending(path: "originals")
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        try manager.createDirectory(at: originals, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let catalogue = try Catalogue.fixture(at: root.appending(path: "catalogue"))
        let engine = Imaging(previews: catalogue.previews)
        var photos = [Photo]()
        for file in files {
            if part == "browse" {
                let copy = originals.appending(path: file.lastPathComponent)
                try manager.copyItem(at: file, to: copy)
                photos.append(try await engine.ingest(copy))
            } else {
                photos.append(try await engine.ingest(file))
            }
        }
        // Fill the grid and filmstrip. Different edits stop these copies sharing a finished thumbnail.
        let masters = photos
        if part == "raw" {
            guard masters.allSatisfy(\.isRaw), masters[0].digest != masters[1].digest else {
                throw Failure("Use two different RAW photos.")
            }
            for var photo in masters {
                photo.virtualCopy = "ten"
                var basic = BasicEdits()
                basic.highlights = -30
                basic.shadows = 24
                basic.whites = 12
                basic.blacks = -10
                basic.texture = 15
                basic.clarity = 12
                photo.edits.basic = basic
                photo.edits.saturation = 1.08
                photo.edits.vibrance = 0.15
                photo.edits.contrast = 1.08
                // Exposure is the tenth control, moved during the drag.
                photos.append(photo)
            }
        }
        for index in 0..<max(0, stripPhotos - photos.count) {
            var copy = masters[index % masters.count]
            copy.virtualCopy = "timing-\(index)"
            copy.edits.exposure = Double(index + 1) / 500
            photos.append(copy)
        }
        try catalogue.save(photos)

        // Opening photos and scrolling each get a new process.
        for part in part == "browse" ? ["open", "scroll"] : [part] {
            let child = Process()
            child.executableURL = Bundle.main.executableURL
            child.environment = ProcessInfo.processInfo.environment.merging([
                "FLOWSTATE_TIMING_ROOT": root.path, "FLOWSTATE_TIMING_PART": part,
                "FLOWSTATE_HOME": root.appending(path: "catalogue").path, "FLOWSTATE_BACKGROUND": "1",
                "SILVERGRAIN_HOME": root.appending(path: "catalogue").path, "SILVERGRAIN_BACKGROUND": "1",
                "HOME": home.path, "CFFIXED_USER_HOME": home.path
            ]) { $1 }
            try child.run()
            // The child stops itself at the deadline. This covers a hang.
            for _ in 0..<Int(deadline + 5) * 10 where child.isRunning { usleep(100_000) }
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            guard child.terminationStatus == 0 else { throw Failure("The timed app stopped early.") }
        }
    }

    private static func measure(_ root: URL) throws {
        // Without this isolation the app would open the user's own catalogue.
        guard root.lastPathComponent.hasPrefix("flowstate-timing-"),
              ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] == root.appending(path: "catalogue").path,
              URL.applicationSupportDirectory.path.hasPrefix(root.path) else { throw Failure("The timed app is not isolated.") }
        guard untouched else { throw Failure("Somebody used this Mac in the last five minutes. Try again when it is idle.") }
        // The host isolates preferences before AppKit or the recorder reads
        // them. Start in the first main-loop turn, before asking for focus.
        Task { record(root) }
        runMacHost()
    }

    private static func record(_ root: URL) {
        let front = NSWorkspace.shared.frontmostApplication
        func leave(_ code: Int32) -> Never {
            if NSApp.isActive, let front {
                NSApp.yieldActivation(to: front)
                front.activate(from: .current)
            }
            exit(code)
        }
        let bench = Recorder(root: root, part: ProcessInfo.processInfo.environment["FLOWSTATE_TIMING_PART"] ?? "")
        func stop(_ reason: String) -> Never {
            FileHandle.standardError.write(Data("\(reason) \(bench.state)\n".utf8))
            try? bench.writeRaw()
            leave(1)
        }
        Task {
            do { try await bench.run() }
            catch { stop(error.localizedDescription) }
            leave(0)
        }
        Task {
            let start = CACurrentMediaTime()
            while CACurrentMediaTime() < start + deadline {
                try? await Task.sleep(for: .seconds(0.1))
                if !untouched { stop("Somebody touched the Mac.") }
            }
            stop("Out of time.")
        }
    }

    /// Drop the originals and saved previews from the system's file cache, so the next read comes from the disk.
    static func evict(_ root: URL) throws {
        let paths = FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? []
        for path in paths where path.hasPrefix("originals/") || path.contains("Previews/") {
            let handle = Darwin.open(root.path + "/" + path, O_RDONLY)
            defer { close(handle) }
            let size = Int(lseek(handle, 0, SEEK_END))
            guard size > 0, let map = mmap(nil, size, PROT_READ, MAP_SHARED, handle, 0), map != MAP_FAILED else { throw Failure("Could not map \(path).") }
            defer { munmap(map, size) }
            var pages = [CChar](repeating: 0, count: (size - 1) / Int(getpagesize()) + 1)
            guard msync(map, size, MS_SYNC | MS_INVALIDATE) == 0, mincore(map, size, &pages) == 0,
                  !pages.contains(where: { $0 & CChar(MINCORE_INCORE) != 0 }) else { throw Failure("\(path) stayed in the file cache.") }
        }
    }
}

/// Real input reaches the main run loop through a Mach port, so it commits a frame between inputs.
/// Blocks on the main queue and posted events do not let it.
private final class Inbox: NSObject, NSMachPortDelegate, @unchecked Sendable {
    let port = NSMachPort()
    let newest = OSAllocatedUnfairLock<(index: Int, time: Double, merged: Int)?>(initialState: nil)
    var handle: @MainActor () -> Void = {}

    override init() {
        super.init()
        port.setDelegate(self)
    }

    func handle(_ message: PortMessage) { MainActor.assumeIsolated(handle) }
}

@MainActor private final class Recorder {
    private let root: URL, part: String
    init(root: URL, part: String) { (self.root, self.part) = (root, part) }

    private struct Frame: Codable {
        let area: String, photo: String, input: Double, requested: Double?, complete: Bool
        var committed = 0.0, presented = 0.0
    }
    private struct Wait: Codable { let area: String, start: Double, end: Double }
    /// One turn of the main run loop, from waking to sleeping again.
    private struct Pass: Codable { let start: Double, end: Double }
    private struct Raw: Codable {
        let stages: [Stage], frames: [Frame], waits: [Wait], passes: [Pass], refresh: Double
    }
    private var frames = [Frame]()
    private var photos = [Frame]()
    private var waits = [Wait]()
    private var passes = [Pass]()
    private var committed = 0
    private var turn = 0
    private var woke = 0.0
    private var window: NSWindow!
    // A layer has three drawables and the screen can be three refreshes behind. Take turns, so none ever waits.
    private let layers = (0..<4).map { _ in CAMetalLayer() }
    // Not in the public headers. Only this tool uses it, never the app.
    private let commitHandler = NSSelectorFromString("addCommitHandler:forPhase:")
    private lazy var afterCommit = unsafeBitCast(CATransaction.method(for: commitHandler),
        to: (@convention(c) (AnyClass, Selector, @escaping @convention(block) () -> Void, Int32) -> Bool).self)
    private let marker = NSView(frame: CGRect(x: 0, y: 0, width: 4, height: 1))
    private var refresh = 0.0

    // MARK: Observing the window

    private func attach() async throws {
        for _ in 0..<200 {
            window = NSApp.windows.first { $0.title == "flowstate" && $0.isVisible }
            if window != nil { break }
            await pause(0.05)
        }
        guard let window, let frame = window.contentView?.superview, let device = MTLCreateSystemDefaultDevice() else { throw Failure("No app window or GPU.") }
        guard CATransaction.responds(to: commitHandler) else { throw Failure("This macOS does not report commits.") }
        // Keep other windows from covering it. A hidden window presents nothing.
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.makeKeyAndOrderFront(nil)
        refresh = 1 / Double(window.screen?.maximumFramesPerSecond ?? 60)

        // Transparent pixels in the same window. Core Animation shows each together with the
        // views' changes and Metal reports when that frame reached the screen.
        marker.wantsLayer = true
        for (index, layer) in layers.enumerated() {
            layer.device = device
            layer.isOpaque = false
            layer.drawableSize = CGSize(width: 1, height: 1)
            layer.presentsWithTransaction = true
            layer.frame = CGRect(x: index, y: 0, width: 1, height: 1)
            marker.layer?.addSublayer(layer)
        }
        // Metal reports no display time for a layer inside SwiftUI's own hosting view.
        frame.addSubview(marker)

        // Independent Metal submissions have no corresponding transaction marker.
        WindowTiming.submitted = { [unowned self] update, drawable in
            let index = photos.count
            photos.append(Frame(area: "canvas", photo: update.photo, input: update.input,
                                requested: update.requested, complete: true, committed: CACurrentMediaTime()))
            drawable.addPresentedHandler { [weak self] frame in
                let time = frame.presentedTime
                DispatchQueue.main.async { self?.photos[index].presented = time }
            }
        }
        WindowTiming.shown = { [unowned self] in
            add(String(describing: $0.area), photo: $0.photo, input: $0.input, requested: $0.requested, complete: $0.complete)
        }
        WindowTiming.waited = { [unowned self] in waits.append(Wait(area: String(describing: $0), start: $1, end: $2)) }
        observe(.afterWaiting, order: .min) { [unowned self] in woke = CACurrentMediaTime() }
        observe(.beforeWaiting, order: .max) { [unowned self] in passes.append(Pass(start: woke, end: CACurrentMediaTime())) }
        // A layer's first drawable, and its first after about a second of rest, has no display time. Keep them all going.
        let pulse = Timer(timeInterval: 0.1, repeats: true) { [unowned self] _ in MainActor.assumeIsolated { present { _ in } } }
        RunLoop.main.add(pulse, forMode: .common)
        try await focus()
        // Leave the search field, or it swallows the shortcuts.
        window.makeFirstResponder(nil)
    }

    /// Shortcuts need the keyboard focus, and AppKit swallows the first click on a window without it.
    private func focus() async throws {
        for _ in 0..<100 where !window.isKeyWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            await pause(0.02)
        }
        guard window.isKeyWindow else { throw Failure("Another app keeps the keyboard focus.") }
    }

    private func observe(_ activity: CFRunLoopActivity, order: CFIndex, _ body: @escaping @MainActor () -> Void) {
        CFRunLoopAddObserver(CFRunLoopGetMain(), CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { _, _ in
            MainActor.assumeIsolated(body)
        }, .commonModes)
    }

    private func add(_ area: String, photo: String = "", input: Double, requested: Double? = nil, complete: Bool = true) {
        frames.append(Frame(area: area, photo: photo, input: input, requested: requested, complete: complete))
        guard frames.count == committed + 1 else { return }
        // Put one marker into the transaction that is about to carry these updates to the screen.
        let start = committed
        present { [unowned self] shown in
            // Everything that was committed together. Zero means the screen skipped the marker, so the time stays unknown.
            let end = frames[start...].firstIndex { $0.committed != frames[start].committed } ?? frames.count
            for index in start..<end { frames[index].presented = shown }
        }
        // AppKit can commit part way through a pass or in the next one, so ask Core Animation. Phase 2 is after the commit.
        let block: @convention(block) () -> Void = { [unowned self] in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                for index in committed..<frames.count { frames[index].committed = now }
                committed = frames.count
            }
        }
        _ = afterCommit(CATransaction.self, commitHandler, block, 2)
    }

    /// Ask Metal when the current transaction reaches the screen.
    private func present(_ shown: @escaping @MainActor (Double) -> Void) {
        turn += 1
        guard let drawable = layers[turn % layers.count].nextDrawable() else { return }
        drawable.addPresentedHandler { drawable in
            let time = drawable.presentedTime
            DispatchQueue.main.async { MainActor.assumeIsolated { shown(time) } }
        }
        // Nothing is drawn. Only its place in the transaction matters.
        drawable.present()
    }

    // MARK: Driving the window

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> Double {
        let time = CACurrentMediaTime()
        WindowTiming.input = time
        NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: time,
                                         windowNumber: window.windowNumber, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!, atStart: false)
        return time
    }

    private func arrow(_ step: Int) -> Double {
        key(step > 0 ? "\u{F703}" : "\u{F702}", code: step > 0 ? 124 : 123, flags: [.function, .numericPad])
    }

    /// Make one input per display refresh. Another thread keeps time, so a busy main thread cannot slow the input.
    /// It then gets the newest input and how many were merged into it, as AppKit does with real drags.
    private func stream(_ count: Int, _ send: @escaping @MainActor (_ index: Int, _ time: Double, _ merged: Int) -> Void) async -> [Double] {
        let interval = refresh, inbox = Inbox()
        inbox.handle = {
            guard let input = inbox.newest.withLock({ held in defer { held = nil }; return held }) else { return }
            send(input.index, input.time, input.merged)
        }
        RunLoop.main.add(inbox.port, forMode: .common)
        defer { RunLoop.main.remove(inbox.port, forMode: .common) }
        return await withCheckedContinuation { done in
            Thread.detachNewThread {
                var times = [Double]()
                let start = CACurrentMediaTime()
                for index in 0..<count {
                    Thread.sleep(until: Date(timeIntervalSinceNow: start + Double(index) * interval - CACurrentMediaTime()))
                    let time = CACurrentMediaTime()
                    times.append(time)
                    let idle = inbox.newest.withLock { held in
                        defer { held = (index, time, (held?.merged ?? 0) + 1) }
                        return held == nil
                    }
                    if idle { inbox.port.send(before: Date(timeIntervalSinceNow: 1), components: nil, from: nil, reserved: 0) }
                }
                // Let the last one through before the port goes away.
                Thread.sleep(forTimeInterval: 0.3)
                done.resume(returning: times)
            }
        }
    }

    private func drag(_ slider: String) async throws -> Gesture {
        guard let rail = WindowTiming.sliders[slider], let content = window.contentView else { throw Failure("No \(slider) slider.") }
        let count = Int(1.5 / refresh), reach = min(45, rail.width * 0.4), number = window.windowNumber
        let centre = content.convert(CGPoint(x: rail.midX, y: content.isFlipped ? rail.midY : content.bounds.height - rail.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, _ x: Double, _ time: Double) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: centre.x + x, y: centre.y), modifierFlags: [], timestamp: time,
                               windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        guard content.bounds.contains(content.convert(centre, from: nil)) else { throw Failure("The \(slider) slider is off screen.") }
        try await focus()
        let before = waits.count, photo = WindowTiming.current()
        if let down = mouse(.leftMouseDown, 0, CACurrentMediaTime()) { NSApp.postEvent(down, atStart: false) }
        await pause(0.1)
        // Right, then left past the centre, then part of the way back. Every event changes the value, and
        // the last one differs from the first, so there is always a new frame to wait for.
        let times = await stream(count) { index, time, _ in
            let turn = Double(index + 1) / Double(count) * 3.5
            if let event = mouse(.leftMouseDragged, reach * (turn < 1 ? turn : turn < 3 ? 2 - turn : turn - 4), time) {
                WindowTiming.input = time
                NSApp.sendEvent(event)
            }
        }
        if let last = times.last { _ = await arrival("canvas", after: last); _ = await arrival("histogram", after: last) }
        guard waits.dropFirst(before).contains(where: { $0.area == "canvas" }) else { throw Failure("The \(slider) slider did not move.") }
        if let up = mouse(.leftMouseUp, 0, CACurrentMediaTime()) { NSApp.postEvent(up, atStart: false) }
        await pause(0.5)
        return Gesture(inputs: times, photo: photo)
    }

    private func scroll(_ area: String, horizontal: Bool, forwards: Bool) async throws -> Gesture {
        func views(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(views) }
        let found = views(window.contentView!).filter { (($0.documentView?.frame.width ?? 0) > $0.frame.width + 1) == horizontal }
        guard let view = found.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
            throw Failure("Nothing to scroll in the \(area).")
        }
        let watch = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: view.contentView, queue: nil) { [unowned self] _ in
            MainActor.assumeIsolated { add(area, input: WindowTiming.input) }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        let step: Int32 = forwards ? -20 : 20
        let times = await stream(Int(1.5 / refresh)) { _, time, merged in
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: horizontal ? 0 : step * Int32(merged),
                                      wheel2: horizontal ? step * Int32(merged) : 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)) else { return }
            // A scroll event made here belongs to no window, so hand it to the view under it.
            WindowTiming.input = time
            view.scrollWheel(with: event)
        }
        await pause(0.7)
        return Gesture(inputs: times, photo: nil)
    }

    /// Wait until the selected photo's answer to `time` is on its way to the screen.
    /// The pause between looks does not affect its timestamps.
    private func arrival(_ area: String, after time: Double) async -> Bool {
        for _ in 0..<300 {
            if (area == "canvas" ? photos : frames).contains(where: { $0.area == area && $0.photo == WindowTiming.current() && $0.input >= time && $0.complete && $0.committed > 0 }) { return true }
            await pause(0.01)
        }
        return false
    }

    // MARK: The run

    func run() async throws {
        try await attach()
        await pause(1.5)
        // Wait until the window really is on screen.
        for tries in 0... {
            let count = frames.count
            for _ in 0..<4 { add("start", input: 0); await pause(0.05) }
            await pause(0.1)
            if frames[count...].allSatisfy({ $0.presented > 0 }) { break }
            if tries == 10 { throw Failure("The window is not on screen.") }
        }
        var idle = [Double]()
        for _ in 0..<20 {
            await pause(0.05)
            idle.append(CACurrentMediaTime())
            add("idle", input: idle.last!)
        }
        record("Unchanged window", "idle", Gesture(inputs: idle, photo: nil))

        switch part {
        case "raw": try await rawEdits()
        case "edit": try await edit()
        case "panels": try await panels()
        case "open": try await opening()
        default: try await scrolls()
        }
        await pause(0.3)
        try report()
    }

    private func opening() async throws {
        let masters = try FileManager.default.contentsOfDirectory(atPath: root.path + "/originals").count
        for pass in ["cold", "warm"] {
            for index in 0..<masters {
                if pass == "cold" { try WindowBench.evict(root) }
                let shown = try await open { key("d", code: 2) }
                record("Open in Develop, first picture, " + pass, "canvas", shown, partial: true)
                record("Open in Develop, full preview, " + pass, "canvas", shown)
                _ = key("g", code: 5)
                await pause(0.2)
                if index < masters - 1 { _ = arrow(1); await pause(0.3) }
            }
            for _ in 1..<masters { _ = arrow(-1); await pause(0.05) }
            await pause(0.3)
        }
        _ = try await open { key("d", code: 2) }
        for _ in 1..<masters { record("Next photo in Develop, full preview, warm", "canvas", try await open { arrow(1) }) }
    }

    private func rawEdits() async throws {
        _ = try await open { key("d", code: 2) }
        for index in 0..<4 {
            if index > 0 { _ = try await open { arrow(1) } }
            for pass in index < 2 ? ["first", "repeat"] : ["ten controls"] {
                for slider in index < 2 ? ["Exposure", "Contrast"] : ["Exposure"] {
                    let gesture = try await drag(slider)
                    record("\(slider) drag, " + pass, "canvas", gesture)
                    record("Histogram after the last input of a drag", "histogram",
                           Gesture(inputs: gesture.inputs.suffix(1), photo: gesture.photo))
                }
            }
        }
        // Both originals and both virtual copies are now warm.
        for direction in [-1, 1] {
            for _ in 0..<3 {
                record("Step to full preview, warm", "canvas", try await open { arrow(direction) })
            }
        }
    }

    private func edit() async throws {
        _ = try await open { key("d", code: 2) }
        for photo in 0..<4 {
            if photo > 0 { _ = try await open { arrow(1) } }
            for pass in ["first", "repeat"] {
                for slider in ["Exposure", "Contrast"] {
                    let drag = try await drag(slider)
                    record("\(slider) drag, " + pass, "canvas", drag)
                    record("Histogram after the last input of a drag", "histogram", Gesture(inputs: drag.inputs.suffix(1), photo: drag.photo))
                }
            }
        }
    }

    /// The same drag with parts of the window hidden. The difference is what those parts cost.
    private func panels() async throws {
        let strip = { [self] in key("\u{F709}", code: 97, flags: .function) }, left = { [self] in key("\u{F70A}", code: 98, flags: .function) }
        _ = try await open { key("d", code: 2) }
        for photo in 0..<3 {
            if photo > 0 { _ = try await open { arrow(1) } }
            for (title, toggle) in [("all panels", nil), ("no filmstrip", strip), ("no filmstrip or left panel", left), ("no left panel", strip)] {
                if let toggle { try await focus(); _ = toggle(); await pause(0.5) }
                record("Contrast drag, " + title, "canvas", try await drag("Contrast"))
            }
            try await focus()
            _ = left()
            await pause(0.5)
        }
    }

    /// Send the key, then wait for the full preview.
    private func open(_ send: () -> Double) async throws -> Gesture {
        try await focus()
        let time = send()
        // Look twice, because the first look can come before the selection moves.
        for _ in 0..<2 {
            guard await arrival("canvas", after: time) else { throw Failure("A photo did not open.") }
            await pause(0.3)
        }
        return Gesture(inputs: [time], photo: WindowTiming.current())
    }

    private func scrolls() async throws {
        for (area, title) in [("grid", "Library grid"), ("filmstrip", "Filmstrip")] {
            if area == "filmstrip" { _ = try await open { key("d", code: 2) } }
            for (pass, forwards) in [("first", true), ("again", false)] {
                let moved = try await scroll(area, horizontal: area == "filmstrip", forwards: forwards)
                record("\(title) scroll, " + pass, area, moved)
                record("\(title) thumbnail, " + pass, "thumbnail", moved)
            }
        }
    }

    // MARK: Results

    /// The inputs of one drag, scroll or key press, and the photo they were for.
    private struct Gesture: Codable { let inputs: [Double], photo: String? }
    private struct Stage: Codable {
        let title: String, area: String, partial: Bool
        var gestures = [Gesture]()
    }
    private var stages = [Stage]()

    private func record(_ title: String, _ area: String, _ gesture: Gesture, partial: Bool = false) {
        let index = stages.firstIndex { $0.title == title } ?? stages.count
        if index == stages.count { stages.append(Stage(title: title, area: area, partial: partial)) }
        stages[index].gestures.append(gesture)
    }

    /// Time inside `range` when at least one wait for a renderer was open. `only` counts just the wait that opens it.
    private func rendering(_ area: String, _ range: ClosedRange<Double>, only: Bool) -> Double {
        var total = 0.0, reached = range.lowerBound
        for wait in waits where wait.area == area && (!only || wait.start == range.lowerBound) && wait.end > reached && wait.start < range.upperBound {
            total += max(0, min(wait.end, range.upperBound) - max(wait.start, reached))
            reached = max(reached, wait.end)
        }
        return total
    }

    var state: String {
        "Keyboard focus: \(window?.isKeyWindow == true) in \(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"), visible: \(window?.occlusionState.contains(.visible) == true), " +
            "sliders: \(WindowTiming.sliders.keys.sorted()), updates seen: \(Dictionary(grouping: frames) { $0.area + ($0.complete ? "" : " partial") + ($0.presented > 0 ? "" : " unpresented") }.mapValues(\.count))"
    }

    func writeRaw() throws {
        guard let path = ProcessInfo.processInfo.environment["FLOWSTATE_TIMING_RAW"] else { return }
        try JSONEncoder().encode(Raw(stages: stages, frames: (frames + photos).sorted { $0.committed < $1.committed }, waits: waits, passes: passes, refresh: refresh))
            .write(to: URL(fileURLWithPath: "\(path)-\(part).json"))
    }

    private func report() throws {
        waits.sort { $0.start < $1.start }
        try writeRaw()
        let frames = (self.frames + photos).sorted { $0.committed < $1.committed }
        func pick(_ values: [Double], _ part: Double) -> String {
            guard !values.isEmpty else { return "-" }
            return String(format: "%.1f", values.sorted()[max(0, Int((part * Double(values.count)).rounded(.up)) - 1)] * 1000)
        }
        var latency = "| Step | Samples | p50 | p95 | Worst | Missing |\n|---|---:|---:|---:|---:|---:|\n"
        var split = "| Step | Render p50 | Render p95 | SwiftUI p50 | SwiftUI p95 | Screen p50 | Screen p95 | Main thread p95 | Main thread worst |\n|---|---:|---:|---:|---:|---:|---:|---:|---:|\n"
        var measured = 0, lost = 0
        for stage in stages {
            var total = [Double](), render = [Double](), views = [Double](), screen = [Double](), busy = [Double]()
            var missing = 0
            for gesture in stage.gestures {
                guard let first = gesture.inputs.first, let last = gesture.inputs.last else { continue }
                var end = last
                func take(_ frame: Frame?, since start: Double) {
                    guard let frame, frame.presented > 0 else { missing += 1; return }
                    let waiting = rendering(stage.area, start...frame.committed, only: stage.area == "thumbnail")
                    total.append(frame.presented - start)
                    render.append(waiting)
                    screen.append(frame.presented - frame.committed)
                    views.append(frame.committed - start - waiting)
                    end = max(end, frame.committed)
                }
                if stage.area == "thumbnail" {
                    for frame in frames where frame.area == "thumbnail" {
                        if let start = frame.requested, (first...last).contains(start) { take(frame, since: start) }
                    }
                } else {
                    // A surface can retry the same input after a discarded drawable.
                    // Only count an answer once its pixels reached the display.
                    let answers = frames.filter {
                        $0.area == stage.area && (first...last).contains($0.input) && ($0.complete || stage.partial) &&
                            (gesture.photo == nil || $0.photo == gesture.photo)
                    }
                    for input in gesture.inputs {
                        let answer = answers.first { $0.input >= input }
                        if let answer, answer.presented == 0, stage.area == "canvas" {
                            take(answers.first { $0.input == answer.input && $0.presented > 0 }, since: input)
                        } else { take(answer, since: input) }
                    }
                }
                busy += passes.filter { $0.end > first && $0.start < end }.map { $0.end - $0.start }
            }
            measured += total.count
            lost += missing
            latency += "| \(stage.title) | \(total.count) | \(pick(total, 0.5)) | \(pick(total, 0.95)) | \(pick(total, 1)) | \(missing) |\n"
            split += "| \(stage.title) | " + [pick(render, 0.5), pick(render, 0.95), pick(views, 0.5), pick(views, 0.95), pick(screen, 0.5),
                                              pick(screen, 0.95), pick(busy, 0.95), pick(busy, 1)].joined(separator: " | ") + " |\n"
        }
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        let size = window.contentLayoutRect.size
        print("All times in ms.\n\n" + latency + "\n" + split)
        print("Peak memory footprint: \(status == 0 ? String(usage.ri_lifetime_max_phys_footprint >> 20) : "unknown") MiB")
        // Count what reached the screen. A request can also fail, be cancelled or be overtaken.
        let canvas = frames.filter { $0.area == "canvas" }, asked = waits.filter { $0.area == "canvas" }
        let seen = Set(canvas.filter { $0.presented > 0 }.compactMap(\.requested))
        let unknown = Set(canvas.filter { $0.presented == 0 }.compactMap(\.requested)).subtracting(seen)
        let took = asked.filter { seen.contains($0.start) }.map { $0.end - $0.start }
        print("Develop previews requested \(asked.count), shown \(took.count), display time missing \(unknown.count). Those shown took p50 \(pick(took, 0.5)), p95 \(pick(took, 0.95)) ms")
        print("Window \(Int(size.width)) x \(Int(size.height)) at \(window.backingScaleFactor)x, \(Int((1 / refresh).rounded())) Hz, \(ProcessInfo.processInfo.operatingSystemVersionString)")
        guard lost * 20 <= measured else { throw Failure("\(lost) samples are missing. Discard this run.") }
    }
}
