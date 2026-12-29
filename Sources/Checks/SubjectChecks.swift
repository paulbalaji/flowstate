import Foundation
@testable import Grain
import ImageIO
import Metal

extension Checks {
    @MainActor static func subjectChecks() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { print("SKIP Subject checks without Metal"); return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Subject.flowstate")
        let library = try Catalogue.project(file, cache: folder, create: true)
        let engine = Imaging(previews: folder)
        let source = folder.appending(path: "flat.jpg")
        try fixture(at: source, stripes: false)
        var photo = try await engine.ingest(source)
        try library.save([photo])
        let neutral = photo
        let exposure = MaskSlider.all.first { $0.name == "Exposure" }!.id
        let alpha: [Float] = [1, 0.5, 0, 1, 0.5, 0]
        func subject(_ base: MaskRecord?, _ mask: Int? = nil, _ combine: MaskCombine = .add) throws -> MaskRecord {
            try alpha.withUnsafeBufferPointer {
                try MaskSet.subject(base, mask: mask, combine: combine, width: 3, height: 2, pixels: $0, stride: 3).record
            }
        }
        photo.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure, -2), to: subject(nil)).record
        let count = "SELECT count(*) FROM brush_nodes WHERE kind=1"
        try run(file, "CREATE TRIGGER stop AFTER UPDATE ON photos WHEN (SELECT count(*) FROM brush_nodes WHERE kind=1)=1 BEGIN SELECT RAISE(ABORT,'stop'); END")
        let blocked = try Catalogue.project(file, cache: folder)
        do { try blocked.save([photo]); throw Failure("Expected the photo update to fail") }
        catch let error as Failure where error.localizedDescription == "stop" {
            print("PASS Subject save rolls back on photo failure")
        }
        try run(file, "DROP TRIGGER stop")
        let writable = try Catalogue.project(file, cache: folder)
        try expect(try text(file, count) == "0" && writable.load()[0].edits == neutral.edits, "no partial Subject save")
        try writable.save([photo])
        let originalFrame = try await engine.preview(photo, edge: 0)
        try await compareCanvas([(try await engine.canvas(photo, revision: 1), originalFrame)], clipping: false)
        let before = try codes(originalFrame)
        let left = 4 * (300 * 900 + 100), middle = left + 4 * 350, right = middle + 4 * 350
        try expect(before[left] < before[middle] && before[middle] < before[right], "Subject retains soft alpha")
        var pasted = neutral
        pasted.edits.apply(photo.edits, groups: [.masks])
        try expect(pasted.edits.masks == nil, "Paste never reuses another photo’s Subject pixels")

        var cut = photo
        cut.edits.masks = try subject(photo.edits.masks, 0, .subtract)
        let levels = try codes(await engine.preview(cut, edge: 0))
        try expect(levels[left] == levels[right] && levels[middle] < levels[left], "subtracting a soft Subject preserves partial coverage")
        let brush = try await engine.brush(photo, target: .append(0, .add))
        try brush.down(BrushTip(radius: 0.045, feather: 0, flow: 1))
        try brush.input(CGPoint(x: 800, y: 300), in: CGSize(width: 900, height: 600))
        let gpu = try brush.preview(edge: 0), fit = try brush.preview(edge: 315)
        photo = try brush.lift(in: writable)
        let reopened = try Catalogue.project(file, cache: folder)
        photo = try reopened.load()[0]
        let cpu = try await engine.preview(photo, edge: 0)
        try await compareCanvas([(gpu, cpu), (fit, try await engine.preview(photo, edge: 315))], clipping: false)
        try expect(try codes(cpu)[right] == before[left] && codes(cpu)[middle] == before[middle],
                   "brush over Subject reopens within one sRGB code of Metal at Fit and 100%")
        var copy = photo
        copy.virtualCopy = "copy"
        copy.edits.turns = 1
        copy.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 0)
        copy.edits.masks = try MaskSet.apply(.invert(mask: 0), to: copy.edits.masks).record
        try reopened.save([copy])
        let backup = folder.appending(path: "Backup.flowstate"), restored = folder.appending(path: "Restore.flowstate")
        try await reopened.backup(to: backup)
        try await Catalogue.restore(from: backup, to: restored)
        let archive = try Catalogue.project(restored, cache: folder)
        let restoredCopy = try archive.load()[1]
        let turned = try await engine.preview(restoredCopy, edge: 0)
        try await compareCanvas([(try await engine.canvas(restoredCopy, revision: 2), turned)], clipping: false)
        let pixels = try codes(turned)
        try expect(try text(restored, count) == "1" && restoredCopy.edits == copy.edits && turned.height == 720 && turned.width == 480 &&
                   pixels[4 * (30 * 480 + 60)] > pixels[4 * (680 * 480 + 60)], "one stored Subject follows crop, turn and inversion through backup")
        let upgraded = try Catalogue.project(backup, cache: folder, rendering: Rendering.current + 1)
        _ = try upgraded.loadUpdated()
        var snapshot = try upgraded.load()[1]
        guard let edits = snapshot.rendering?.earlier?.edits else { throw Failure("Missing earlier edits") }
        snapshot.edits = edits
        let earlier = try await engine.preview(snapshot, edge: 0)
        try expect(try text(backup, count) == "1" && codes(earlier) == pixels, "saved snapshot shares the same Subject")
        let export = folder.appending(path: "Copy.tif")
        try await engine.writeComparisonTIFF(restoredCopy, to: export)
        let tiff = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(export as CFURL, nil)!, 0, nil)!
        let previewLight = try light(turned, 80, 120), exportLight = try light(tiff, 80, 120)
        try expect(tiff.bitsPerComponent == 16 && tiff.width == turned.width && tiff.height == turned.height &&
                   zip(previewLight, exportLight).allSatisfy { abs($0 - $1) < 0.01 }, "Subject pixels export to cropped 16-bit TIFF")

        let independent = try await engine.brush(copy, target: .new)
        try independent.down(BrushTip(radius: 0.1, feather: 0, flow: 1))
        try independent.input(CGPoint(x: 240, y: 360), in: CGSize(width: 480, height: 720))
        var withBrush = try independent.lift(in: archive)
        withBrush.edits.masks = try MaskSet.apply(.slide(mask: 1, slider: exposure, -1), to: withBrush.edits.masks).record
        try archive.save([withBrush])
        var reference = withBrush
        reference.edits.masks = try MaskSet.apply(.delete(mask: 0), to: withBrush.edits.masks).record
        let expected = try codes(await engine.preview(reference, edge: 0))
        for sql in ["UPDATE brush_nodes SET stroke=zeroblob(length(stroke)) WHERE kind=1", "DELETE FROM brush_nodes WHERE kind=1"] {
            try run(restored, sql)
            let broken = try archive.load()[1]
            let actual = try codes(await engine.preview(broken, edge: 0))
            try expect(broken.edits.masks?.maskWarning != nil && actual == expected && actual[0] != actual[4 * (360 * 480 + 240)],
                       "a missing or damaged inverted Subject skips only its own layer")
        }
    }
}

