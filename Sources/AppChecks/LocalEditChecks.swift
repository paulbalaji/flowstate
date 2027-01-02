@testable import Flowstate
@testable import Grain
import GrainZig
import Metal
import os
import SwiftUI

@MainActor func repair(_ library: Library, at x: Double, mode: String) throws {
    let dust = Array(#"{"version":1,"orientation":1,"spots":[{"id":"dust","mode":"\#(mode)","target":[\#(x),0.5],"source":[0.2,0.25],"size":0.05}]}"#.utf8)
    var spots: OpaquePointer?
    guard sg_spots_read(dust, dust.count, nil, 0, &spots) == 0, let spots, let photo = library.active else {
        throw Failure("Missing repair")
    }
    defer { sg_spots_release(spots) }
    var edits = photo.edits
    edits.repairs = try RepairRecord(copying: spots)
    library.commit(photo, edits)
}

@MainActor func checkLocalCopies(_ root: URL) throws {
    let project = try Project.fixture(at: root.appending(path: "Local settings"))
    let photos = try (0...1).map {
        var photo = try workspacePhoto(root.appending(path: "local-\($0).jpg"), bytes: Data([UInt8($0)]), width: 480, height: 320)
        photo.edits.masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0.0857387,0.2\#($0)],"end":[0.5,0.8]}}}]}]}"#)
        return photo
    }
    try project.save(photos)
    let lib = try Library(project: project)
    lib.select(photos[1])
    lib.send(.develop)
    try repair(lib, at: 0.7, mode: "heal")
    let own = lib.photos[1].edits.repairs
    lib.select(photos[0])
    // JSONSerialization writes this place with more digits than Zig.
    try repair(lib, at: 0.08573877251389317, mode: "clone")
    lib.change { $0.edits.exposure = 1 }
    lib.selected = Set(photos.map(\.id))
    lib.syncImmediately()
    guard lib.photos[0].copyGroups == [.exposure], lib.photos[1].edits.exposure == 1,
          lib.photos[1].edits.repairs == own else { throw Failure("Quick Sync replaced a repair") }
    lib.autoSync = true
    lib.send(.heal)
    lib.heal.selected = 0
    lib.heal.update(lib) { $0.opacity = 0.45 }
    lib.heal.finish(lib)
    lib.autoSync = false
    guard lib.photos[1].edits.repairs == own else { throw Failure("Auto Sync changed a repair") }
    lib.beginSettings(.syncSettings)
    lib.confirmSettings([.heal, .masks])
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.heal, .masks])
    lib.select(photos[1])
    lib.paste()
    guard try project.savedPhotos()[1].edits.repairs?.count == 2 else { throw Failure("Lost or duplicated repairs") }
    lib.applyPrevious()
    let reopened = try Library(project: project.afterSaves())
    reopened.select(photos[0])
    reopened.send(.develop)
    reopened.beginSettings(.copySettings)
    reopened.confirmSettings([.heal, .masks])
    reopened.select(photos[1])
    reopened.paste()
    let edits = try project.savedPhotos()[1].edits
    guard edits.repairs?.count == 2, edits == lib.photos[1].edits, try edits.masks.map(MaskSet.init)?.items(width: 480, height: 320).count == 2 else {
        throw Failure("Previous or Paste after reopening added a repair or mask again")
    }
}

private let drawingSize = CGSize(width: 480, height: 320)

@MainActor func localLibrary(_ root: URL, count: Int = 2, raw: Bool = false) throws -> Library {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let project = try Project.fixture(at: root.appending(path: "Project"))
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 320, bitsPerSample: 8,
        samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let pixels = bitmap.bitmapData else { throw Failure("No bitmap") }
    for y in 0..<320 { memset(pixels + y * bitmap.bytesPerRow, Int32(60 + y / 4), bitmap.bytesPerRow) }
    for y in 156..<164 { memset(pixels + y * bitmap.bytesPerRow + 260 * 3, 240, 8 * 3) }
    guard let bytes = bitmap.representation(using: .jpeg, properties: [:]) else { throw Failure("No JPEG") }
    var photos = try (0..<count).map { i in
        let url = root.appending(path: "frame-\(i).jpg")
        try bytes.write(to: url)
        return try workspacePhoto(url, bytes: bytes, width: 480, height: 320)
    }
    if raw {
        let url = root.appending(path: "frame-\(count).dng"), bytes = try greyDNG(6000)
        try bytes.write(to: url)
        photos.append(try workspacePhoto(url, bytes: bytes, width: 768, height: 512))
    }
    try project.save(photos)
    let lib = try Library(project: project)
    lib.select(photos[0])
    lib.send(.develop)
    return lib
}

@MainActor func paint(_ lib: Library, release: Bool = true) throws {
    if !lib.masking { lib.send(.mask) }
    let session = lib.masks
    guard let active = lib.active else { throw Failure("No photo to paint") }
    session.learnFrame(of: active, portrait: false)
    session.armBrush()
    guard session.brush.begin(CGPoint(x: 80, y: 140), in: drawingSize, erase: false, session: session) else {
        throw Failure("Could not start painting")
    }
    session.brush.move(CGPoint(x: 250, y: 140), session: session)
    if release { session.brush.finish(in: session) }
}

@MainActor private func deliver(_ lib: Library, to folder: URL) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var batch: Result<DeliveryBatch, Error>?
    Task {
        do {
            var options = ExportOptions()
            options.conflict = .number
            batch = .success(try await lib.worker.prepareExport(lib.selection, project: lib.photos, folder: folder, options: options))
        } catch { batch = .failure(error) }
    }
    try waitFor("export plan") { batch != nil }
    lib.export(try batch!.get())
    try waitFor("export") { lib.job == nil }
    if lib.presenting { lib.cancelPresentation() }
    guard let url = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .first(where: { $0.pathExtension == "jpg" }) else { throw Failure("No JPEG exported") }
    return url
}

/// A zoomed photo continues behind the panels. Leave it between two dabs and come back.
@MainActor private func checkBrushEdge(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Brush edge"))
    lib.send(.mask)
    let session = lib.masks
    session.learnFrame(of: lib.photos[0], portrait: false)
    session.armBrush()
    let window = PointerWindow(contentRect: CGRect(origin: CGPoint(x: -20000, y: -20000), size: drawingSize), styleMask: .borderless, backing: .buffered, defer: false)
    let view = MaskMarksView(session: session)
    view.frame = CGRect(origin: .zero, size: drawingSize)
    window.contentView = view
    window.orderBack(nil)
    defer { window.orderOut(nil); window.contentView = nil }
    view.scene = .init(frame: session.frame, tip: session.brush.tip, visible: CGRect(origin: .zero, size: drawingSize).insetBy(dx: 60, dy: 0))
    for (type, x) in [(NSEvent.EventType.leftMouseDown, 80.0), (.leftMouseDragged, 20), (.leftMouseDragged, 240), (.leftMouseUp, 460)] {
        try window.send(type, at: CGPoint(x: x, y: 160))
        if type == .leftMouseDown, !session.brush.drawing { throw Failure("The edge press missed the brush") }
    }
    guard let record = lib.active?.edits.masks, let image = session.frame?.paint(record, mask: 0, edge: 480, colour: nil),
          image.width == 480, image.height == 320 else { throw Failure("Missing brush stroke at the edge") }
    let bitmap = NSBitmapImageRep(cgImage: image)
    func painted(_ x: Int) -> Bool { (bitmap.colorAt(x: x, y: 160)?.redComponent ?? 0) > 0.1 }
    guard painted(80), painted(240), !painted(20), !painted(160), !painted(400) else {
        throw Failure("The brush paints under a panel or joins separate runs")
    }
}

@MainActor func checkSavedMasks(_ root: URL) throws {
    try checkBrushEdge(root)
    let lib = try localLibrary(root.appending(path: "Paint"))
    try paint(lib)
    try waitFor("brush") { !lib.masks.brush.drawing }
    lib.send(.finishTool)
    let subject = try [Float(1), 0, 1, 0].withUnsafeBufferPointer {
        try MaskSet.subject(lib.active?.edits.masks, mask: nil, combine: .add, width: 2, height: 2, pixels: $0, stride: 2)
    }
    lib.change { photo in
        photo.edits.masks = subject.record
        photo.edits.exposure = 1
    }
    let saved = lib.photos[0].edits
    lib.beginSnapshot()
    lib.saveSnapshot("Paint and Subject")
    let presets = PresetStore(root: root.appending(path: "Portable"))
    let file = try presets.save(name: "Local", folder: "Set", edits: saved, groups: [.masks, .exposure])
    let output = try deliver(lib, to: root.appending(path: "Archive"))
    lib.commit(lib.photos[0], Edits(), reset: true)
    let other = try localLibrary(root.appending(path: "Other"))
    guard let preset = presets.scan().presets.first else { throw Failure("Missing personal preset") }
    other.apply(preset)
    guard try other.project.savedPhotos()[0].edits == saved, other.error == nil else { throw Failure("Incomplete personal preset") }
    let reopened = try Library(project: lib.project.afterSaves())
    reopened.select(reopened.photos[0])
    reopened.send(.develop)
    guard let snapshot = reopened.active?.snapshots?.first else { throw Failure("No snapshot") }
    reopened.applySnapshot(snapshot)
    guard reopened.active?.edits == saved else { throw Failure("Incomplete snapshot") }
    reopened.commit(reopened.photos[0], Edits(), reset: true)
    guard reopened.findOriginal(output) else { throw Failure("Could not look up export") }
    try waitFor("export history") { reopened.job == nil }
    guard let match = reopened.originalSearch?.matches.first else { throw Failure("No exported edit") }
    reopened.recover(match, asCopy: true)
    guard reopened.photos.count == 3, reopened.active?.edits == saved else { throw Failure("Incomplete recovered edit") }

    guard var json = try JSONSerialization.jsonObject(with: Data(contentsOf: file.id)) as? [String: Any] else {
        throw Failure("Missing preset settings")
    }
    json.removeValue(forKey: "brushes")
    try JSONSerialization.data(withJSONObject: json).write(to: file.id)
    guard let broken = presets.scan().presets.first else { throw Failure("Lost other settings with missing mask data") }
    other.select(other.photos[1])
    other.apply(broken)
    guard other.active?.edits.exposure == 1, other.active?.edits.masks?.maskWarning != nil, other.error == nil else {
        throw Failure("Missing masks blocked the rest of a preset")
    }
}

