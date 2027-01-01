import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
@testable import Grain
import GrainZig

// Noise changes the camera frame itself, and Fit, 100%, Grid, a brush and export
// each keep something made from that frame. After every step what they show has to
// be what a viewer that never saw another step shows.
extension Checks {
    /// Light is metered in cells of 8 pixels, cleaning needs 40 and noise is measured in patches of 34. A crop or
    /// a small file can have less. So every edge up to 40 is held, left alone and exported once, and no two may differ.
    static func smallNoiseChecks(_ root: URL) async throws {
        struct Small { let width, height: Int; let cropped, known: Bool }
        var sizes = [Small]()
        for edge in 1...40 {
            // The cut-offs depend on the shorter edge. Rotate the shapes and alternate which file supplies a profile.
            let shapes = [(edge, 97), (97, edge), (edge, edge)]
            for cropped in [false, true] {
                let (width, height) = shapes[(edge + (cropped ? 1 : 0)) % shapes.count]
                sizes.append(Small(width: width, height: height, cropped: cropped, known: edge.isMultiple(of: 2) == cropped))
            }
        }
        sizes.append(Small(width: 40, height: 40, cropped: false, known: true))
        // Fit makes these smaller. Straddle the metering, measurement and cleaning cut-offs in both directions.
        for edge in [1, 2, 7, 8, 33, 34, 39, 40] {
            for (width, height) in [(edge, 2999), (2999, edge)] { sizes.append(Small(width: width, height: height, cropped: false, known: false)) }
        }
        let all = sizes, lanes = 8
        @Sendable func off(_ a: [UInt8], _ b: [UInt8]) -> Int { a.count == b.count ? zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) } : 255 }
        let wrong = try await withThrowingTaskGroup(of: [String].self) { group in
            for lane in 0..<lanes { group.addTask {
                let files = FileManager.default, folder = root.appending(path: "Small \(lane)"), previews = folder.appending(path: "Previews")
                try files.createDirectory(at: previews, withIntermediateDirectories: true)
                let app = Imaging(previews: previews)
                var wrong = [String]()
                for i in stride(from: lane, to: all.count, by: lanes) {
                    let size = all[i], name = "\(size.width) x \(size.height)\(size.cropped ? " of a larger sensor" : "")\(size.known ? " with a noise profile" : "")"
                    let url = folder.appending(path: "\(i).dng")
                    try syntheticDNG(model: "Small", at: url, width: size.cropped ? 128 : size.width, height: size.cropped ? 128 : size.height,
                                     crop: size.cropped ? (size.width, size.height) : nil, noise: size.known ? (1e-4, 1e-6) : nil, grain: 600)
                    guard var photo = try? await app.ingest(url) else {
                        // No camera leaves a single row or column.
                        if size.cropped || min(size.width, size.height) > 1 { wrong.append("\(name) doesn't open") }
                        continue
                    }
                    photo.edits.finishing = photo.edits.finishing ?? FinishingEdits()
                    func drag(_ noise: Double, _ chroma: Double) async throws -> CanvasFrame {
                        photo.edits.finishing?.luminance = noise
                        photo.edits.finishing?.chroma = chroma
                        return try await app.canvas(photo, revision: 0, scrubbing: true)
                    }
                    _ = try await drag(50, 25)
                    let first = try await pixels(drag(50, 45)), held = try await drag(80, 70)
                    let rest = try await app.canvas(photo, revision: 0)
                    let settled = try await pixels(app.settledCanvas(photo, over: rest, main: true) ?? rest)
                    let moved = off(try await pixels(held), settled)
                    // Hard edges in Fit of a longer photo move after any drag, without Noise too.
                    if max(size.width, size.height) < 2048, moved > 3 { wrong.append("\(name) moves by \(moved) after a drag") }
                    if size.cropped, first == settled { wrong.append("\(name) never changes") }
                    let file = try await app.exportFrame(photo, edge: 2048, format: .RGBA16, outputSpace: Imaging.proPhotoSpace() ?? Imaging.rgb).image
                    let exported = off(try await pixels(CanvasFrame(renderer: held.renderer, context: held.context, image: CIImage(cgImage: file))), settled)
                    if exported > 1 { wrong.append("\(name) is off by \(exported) in the file") }
                    await app.engine.retainOnly(nil)
                    try files.removeItem(at: url)
                }
                return wrong
            } }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        try expect(wrong.isEmpty, "all \(all.count) photos with an edge from 1 to 40 pixels look the same held, at rest and exported with Noise\(wrong.isEmpty ? "" : ": \(wrong.count) don't, like " + wrong.prefix(5).joined(separator: ", "))")
    }

    // Public Fotopolis Q3 at ISO 100,000, opcode 4 only. Hash the same
    // 64 × 64 lamp crop with constant repair alone as the reference.
    private static func checkQ3Noise(_ original: Photo, engine: Imaging) async throws {
        guard original.digest == "9d446623824dc6719e349d72d67bbce572ca00bdc4a588835dc10f99e088acab" else { return }
        var options = ExportOptions()
        options.format = .tiff
        options.space = .proPhoto
        options.longEdge = 0
        for (level, digest) in [
            (0, "4a52095c5c523cdc1f54fc44ccafbe707275d7f3a4fb025cc990b2c8987b9f53"),
            (50, "3361accf78cbcab07e97ce66a94beff80f20b2b48db4b18b6468733387d8ae02")
        ] {
            var photo = original
            photo.edits.finishing?.luminance = Double(level)
            let image = try await engine.exportPreview(photo, options: options)
            guard image.width == 9520, image.height == 6336, image.bitsPerPixel == 64,
                  let data = image.dataProvider?.data else { throw Failure("Missing Q3 export") }
            var crop = Data()
            let pixels = data as Data
            for y in 1920..<1984 {
                let start = y * image.bytesPerRow + 7976 * 8
                crop.append(pixels[start..<start + 64 * 8])
            }
            try expect(PreviewKey.hex(SHA256.hash(data: crop)) == digest, "Q3 clipped zeros preserve the lamp at Noise \(level)")
        }
    }

    static func cameraNoiseChecks(_ root: URL) async throws {
        let files = FileManager.default, folder = root.appending(path: "Noise " + UUID().uuidString)
        let drive = folder.appending(path: "Drive"), source = drive.appending(path: "noise.dng")
        try files.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try noisyDNG.write(to: source)
        func start(_ memory: UInt64 = 24 << 30) throws -> Imaging {
            let previews = folder.appending(path: UUID().uuidString)
            try files.createDirectory(at: previews, withIntermediateDirectories: false)
            return Imaging(previews: previews, memory: memory)
        }
        if let path = ProcessInfo.processInfo.environment["Q3_NOISY_DNG"] {
            let camera = try start()
            try await checkQ3Noise(camera.ingest(URL(fileURLWithPath: path)), engine: camera)
        }
        let app = try start()
        let batch = try await ImportBatch(engine: app, destination: nil, photographer: "", library: [])
        guard let listed = try await batch.list([source]).first else { throw Failure("Add lists no photo") }
        let photo = try await app.reference(listed)
        await app.finishAdding()

        guard let slider = MaskSlider.all.first(where: { $0.name == "Noise" }) else { throw Failure("No Noise in masks") }
        func set(_ noise: Double, chroma: Double = 25, _ masks: [(from: Double, to: Double, noise: Double)] = []) -> Photo {
            var next = photo
            next.edits.finishing = next.edits.finishing ?? FinishingEdits()
            next.edits.finishing?.luminance = noise
            next.edits.finishing?.chroma = chroma
            next.edits.finishing?.sharpen = 60
            guard !masks.isEmpty else { return next }
            let list = masks.enumerated().map { index, mask in
                #"{"id":"m\#(index)","edits":{"noise":\#(mask.noise)},"components":[{"id":"a","shape":{"linear":{"start":[\#(mask.from),0.5],"end":[\#(mask.to),0.5]}}}]}"#
            }
            next.edits.masks = MaskRecord(json: #"{"version":1,"masks":[\#(list.joined(separator: ","))]}"#)
            return next
        }
        var turned = set(15, [(0.4, 0.6, 50)])
        turned.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 7)
        let steps: [(String, Photo)] = [
            ("no Noise", set(0)), ("the first step", set(40)), ("a mask", set(40, [(0.4, 0.5, 50)])),
            ("a moved mask", set(40, [(0.42, 0.52, 50)])), ("a second mask that takes Noise away", set(40, [(0.42, 0.52, 50), (0.45, 0.6, -80)])),
            ("moving that one", set(40, [(0.42, 0.52, 50), (0.35, 0.5, -80)])), ("Colour Noise", set(40, chroma: 60, [(0.42, 0.52, 50), (0.35, 0.5, -80)])),
            ("Undo", set(40)), ("a mask alone", set(0, [(0.4, 0.5, 70)])), ("Reset", set(0)), ("Redo", set(75)),
            ("Noise 1", set(1)), ("Noise 15", set(15)), ("a hard mask edge", set(15, [(0.4999, 0.5001, 60)])),
            ("a turned crop", turned)
        ]
        // Where the masks end, and far from the edges of the photo.
        let rect = CGRect(x: 2500, y: 1500, width: 480, height: 320)
        func far(_ a: [UInt8], _ b: [UInt8]) -> (most: Int, mean: Double) {
            var most = 0, sum = 0
            for (x, y) in zip(a, b) { let d = abs(Int(x) - Int(y)); most = max(most, d); sum += d }
            return (a.count == b.count ? most : 255, Double(sum) / Double(max(1, a.count)))
        }
        let live = try start()
        var before: [UInt8]?
        var fit = try await live.canvas(steps[0].1, revision: 0)
        try await live.prepareOriginal(steps[0].1, rect: rect)
        for (name, photo) in steps {
            let fresh = try start()
            // Fit while the pointer is down, then at rest.
            fit = try await live.canvas(photo, revision: 0, scrubbing: true)
            let first = try await fresh.canvas(photo, revision: 0, scrubbing: true)
            let drag = far(try await pixels(fit), try await pixels(first))
            // The profile corrects reduced pixels for the spread of the whole photo's
            // noise. A drag knows it without the masks. At rest it is measured.
            try expect(drag.most <= (photo.edits.masks == nil ? 3 : 12) && drag.mean < (photo.edits.masks == nil ? 0.1 : 2), "Fit follows \(name) during a drag (\(drag))")
            // The filter after the profile must not run again on the same frame.
            guard let reduced = live.engine.frame(photo) else { throw Failure("No camera frame with \(name)") }
            let plain = try CanvasFrame(renderer: fit.renderer, context: fit.context, image: CIImage(cgImage: live.develop(reduced, edits: photo.edits, edge: 2048)))
            let once = far(try await pixels(plain), try await pixels(fit))
            try expect(once.most <= 2, "Fit reduces noise once with \(name) (\(once))")
            guard let settled = try await live.settledCanvas(photo, over: fit, main: true),
                  let expected = try await fresh.settledCanvas(photo, over: first, main: true) else { throw Failure("Missing settled Fit") }
            let rest = try await pixels(settled)
            try expect(try await rest == pixels(expected), "Fit at rest shows \(name)")
            if let before { try expect(before != rest, "\(name) changes Fit") }
            before = rest
            let small = try await fresh.exportFrame(photo, edge: 2048, format: .RGBA16, outputSpace: Imaging.proPhotoSpace() ?? Imaging.rgb).image
            let scaled = far(try await pixels(CanvasFrame(renderer: fit.renderer, context: fit.context, image: CIImage(cgImage: small))), rest)
            try expect(scaled.most <= 1, "a file of 2048 pixels matches Fit with \(name) (\(scaled))")

            // 100% during the drag, at rest and in the exported file.
            guard let section = try await live.engine.dragDetail(photo, rect: rect, over: fit) else { throw Failure("100% stopped at \(name)") }
            guard let shown = try await live.detail(photo, rect: rect), let again = try await fresh.detail(photo, rect: rect) else {
                throw Failure("Missing 100%")
            }
            let native = try await pixels(shown)
            try expect(try await native == pixels(again), "100% at rest shows \(name)")
            let moving = far(try await pixels(section), native)
            try expect(moving.most <= 1, "100% follows \(name) during a drag (\(moving))")
            guard let whole = try await fresh.exportFrame(photo, edge: 0, format: .RGBA16, outputSpace: Imaging.proPhotoSpace() ?? Imaging.rgb).image
                .cropping(to: rect) else { throw Failure("Missing export") }
            let file = try CanvasFrame(renderer: fit.renderer, context: fit.context, image: CIImage(cgImage: whole))
            let export = far(try await pixels(file), native)
            try expect(export.most <= 1, "the exported file has \(name) (\(export))")
        }

        // Copies next to each other share the original, not each other's Noise.
        var copies = [set(0), set(60), set(60, [(0.4, 0.5, 40)]), set(60, [(0.4, 0.5, 40)]), set(0)]
        for i in copies.indices.dropFirst() {
            var copy = photo.copyVersion()
            copy.edits = copies[i].edits
            copies[i] = copy
        }
        func export(_ photos: [Photo], _ name: String) async throws -> [Data] {
            let target = folder.appending(path: name), engine = try start()
            try files.createDirectory(at: target, withIntermediateDirectories: false)
            let reports = try await engine.export(engine.prepareExport(photos, project: copies, folder: target, options: ExportOptions()))
            return try reports.map { report in
                guard let file = report.written.first else { throw Failure("No file from \(name)") }
                return try Data(contentsOf: file)
            }
        }
        var single = [Data]()
        for (index, copy) in copies.enumerated() { single += try await export([copy], "Alone \(index)") }
        let together = try await export(copies, "Together"), reversed = try await export(copies.reversed(), "Reversed")
        try expect(together == single && reversed == single.reversed(),
                   "copies with and without Noise export the same together, in either order, and one by one")
        try expect(Set(single).count == 3, "copies with other Noise are other files")

        // Texture and Clarity read the finished frame. Noise keeps moving under them,
        // and Clarity reads the whole photo again at rest.
        for (name, most, change) in [("Texture", 1, { $0.basic?.texture = 50 }), ("Clarity", 12, { $0.basic?.clarity = 40 })] as [(String, Int, (inout Edits) -> Void)] {
            let viewer = try start()
            var photo = set(40)
            photo.edits.basic = photo.edits.basic ?? BasicEdits()
            change(&photo.edits)
            let fit = try await viewer.canvas(photo, revision: 0)
            try await viewer.prepareOriginal(photo, rect: rect)
            await viewer.engine.prepareGuides(photo, rect: rect, scene: true)
            guard let still = try await viewer.engine.dragDetail(photo, rect: rect, over: fit) else { throw Failure("Missing 100% with \(name)") }
            for noise in [70.0, 0, 40] {
                photo.edits.finishing?.luminance = noise
                guard let section = try await viewer.engine.dragDetail(photo, rect: rect, over: fit) else { throw Failure("100% stopped under \(name)") }
                let fresh = try start()
                _ = try await fresh.canvas(photo, revision: 0)
                try await fresh.prepareOriginal(photo, rect: rect)
                guard let expected = try await fresh.detail(photo, rect: rect) else { throw Failure("Missing 100% with \(name)") }
                let shown = try await pixels(section), off = far(shown, try await pixels(expected))
                try expect(off.most <= most && off.mean < 2.5, "100% follows Noise \(Int(noise)) under \(name) (\(off))")
                try expect(try await (shown == pixels(still)) == (noise == 40), "Noise \(Int(noise)) changes 100% under \(name)")
            }
        }

        // At ISO 6400 this camera needs no finer Fit. A drag of Noise draws between three stages,
        // so with Noise the picture at rest is made anew, whether the photo was dragged or just opened.
        var data = try noisyDNG
        while let iso = data.range(of: Data([0x27, 0x88, 3, 0, 1, 0, 0, 0, 0x00, 0x64])) { data.replaceSubrange(iso.upperBound - 1..<iso.upperBound, with: [0x19]) }
        let low = drive.appending(path: "quiet.dng")
        try data.write(to: low)
        var quiet = try await start().ingest(low)
        quiet.edits.finishing = quiet.edits.finishing ?? FinishingEdits()
        quiet.edits.finishing?.luminance = 40
        let moving = try start(), other = try start(), dragged = try await moving.canvas(quiet, revision: 0, scrubbing: true)
        _ = try await other.canvas(quiet, revision: 0)
        guard moving.needsFit(quiet, canvas: true) else { throw Failure("Fit stays on the picture from the drag of Noise") }
        guard other.needsFit(quiet, canvas: true) else { throw Failure("Fit of a photo opened with Noise isn't the one after a drag") }
        guard let rest = try await moving.settledCanvas(quiet, over: dragged, main: true),
              let exact = try await other.settledCanvas(quiet, over: other.canvas(quiet, revision: 0), main: true) else { throw Failure("Missing Fit at rest") }
        try expect(try await pixels(rest) == pixels(exact), "Fit after a drag of Noise at low ISO is the exact picture")

        // At this ISO Grid may save its first draw. Another copy's reduction can
        // supply a plain frame, never one with different Noise already mixed in.
        func tile(_ copy: Photo, after sibling: Photo?) async throws -> ([UInt8], [UInt8]) {
            let viewer = try start()
            if let sibling {
                guard try await viewer.prepareEngine(sibling) == .ready, viewer.hasEngineFrame(sibling) else { throw Failure("No RAW for the first copy") }
            }
            var grid = try await viewer.thumbnail(copy)
            if !grid.settled, viewer.needsFit(copy) {
                guard let settled = try await viewer.settledThumbnail(copy, after: grid) else { throw Failure("No finished Grid picture") }
                grid = settled
            }
            let strip = try await viewer.thumbnail(copy)
            guard try bytes(of: strip.image) == bytes(of: grid.image) else { throw Failure("The filmstrip shows different Noise from Grid") }
            await viewer.tilesSaved()
            let reopened = try await Imaging(previews: viewer.previews).thumbnail(copy)
            guard reopened.finish == .saved else { throw Failure("The copy has no saved Grid picture") }
            return try (bytes(of: grid.image), bytes(of: reopened.image))
        }
        for (from, to, mask) in [(100, 0, false), (0, 100, false), (100, 40, false), (40, 40, true)] {
            var first = quiet
            first.edits.finishing?.luminance = Double(from)
            if mask { first.edits.masks = set(40, [(0.4, 0.5, 50)]).edits.masks }
            var copy = quiet.copyVersion()
            copy.edits.exposure = 1
            copy.edits.finishing?.luminance = Double(to)
            let warm = try await tile(copy, after: first), cold = try await tile(copy, after: nil)
            let change = "Noise \(to) after \(from) with mask \(mask)"
            try expect(warm.0 == cold.0, "Grid and filmstrip show \(change)")
            try expect(warm.1 == cold.1, "The saved copy shows \(change)")
        }

        // A held Colour Noise slider makes the stages of Noise anew on every step. Each step is the
        // same picture, whatever came before it.
        let holding = try start()
        for (name, photo) in [("Colour Noise", set(40, chroma: 45)), ("more of it", set(40, chroma: 70)), ("Noise after it", set(70, chroma: 70)), ("Noise back", set(40, chroma: 70)),
                              ("a mask", set(40, chroma: 45, [(0.4, 0.5, 50)])), ("Undo", set(40, chroma: 45)), ("another photo", quiet), ("the first photo again", set(40, chroma: 60))] {
            let shown = try await pixels(holding.canvas(photo, revision: 0, scrubbing: true))
            try expect(holding.engine.ready(photo)?.staged == true, "a drag holds the stages of Noise with \(name)")
            try expect(try await shown == pixels(start().canvas(photo, revision: 0, scrubbing: true)), "a held slider shows \(name)")
        }

        // A tile may show the filter after the profile first. Develop must not take that frame over.
        let grid = try start(), edited = set(60)
        let quick = try await grid.thumbnail(edited)
        try expect(!quick.settled && grid.needsFit(edited), "a tile's first picture with Noise isn't its last")
        guard let tile = try await grid.settledThumbnail(edited, after: quick),
              let own = try await start().settledThumbnail(edited, after: quick) else { throw Failure("Missing tile") }
        try expect(try far(bytes(of: tile.image), bytes(of: own.image)).most == 0, "a tile settles on the picture with Noise")
        let opened = try await grid.canvas(edited, revision: 0), alone = try await start().canvas(edited, revision: 0)
        let gap = far(try await pixels(opened), try await pixels(alone))
        try expect(gap.most <= 1, "Develop never opens with a tile's first frame (\(gap))")
        // After a wait for its turn a tile has no time left for the first picture.
        let late = try start(), straight = try await late.thumbnail(edited, settle: .now)
        try expect(try straight.settled && bytes(of: straight.image) == bytes(of: own.image) && late.canEdit(edited, issue: nil),
                   "a tile that starts with the finished picture has Noise")

        // A painted mask with Noise needs a new camera frame for every dab.
        let paint = try start(), size = CGSize(width: 900, height: 600)
        var brushed = set(20)
        brushed.edits.masks = try paintedMask(brushed, follow: false)
        brushed.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: slider.id, 60), to: brushed.edits.masks).record
        let session = try await paint.brush(brushed, target: .paint(0, 0))
        try session.down(BrushTip(radius: 0.08, feather: 0.3, flow: 1))
        for x in [450.0, 600] {
            try session.input(CGPoint(x: x, y: 300), in: size)
            _ = try session.preview(edge: 2048)
        }
        let held = try session.preview(edge: 2048)
        brushed = try session.lift()
        let lifted = try await start().canvas(brushed, revision: 0)
        try expect(try await pixels(held) == pixels(lifted), "paint with Noise stays put after lifting")
        for noise in [30.0, -20, 60] {
            brushed.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: slider.id, noise), to: brushed.edits.masks).record
            let shown = try await paint.canvas(brushed, revision: 0), fresh = try await start().canvas(brushed, revision: 0)
            try expect(try await pixels(shown) == pixels(fresh), "a painted mask follows its Noise to \(Int(noise))")
        }

        // A step that fails says nothing about the original. Undo and the slider go on.
        let failing = try start(), barred = try start()
        for viewer in [failing, barred] { _ = try await viewer.canvas(set(0), revision: 0) }
        guard let json = brushed.edits.masks?.json else { throw Failure("No painted mask") }
        var lost = brushed
        lost.edits.masks = MaskRecord(json: json)
        guard case .failed = try await failing.prepareEngine(lost), (try? await failing.canvas(lost, revision: 0)) == nil else { throw Failure("Noise in a mask without its paint succeeds") }
        try expect(failing.canEdit(lost, issue: nil) && failing.canEdit(set(0), issue: nil), "a failed step of Noise never locks the photo")
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
        guard case .failed = try await barred.prepareEngine(set(50)), (try? await barred.canvas(set(50), revision: 0)) == nil else { throw Failure("An original nobody may read can be cleaned") }
        try expect(barred.canEdit(set(0), issue: nil), "Undo unlocks a photo whose original could not be read")
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)

        // The first step needs the original. Without it nothing may pass for the edit.
        let ready = try start(), cold = try start(), open = try start(), closed = try start()
        for viewer in [ready, cold] { _ = try await viewer.canvas(set(0), revision: 0) }
        _ = try await ready.canvas(set(30), revision: 0, scrubbing: true)
        // Opened with Noise. One still has the original in memory, the other only the reduced picture.
        let fifty = try await pixels(open.canvas(set(50), revision: 0))
        try expect(try await fifty == pixels(closed.canvas(set(50), revision: 0)), "the same photo opens the same")
        await closed.engine.retainOnly(nil)
        var online = [Double: [UInt8]]()
        for noise in [1.0, 100, 0] { online[noise] = try await pixels(start().canvas(set(noise), revision: 0)) }
        let away = folder.appending(path: "away.dng")
        try files.moveItem(at: source, to: away)
        let offline = try await ready.canvas(set(50), revision: 0, scrubbing: true)
        try expect(offline.source == .rendered && !cold.hasEngineFrame(set(50)), "Noise keeps moving after the drive is gone once it has started")
        for noise in [1.0, 100, 0] {
            let shown = try await open.canvas(set(noise), revision: 0), drawn = try await pixels(shown)
            try expect(shown.source == .rendered && drawn == online[noise], "an open photo shows Noise \(Int(noise)) after the drive is gone")
            let kept = try await closed.canvas(set(noise), revision: 0), stays = try await pixels(kept)
            try expect(kept.source == .earlierNoise && stays == fifty, "nothing in memory without Noise, so the photo stays at 50 and says so")
        }
        // With only its sibling's reduction available the copy can show earlier Noise
        // in Develop. Grid must not keep that picture as the copy's finished tile.
        let copy = set(0).copyVersion()
        let temporary = try await closed.canvas(copy, revision: 0)
        guard temporary.source == .earlierNoise, try await pixels(temporary) == fifty,
              let file = try closed.file(closed.gridKey(copy)) else { throw Failure("Missing offline stand-in for the copy") }
        let offlineTile = try? await closed.thumbnail(copy)
        await closed.tilesSaved()
        try expect(offlineTile?.settled != true && !Imaging.exists(file), "Grid never saves another copy's Noise while the drive is away")
        let missing = try await cold.canvas(set(50), revision: 0), other100 = try await cold.canvas(set(100), revision: 0)
        try expect(missing.source == .approximateNoise && missing.nativeSize != nil, "without its original the photo stays, but never as finished")
        try expect(try await pixels(missing) != pixels(other100), "an approximate Noise still moves with its slider")
        try expect(try await cold.engine.dragDetail(set(50), rect: rect, over: missing) == nil, "100% waits for the original too")
        guard case .offline = try await cold.prepareEngine(set(50)) else { throw Failure("A missing original isn't reported") }
        try files.moveItem(at: away, to: source)
        let back = try await cold.canvas(set(50), revision: 1)
        try expect(back.source == .rendered, "the photo is finished once its original is back")
    }

    private static func bytes(of image: CGImage) throws -> [UInt8] {
        guard let data = image.dataProvider?.data else { throw Failure("Missing pixels") }
        return [UInt8](data as Data)
    }
}
