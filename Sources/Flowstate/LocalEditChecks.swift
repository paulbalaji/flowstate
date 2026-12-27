import Grain
import GrainZig
import SwiftUI

@MainActor private func repair(_ library: Library, at x: Double, mode: String) throws {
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
    let catalogue = try Catalogue(at: root.appending(path: "Local settings"))
    let photos = try (0...1).map {
        var photo = try workspacePhoto(root.appending(path: "local-\($0).jpg"), bytes: Data([UInt8($0)]), width: 480, height: 320)
        photo.edits.masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0.0857387,0.2\#($0)],"end":[0.5,0.8]}}}]}]}"#)
        return photo
    }
    try catalogue.save(photos)
    let lib = try Library(catalogue: catalogue)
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
    guard try catalogue.load()[1].edits.repairs?.count == 2 else { throw Failure("Lost or duplicated repairs") }
    lib.applyPrevious()
    let reopened = try Library(catalogue: catalogue)
    reopened.select(photos[0])
    reopened.send(.develop)
    reopened.beginSettings(.copySettings)
    reopened.confirmSettings([.heal, .masks])
    reopened.select(photos[1])
    reopened.paste()
    let edits = try catalogue.load()[1].edits
    guard edits.repairs?.count == 2, edits == lib.photos[1].edits, try edits.masks.map(MaskSet.init)?.items(width: 480, height: 320).count == 2 else {
        throw Failure("Previous or Paste after reopening added a repair or mask again")
    }
}

private let drawingSize = CGSize(width: 480, height: 320)

@MainActor private func localLibrary(_ root: URL, count: Int = 2) throws -> Library {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let catalogue = try Catalogue(at: root.appending(path: "Project"))
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 320, bitsPerSample: 8,
        samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let pixels = bitmap.bitmapData else { throw Failure("No bitmap") }
    for y in 0..<320 { memset(pixels + y * bitmap.bytesPerRow, Int32(60 + y / 4), bitmap.bytesPerRow) }
    for y in 156..<164 { memset(pixels + y * bitmap.bytesPerRow + 260 * 3, 240, 8 * 3) }
    guard let bytes = bitmap.representation(using: .jpeg, properties: [:]) else { throw Failure("No JPEG") }
    let photos = try (0..<count).map { i in
        let url = root.appending(path: "frame-\(i).jpg")
        try bytes.write(to: url)
        return try workspacePhoto(url, bytes: bytes, width: 480, height: 320)
    }
    try catalogue.save(photos)
    let lib = try Library(catalogue: catalogue)
    lib.select(photos[0])
    lib.send(.develop)
    return lib
}

@MainActor private func paint(_ lib: Library, release: Bool = true) throws {
    if !lib.masking { lib.send(.mask) }
    let session = lib.masks
    session.learnFrame(of: lib.photos[0], portrait: false)
    session.armBrush()
    guard session.brush.begin(CGPoint(x: 80, y: 140), in: drawingSize, erase: false, session: session) else {
        throw Failure("Could not start painting")
    }
    session.brush.move(CGPoint(x: 250, y: 140), session: session)
    if release { session.brush.move(nil, session: session) }
}