@MainActor func checkImmediateStroke(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Immediate"))
    let undo = UndoManager()
    lib.undo = undo
    try paint(lib, release: false)
    lib.beginSettings(.copySettings)
    guard let painted = lib.sheetSource?.edits.masks else { throw Failure("Copy lost the unfinished stroke") }
    lib.cancelPresentation()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
    undo.undo()
    guard lib.active?.edits.masks == nil else { throw Failure("Undo lost the stroke boundary") }
    undo.redo()
    guard lib.active?.edits.masks == painted else { throw Failure("Redo lost the stroke") }
    let session = lib.masks
    guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" }) else { throw Failure("No Exposure") }
    session.slide(exposure.id, 2)
    session.finishSlider()
    let folder = root.appending(path: "Immediate exports")
    let first = try deliver(lib, to: folder)
    session.select(mask: session.items[0].id)
    session.resumeBrush()
    guard session.brush.begin(CGPoint(x: 80, y: 230), in: drawingSize, erase: false, session: session) else {
        throw Failure("Could not extend the stroke")
    }
    session.brush.move(CGPoint(x: 380, y: 230), session: session)
    session.brush.finish(in: session)
    lib.exportAgain()
    try waitFor("Export Again") { lib.job == nil }
    if lib.presenting { lib.cancelPresentation() }
    guard let second = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .first(where: { $0.pathExtension == "jpg" && $0 != first }) else { throw Failure("No second export: \(lib.error ?? lib.exportNotice ?? lib.status)") }
    func pixels(_ file: URL) throws -> Data {
        guard let image = NSBitmapImageRep(data: try Data(contentsOf: file)), let bytes = image.bitmapData else {
            throw Failure("No image in export")
        }
        return Data(bytes: bytes, count: image.pixelsHigh * image.bytesPerRow)
    }
    guard try pixels(first) != pixels(second) else { throw Failure("The export missed the second stroke") }
    let before = lib.active?.edits
    try paint(lib)
    lib.step(1)
    guard lib.current == lib.photos[1].id, try lib.project.savedPhotos()[0].edits != before else { throw Failure("Step lost the stroke") }
}

@MainActor func checkLateChange(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Late change"))
    let session = lib.masks
    lib.send(.gradient(radial: false))
    session.learnFrame(of: lib.photos[0], portrait: false)
    guard session.press(at: CGPoint(x: 150, y: 25), in: drawingSize) else { throw Failure("No gradient") }
    session.pull(to: CGPoint(x: 155, y: 180), in: drawingSize, shift: false)
    guard lib.holdingDrag, lib.draft?.edits.masks != nil else { throw Failure("No held gradient") }
    let subject = try [Float(1), 0, 1, 0].withUnsafeBufferPointer {
        try MaskSet.subject(nil, mask: nil, combine: .add, width: 2, height: 2, pixels: $0, stride: 2)
    }
    lib.change { $0.edits.exposure = 2; $0.edits.masks = subject.record }
    session.release()
    guard lib.active?.edits.exposure == 2, lib.active?.edits.masks?.hasSubject == true, session.items.count == 2 else {
        throw Failure("The released gradient replaced a later adjustment or Subject")
    }
    try paint(lib, release: false)
    lib.change { $0.edits.exposure = 3 }
    session.brush.finish(in: session)
    guard lib.active?.edits.exposure == 3, session.items.count == 3 else {
        throw Failure("The released brush lost a stroke or a later adjustment")
    }
}

@MainActor func checkBrushRepair(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Repaired"))
    try repair(lib, at: 0.55, mode: "clone")
    try paint(lib)
    let session = lib.masks
    guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" }), let mask = session.items.first else {
        throw Failure("Missing painted mask")
    }
    session.slide(exposure.id, 2)
    session.finishSlider()
    session.select(mask: mask.id)
    session.resumeBrush()
    guard session.brush.begin(CGPoint(x: 120, y: 260), in: drawingSize, erase: false, session: session) else {
        throw Failure("Could not resume the brush")
    }
    try waitFor("live repair") { session.brush.frame != nil || !session.brush.drawing }
    guard let frame = session.brush.frame else { throw Failure("Missing brush preview") }
    let live = try frame.image()
    session.brush.finish(in: session)
    let file = try deliver(lib, to: root.appending(path: "Repaired exports"))
    guard let jpeg = NSBitmapImageRep(data: try Data(contentsOf: file))?.cgImage else { throw Failure("Missing repair export") }
    func centre(_ image: CGImage) throws -> Int {
        guard let context = CGContext(data: nil, width: 480, height: 320, bitsPerComponent: 8, bytesPerRow: 480 * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let bytes = context.data else { throw Failure("Could not read the repaired pixel") }
        context.draw(image, in: CGRect(origin: .zero, size: drawingSize))
        return Int(bytes.assumingMemoryBound(to: UInt8.self)[(160 * 480 + 264) * 4])
    }
    let preview = try centre(live), exported = try centre(jpeg)
    guard exported < 150, abs(preview - exported) < 5 else { throw Failure("Clone under Brush: \(preview) vs \(exported)") }
}

// The brush draws its own picture. The settled one must wait for the end of the stroke.
@MainActor func checkPausedStroke(_ root: URL) throws {
    let folder = root.appending(path: "Paused stroke")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "wide.jpg")
    guard let context = CGContext(data: nil, width: 4096, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
        let image = context.makeImage(), let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:])
    else { throw Failure("Could not make a wide photo") }
    try jpeg.write(to: file)
    let engine = Imaging(previews: folder)
    var opened: Photo?
    Task { opened = try? await engine.ingest(file) }
    try waitFor("wide photo") { opened != nil }
    guard var photo = opened else { throw Failure("Missing wide photo") }
    photo.edits.framing = CropFraming(rect: [0, 0, 0.5, 1], angle: 0)
    let surface = PhotoSurface(frame: CGRect(x: 0, y: 0, width: 512, height: 128))
    defer { surface.stop() }
    var frames = [CanvasFrame]()
    func show(_ live: CanvasFrame?) {
        surface.request(PhotoCanvas(engine: engine, picture: photo, revision: 0, clipping: false, main: true, developing: true,
            scrubbing: false, previewing: false, covered: false, hidden: false, viewport: CGRect(x: 0, y: 0, width: 2048, height: 512),
            canvas: CGSize(width: 2048, height: 512), zoom: 0, live: live,
            prepared: { picture, _ in frames.append(picture.frame) }, changed: { _ in }))
    }
    show(nil)
    try waitFor("reduced crop") { !frames.isEmpty }
    show(frames[0])
    let end = Date.now + 0.6
    while Date.now < end { RunLoop.main.run(until: .now + 0.02) }
    guard frames.count == 1 else { throw Failure("A settled picture replaced the photo during a stroke") }
    show(nil)
    try waitFor("settled crop") { frames.count == 2 }
    guard frames[1].width > frames[0].width else { throw Failure("The settled crop is no sharper") }
}

@MainActor func drawRadial(_ lib: Library) throws {
    lib.send(.gradient(radial: true))
    lib.masks.learnFrame(of: lib.photos[0], portrait: false)
    guard lib.masks.press(at: CGPoint(x: 200, y: 150), in: drawingSize) else { throw Failure("No radial gradient") }
    lib.masks.pull(to: CGPoint(x: 300, y: 220), in: drawingSize, shift: false)
}

