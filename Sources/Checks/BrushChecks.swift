import Foundation
import ImageIO
@testable import Grain
import Metal

extension BrushSession {
    @discardableResult func lift(in project: Project) throws -> Photo {
        let photo = try lift()
        try project.save([photo])
        return photo
    }
}

extension Checks {
    private static let tip = BrushTip(radius: 0.04, feather: 0.5, flow: 0.7, followEdges: true)
    private static let size = CGSize(width: 900, height: 600)

    @MainActor private static func paintedSlider(_ folder: URL) async throws {
        let path = folder.appending(path: "slider.jpg")
        let away = path.appendingPathExtension("away")
        try fixture(at: path, stripes: true)
        // Exercise the low-memory export cleanup on every test host.
        let viewer = Imaging(previews: folder, memory: 8 << 30)
        let original = try await viewer.ingest(path)
        _ = try await viewer.canvas(original, revision: 0, scrubbing: false, onScreen: true)
        let brush = try BrushSession(recording: original, width: original.width, height: original.height, target: .new)
        try brush.down(tip)
        try brush.input(CGPoint(x: 140, y: 150), in: size)
        let painted = try brush.lift()
        guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" }) else { throw Failure("No Exposure") }
        func expose(_ value: Double) throws -> Photo {
            var photo = painted
            photo.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, value), to: painted.edits.masks).record
            return photo
        }
        func draw(_ photo: Photo, held: Bool = true) async throws -> CanvasFrame {
            try await viewer.canvas(photo, revision: 1, scrubbing: held, onScreen: true).0
        }
        viewer.trackBrushDrag(original.digest)
        let file = FileManager.default
        try file.moveItem(at: path, to: away)
        defer { if file.fileExists(atPath: away.path) { try? file.moveItem(at: away, to: path) } }
        var owner: ObjectIdentifier?
        var previous: [UInt8]?
        for step in 1...10 {
            let shown = try await draw(expose(-0.2 * Double(step)))
            let next = try await pixels(shown)
            guard shown.source == .rendered, let current = await viewer.paintedMaskOwner,
                  owner == nil || current == owner, previous != next else {
                throw Failure("Held mask Exposure did not reuse coverage and draw the requested value at step \(step).")
            }
            owner = current
            previous = next
        }
        try file.moveItem(at: away, to: path)
        print("PASS ten painted slider steps rasterise once with the JPEG unavailable")

        let exposed = try expose(-1.5)
        let settled = try await draw(exposed, held: false)
        let expected = try await viewer.exportFrame(exposed, edge: 2048, format: .RGBA8).image
        try await compareCanvas([(settled, expected)], clipping: false)
        viewer.trackBrushDrag(nil)
        viewer.trackBrushDrag(original.digest)
        _ = try await draw(exposed)
        try expect(await viewer.paintedMaskOwner == owner, "Fit coverage survives release and a second adjustment")

        let changed = try BrushSession(recording: exposed, width: original.width, height: original.height, target: .paint(0, 0))
        var plain = tip
        plain.followEdges = false
        try changed.down(plain)
        try changed.input(CGPoint(x: 520, y: 400), in: size)
        let paintedAgain = try changed.lift()
        var cropped = exposed
        cropped.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 0)
        var turned = exposed
        turned.edits.turns = 1
        let otherPath = folder.appending(path: "slider-other.jpg")
        try fixture(at: otherPath, stripes: false)
        let other = try await viewer.ingest(otherPath)
        var synced = exposed
        synced.edits.sync(from: exposed.edits, to: paintedAgain.edits)
        try expect(synced.edits.masks == paintedAgain.edits.masks, "Auto Sync applies the changed brush head")
        for (name, before, after) in [
            ("stroke", exposed, paintedAgain), ("Undo", paintedAgain, exposed), ("Auto Sync", exposed, synced),
            ("crop", exposed, cropped), ("turn", exposed, turned),
            ("virtual copy", exposed, exposed.copyVersion()), ("another photo", exposed, other)
        ] {
            viewer.trackBrushDrag(before.digest)
            _ = try await draw(before)
            try expect(await viewer.paintedMaskOwner != nil, "Fit coverage is ready before " + name)
            _ = try await draw(after, held: false)
            try expect(await viewer.paintedMaskOwner == nil, "Fit coverage is dropped after " + name)
        }
        viewer.trackBrushDrag(exposed.digest)
        _ = try await draw(exposed)
        try expect(await viewer.paintedMaskOwner != nil, "Fit coverage is ready before export")
        let destination = folder.appending(path: "Paint export")
        try file.createDirectory(at: destination, withIntermediateDirectories: true)
        var options = ExportOptions()
        options.format = .tiff
        let batch = try await viewer.prepareExport([exposed], project: [exposed], folder: destination, options: options)
        let reports = try await viewer.export(batch)
        let released = await viewer.paintedMaskOwner == nil
        try expect(reports.first?.written.count == 1 && released, "TIFF export drops the Fit working picture")
        // Start a new drag, as Develop does after export ends.
        viewer.trackBrushDrag(exposed.digest)
        _ = try await draw(expose(-1.7))
        try expect(await viewer.paintedMaskOwner != nil, "painting can prepare coverage again after export")
    }

    @MainActor private static func paintedRAWSlider(_ folder: URL) async throws {
        let path = folder.appending(path: "slider.dng")
        let away = path.appendingPathExtension("away")
        try syntheticDNG(model: "Synthetic", at: path, width: 900, height: 600)
        let viewer = Imaging(previews: folder)
        let original = try await viewer.ingest(path)
        _ = try await viewer.canvas(original, revision: 0)
        var plain = tip
        plain.followEdges = false
        let brush = try BrushSession(recording: original, width: original.width, height: original.height, target: .new)
        try brush.down(plain)
        try brush.input(CGPoint(x: 140, y: 150), in: size)
        var painted = try brush.lift()
        guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" }) else { throw Failure("No Exposure") }
        painted.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, -1), to: painted.edits.masks).record
        viewer.trackBrushDrag(original.digest)
        let still = try await viewer.canvas(painted, revision: 1, scrubbing: true, onScreen: true)
        guard let stamp = still.1, let owner = await viewer.paintedMaskOwner else { throw Failure("No held RAW mask coverage") }
        let file = FileManager.default
        try file.moveItem(at: path, to: away)
        defer { try? file.moveItem(at: away, to: path) }
        painted.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, -2), to: painted.edits.masks).record
        let held = try await viewer.canvas(painted, revision: 1, scrubbing: true, onScreen: true)
        let next = try await pixels(held.0), previous = try await pixels(still.0)
        let kept = await viewer.paintedMaskOwner
        try expect(held.1 == stamp && next != previous && kept == owner,
                   "a held RAW mask adjustment reuses verified samples and coverage")
        let current = try await viewer.stillCurrent(painted, stamp: stamp)
        let dropped = await viewer.paintedMaskOwner == nil
        try expect(!current && dropped, "losing the RAW original withdraws the held mask coverage")
    }

    // Run only in the child. The parent kills it inside the UPDATE trigger.
    @MainActor static func brushCrash() async throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let library = try Project.open(folder.appending(path: "Paint.flowstate"), cache: folder)
        let photo = try library.load()[0]
        let brush = try await Imaging(previews: folder).brush(photo, target: .paint(0, 0))
        try brush.down(tip)
        try brush.input(CGPoint(x: 24, y: 25), in: size)
        try brush.lift(in: library)
        throw Failure("The crash hook did not run.")
    }

    // A pan keeps a finished picture for Brush. Compare each move with an independent full render.
    @MainActor private static func paintedPan(_ first: Photo, erased: Photo, restored: Photo, folder: URL) async throws {
        let viewer = Imaging(previews: folder, memory: 24 << 30)
        let fresh = Imaging(previews: folder, memory: 16 << 30)
        let area = CGRect(x: 110, y: 90, width: 80, height: 60)
        func compare(_ photo: Photo, _ step: String) async throws {
            guard let shown = try await viewer.nativeImage(photo, rect: area, pan: true)?.dataProvider?.data,
                  let expected = try await fresh.nativeImage(photo, rect: area, pan: true)?.dataProvider?.data else {
                throw Failure("Missing painted detail after " + step)
            }
            let kept = await viewer.engine.hasPanDetail
            let discarded = await !fresh.engine.hasPanDetail
            try expect(kept && discarded && shown as Data == expected as Data, "painted pan matches a fresh render after " + step)
        }
        _ = try await viewer.nativeImage(first, rect: area.offsetBy(dx: 600, dy: 0), pan: true)
        try await compare(first, "moving over a stroke")
        var changed = first
        guard let exposure = MaskSlider.all.first(where: { $0.name == "Exposure" }) else { throw Failure("No Exposure") }
        changed.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, 1), to: first.edits.masks).record
        try await compare(changed, "changing mask exposure")
        try await compare(first, "undoing mask exposure")
        try await compare(erased, "erasing a stroke")
        try await compare(restored, "undoing the eraser")
        changed = restored
        changed.edits.exposure = 1
        try await compare(changed, "changing exposure")
        changed.edits.framing = CropFraming(rect: [0.05, 0.05, 0.95, 0.95], angle: 0)
        try await compare(changed, "cropping")
        await viewer.engine.invalidatePan()
        try expect(await !viewer.engine.hasPanDetail, "an edit drops the painted picture")
        try await compare(first, "opening again")
        await viewer.engine.memoryPressure(true)
        try expect(await !viewer.engine.hasPanDetail, "memory pressure drops the painted picture")
        await viewer.engine.memoryPressure(false)

        let away = first.url.appendingPathExtension("away")
        for replaced in [true, false] {
            _ = try await viewer.nativeImage(first, rect: area, pan: true)
            try FileManager.default.moveItem(at: first.url, to: away)
            defer {
                if replaced { try? FileManager.default.removeItem(at: first.url) }
                try? FileManager.default.moveItem(at: away, to: first.url)
            }
            if replaced { try Data([1]).write(to: first.url) }
            try await expectError(replaced ? "painted pan refuses a replacement" : "painted pan refuses a missing original") {
                _ = try await viewer.nativeImage(first, rect: area, pan: true)
            }
            try expect(await !viewer.engine.hasPanDetail, "painted pan drops a changed or missing original")
        }
    }

    @MainActor private static func brushReplay(_ folder: URL, engine: Imaging) async throws {
        let url = folder.appending(path: "edges.jpg")
        try fixture(at: url, stripes: true)
        let original = try await engine.ingest(url)
        var seed: UInt64 = 37191
        func draw(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % limit
        }
        for guidedFirst in [true, false] {
            let file = folder.appending(path: "Edges-\(guidedFirst).flowstate")
            let live = try await engine.brush(original, target: .new)
            let plain = try await engine.brush(original, target: .new, followEdges: false)
            for i in 0..<12 {
                let follow = i == 0 ? guidedFirst : i == 1 || draw(2) == 0
                var tip = BrushTip(radius: Float(20 + draw(60)) / 900, feather: Float(draw(101)) / 100,
                                   flow: Float(20 + draw(81)) / 100, followEdges: follow)
                let erase = i > 1 && draw(3) == 0
                try live.down(tip, erase: erase)
                tip.followEdges = false
                try plain.down(tip, erase: erase)
                for _ in 0..<3 {
                    let point = CGPoint(x: draw(900), y: draw(600))
                    try live.input(point, in: size)
                    try plain.input(point, in: size)
                }
                let colour: [Float]? = i.isMultiple(of: 2) ? nil : [1, 0, 0, 0.5]
                let edge = colour == nil ? 96 : 768
                guard let exact = live.overlay(edge: edge, colour: colour),
                      let footprint = plain.overlay(edge: edge, colour: colour) else { throw Failure("Missing live brush") }
                _ = try plain.lift()
                try live.lift(in: Project.open(file, cache: folder, create: i == 0))
                let saved = try Project.open(file, cache: folder).load()[0]
                let frame = MaskFrame(saved)
                guard let record = saved.edits.masks else { throw Failure("Missing saved brush") }
                if !guidedFirst, i == 1 {
                    // The first stroke opens a batch. Reject the second for
                    // rendering and discard the batch without a Metal abort.
                    let missing = BrushGuide(width: frame.width, height: frame.height, rgba: nil)
                    try await expectError("rendering still requires the original for Follow edges") {
                        _ = try missing.prepared(record)
                    }
                    let copy = try MaskSet.apply(.duplicate(mask: 0), to: record)
                    var limit = MaskLimit()
                    limit.low = 50
                    guard let pair = try MaskSet.apply(.limit(mask: copy.mask, limit), to: copy.record).record,
                          let other = frame.paint(pair, mask: 1 - copy.mask, edge: edge, colour: colour),
                          try codes(other) == codes(footprint) else { throw Failure("Another mask’s limit hid the brush") }
                }
                guard let pending = frame.paint(record, mask: 0, edge: edge, colour: colour),
                      let ready = frame.paint(record, mask: 0, edge: edge, colour: colour, guide: live.edgeGuide),
                      try codes(pending) == codes(footprint), try codes(ready) == codes(exact) else {
                    throw Failure("Brush replay differs at stroke \(i + 1), guided first \(guidedFirst)")
                }
            }
        }
        print("PASS reopened brush thumbnails and hover overlays before and after Follow edges loads")
    }

    @MainActor static func brushChecks() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { print("SKIP brush checks without Metal"); return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Paint.flowstate")
        let source = folder.appending(path: "photo.jpg")
        let engine = Imaging(previews: folder)
        try await paintedSlider(folder)
        try await paintedRAWSlider(folder)
        try await brushReplay(folder, engine: engine)
        try fixture(at: source, stripes: false)
        let original = try await engine.ingest(source)
        try Project.open(file, cache: folder, create: true, rendering: 4).save([original])
        try run(file, #"UPDATE photos SET rendering='{"version":4}'"#)
        let library = try Project.open(file, cache: folder)
        var photo = try library.loadUpdated()[0]
        let backup = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("Paint before v") }!
        let schema = "SELECT count(*) FROM sqlite_schema WHERE name='brush_nodes'"
        try expect(try text(backup, schema) == "0" && text(file, schema) == "1", "brush upgrade leaves the version 4 backup unchanged")
        do {
            _ = try Project.open(file, cache: folder, rendering: 4)
            throw Failure("Older build opened the brush catalogue")
        } catch let error as Failure where error.localizedDescription == "Made with a newer version of flowstate. Update to open it." {}

        let brush = try await engine.brush(photo, target: .new)
        try brush.down(tip)
        try brush.input(CGPoint(x: 150, y: 120), in: size)
        try brush.input(CGPoint(x: -1, y: 120), in: size)
        try brush.input(CGPoint(x: 750, y: 120), in: size)
        photo = try brush.lift(in: library)
        let exposure = MaskSlider.all.first { $0.name == "Exposure" }!
        photo.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, -1.5), to: photo.edits.masks).record
        try library.save([photo])
        let count = "SELECT count(*) FROM brush_nodes"
        // Force a spill to disk only after both writes. The file grows while
        // the rollback journal is hot. A bounded query holds COMMIT back.
        try run(file, """
            CREATE TABLE spill(data BLOB);
            CREATE TRIGGER pause AFTER UPDATE ON photos WHEN (SELECT count(*) FROM brush_nodes)=2 BEGIN
              INSERT INTO spill SELECT zeroblob(65536) FROM json_each('[' || replace(hex(zeroblob(256)), '0','0,') || '0]');
              SELECT sum(i) FROM (WITH RECURSIVE stall(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM stall WHERE i<10000000) SELECT i FROM stall);
            END;
            """)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--brush-crash", folder.path]
        try child.run()
        while child.isRunning {
            if let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber, size.intValue > 1 << 20 {
                kill(child.processIdentifier, SIGKILL)
                break
            }
            usleep(2000)
        }
        child.waitUntilExit()
        try run(file, "DROP TRIGGER pause; DROP TABLE spill")
        let reopened = try Project.open(file, cache: folder)
        try expect(try child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL &&
                   reopened.load()[0].edits == photo.edits && text(file, count) == "1", "a killed lift rolls back both the node and the photo")
        let prior = photo
        // Force a complete render in the reference session by changing
        // zoom before each draw. Also keep an older published frame alive.
        for edge in [0, 315] {
            let a = try await engine.brush(photo, target: .paint(0, 0))
            let b = try await engine.brush(photo, target: .paint(0, 0))
            for session in [a, b] {
                try session.down(tip)
                try session.input(CGPoint(x: 123, y: 250), in: size)
            }
            let held = try a.preview(edge: edge)
            let original = try await pixels(held)
            for x in [129, 270, 481, 898] {
                for session in [a, b] {
                    try session.input(CGPoint(x: x, y: 266), in: size)
                    try session.input(CGPoint(x: x, y: 315), in: size)
                }
                _ = try b.preview(edge: edge == 0 ? 315 : 0)
                let partial = try await pixels(a.preview(edge: edge))
                let full = try await pixels(b.preview(edge: edge))
                guard partial == full, partial != original else { throw Failure("Brush canvas diverged at \(x), edge \(edge)") }
            }
            let retained = try await pixels(held)
            try expect(retained == original, "brush patches preserve published frames at edge \(edge)")
        }
        let painter = try await engine.brush(photo, target: .paint(0, 0))
        try painter.down(tip, erase: true)
        try painter.input(CGPoint(x: 150, y: 120), in: size)
        let frame = try painter.preview(edge: 0), fit = try painter.preview(edge: 315)
        photo = try painter.lift(in: reopened)
        let after = try await engine.preview(photo, edge: 0)
        let small = try await engine.preview(photo, edge: 315)
        try await compareCanvas([(frame, after), (fit, small)], clipping: false)
        print("PASS live brush agrees with saved Fit and native output within one sRGB code")
        try reopened.save([prior])
        let restored = try reopened.load()[0]
        try await paintedPan(prior, erased: photo, restored: restored, folder: folder)
        let levels = try await engine.preview(restored, edge: 0)
        let before = try codes(levels), erased = try codes(after)
        let a = (120 * 900 + 150) * 4, b = (120 * 900 + 450) * 4
        try expect(restored.edits == prior.edits && before[a] < erased[a] && before[b] == erased[a],
                   "Undo restores one lift and leaving the picture breaks the stroke")
        // Paint in display coordinates, then compare the live stroke to the
        // reopened export and verify the press hit the intended pixels.
        for turn in [0, 1] {
            var framed = original
            framed.edits.turns = turn
            if turn == 0 { framed.edits.framing = CropFraming(rect: [0.25, 0.1, 0.95, 0.75], angle: 6) }
            let bounds = MaskFrame(framed).size
            let plain = try await engine.preview(framed, edge: 0)
            let seed = try await engine.brush(framed, target: .new)
            try seed.down(tip)
            try seed.input(CGPoint(x: bounds.width * 0.25, y: bounds.height * 0.75), in: bounds)
            framed = try seed.lift()
            framed.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, -1.5), to: framed.edits.masks).record
            let live = try await engine.brush(framed, target: .paint(0, 0))
            try live.down(tip)
            try live.input(CGPoint(x: bounds.width * 0.75, y: bounds.height * 0.25), in: bounds)
            let preview = try live.preview(edge: 0)
            let project = folder.appending(path: "Framed-\(turn).flowstate")
            try live.lift(in: Project.open(project, cache: folder, create: true))
            let saved = try Project.open(project, cache: folder).load()[0]
            let result = try await engine.preview(saved, edge: 0)
            let before = try codes(plain), after = try codes(result)
            for (x, y, hit) in [(1, 3, true), (3, 1, true), (1, 1, false), (3, 3, false)] {
                let i = (result.width * (result.height * y / 4) + result.width * x / 4) * 4
                guard (before[i] > after[i]) == hit else { throw Failure("Brush missed its displayed position") }
            }
            var options = ExportOptions()
            options.format = .tiff
            options.space = .sRGB
            options.prefix = "Brush-\(turn)"
            options.longEdge = 0
            let report = try await engine.deliver(options.plan([saved])[0], folder: folder, options: options)
            guard let url = report.written.first, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let tiff = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failure("Brush TIFF export failed") }
            try await compareCanvas([(preview, result), (preview, tiff)], clipping: false)
        }
        print("PASS painted masks land on the press across crop and turn, matching reopened previews and TIFFs")
        var copy = prior
        copy.virtualCopy = "copy"
        let second = folder.appending(path: "second.jpg")
        try fixture(at: second, stripes: false, width: 450, height: 300)
        var pasted = try await engine.ingest(second)
        pasted.edits.turns = 1
        pasted.edits.apply(prior.edits, groups: [.masks])
        try reopened.save([copy, pasted])
        let turned = try await engine.preview(pasted, edge: 0)
        let other = try codes(turned)
        try expect(turned.width == 300 && turned.height == 450 && other[(75 * 300 + 239) * 4] < other[(225 * 300 + 239) * 4],
                   "paste follows the upright picture through a change of size and turn")

        for i in 2..<500 {
            try painter.down(BrushTip(radius: 0.003, feather: 0.5, flow: 0.1))
            try painter.input(CGPoint(x: 100 + i, y: 320), in: size)
            try painter.lift(in: reopened)
        }
        let last = try Project.open(file, cache: folder).load()[0]
        let final = try await engine.preview(last, edge: 0)
        try expect(try text(file, count) == "500" && last.edits == painter.photo.edits && codes(final)[(320 * 900 + 250) * 4] < before[b],
                   "500 strokes reopen and replay while a virtual copy and paste share the parent")
        let saved = folder.appending(path: "Backup.flowstate"), recovered = folder.appending(path: "Recovered.flowstate")
        try await reopened.backup(to: saved)
        try await Project.restore(from: saved, to: recovered)
        let archive = try Project.open(recovered, cache: folder)
        try expect(try archive.load().map(\.edits) == [last.edits, copy.edits, pasted.edits] && text(recovered, count) == "500",
                   "backup and restore retain every shared brush head")
        photo.edits = Edits()
        try reopened.save([photo])
        try expect(try reopened.load()[0].edits.masks == nil && text(file, count) == "500", "Reset removes the head and retains Undo data")
        for sql in ["UPDATE brush_nodes SET stroke=zeroblob(32) WHERE parent IS NULL", "DELETE FROM brush_nodes WHERE parent IS NULL"] {
            try run(recovered, sql)
            let broken = try archive.load()[0]
            guard let warning = broken.edits.masks?.maskWarning else { throw Failure("No warning for missing paint") }
            _ = try await engine.preview(broken, edge: 315)
            do { try await archive.backup(to: folder.appending(path: "Invalid.flowstate")); throw Failure("Copied invalid brush data") }
            catch let failure as Failure where failure.localizedDescription == warning {}
        }
        print("PASS missing or damaged paint leaves other edits visible and prevents an incomplete backup")
    }
}