@MainActor private func deliver(_ lib: Library, to folder: URL) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var batch: Result<DeliveryBatch, Error>?
    Task {
        do {
            var options = ExportOptions()
            options.conflict = .number
            batch = .success(try await lib.worker.prepareExport(lib.selection, catalogue: lib.photos, folder: folder, options: options))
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

@MainActor func checkSavedMasks(_ root: URL) throws {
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
    guard try other.catalogue.load()[0].edits == saved, other.error == nil else { throw Failure("Incomplete personal preset") }
    let reopened = try Library(catalogue: lib.catalogue)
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
    session.brush.move(nil, session: session)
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
    guard lib.current == lib.photos[1].id, try lib.catalogue.load()[0].edits != before else { throw Failure("Step lost the stroke") }
}

@MainActor func checkDragUndo(_ root: URL) throws {
    let lib = try localLibrary(root.appending(path: "Undo drag"))
    let undo = UndoManager()
    lib.undo = undo
    lib.change { $0.edits.exposure = 1 }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
    let session = lib.masks
    func hold() throws {
        lib.send(.gradient(radial: false))
        session.learnFrame(of: lib.photos[0], portrait: false)
        guard session.press(at: CGPoint(x: 150, y: 25), in: drawingSize) else { throw Failure("No gradient") }
        session.pull(to: CGPoint(x: 155, y: 180), in: drawingSize, shift: false)
        guard lib.holdingDrag, lib.draft?.edits.masks != nil else { throw Failure("No held gradient") }
    }
    try hold()
    lib.cancelHeldDrag()
    session.release()
    try paint(lib, release: false)
    guard lib.holdingDrag else { throw Failure("No held brush") }
    lib.cancelHeldDrag()
    session.brush.move(nil, session: session)
    guard lib.active?.edits.exposure == 1, lib.active?.edits.masks == nil, undo.canUndo else {
        throw Failure("Cancelling a drag changed the previous edit")
    }
    undo.undo()
    guard lib.active?.edits.exposure == 0 else { throw Failure("Drag left an empty Undo step") }
    try hold()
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
    session.brush.move(nil, session: session)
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
    session.brush.move(nil, session: session)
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
            prepared: { frame, _ in frames.append(frame) }, changed: { _ in }))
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

@MainActor private func drawRadial(_ lib: Library) throws {
    lib.send(.gradient(radial: true))
    lib.masks.learnFrame(of: lib.photos[0], portrait: false)
    guard lib.masks.press(at: CGPoint(x: 200, y: 150), in: drawingSize) else { throw Failure("No radial gradient") }
    lib.masks.pull(to: CGPoint(x: 300, y: 220), in: drawingSize, shift: false)
}

@MainActor func checkHeldEdits(_ root: URL, offline: Bool) throws {
    enum Tool: CaseIterable { case brush, gradient, feather, heal, crop, level, slider, glow }
    enum Action { case disconnect, paste, sync, preset, auto, reset }
    let actions: [Action] = offline ? [.disconnect] : [.paste, .sync, .preset, .auto, .reset]
    for (tool, action) in Tool.allCases.flatMap({ tool in actions.map { (tool, $0) } }) {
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
        case .disconnect:
            lib.startMonitoring()
            defer { lib.stopMonitoring() }
            let away = source.url.appendingPathExtension("away")
            try FileManager.default.moveItem(at: source.url, to: away)
            lib.showOriginalIssues([source.url: .offline])
            try FileManager.default.moveItem(at: away, to: source.url)
            lib.paste()
            guard lib.originalOffline, lib.photos[0].edits.exposure == 0 else { throw Failure("Started an offline edit during \(name)") }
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
        if !offline { undo.undo() }
        let held = lib.photos.map(\.edits)
        guard held[0] != before[0], held[0].exposure == before[0].exposure, held[1] == before[1], lib.draft == nil,
              lib.keyboard.drag == nil, try lib.catalogue.load().map(\.edits) == held else { throw Failure("Lost \(name)") }
        undo.undo()
        guard lib.photos.map(\.edits) == before, !undo.canUndo else { throw Failure("Wrong Undo boundary for \(name)") }
        undo.redo()
        guard lib.photos.map(\.edits) == held else { throw Failure("Redo lost \(name)") }
        if !offline {
            undo.redo()
            guard held != result, lib.photos.map(\.edits) == result else { throw Failure("Redo lost command in \(name)") }
        }
    }
}

// Escape and another app coming forward both call a held slider off.
@MainActor func checkCancelledSliders(_ root: URL) throws {
    enum Tool: CaseIterable { case mask, amount, feather, heal, glow, basic }
    enum Next: CaseIterable { case step, export, copy }
    guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" })?.id else { throw Failure("No mask slider") }
    for (tool, next) in Tool.allCases.flatMap({ tool in Next.allCases.map { (tool, $0) } }) {
        for escape in [true, false] {
            let name = "\(tool), \(escape ? "Escape" : "other app"), \(next)"
            let lib = try localLibrary(root.appending(path: name))
            let masks = lib.masks
            switch tool {
            case .mask, .amount, .feather:
                try drawRadial(lib)
                masks.finish()
                masks.slide(exposure, -1)
                masks.finishSlider()
            case .heal:
                try repair(lib, at: 0.55, mode: "clone")
                lib.send(.heal)
                lib.heal.selected = 0
            case .glow, .basic: lib.change { $0.edits.exposure = 1 }
            }
            let undo = UndoManager()
            lib.undo = undo
            let before = lib.photos.map(\.edits), size = lib.heal.brush.pin.size
            _ = lib.beginSlider()
            switch tool {
            case .mask:
                masks.slide(exposure, 2)
                (masks.brush.size, masks.brush.feather, masks.brush.flow) = (90, 1, 2)
            case .amount: masks.setAmount(30)
            case .feather: masks.soften(90)
            case .heal: lib.heal.update(lib) { $0.opacity = 0.5; $0.pin.size = 0.07 }
            case .glow, .basic:
                lib.draft = lib.active
                if tool == .basic { lib.draft?.edits.exposure = 3 } else {
                    var list = sg_glow_list()
                    _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), 1)
                    lib.draft?.edits.glow = GlowList(list)
                }
            }
            guard lib.previewPhoto(lib.photos[0]).edits != before[0] else { throw Failure("No held value: \(name)") }
            if escape { lib.cancelSlider(holdingKeys: true) }
            lib.cancelSlider()
            guard lib.draft == nil, lib.stagedMasks == nil, !masks.sliding, lib.heal.staged == nil, lib.heal.brush.pin.size == size,
                  (masks.brush.size, masks.brush.feather, masks.brush.flow) == (12, 50, 100) else {
                throw Failure("Still staged: \(name)")
            }
            switch next {
            case .step: lib.select(lib.photos[1])
            case .export: _ = try deliver(lib, to: root.appending(path: name).appending(path: "Exports"))
            case .copy:
                lib.beginSettings(.copySettings)
                lib.confirmSettings(Set(EditGroup.allCases))
                guard lib.copied?.source.edits == before[0] else { throw Failure("Copied a cancelled value: \(name)") }
            }
            guard lib.keepTool(), lib.photos.map(\.edits) == before, try lib.catalogue.load().map(\.edits) == before, !undo.canUndo else {
                throw Failure("Saved a cancelled value: \(name)")
            }
            if masks.selected != nil, lib.masking {
                masks.armBrush()
                guard masks.brush.armed else { throw Failure("Brush stayed blocked: \(name)") }
            }
        }
    }
}