// The layout learns a photo's size from its first picture. Nothing is drawn before that, and then the whole photo, however narrow it is.
@MainActor func checkFirstDrawing(_ root: URL) throws {
    // Away from every screen no window counts as visible, and the photo would never be drawn.
    final class VisibleWindow: NSWindow { override var occlusionState: NSWindow.OcclusionState { .visible } }
    func open(_ view: NSView) -> NSWindow {
        let window = VisibleWindow(contentRect: CGRect(x: -20000, y: -20000, width: 480, height: 320), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return window
    }
    func surface(_ view: NSView) -> PhotoSurface? { view as? PhotoSurface ?? view.subviews.lazy.compactMap(surface).first }
    /// The size of the last drawing, zero before the first.
    func drawn(_ view: NSView) -> CGSize { (surface(view)?.layer as? CAMetalLayer)?.drawableSize ?? .zero }
    let folder = root.appending(path: "First drawing")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let engine = Imaging(previews: folder)
    for (width, height) in [(1, 32), (32, 1), (1, 1), (480, 320)] {
        let name = "\(width)x\(height)", file = folder.appending(path: name + ".jpg"), size = CGSize(width: width, height: height)
        try plainPicture(width, height, white: 0.5).write(to: file)
        let photo = try result("Adding \(name)") { try await engine.ingest(file) }
        for before in [false, true] {
            let host = NSHostingView(rootView: FrameView(engine: engine, photo: photo, edge: 2048, before: before, zoom: before ? 1 : 0)), window = open(host)
            defer { window.close() }
            try waitFor("\(name) is never drawn \(before ? "in Before at 100%" : "at Fit")") { drawn(host) == size }
        }
        let view = PhotoSurface(), window = open(view)
        defer { view.stop(); window.close() }
        var ready = false
        func show(_ canvas: CGSize?) {
            view.request(PhotoCanvas(engine: engine, picture: photo, revision: 0, clipping: false, main: true, developing: true,
                scrubbing: false, previewing: false, covered: false, hidden: false, viewport: CGRect(origin: .zero, size: size),
                canvas: canvas, zoom: 0, live: nil, prepared: { _, _ in ready = true }, changed: { _ in }))
        }
        show(nil)
        try waitFor("No picture of \(name)") { ready }
        guard drawn(view) == .zero else { throw Failure("\(name) is drawn before its size is known") }
        show(size)
        guard drawn(view) != .zero else { throw Failure("\(name) is not drawn once its size is known") }
    }
}

// The film tiles wait for the photo. They must not wait for one that failed.
@MainActor func checkFailedFit(_ root: URL) throws {
    let folder = root.appending(path: "Failed Fit")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let engine = Imaging(previews: folder), file = folder.appending(path: "Sharp.jpg"), size = CGSize(width: 2400, height: 60)
    try plainPicture(2400, 60, white: 0.5).write(to: file)
    var photo = try result("Adding the photo") { try await engine.ingest(file) }
    // Sharpening needs the original at Fit. Another file has its place by then.
    var sharp = FinishingEdits()
    sharp.sharpen = 50
    photo.edits.finishing = sharp
    let view = PhotoSurface(), other = try plainPicture(2400, 60, white: 0.2)
    defer { view.stop() }
    var ready = false, failures = 0
    func show() {
        view.request(PhotoCanvas(engine: engine, picture: photo, revision: 0, clipping: false, main: true, developing: true,
            scrubbing: false, previewing: false, covered: false, hidden: false, viewport: CGRect(origin: .zero, size: size),
            canvas: size, zoom: 0, live: nil, prepared: { _, _ in
                if !ready { try? other.write(to: file, options: .atomic) }
                ready = true
            }, changed: { if case .failure = $0 { failures += 1 } }))
    }
    show()
    try waitFor("No first picture") { ready }
    guard !view.rests(on: photo) else { throw Failure("A photo rests before it is drawn in full") }
    try waitFor("The original was replaced and Fit did not fail") { failures > 0 }
    // FrameView shows the message and asks for the same photo again.
    show()
    let end = Date.now + 0.6
    while Date.now < end { try nextTurn("The photo stopped") }
    guard view.rests(on: photo) else { throw Failure("A photo whose Fit failed never comes to rest") }
    guard failures == 1 else { throw Failure("The same failing Fit ran \(failures) times") }
}

// A photo has its place before its first picture is there. In a square that picture would be squeezed for
// a moment, and a click beside it lost.
@MainActor func checkEmptyPhoto(_ root: URL) throws {
    let folder = root.appending(path: "Empty photo")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let engine = Imaging(previews: folder), file = folder.appending(path: "Wide.jpg")
    try plainPicture(480, 320, white: 0.5).write(to: file)
    let photo = try result("Adding the photo") { try await engine.ingest(file) }
    func surface(_ view: NSView) -> PhotoSurface? { view as? PhotoSurface ?? view.subviews.lazy.compactMap(surface).first }
    var wrong = [String]()
    for (turns, before, shape, aside) in [(0, false, 1.5, 200.0), (0, true, 1.5, 200), (1, false, 1 / 1.5, 90)] {
        var copy = photo, clicks = 0
        copy.edits.turns = turns
        let name = "\(turns) turns\(before ? " in Before" : "")"
        func open(stepping: Bool) -> PointerWindow {
            let window = PointerWindow(height: 320)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FrameView(engine: engine, photo: copy, edge: 2048, before: before, stepping: stepping, toggleZoom: { clicks += 1 }))
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        // No turn of the run loop yet, so no picture either.
        let empty = open(stepping: false)
        defer { empty.close() }
        guard let view = empty.contentView.flatMap(surface), view.ready == nil else { throw Failure("No empty photo with \(name)") }
        let size = view.bounds.size
        // While somebody steps through photos none is asked for.
        let window = open(stepping: true), point = CGPoint(x: 660 + aside, y: 160)
        defer { window.close() }
        window.orderBack(nil)
        try window.click(point)
        let end = Date.now + 1
        while clicks == 0, Date.now < end { RunLoop.main.run(until: .now + 0.02) }
        if abs(size.width / size.height - shape) > 0.01 { wrong.append("\(name) is \(size)") }
        if clicks != 1 { wrong.append("\(name) gets \(clicks) clicks of 1") }
    }
    guard wrong.isEmpty else { throw Failure("The empty photo with " + wrong.joined(separator: ", ")) }
}

// An edit in Loupe is not another photo. The picture from before it stays until the new one is there.
@MainActor func checkLoupeEdit(_ root: URL) throws {
    let stage = try Stage(localLibrary(root.appending(path: "Loupe edit"))), lib = stage.lib
    defer { stage.close() }
    lib.undo = stage.window.undoManager
    func surface(_ view: NSView) -> PhotoSurface? {
        if let found = view as? PhotoSurface, found.bounds.width > 300 { return found }
        return view.subviews.lazy.compactMap(surface).first
    }
    try stage.key(14, "e")
    try waitFor("No picture in Loupe") { surface(stage.spoken.host)?.ready != nil }
    let view = surface(stage.spoken.host)
    for step in ["V", "Undo"] {
        let edits = lib.active?.edits
        if step == "V" { try stage.key(9, "v") } else { stage.window.undoManager?.undo() }
        try waitFor("\(step) changes nothing in Loupe") { lib.active?.edits != edits }
        try waitFor("No new picture after \(step) in Loupe") {
            guard surface(stage.spoken.host) === view else { throw Failure("\(step) in Loupe starts with an empty photo") }
            return view?.ready?.request.picture.edits == lib.active?.edits
        }
    }
}

@MainActor func checkHeldEdits(_ root: URL) throws {
    enum Tool: CaseIterable { case brush, gradient, feather, heal, crop, level, slider, glow }
    enum Action: CaseIterable { case paste, sync, preset, auto, reset }
    for (tool, action) in Tool.allCases.flatMap({ tool in Action.allCases.map { (tool, $0) } }) {
        let name = "\(tool) before \(action)"
        let lib = try localLibrary(root.appending(path: name))
        let source = lib.photos[0]
        lib.select(lib.photos[1])
        lib.change { $0.edits.exposure = 1 }
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.exposure])
        lib.select(source)
        if tool == .heal {
            try repair(lib, at: 0.55, mode: "clone")
            lib.send(.heal)
            lib.heal.selected = 0
        }
        if tool == .feather {
            try drawRadial(lib)
            lib.masks.finish()
        }
        if action == .auto || action == .sync { lib.change { $0.edits.exposure = -2 } }
        if action == .sync { lib.selected.insert(lib.photos[1].id) }
        let before = lib.photos.map(\.edits)
        let undo = UndoManager()
        lib.undo = undo
        let masks = lib.masks
        switch tool {
        case .brush: try paint(lib, release: false)
        case .gradient:
            lib.send(.gradient(radial: false))
            masks.learnFrame(of: source, portrait: false)
            guard masks.press(at: CGPoint(x: 100, y: 30), in: drawingSize) else { throw Failure(name) }
            masks.pull(to: CGPoint(x: 110, y: 190), in: drawingSize, shift: false)
        case .feather:
            _ = lib.beginSlider()
            masks.soften(90)
        case .heal: lib.heal.update(lib) { $0.opacity = 0.5 }
        case .crop, .level:
            lib.send(.crop)
            lib.crop.learn(source, shown: drawingSize, turns: 0)
            if tool == .level {
                lib.crop.press(.level)
                lib.crop.levelLine = CGSize(width: 120, height: 15)
            } else { lib.crop.angle = 7 }
        case .slider:
            _ = lib.beginSlider()
            lib.draft = lib.active
            lib.draft?.edits.warmth = 500
        case .glow:
            _ = lib.beginSlider()
            lib.draft = lib.active
            var list = sg_glow_list()
            _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), 1)
            lib.draft?.edits.glow = GlowList(list)
        }
        switch action {
        case .paste: lib.paste()
        case .sync: lib.syncImmediately()
        case .preset:
            let store = PresetStore(root: root.appending(path: name).appending(path: "Presets"))
            lib.apply(try store.save(name: "Exposure", folder: "Test", edits: before[1], groups: [.exposure]))
        case .auto:
            lib.autoAdjust(lib.photos[0], whiteBalance: false)
            try waitFor(name) { lib.job == nil }
        case .reset: lib.commit(source, Edits(), reset: true)
        }
        let result = lib.photos.map(\.edits)
        undo.undo()
        let held = lib.photos.map(\.edits)
        guard held[0] != before[0], held[0].exposure == before[0].exposure, held[1] == before[1], lib.draft == nil,
              lib.keyboard.drag == nil, try lib.project.savedPhotos().map(\.edits) == held else { throw Failure("Lost \(name)") }
        undo.undo()
        guard lib.photos.map(\.edits) == before, !undo.canUndo else { throw Failure("Wrong Undo boundary for \(name)") }
        undo.redo()
        guard lib.photos.map(\.edits) == held else { throw Failure("Redo lost \(name)") }
        undo.redo()
        guard held != result, lib.photos.map(\.edits) == result else { throw Failure("Redo lost command in \(name)") }
    }
}

/// Auto Sync sets what changed here on the glow of the same style there, in the project, the export and Undo.
@MainActor func checkSyncedGlow(_ root: URL) throws {
    typealias Light = (style: Int, amount: Int, spread: Int)
    func glows(_ lights: [Light]) throws -> GlowList? {
        let entries = lights.map {
            #"{"style":\#($0.style),"amount":\#($0.amount),"range":50,"spread":\#($0.spread),"warmth":0,"direction":0,"softness":50,"enabled":true}"#
        }
        let record = #"{"version":1,"entries":[\#(entries.joined(separator: ","))]}"#
        return lights.isEmpty ? nil : try JSONDecoder().decode(GlowList.self, from: Data(record.utf8))
    }
    let diffusion = 0, bloom = 1, halation = 2, motion = 3, streak = 4
    let others: [Light] = [(diffusion, 20, 50), (halation, 60, 50), (motion, 25, 50), (streak, 15, 50)]
    // Every step names the glows of all photos. Only the first photo is edited.
    let cases: [(name: String, before: [[Light]], steps: [[[Light]]])] = [
        ("a slider", [[(bloom, 40, 50)], [(motion, 60, 70), (bloom, 80, 20)], [(streak, 50, 50)]],
         [[[(bloom, 90, 50)], [(bloom, 90, 20), (motion, 60, 70)], [(bloom, 90, 50), (streak, 50, 50)]]]),
        // A damaged record can hold two of a style. The first one counts.
        ("two of a style", [[(bloom, 40, 50), (bloom, 40, 50)], [(bloom, 10, 50), (bloom, 90, 50), (motion, 60, 70)]],
         [[[], [(motion, 60, 70)]]]),
        ("a full list", [[], others + [(bloom, 77, 20)]], [[[(bloom, 40, 50)], others + [(bloom, 40, 50)]], [[], others]])
    ]
    func library(_ name: String, _ lists: [GlowList?]) throws -> Library {
        let lib = try localLibrary(root.appending(path: name), count: lists.count)
        for (photo, list) in zip(lib.photos, lists) {
            lib.select(photo)
            lib.change { $0.edits.glow = list }
        }
        lib.select(lib.photos[0])
        return lib
    }
    func exports(_ lib: Library, _ name: String) throws -> [Data] {
        try lib.photos.enumerated().map { i, photo in
            lib.select(photo)
            let file = try deliver(lib, to: root.appending(path: "\(name) \(i)"))
            guard let image = NSBitmapImageRep(data: try Data(contentsOf: file)), let bytes = image.bitmapData else { throw Failure("No image in export") }
            return Data(bytes: bytes, count: image.pixelsHigh * image.bytesPerRow)
        }
    }
    for (name, start, steps) in cases {
        let before = try start.map(glows), lib = try library("Synced " + name, before)
        let undo = UndoManager()
        undo.groupsByEvent = false
        lib.undo = undo
        var states = [before]
        for (i, step) in steps.enumerated() {
            let after = try step.map(glows)
            lib.selected = Set(lib.photos.map(\.id))
            lib.autoSync = true
            _ = lib.beginSlider()
            lib.draft = lib.active
            lib.draft?.edits.glow = after[0]
            lib.keyboard.drag = nil
            undo.beginUndoGrouping()
            lib.finishAdjustment(on: lib.photos[0].id)
            undo.endUndoGrouping()
            guard try lib.project.savedPhotos().map(\.edits.glow) == after else { throw Failure("Auto Sync with \(name), step \(i + 1)") }
            states.append(after)
            lib.autoSync = false
            guard try exports(lib, "Synced \(name) \(i)") == exports(library("Wanted \(name) \(i)", after), "Wanted \(name) \(i)") else {
                throw Failure("Exported another glow with \(name), step \(i + 1)")
            }
            lib.select(lib.photos[0])
        }
        for state in states.dropLast().reversed() {
            undo.undo()
            guard try lib.project.savedPhotos().map(\.edits.glow) == state else { throw Failure("One Undo did not restore all photos with \(name)") }
        }
        guard !undo.canUndo else { throw Failure("Extra Undo step with \(name)") }
        for state in states.dropFirst() {
            undo.redo()
            guard try lib.project.savedPhotos().map(\.edits.glow) == state else { throw Failure("Redo with \(name)") }
        }
    }
}