extension Checks {
    @MainActor static func brushTiming() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = try Project.fixture(at: folder)
        let source = folder.appending(path: "60MP.jpg")
        let engine = Imaging(previews: folder)
        try fixture(at: source, stripes: true, width: 9504, height: 6336)
        var photo = try await engine.ingest(source)
        guard photo.width == 9504, photo.height == 6336 else { throw Failure("Unexpected timing fixture") }
        let first = try await engine.brush(photo, target: .new)
        try first.down(tip)
        try first.input(CGPoint(x: 100, y: 100), in: size)
        photo = try first.lift(in: library)
        let slider = MaskSlider.all.first { $0.name == "Exposure" }!
        photo.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: slider.id, -1.5), to: photo.edits.masks).record
        try library.save([photo])
        // Vary stroke depth and mask count independently. Duplicates
        // share the saved head but each contributes its own adjustment.
        let seed = photo
        for (strokes, masks) in [(1, 1), (5, 1), (20, 1), (1, 5), (1, 20)] {
            photo = seed
            for _ in 1..<masks {
                photo.edits.masks = try MaskSet.apply(.duplicate(mask: 0), to: photo.edits.masks).record
            }
            let brush = try await engine.brush(photo, target: .paint(0, 0))
            for i in 1..<strokes {
                try brush.down(tip)
                try brush.input(CGPoint(x: 100 + i, y: 100), in: size)
                try brush.lift(in: library)
            }
            for (index, (edge, follow)) in [(0, false), (2048, false), (0, true), (2048, true)].enumerated() {
                if (strokes > 1 || masks > 1) && (edge != 0 || follow) { continue }
                try brush.down(BrushTip(radius: 0.012, feather: 0.5, flow: 0.7, followEdges: follow))
                var times = [Double]()
                for i in 0..<85 {
                    let point = CGPoint(x: 100 + 8 * i, y: (follow ? 230 : 350) + i % 20)
                    let start = DispatchTime.now().uptimeNanoseconds
                    try autoreleasepool {
                        try brush.input(point, in: size, pressure: 0.9)
                        let frame = try brush.preview(edge: edge)
                        guard frame.width == (edge == 0 ? 9504 : edge) else { throw Failure("Wrong brush frame") }
                        if i >= 5 { times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
                    }
                }
                let start = DispatchTime.now().uptimeNanoseconds
                let saved = try brush.lift(in: library)
                let save = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                guard try library.load().first?.edits == saved.edits else { throw Failure("Brush did not save") }
                print("9504x6336 strokes=\(strokes + index) masks=\(masks) edge=\(edge) follow=\(follow) frames=\(times.count) p50_ms=\(times.sorted()[39]) p95_ms=\(times.sorted()[75]) save_ms=\(save)")
            }
        }
    }
}