/// Auto Sync sets what changed here on the glow of the same style there, in the catalogue, the export and Undo.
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
            guard try lib.catalogue.load().map(\.edits.glow) == after else { throw Failure("Auto Sync with \(name), step \(i + 1)") }
            states.append(after)
            lib.autoSync = false
            guard try exports(lib, "Synced \(name) \(i)") == exports(library("Wanted \(name) \(i)", after), "Wanted \(name) \(i)") else {
                throw Failure("Exported another glow with \(name), step \(i + 1)")
            }
            lib.select(lib.photos[0])
        }
        for state in states.dropLast().reversed() {
            undo.undo()
            guard try lib.catalogue.load().map(\.edits.glow) == state else { throw Failure("One Undo did not restore all photos with \(name)") }
        }
        guard !undo.canUndo else { throw Failure("Extra Undo step with \(name)") }
        for state in states.dropFirst() {
            undo.redo()
            guard try lib.catalogue.load().map(\.edits.glow) == state else { throw Failure("Redo with \(name)") }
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
        case .ingest, .classicImport, .album, .credit, .time, .rename, .statistics, .findOriginals, .renamePreset, .smart, .removePhoto:
            continue // Uses no edits.
        case .export: confirm = { $0.sheetSelection.first?.edits }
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
            try waitFor("Save Preset does not name the late subject: \(picker.texts)") { picker.texts.contains("Exposure, Masking changed but not included") }
            try picker.press("Include changes")
            try waitFor("Include changes left something out: \(picker.texts)") { picker.texts.contains("All changes included") }
        } else { _ = picker.labels }
        try picker.press(sheet == .savePreset ? "Save" : "Copy")
        let saved = lib.personal.presets.compactMap(\.saved).first { $0.edits.masks != nil && $0.groups.contains(.contrast) }
        if sheet == .savePreset ? saved == nil : lib.copied?.groups.contains(.contrast) != true { stale.append("picker for \(sheet)") }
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
        do { batch = .success(try await lib.worker.prepareExport([lib.photos[0]], catalogue: lib.photos, folder: folder, options: options) { try FileManager.default.removeItem(at: $0) }) }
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