/// Subject can finish behind a dialogue. What the photo shows at the confirmation counts.
@MainActor func checkLateSubject(_ root: URL) throws {
    let subject = try [Float(1), 0, 1, 0].withUnsafeBufferPointer {
        try MaskSet.subject(nil, mask: nil, combine: .add, width: 2, height: 2, pixels: $0, stride: 2)
    }
    guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" }), let guides = Perspective.guided([.init(x: 0.2, y: 0, endX: 0.1, endY: 1), .init(x: 0.8, y: 0, endX: 0.9, endY: 1)], aspect: 1.5) else {
        throw Failure("Missing slider or guide correction")
    }
    let late = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, 4), to: subject.record).record
    var stale = [String]()
    func library(_ name: String) throws -> Library {
        let lib = try localLibrary(root.appending(path: "Late " + name))
        lib.personal = PersonalPresets(root: root.appending(path: "Late presets"))
        lib.change { $0.edits.exposure = 1 }
        return lib
    }
    for sheet in Sheet.allCases {
        // A new dialogue has to choose a side here before this compiles.
        let confirm: @MainActor (Library) -> Edits?
        switch sheet {
        case .ingest, .classicImport, .album, .credit, .time, .rename, .statistics, .findOriginals, .renamePreset, .smart, .removePhoto, .panorama, .double:
            continue // Uses no edits.
        case .export: confirm = { $0.selection.first?.edits }
        case .copySettings: confirm = { $0.confirmSettings([.exposure, .masks]); return $0.copied?.source.edits }
        case .syncSettings:
            // Sync leaves a subject behind, and it still has to run.
            confirm = { lib in
                lib.confirmSettings([.exposure, .masks])
                return lib.photos[1].edits.exposure == 1 && lib.photos[1].edits.masks == nil ? lib.photos[0].edits : nil
            }
        case .savePreset:
            confirm = { lib in
                _ = lib.savePreset(name: "Late", folder: "Test", groups: [.exposure, .masks], replacing: nil)
                return lib.personal.presets.compactMap(\.saved).first?.edits
            }
        case .snapshot: confirm = { $0.saveSnapshot("Late"); return $0.photos[0].snapshots?.first?.edits }
        case .perspective: confirm = { $0.confirmGuides(guides); return $0.photos[0].edits.finishing?.perspective == guides ? $0.photos[0].edits : nil }
        }
        let lib = try library(sheet.rawValue)
        if sheet == .syncSettings { lib.selected = Set(lib.photos.map(\.id)) }
        lib.sheet = sheet
        guard lib.sheet == sheet else { throw Failure("No dialogue for \(sheet)") }
        lib.stage(masks: late)
        lib.saveStagedMasks()
        guard lib.photos[0].edits.masks?.hasSubject == true else { throw Failure("No late subject for \(sheet)") }
        let edits = confirm(lib)
        if edits?.masks?.hasSubject != true || lib.error != nil { stale.append("\(sheet) \(lib.error ?? "")") }
    }

    // The pickers offer, tick and name what the photo has now.
    for sheet in hasSession ? [Sheet.copySettings, .savePreset] : [] {
        let lib = try library("picker " + sheet.rawValue)
        lib.sheet = sheet
        let picker = try SpokenView(SettingsPicker(lib: lib, syncing: false, groups: lib.startingGroups, presetName: "Late picker", folder: "Test"),
                                    size: CGSize(width: 700, height: 800))
        defer { picker.close() }
        lib.change { $0.edits.contrast = 1.3 }
        lib.stage(masks: late)
        lib.saveStagedMasks()
        if sheet == .savePreset {
            try waitFor("Save Preset does not name the late subject: \(picker.texts)") { picker.texts.contains("Exposure, Masks changed but not included") }
            try picker.press("Include changes")
            try waitFor("Include changes left something out: \(picker.texts)") { picker.texts.contains("All changes included") }
        } else {
            try waitFor("Copy did not tick Contrast") {
                picker.all().contains { picker.label($0) == "Contrast" && picker.read($0, "accessibilityValue") as? Int == 1 }
            }
        }
        try picker.press(sheet == .savePreset ? "Save" : "Copy")
        // Wait for the press to finish, even if it saved the wrong groups.
        try waitFor("No result from \(sheet)") { lib.sheet == nil || lib.error != nil }
        let saved = lib.personal.presets.first { $0.name == "Late picker" }?.saved
        let groups = sheet == .savePreset ? saved?.groups : lib.copied?.groups
        let expected: Set<EditGroup> = sheet == .savePreset ? [.contrast, .exposure, .masks] : [.contrast, .exposure]
        if groups != expected || sheet == .savePreset && saved?.edits.masks?.hasSubject != true || lib.error != nil {
            stale.append("\(sheet) saved \(groups?.map(\.title).sorted() ?? []), \(lib.error ?? "no error")")
        }
    }

    // Export asks once more before it replaces a file. Undo and a late subject both count there.
    let lib = try library("replace"), folder = root.appending(path: "Late files")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "Late-0001.jpg")
    try Data([1]).write(to: file)
    let undo = UndoManager()
    lib.undo = undo
    lib.change { $0.edits.exposure = 3 }
    var options = ExportOptions()
    (options.prefix, options.conflict) = ("Late", .replace)
    var batch: Result<DeliveryBatch, Error>?
    Task { [options] in
        do { batch = .success(try await lib.worker.prepareExport([lib.photos[0]], project: lib.photos, folder: folder, options: options) { try FileManager.default.removeItem(at: $0) }) }
        catch { batch = .failure(error) }
    }
    try waitFor("No plan for a late subject") { batch != nil }
    if let batch = try batch?.get() { lib.export(batch) }
    guard lib.replacement != nil else { throw Failure("Export did not ask before replacing") }
    undo.undo()
    lib.stage(masks: late)
    lib.saveStagedMasks()
    lib.confirmReplacement()
    try waitFor("Replacing did not end") { lib.job == nil }
    let picture = NSBitmapImageRep(data: try Data(contentsOf: file))
    guard let subject = picture?.colorAt(x: 40, y: 20)?.brightnessComponent, let rest = picture?.colorAt(x: 440, y: 20)?.brightnessComponent else {
        throw Failure("No replaced file: \(lib.exportSummary?.details ?? [])")
    }
    // The photo is about 0.25 here. Undo leaves one stop, and the subject adds four on the left.
    if subject < 0.9 || rest > 0.5 { stale.append("replace \(subject) \(rest)") }
    guard stale.isEmpty else { throw Failure("Without the late subject: " + stale.joined(separator: ", ")) }
}

@MainActor private func mainSurface(_ view: NSView) -> PhotoSurface? {
    if let found = view as? PhotoSurface, found.bounds.width > 400 { return found }
    for child in view.subviews {
        if let found = mainSurface(child) { return found }
    }
    return nil
}

private extension Stage {
    func closeUpSample(_ photo: Photo) throws -> Int {
        let host = spoken.host, rect = window.convertFromScreen(spoken.frame("Close-up, " + photo.name))
        guard !rect.isEmpty else { throw Failure("The close-up disappeared during the drag") }
        let box = host.convert(CGRect(x: rect.midX, y: rect.midY, width: 2, height: 2), from: nil)
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: box) else { throw Failure("No close-up pixels") }
        host.cacheDisplay(in: box, to: bitmap)
        guard let image = bitmap.cgImage else { throw Failure("No close-up image") }
        return try Int(Drawing(image).pixels[0])
    }

    enum Release { case escape, zero, change }

    func checkExposureRelease(_ photo: Photo, _ release: Release) throws {
        try waitFor("No Exposure slider") { !spoken.frame("Exposure").isEmpty }
        let initial = try closeUpSample(photo)
        let box = window.convertFromScreen(spoken.frame("Exposure")), row = SliderScale.row
        let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
        let to = CGPoint(x: from.x - 32, y: from.y)
        try window.send(.leftMouseDown, at: from)
        try window.send(.leftMouseDragged, at: to)
        try waitFor("The held close-up did not darken") { try lib.drafting && closeUpSample(photo) < initial - 8 }
        let dark = try closeUpSample(photo)

        // Leave the drive busy across a clean audit, including the last mouse event.
        let started = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        let reading = Task {
            try await PhotoBudget.reading(photo.url) {
                started.signal()
                Thread.sleep(forTimeInterval: 2)
                defer { finished.signal() }
                _ = try FileStamp.original(at: photo.url)
            }
        }
        try waitFor("No pending original check") { started.wait(timeout: .now()) == .success }
        lib.showOriginalIssues([:])
        if release == .escape {
            try key(53, "\u{1b}")
            guard try closeUpSample(photo) == initial else { throw Failure("Escape kept the held close-up") }
            try window.send(.leftMouseUp, at: to)
        } else {
            let end = release == .zero ? from : CGPoint(x: from.x - 16, y: from.y)
            try window.send(.leftMouseDragged, at: end)
            try window.send(.leftMouseUp, at: end)
        }
        try nextTurn("No release")
        guard !lib.drafting else { throw Failure("Exposure still held") }
        if release == .change {
            try waitFor("No final Exposure before the drive answered") {
                guard finished.wait(timeout: .now()) == .timedOut else { throw Failure("The last step waited for the drive") }
                guard !spoken.frame("Close-up, " + photo.name).isEmpty else { return false }
                return try (dark + 2 ..< initial - 2).contains(closeUpSample(photo))
            }
        } else {
            guard lib.active?.edits.exposure == 0, try closeUpSample(photo) == initial else {
                throw Failure("Releasing at zero kept the held close-up")
            }
            guard finished.wait(timeout: .now()) == .timedOut else { throw Failure("The patch waited for the drive") }
        }
        try result("Finishing the original check") { try await reading.value }
    }
}