extension Checks {
    @MainActor static func subjectFiles() async throws {
        let files = CommandLine.arguments.dropFirst(2)
        for (index, file) in files.enumerated() {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let engine = Imaging(previews: folder)
            let project = folder.appending(path: "Photo.flowstate")
            let library = try Catalogue.project(project, cache: folder, create: true)
            let url = URL(fileURLWithPath: file).standardizedFileURL
            var photo = try await engine.ingest(url)
            if index == 0 {
                do { _ = try await engine.subject(photo); throw Failure("Made a mask on the empty frame") }
                catch let error as Failure where error.localizedDescription == "No subject found." {}
                try expect(try library.load().isEmpty, "no edit on an empty scene")
                continue
            }
            let initial = try await engine.subject(photo)
            photo.edits.turns = 1
            photo.edits.framing = CropFraming(rect: [0.05, 0.05, 0.95, 0.95], angle: 0)
            photo.edits.exposure = -0.3
            let second = try await engine.subject(photo)
            let upright = try await engine.preview(photo, edge: 512, original: true)
            let frame = MaskFrame(photo, sideways: (upright.width > upright.height) != (photo.width > photo.height))
            guard let a = frame.paint(initial.record, mask: 0, edge: 512, colour: nil),
                  let b = frame.paint(second.record, mask: 0, edge: 512, colour: nil) else { throw Failure("Missing Subject overlay") }
            try expect(try codes(a) == codes(b), "\(photo.name) Subject ignores crop, turn and exposure")
            let exposure = MaskSlider.all.first { $0.name == "Exposure" }!.id
            let base = try codes(await engine.preview(photo, edge: 384))
            photo.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure, -2), to: initial.record).record
            let edited = try await engine.preview(photo, edge: 384)
            let expected = try codes(edited)
            var copy = photo
            copy.virtualCopy = "copy"
            try library.save([photo, copy])
            let backup = folder.appending(path: "Backup.flowstate")
            try await library.backup(to: backup)
            let reopened = try Catalogue.project(backup, cache: folder).load()[1]
            let actual = try codes(await engine.preview(reopened, edge: 384))
            let bytes = try text(backup, "SELECT length(stroke) FROM brush_nodes WHERE kind=1")
            try expect(actual == expected && actual != base, "\(photo.name) Subject survives save, backup and virtual copy (\(bytes) bytes)")
            let tiff = folder.appending(path: "Export.tif")
            try await engine.writeComparisonTIFF(reopened, to: tiff)
            guard let source = CGImageSourceCreateWithURL(tiff as CFURL, nil),
                  let result = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("Export failed") }
            let reference = try light(edited, 96, 96), output = try light(result, 96, 96)
            let mean = zip(reference, output).reduce(0.0) { $0 + abs($1.0 - $1.1) } / Double(output.count)
            try expect(result.bitsPerComponent == 16 && mean < 0.01, "\(photo.name) TIFF \(result.width)x\(result.height)")
        }
    }
}