// A brightness limit draws Fit straight from the original, bypassing the normal picture preview.
@MainActor func checkSavedCloseUp(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let project = try Project.fixture(at: root.appending(path: "Saved close-up"))
    let jpeg = try plainPicture(1200, 800, colour: .darkGray, middle: .orange)
    guard let bitmap = NSBitmapImageRep(data: jpeg) else { throw Failure("No source picture") }
    let reader = Imaging(previews: root)
    func picture(_ name: String, _ data: Data) throws -> Photo {
        let file = root.appending(path: name)
        try data.write(to: file)
        return try result("Adding \(name)") { try await reader.ingest(file) }
    }
    var first = try picture("Limited.jpg", jpeg)
    let gradient = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0.5,0.1],"end":[0.5,0.8]}}}]}]}"#)
    var light = MaskLimit()
    light.low = 24
    first.edits.masks = try MaskSet.apply(.limit(mask: 0, light), to: gradient).record
    var copy = first.copyVersion()
    copy.edits.turns = 1
    var photos = [first, copy]
    for (name, type) in [("Detail.tif", NSBitmapImageRep.FileType.tiff), ("Detail.png", .png)] {
        guard let data = bitmap.representation(using: type, properties: [:]) else { throw Failure(name) }
        photos.append(try picture(name, data))
    }
    let shots = try [0.0, 0.5].enumerated().map { try picture("Part-\($0.offset).dng", turningRAW(yaw: $0.element)) }
    let panorama = try result("Merging the close-up panorama") {
        let scene = try await reader.panorama(reader.sketch(shots))
        return try await reader.ingest(reader.merge(scene, avoiding: []).url)
    }
    photos.append(panorama)
    try project.save(photos)
    let lib = try Library(project: project), stage = try Stage(lib)
    defer { stage.close() }
    try stage.key(2, "d")
    try stage.key(45, "n")
    for (index, photo) in photos.enumerated() {
        if index > 0 {
            _ = try result("Reading Fit ahead") { try await lib.viewer.load(photo, edge: 2048) }
            try stage.key(124, "\u{f703}", [.numericPad, .function])
        }
        let frame = try result("Reading Fit") { try await lib.viewer.canvas(photo, revision: lib.revision(for: photo)) }
        guard let size = frame.nativeSize, photo.isRaw || size == photo.shownSize else {
            throw Failure("Missing or wrong Fit dimensions for \(photo.name), turns \(photo.edits.turns)")
        }
        func shown() -> Bool { !stage.spoken.frame("Close-up, " + photo.name).isEmpty }
        try waitFor("No close-up of \(photo.name)") { lib.current == photo.id && shown() }
        if index == 0 {
            try stage.checkExposureRelease(photo, .escape)
            try stage.checkExposureRelease(photo, .zero)
            lib.showOriginalIssues([photo.url: .offline])
            try waitFor("Offline kept the close-up") { !shown() && stage.spoken.texts.contains("Offline") }
            lib.showOriginalIssues([:])
            try waitFor("No close-up after reconnect") { shown() }
        } else if photo.format == "TIF" {
            try stage.checkExposureRelease(photo, .change)
        }
    }
    return true
}

// A new pointer event must not restart a delay before drawing the JPEG.
@MainActor func checkMovingCloseUp(_ root: URL) throws -> Bool {
    let lib = try localLibrary(root.appending(path: "Moving Close-up"), count: 1)
    lib.change { $0.edits.profile = .film(Film(.n1)) }
    let stage = try Stage(lib), window = stage.window
    defer { stage.close() }
    let photo = lib.photos[0]
    try stage.key(45, "n")
    try waitFor("No JPEG close-up or Exposure") {
        !stage.spoken.frame("Close-up, " + photo.name).isEmpty && !stage.spoken.frame("Exposure").isEmpty
    }
    let initial = try stage.closeUpSample(photo)
    let box = window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
    let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
    try window.send(.leftMouseDown, at: from)
    var to = from
    var moves = 0, next = ContinuousClock.now
    // Keep moving while waiting for pixels. A render can miss several input
    // samples, but waiting for stillness would leave this loop stuck.
    try waitFor("JPEG close-up stayed still during \(moves) Exposure moves") {
        guard ContinuousClock.now >= next else { return false }
        to.x = from.x + (moves.isMultiple(of: 2) ? 24 : 36)
        let exposure = lib.draft?.edits.exposure
        try window.send(.leftMouseDragged, at: to)
        guard lib.holdingDrag, let draft = lib.draft, draft.edits.exposure != exposure else {
            throw Failure("Exposure did not follow the held pointer")
        }
        moves += 1
        next = .now + .milliseconds(50)
        guard moves >= 3 else { return false }
        return try stage.closeUpSample(photo) > initial + 8
    }
    try window.send(.leftMouseUp, at: to)
    return true
}

// Digital zoom can leave the catalogue dimensions larger than the decoded RAW.
@MainActor func checkCloseUp(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let project = try Project.fixture(at: root.appending(path: "Close-up"))
    let photos = try [1, 2].map { scale in
        let file = root.appending(path: "Detail-\(scale).dng")
        let data = try greyDNG(UInt16(3000 * scale))
        try data.write(to: file)
        var photo = try workspacePhoto(file, bytes: data, width: 768 * scale, height: 512 * scale)
        if scale == 1 { photo.edits.profile = .film(Film(.n1)) }
        return photo
    }
    try project.save(photos)
    let lib = try Library(project: project), stage = try Stage(lib)
    defer { stage.close() }
    let window = stage.window, host = stage.spoken.host
    func frame(_ index: Int) -> CGRect {
        window.convertFromScreen(stage.spoken.frame("Close-up, " + photos[index].name))
    }
    func sample() throws -> Int { try stage.closeUpSample(photos[0]) }

    try stage.key(2, "d")
    try stage.key(45, "n")
    try waitFor("N did not show the close-up") { !frame(0).isEmpty && !stage.spoken.frame("Exposure").isEmpty }
    let initial = try sample()
    let box = window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
    let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
    guard let main = mainSurface(host) else { throw Failure("No Fit photo") }
    try waitFor("No initial film at Fit") { main.ready?.request.picture.edits == photos[0].edits }
    // The DNG is uniformly grey. Both views should show the same film
    // and Exposure as an independent draw, including on the way back.
    func checkFilm(_ photo: Photo, held: Bool) throws {
        guard photo.edits.profile == photos[0].edits.profile else { throw Failure("Exposure removed the film") }
        let fresh = try result("Drawing the film separately") {
            try await Imaging(previews: project.previews).canvas(photo, revision: 0, scrubbing: held)
        }
        let expected = try Int(Drawing(fresh.image()).pixels[0])
        try waitFor("Fit did not reach Exposure \(photo.edits.exposure) with the film") {
            guard let drawn = main.ready, drawn.request.scrubbing == held else { return false }
            return drawn.request.picture.edits == photo.edits
        }
        guard let drawn = main.ready, try Int(Drawing(drawn.frame.image()).pixels[0]) == expected else {
            throw Failure("Fit showed the wrong film pixels at Exposure \(photo.edits.exposure)")
        }
        try waitFor("Close-up did not match Fit at Exposure \(photo.edits.exposure)") {
            try !frame(0).isEmpty && abs(sample() - expected) <= 2
        }
    }
    try window.send(.leftMouseDown, at: from)
    // An original check can finish between the press and the first motion.
    lib.showOriginalIssues([:])
    var to = from
    for offset: CGFloat in [16, 32, 20] {
        to.x = from.x + offset
        try window.send(.leftMouseDragged, at: to)
        guard let draft = lib.draft else { throw Failure("Exposure did not move") }
        try checkFilm(draft, held: true)
    }
    guard try sample() > initial + 8 else { throw Failure("Exposure did not brighten the close-up") }
    // Mouse-up overtakes the last drag. Neither view may keep the penultimate step.
    to.x = from.x - 12
    try window.send(.leftMouseDragged, at: to)
    guard let last = lib.draft, last.edits.exposure < 0 else { throw Failure("Exposure did not cross zero") }
    try window.send(.leftMouseUp, at: to)
    guard let released = lib.active, !lib.drafting, released.edits == last.edits else {
        throw Failure("Exposure lost the last drag on release")
    }
    try checkFilm(released, held: false)

    let spot = main.convert(CGPoint(x: main.bounds.width * 0.8, y: main.bounds.midY), to: nil)
    try window.click(spot)
    try waitFor("Click did not pin the spot") { (lib.closeUpPoint?.x ?? 0) > 0.7 }
    let point = lib.closeUpPoint
    try stage.key(124, "\u{f703}", [.numericPad, .function])
    try waitFor("The pinned spot fell outside the decoded RAW") { !frame(1).isEmpty }
    guard lib.closeUpPoint == point, frame(0).isEmpty else { throw Failure("Wrong spot or previous photo") }
    try window.click(spot, count: 2)
    try waitFor("Double-click left the spot pinned") { lib.closeUpPoint == nil }
    try stage.key(123, "\u{f702}", [.numericPad, .function])
    try waitFor("Left did not restore the first photo") { !frame(0).isEmpty }
    try stage.key(53, "\u{1b}")
    try waitFor("Escape left the close-up open") { !lib.workspace.close_up && frame(0).isEmpty }
    return true
}

// A covered window never presents a drawable. Put the captured texture in its
// place so the sample includes anything SwiftUI draws over the edited photo.
@MainActor func checkOpeningEdit(_ root: URL) throws -> Bool {
    let project = try Project.fixture(at: root.appending(path: "Opening"))
    let first = root.appending(path: "First.jpg"), second = root.appending(path: "Second.dng")
    let jpeg = try plainPicture(768, 512, white: 0.5), raw = try greyDNG(4000)
    try jpeg.write(to: first)
    try raw.write(to: second)
    let photo = try workspacePhoto(second, bytes: raw, width: 768, height: 512)
    try project.save([workspacePhoto(first, bytes: jpeg, width: 768, height: 512), photo])
    let lib = try Library(project: project)
    guard let proxy = lib.viewer.engineProxy(photo) else { throw Failure("No preview path") }
    try jpeg.write(to: proxy)
    let stage = try Stage(lib), window = stage.window, host = stage.spoken.host
    defer { stage.close() }
    try stage.key(2, "d")
    try waitFor("No Exposure") { lib.develop && stage.spoken.frame("Exposure").width > 0 }
    // Keep the original behind its saved preview, including on a warm cache.
    let gate = DispatchSemaphore(value: 0)
    let reading = Task { try await PhotoBudget.reading(second) { gate.wait() } }
    defer { gate.signal() }
    try waitFor("No pending read") {
        try result("Checking the read") { await PhotoBudget.subscribers(second) } > 0
    }
    try stage.key(124, "\u{f703}")
    func sample(_ main: PhotoSurface) throws -> Int {
        let centre = main.convert(CGRect(x: main.bounds.midX, y: main.bounds.midY, width: 2, height: 2), to: host)
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: centre) else { throw Failure("No picture of Fit") }
        host.cacheDisplay(in: centre, to: bitmap)
        guard let shown = bitmap.cgImage else { throw Failure("No Fit pixels") }
        return try Int(Drawing(shown).pixels[0])
    }
    try waitFor("No saved picture") {
        guard lib.current == photo.id, let main = mainSurface(host) else { return false }
        return try abs(sample(main) - 128) < 5
    }
    gate.signal()
    try result("Reading the original") { try await reading.value }
    try waitFor("No RAW at Fit") { try lib.viewer.hasEngineFrame(photo) && mainSurface(host)?.captureTexture() != nil }
    guard let main = mainSurface(host) else { throw Failure("No main picture") }
    let box = window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
    let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
    let to = CGPoint(x: from.x + 48, y: from.y)
    try window.send(.leftMouseDown, at: from)
    try window.send(.leftMouseDragged, at: to)
    try window.send(.leftMouseUp, at: to)
    guard !lib.holdingDrag, let saved = try project.afterSaves().savedPhotos().first(where: { $0.id == photo.id }),
          saved.edits.exposure > 0, saved.edits == lib.active?.edits else {
        throw Failure("No edited RAW")
    }
    let expected = try result("Reopening the edit") {
        try await Imaging(previews: project.previews).canvas(saved, revision: 0).image()
    }
    let wanted = try Int(Drawing(expected).pixels[0])
    // Allow for colour conversion through the window. The fixture is an even grey.
    let context = CIContext()
    let standIn = NSImageView(frame: main.bounds)
    standIn.imageScaling = .scaleAxesIndependently
    try waitFor("No matching Exposure texture") {
        guard let texture = try main.captureTexture(), let image = CIImage(mtlTexture: texture),
              let pixels = context.createCGImage(image, from: image.extent),
              try abs(Int(Drawing(pixels).pixels[0]) - wanted) < 8 else { return false }
        standIn.image = NSImage(cgImage: pixels, size: main.bounds.size)
        return true
    }
    main.addSubview(standIn)
    defer { standIn.removeFromSuperview() }
    let actual = try sample(main)
    guard abs(actual - wanted) < 8 else { throw Failure("Fit shows grey \(actual) after Exposure \(saved.edits.exposure), reopened \(wanted)") }
    return true
}

// Disconnect after the audit reads the files but before the project accepts their DNG metadata.
@MainActor func checkDNGDisconnect(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "DNG disconnect"), project = try Project.fixture(at: folder)
    let photos = try ["away.dng", "here.dng", "changed.dng"].enumerated().map { i, name in
        let url = folder.appending(path: name), data = try greyDNG(UInt16(4000 + i))
        try data.write(to: url)
        return try workspacePhoto(url, bytes: data, width: 768, height: 512)
    }
    try project.save(photos)
    let lib = try Library(project: project)
    let updates = try result("Reading the DNGs") { try await OriginalAudit(cache: project.previews).review(photos).updates }
    guard updates.count == 3 else { throw Failure("Missing DNG metadata before disconnect") }
    try FileManager.default.removeItem(at: photos[0].url)
    try greyDNG(6000).write(to: photos[2].url, options: .atomic)
    _ = try result("Accepting DNG metadata") { try await lib.applyDNGUpdates(updates) }
    let saved = try project.savedPhotos()
    guard saved.count == 3, saved.allSatisfy({ $0.dngDigest == ($0.url == photos[1].url ? updates[$0.url]?.picture : nil) }) else {
        throw Failure("Only the unchanged DNG should have its metadata")
    }
    let stage = try Stage(lib)
    defer { stage.close() }
    try waitFor("The next check didn't mark the missing DNG offline") { lib.issue(for: photos[0]) == .offline }
    try waitFor("The next check missed a changed DNG") { lib.issue(for: photos[2]) == .changed }
    return lib.error == nil && lib.issue(for: photos[1]) == nil
}

// Noise on the mosaic, from the slider in the panel to the picture and back.
@MainActor func checkNoise(_ root: URL) throws -> Bool {
    let folder = root.appending(path: "Noise")
    let project = try Project.fixture(at: folder)
    let names = ["first.dng", "away.dng", "print.jpg", "gone.dng", "noisy.dng", "softer.dng"]
    let photos = try names.map { name in
        let url = folder.appending(path: name)
        let bytes = try name.hasSuffix("jpg") ? plainPicture(768, 512, white: 0.5) : greyDNG(["first.dng": 4000, "away.dng": 5000, "gone.dng": 6000, "softer.dng": 8000][name] ?? 7000)
        try bytes.write(to: url)
        var photo = try workspacePhoto(url, bytes: bytes, width: 768, height: 512)
        if name == "away.dng" { photo.edits.profile = .film(Film(.n1)) }
        if ["noisy.dng", "softer.dng"].contains(name) {
            photo.edits.finishing = photo.edits.finishing ?? FinishingEdits()
            photo.edits.finishing?.luminance = 50
        }
        return photo
    }
    try project.save(photos)
    let lib = try Library(project: project)
    lib.panels.open = ["Basic": false, "Grain": false, "Detail": true]
    let stage = try Stage(lib), window = stage.window, undo = UndoManager()
    defer { stage.close() }
    lib.undo = undo
    window.setContentSize(CGSize(width: 1320, height: 1120))
    lib.select(photos[0])
    try stage.key(2, "d")
    let slider = "Luminance Noise Reduction, Amount", tuning = ["Detail", "Contrast"].map { "Luminance Noise Reduction, " + $0 }
    try waitFor("No Noise slider") { lib.develop && stage.spoken.frame(slider).width > 0 }
    if stage.spoken.frame("Colour Noise Reduction, Smoothness").width == 0 { try stage.click("Noise Reduction") }
    try waitFor("No RAW at Fit") { lib.viewer.hasEngineFrame(photos[0]) && stage.spoken.frame("Colour Noise Reduction, Smoothness").width > 0 }
    guard tuning.allSatisfy({ stage.spoken.frame($0).width == 0 }) else { throw Failure("Noise on the mosaic still offers Detail or Contrast") }
    func shown() throws -> MTLTexture? { try mainSurface(stage.spoken.host)?.captureTexture() }
    func bytes(_ texture: MTLTexture) throws -> [UInt8] {
        guard let image = CIImage(mtlTexture: texture), let still = CIContext().createCGImage(image, from: image.extent) else { throw Failure("No Fit pixels") }
        return try Drawing(still).pixels
    }
    func matches(_ photo: Photo, _ when: String) throws {
        let reopened = try result("Reopening the photo") { try await Imaging(previews: project.previews).canvas(photo, revision: 0) }
        let wanted = try bytes(reopened.texture)
        try waitFor("Fit isn't the reopened photo \(when)") { try shown().map { try bytes($0) == wanted } == true }
    }
    func saved(_ photo: Photo) throws -> Edits? { try project.afterSaves().savedPhotos().first { $0.id == photo.id }?.edits }
    func drag(by x: CGFloat, held: () throws -> Void, down: () throws -> Void = {}) throws {
        let box = window.convertFromScreen(stage.spoken.frame(slider)), row = SliderScale.row
        let from = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
        try window.send(.leftMouseDown, at: from)
        try down()
        try window.send(.leftMouseDragged, at: CGPoint(x: from.x + x, y: from.y))
        try held()
        try window.send(.leftMouseUp, at: CGPoint(x: from.x + x, y: from.y))
        try waitFor("Noise stayed held") { !lib.holdingDrag }
    }
    try drag(by: 20) {
        try waitFor("Noise doesn't move with the slider") { lib.draft.map { ($0.edits.finishing?.luminance ?? 0) > 0 && lib.viewer.hasEngineFrame($0) } == true }
        guard lib.engineRequest?.mixed == true else { throw Failure("A held Noise slider can't say that it is cleaning the photo") }
    }
    guard let edited = try project.afterSaves().savedPhotos().first(where: { $0.id == photos[0].id }), edited.edits.cameraNoise.mixed,
          edited.edits == lib.active?.edits else { throw Failure("Noise wasn't saved") }
    try matches(edited, "after Noise")
    // The Edit menu runs Undo unless a control wants the key.
    if try !window.handles(stage.keyEvent(6, "z", .command), in: lib) { undo.undo() }
    try waitFor("Undo kept Noise") { lib.active?.edits.cameraNoise.mixed == false }
    guard let undone = lib.active else { throw Failure("No photo after Undo") }
    try matches(undone, "after Undo")

    // A drive reported missing before mouse-down prevents the edit.
    try FileManager.default.removeItem(at: undone.url)
    lib.monitor?.request()
    try waitFor("The monitor didn't notice the missing RAW") { lib.originalOffline }
    try drag(by: 20) {
        guard lib.draft == nil else { throw Failure("Noise started a drag on a known offline RAW") }
    }
    guard lib.active?.edits == undone.edits, try saved(undone) == undone.edits else { throw Failure("Noise edited a known offline RAW") }
    guard try shown() != nil else { throw Failure("A known offline RAW lost its picture") }

    lib.select(photos[1])
    try waitFor("No second RAW") { lib.viewer.hasEngineFrame(photos[1]) }
    // The previous photo can still be on screen when the second frame is ready.
    try matches(photos[1], "before disconnecting the drive")
    guard let surface = mainSurface(stage.spoken.host) else { throw Failure("No Fit canvas for the second RAW") }
    // With just the reduced frame left, a quick drag loses the drive after the slider moves.
    try result("Closing the original") { await lib.viewer.engine.retainOnly(nil) }
    var held: Edits?
    try drag(by: 20) {
        held = lib.draft?.edits
        guard held?.cameraNoise.mixed == true else { throw Failure("Noise didn't move before the drive went away") }
        try FileManager.default.removeItem(at: photos[1].url)
        lib.monitor?.request()
    }
    try waitFor("Nothing says that Noise is approximate") { lib.engineState?.state == .offline && lib.engineState?.cleaning == true || lib.originalOffline }
    guard lib.active?.edits.cameraNoise.mixed == true else { throw Failure("Noise lost the edit when the drive left during a drag") }
    guard lib.active?.edits.profile == photos[1].edits.profile else { throw Failure("Noise lost the film when the drive left during a drag") }
    guard let held, try saved(photos[1]) == held else { throw Failure("The saved Noise isn't what the slider showed") }
    // The offline notice can arrive before Fit prepares the saved edit. The
    // same canvas must stay in place and receive that edit's picture.
    try waitFor("Fit did not show the saved Noise after the drive went away") {
        guard mainSurface(stage.spoken.host) === surface else { throw Failure("The offline RAW lost its Fit canvas") }
        guard let fit = surface.ready else { return false }
        return !fit.request.scrubbing && fit.request.picture.id == photos[1].id && fit.request.picture.edits == held
    }

    // Opened with Noise, and nothing without it is in memory. The slider can't change the photo, so nothing is saved.
    for (photo, distance) in [(photos[4], 20.0), (photos[5], -200)] {
        lib.select(photo)
        func fit() -> PhotoSurface.Picture? {
            guard let ready = mainSurface(stage.spoken.host)?.ready, !ready.request.scrubbing,
                  ready.request.picture.renderID == photo.renderID, ready.request.picture.edits == photo.edits,
                  ready.request.revision == lib.revision(for: photo) else { return nil }
            return ready
        }
        // A reduced frame can be ready before Fit finishes reopening the original.
        try waitFor("No settled Fit for \(photo.name)") { fit()?.settled == true && !lib.checkingOriginals }
        guard let before = fit() else { throw Failure("Fit lost \(photo.name)") }
        let pixels = try bytes(before.frame.texture)
        try result("Closing the original") {
            await lib.viewer.trimCaches(keeping: photo)
            await lib.viewer.engine.retainOnly(nil)
        }
        let steps = UndoManager()
        lib.undo = steps
        try drag(by: distance) {
            guard let draft = lib.draft, draft.edits.cameraNoise != photo.edits.cameraNoise else {
                throw Failure("Noise did not move before it could learn the original was missing")
            }
            try waitFor("A slider that can't change \(photo.name) goes on: \(String(describing: lib.engineState))") { lib.originalOffline }
            guard lib.draft == nil, try saved(photo) == photo.edits else { throw Failure("Noise nobody has seen was saved during the drag") }
        } down: {
            // A press off the thumb starts a draw before the original goes away.
            guard lib.holdingDrag, lib.draft == nil else { throw Failure("Mouse-down moved Noise before removing the original") }
            try FileManager.default.removeItem(at: photo.url)
        }
        guard lib.active?.edits == photo.edits, try saved(photo) == photo.edits, !steps.canUndo else { throw Failure("Noise nobody has seen was saved after the drag") }
        try waitFor("Fit did not return to the earlier Noise on \(photo.name)") {
            guard let restored = fit() else { return false }
            return try bytes(restored.frame.texture) == pixels
        }
    }
    lib.undo = undo

    // Not opened yet and its drive is away: it could be a file that still uses both.
    try FileManager.default.removeItem(at: photos[3].url)
    lib.showOriginalIssues([photos[3].url: .offline])
    lib.select(photos[3])
    try waitFor("A RAW without its original hides Detail and Contrast") { lib.originalOffline && tuning.allSatisfy { stage.spoken.frame($0).width > 0 } }

    lib.select(photos[2])
    try waitFor("Noise on a JPEG lost Detail and Contrast") { tuning.allSatisfy { stage.spoken.frame($0).width > 0 } }
    return true
}

// The drive answers only after Escape, a release, Undo and a round trip to a neighbour.
@MainActor func checkSilentFit(_ root: URL, tiff: Bool) throws -> Bool {
    let ext = tiff ? "tif" : "jpg", url = root.appending(path: "A." + ext)
    let db = try Project.fixture(at: root.appending(path: "Silent Fit " + ext))
    let jpeg = try plainPicture(480, 320, white: 0.45), other = try plainPicture(480, 320, white: 0.85)
    guard let bytes = tiff ? NSBitmapImageRep(data: jpeg)?.tiffRepresentation : jpeg else { throw Failure("No TIFF") }
    let next = root.appending(path: "B-\(ext).jpg")
    try bytes.write(to: url)
    try other.write(to: next)
    let photo = try workspacePhoto(url, bytes: bytes, width: 480, height: 320)
    try db.save([photo, workspacePhoto(next, bytes: other, width: 480, height: 320)])
    let lib = try Library(project: db), undo = UndoManager()
    lib.select(photo)
    let stage = try Stage(lib), window = stage.window
    defer { stage.close() }
    lib.undo = undo
    try stage.key(2, "d")
    let context = CIContext()
    func grey() throws -> Int? {
        guard let texture = try mainSurface(stage.spoken.host)?.captureTexture(),
              let image = CIImage(mtlTexture: texture),
              let sample = context.createCGImage(image, from: CGRect(x: 100, y: 100, width: 1, height: 1)) else { return nil }
        return try Int(Drawing(sample).pixels[0])
    }
    try waitFor("No Fit or Exposure") { try grey() != nil && stage.spoken.frame("Exposure").width > 0 && !lib.checkingOriginals }
    guard let initial = try grey() else { throw Failure("No grey sample") }
    let box = window.convertFromScreen(stage.spoken.frame("Exposure")), row = SliderScale.row
    let mid = CGPoint(x: box.midX + (row.label_width - row.field_width) / 2, y: box.midY)
    let bright = CGPoint(x: mid.x + 30, y: mid.y), dark = CGPoint(x: mid.x - 30, y: mid.y)
    try window.send(.leftMouseDown, at: mid)
    try window.send(.leftMouseDragged, at: bright)
    try waitFor("No bright drag") { try (grey() ?? 0) > initial + 20 }
    let gate = DispatchSemaphore(value: 0), previous = PhotoBudget.asking
    let questions = OSAllocatedUnfairLock(initialState: 0)
    PhotoBudget.asking = { file in
        if file == url, questions.withLock({ $0 += 1; return $0 == 1 }) { _ = gate.wait(timeout: .now() + 30) }
    }
    defer { PhotoBudget.asking = previous; gate.signal() }
    let start = ContinuousClock.now
    var missed = [String]()
    func expect(_ step: String, _ matches: (Int) -> Bool) throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while try grey().map(matches) != true {
            if ContinuousClock.now >= deadline { missed.append(step); return }
            try nextTurn("Checking " + step)
        }
    }
    try window.send(.leftMouseDragged, at: dark)
    try expect("last move") { $0 < initial - 20 }
    try stage.key(53, "\u{1b}")
    try window.send(.leftMouseUp, at: dark)
    try expect("Escape") { $0 == initial }
    window.passDoubleClickTime()
    try window.send(.leftMouseDown, at: mid)
    try window.send(.leftMouseDragged, at: dark)
    try window.send(.leftMouseUp, at: dark)
    guard (lib.active?.edits.exposure ?? 0) < 0 else { throw Failure("No release") }
    try expect("release") { $0 < initial - 20 }
    try stage.key(13, "w")
    guard lib.sampling else { throw Failure("No eyedropper") }
    if try !window.handles(stage.keyEvent(6, "z", .command), in: lib) { undo.undo() }
    guard !lib.sampling else { throw Failure("Undo left the eyedropper on") }
    guard lib.active?.edits.exposure == 0 else { throw Failure("No Undo") }
    try expect("Undo") { $0 == initial }
    try stage.key(124, "\u{f703}")
    try expect("neighbour") { $0 > initial + 50 }
    try stage.key(123, "\u{f702}")
    try expect("return") { $0 == initial }
    while start.duration(to: .now) < .seconds(2) { try nextTurn("Silent drive") }
    guard questions.withLock({ $0 }) == 1, missed.isEmpty else {
        throw Failure("During silence missed \(missed), \(questions.withLock { $0 }) questions")
    }
    try other.write(to: url, options: .atomic)
    gate.signal()
    try waitFor("Fit kept a changed original or hid the warning") {
        try lib.issue(for: photo) == .changed && grey() == nil &&
            (stage.spoken.labels + stage.spoken.texts).contains(Failure.changedOriginal.localizedDescription)
    }
    return true
}

// No turn or layout between the last pointer event and the interruption.
// Both files have identical bytes. The result must still belong to the right photo.
@MainActor func checkHeldFit(_ root: URL) throws -> Bool {
    enum End: CaseIterable { case release, undo, escape, focus, photo }
    let lib = try localLibrary(root.appending(path: "Held Fit"))
    let stage = try Stage(lib), window = stage.window, undo = UndoManager()
    defer { stage.close() }
    lib.undo = undo
    window.setContentSize(CGSize(width: 1320, height: 1000))
    for ending in End.allCases {
        let first = lib.photos[0], second = lib.photos[1]
        try waitFor("Exposure or Fit missing before \(ending)") {
            try stage.spoken.frame("Exposure").width > 0 && mainSurface(stage.spoken.host)?.captureTexture() != nil
        }
        guard let surface = mainSurface(stage.spoken.host), let initial = surface.ready?.generation else {
            throw Failure("No Fit generation before \(ending)")
        }
        let box = window.convertFromScreen(stage.spoken.frame("Exposure"))
        let from = CGPoint(x: box.midX, y: box.midY)
        let to = CGPoint(x: box.midX + (first.edits.exposure == 0 ? 24 : -24), y: box.midY)
        window.passDoubleClickTime()
        try window.send(.leftMouseDown, at: ending == .escape ? to : from)
        try window.send(.leftMouseDragged, at: to)
        guard let held = lib.draft, held.edits != first.edits else { throw Failure("Exposure did not move before \(ending)") }
        guard surface.drawing == held.edits else {
            throw Failure("Fit still has the previous Exposure request before \(ending)")
        }
        switch ending {
        case .release: break
        case .undo: try stage.sendKey(6, "z", .command)
        case .escape:
            try stage.sendKey(53, "\u{1b}")
            guard surface.drawing != held.edits else { throw Failure("Escape left the held Fit request running") }
        case .focus: NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        case .photo: lib.select(second)
        }
        try window.send(.leftMouseUp, at: to)
        if ending == .escape {
            // A new press at the same position can arrive before SwiftUI
            // has submitted the cancelled gesture's replacement.
            window.passDoubleClickTime()
            try window.send(.leftMouseDown, at: to)
            try window.send(.leftMouseDragged, at: to)
            guard lib.draft?.edits == held.edits else { throw Failure("Re-press did not reach the same Exposure") }
            guard surface.drawing == held.edits else {
                throw Failure("Fit reused the cancelled Exposure request")
            }
            try waitFor("Re-press showed the previous gesture") {
                guard let drawn = surface.ready, drawn.request.scrubbing else { return false }
                return drawn.generation > initial && drawn.request.picture.edits == held.edits
            }
            try stage.sendKey(53, "\u{1b}")
            try window.send(.leftMouseUp, at: to)
        }
        let expected = ending == .photo ? second : ending == .release ? held : first
        guard lib.active?.id == expected.id, lib.active?.edits == expected.edits, lib.draft == nil else {
            throw Failure("Wrong selection or edits after \(ending)")
        }
        try waitFor("A late Exposure draw survived \(ending)") {
            guard let surface = mainSurface(stage.spoken.host), let picture = surface.ready else { return false }
            return surface.drawing == nil && picture.request.picture.id == expected.id &&
                picture.request.picture.edits == expected.edits && !picture.request.scrubbing
        }
    }
    return true
}

// A covered window can finish rendering without presenting a single Metal drawable.
// While the slider is held the filmstrip still shows the saved edits.
@MainActor func checkCanvasDuringDrag(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Covered"), count: 1)
    lib.change {
        $0.edits.masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":0},"components":[{"id":"top","shape":{"linear":{"start":[0.5,0.1],"end":[0.5,0.55]}}}]}]}"#)
    }
    lib.send(.mask)
    let window = PointerWindow(contentRect: CGRect(x: -20000, y: -20000, width: 1200, height: 1000),
                               styleMask: .borderless, backing: .buffered, defer: false)
    let ui = try SpokenView(Workspace(lib: lib, projects: Projects(library: lib), canvasShade: .constant(Style.canvasShade)), in: window)
    window.orderBack(nil)
    defer { ui.close() }
    func pictures() throws -> [MTLTexture] {
        try ui.views(PhotoSurface.self).compactMap { try $0.captureTexture() }
    }
    let label = "Masks, Exposure"
    try waitFor("No mask slider or initial picture") { try ui.frame(label).width > 0 && pictures().count == 2 }
    let initial = try pictures()
    let rail = ui.frame(label)
    let start = window.convertPoint(fromScreen: CGPoint(x: rail.midX, y: rail.midY))
    let end = CGPoint(x: start.x + 32, y: start.y)
    try window.send(.leftMouseDown, at: start)
    try window.send(.leftMouseDragged, at: end)
    try nextTurn("The drag did not reach the workspace")
    guard lib.holdingDrag, let draft = lib.draft, draft.edits != lib.active?.edits else { throw Failure("No Exposure draft") }
    // The original finishes opening. Both the Navigator and Fit must keep their picture.
    lib.showOriginalIssues([:])
    try nextTurn("The original did not refresh")
    ui.host.layoutSubtreeIfNeeded()
    guard try pictures().count == 2 else { throw Failure("The original refresh cleared a picture") }
    RunLoop.main.run(until: .now + 1.2)
    guard ui.views(NSProgressIndicator.self).isEmpty else { throw Failure("A spinner replaced the photo during a drag") }
    try window.send(.leftMouseUp, at: end)
    guard let photo = lib.active, photo.edits == draft.edits else { throw Failure("Exposure did not commit") }
    var latest: CanvasFrame?
    Task { latest = try? await lib.viewer.canvas(photo, revision: lib.revision(for: photo)) }
    try waitFor("The last Exposure edit did not reach both pictures") {
        guard let latest else { return false }
        let final = try pictures()
        return final.count == 2 && final.allSatisfy { $0 === latest.texture } && !initial.contains { $0 === latest.texture }
    }
}

// A drag can end on exactly the edits it last drew. Check Fit before
// navigating, against the saved photo opened by a separate viewer.
@MainActor func checkReleasedFit(_ root: URL, _ check: (String, () throws -> Bool) -> Void) throws {
    // A shallow panorama still has a 2048-pixel crop and a 1024-pixel drag preview.
    let bytes = try plainPicture(4096, 512, white: 0.55)
    let names = ["From", "To", "Width", "Exposure", "Linear", "Radial", "Colour", "Zoom", "Crop", "Brush"]
    let photos = try names.map { name in
        let file = root.appending(path: "Fit " + name + ".jpg")
        try bytes.write(to: file)
        var photo = try workspacePhoto(file, bytes: bytes, width: 4096, height: 512)
        photo.edits.framing = CropFraming(rect: [0.25, 0.25, 0.75, 0.75], angle: 0)
        let limit = name == "Width" ? #"{"width":32,"count":1,"picks":[[140,140,140],[0,0,0],[0,0,0],[0,0,0],[0,0,0]]}"# : #"{"low":20,"high":86}"#
        photo.edits.masks = MaskRecord(json: """
        {"version":2,"masks":[{"id":"sky","limit":\(limit),"edits":{"exposure":-2},"components":[{"id":"top","shape":{"linear":{"start":[0,0],"end":[0,1]}}}]}]}
        """)
        if name == "Brush" { photo.edits.masks = nil }
        if name == "Colour" {
            photo.edits.finishing = FinishingEdits()
            photo.edits.finishing?.chroma = 25
        }
        return photo
    }
    let db = try Project.fixture(at: root.appending(path: "Released Fit"))
    try db.save(photos)
    let lib = try Library(project: db)
    let stage = try Stage(lib)
    defer { stage.close() }
    let window = stage.window
    let context = CIContext()
    func pixels(_ texture: MTLTexture) throws -> Data {
        guard let image = CIImage(mtlTexture: texture) else { throw Failure("No Fit pixels") }
        var data = Data(count: texture.width * texture.height * 4)
        data.withUnsafeMutableBytes { buffer in
            if let address = buffer.baseAddress {
                context.render(image, toBitmap: address, rowBytes: texture.width * 4, bounds: image.extent,
                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            }
        }
        return data
    }
    func release(_ name: String, _ photo: Photo) throws {
        lib.endTools()
        lib.select(photo)
        try nextTurn("Selecting the photo for \(name)")
        func fit() throws -> MTLTexture? { try mainSurface(stage.spoken.host)?.captureTexture() }
        if name == "Colour" {
            window.setContentSize(CGSize(width: 1320, height: 1120))
            lib.panels.open = ["Basic": false, "Grain": false, "Detail": true]
            try stage.key(2, "d")
        } else {
            try stage.key(13, "w", .shift)
        }
        try waitFor("No cropped Fit before \(name)") { try fit()?.width == 2048 }
        guard let main = mainSurface(stage.spoken.host) else { throw Failure("No main picture") }
        let centre = main.convert(CGPoint(x: main.bounds.midX, y: main.bounds.midY), to: nil)
        var from = centre, to = CGPoint(x: centre.x + 30, y: centre.y + 24)
        switch name {
        case "Brush":
            try stage.click("Brush")
            try waitFor("Brush not armed") { lib.masks.brush.armed }
        case "Crop":
            try stage.key(15, "r")
            try waitFor("No crop frame") { lib.crop.frame != nil }
        case "Linear", "Radial":
            try stage.key(46, "m", name == "Radial" ? .shift : [])
            // The shortcut arms the tool before the photo's orientation is known.
            try waitFor("No gradient frame") { lib.masks.pending != nil && lib.masks.frame != nil }
        default:
            if name == "Zoom" {
                try stage.key(6, "z")
                try waitFor("No 100% picture") { try lib.workspace.zoom != 0 && fit() != nil }
            }
            let slider = name == "Colour" ? "Colour Noise Reduction, Colour" : "Masks, " + (name == "Zoom" ? "From" : name)
            try waitFor("No \(slider)") { stage.spoken.frame(slider).width > 0 }
            let box = window.convertFromScreen(stage.spoken.frame(slider))
            from = CGPoint(x: box.midX, y: box.midY)
            to = CGPoint(x: from.x + (name == "To" ? -14 : 18), y: from.y)
        }
        if from == centre {
            try waitFor("No \(name) tool on the photo") {
                let target = window.contentView?.hitTest(centre)
                return name == "Crop" ? target is CropPointerView : target is MaskMarksView
            }
        }
        try window.send(.leftMouseDown, at: from)
        try window.send(.leftMouseDragged, at: to)
        switch name {
        case "Brush": try waitFor("Brush did not draw") { lib.masks.brush.overlay != nil }
        case "Crop": try waitFor("Crop did not move") { lib.holdingDrag }
        case "Zoom": try waitFor("No zoomed drag") { lib.drafting }
        default:
            try waitFor("No draft during \(name)") { lib.drafting }
            try waitFor("No reduced Fit during \(name)") { try fit()?.width == 1024 }
        }
        let draft = lib.draft
        try window.send(.leftMouseUp, at: to)
        if name == "Zoom" { try stage.key(6, "z") }
        if name == "Crop" { try stage.key(36, "\r") }
        try waitFor("No committed \(name)") { !lib.holdingDrag && lib.active?.edits != photo.edits && lib.workspace.zoom == 0 }
        if name == "Exposure" {
            // An original check can ask for fresh pixels just after the last drag.
            try waitFor("Exposure release did not start refining Fit") { main.settlingFit }
            lib.showOriginalIssues([:])
            stage.spoken.host.layoutSubtreeIfNeeded()
        }
        guard let saved = try db.savedPhotos().first(where: { $0.id == photo.id }), saved.edits == lib.active?.edits, draft == nil || saved.edits == draft?.edits else {
            throw Failure("\(name) did not save the last drag")
        }
        let reopened = try result("Reopening \(name)") {
            let viewer = Imaging(previews: db.previews)
            return try await viewer.canvas(saved, revision: 0)
        }
        try waitFor("Fit stayed reduced after \(name)") { try fit()?.width == reopened.width }
        if name == "Exposure" || name == "Crop" {
            guard main.settlingFit else { throw Failure("Fit waited for navigation after releasing \(name)") }
        }
        guard let shown = try fit(), shown.height == reopened.height, try pixels(shown) == pixels(reopened.texture) else {
            throw Failure("Fit after \(name) differs from the reopened photo")
        }
    }
    for (name, photo) in zip(names, photos) {
        check("Fit after \(name) matches the reopened photo") {
            try release(name, photo)
            return true
        }
    }
}
