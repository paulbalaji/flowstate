import CoreGraphics
import Foundation
import Grain
import GrainZig

extension Checks {
    /// What this process has in use, as Activity Monitor shows it.
    static func megabytes() throws -> Double {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { throw Failure("Cannot measure memory use") }
        return Double(info.ri_phys_footprint) / 1e6
    }

    /// Grid draws edits one after another without leaving its loop, so what one picture needed has to go before the next.
    static func gridMemoryChecks() async throws {
        guard sg_metal_warm() else { print("SKIP Grid memory without Metal"); return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), source = folder.appending(path: "wide.dng")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try syntheticDNG(model: "Wide", at: source, width: 3072, height: 2048)
        let engine = Imaging(previews: folder, alone: { true }), photo = try await engine.ingest(source)
        var early = 0.0
        for i in 1...30 {
            var edited = photo.copyVersion()
            edited.edits.exposure = Double(i) / 100
            guard try await engine.thumbnail(edited).source == .rendered else { throw Failure("Grid did not draw the edit") }
            if i == 5 { early = try megabytes() }
        }
        let more = try megabytes() - early
        try expect(more < 150, "25 more edits in Grid leave \(Int(more)) MB behind, at most 150")
    }

    /// Grid saves the finished picture of an edited photo. The next start shows it without the original.
    static func savedTileChecks(_ root: URL) async throws {
        let files = FileManager.default
        for name in ["tile.dng", "tile.jpg"] {
            let folder = root.appending(path: "Tiles " + UUID().uuidString), drive = folder.appending(path: "Drive")
            try files.createDirectory(at: drive, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: folder) }
            let source = drive.appending(path: name), away = folder.appending(path: "Away")
            if name.hasSuffix("dng") { try noisyDNG.write(to: source) } else { try fixture(at: source, stripes: true) }
            let library = try Project.open(folder.appending(path: "Tiles.flowstate"), cache: folder, create: true), previews = library.previews
            func start() -> Imaging { Imaging(previews: previews, alone: { true }) }
            var app = start()
            let batch = try await ImportBatch(engine: app, destination: nil, photographer: "", library: [])
            guard let listed = try await batch.list([source]).first else { throw Failure("Add lists no photo") }
            let added = try await app.reference(listed)
            await app.finishAdding()
            try await app.saveLoupe(added)
            let twin = added.copyVersion()
            func edited(_ exposure: Double, copy: Bool = false) -> Photo {
                var photo = copy ? twin : added
                photo.edits.exposure = exposure
                return photo
            }
            func all() throws -> Set<String> { try Set(files.contentsOfDirectory(atPath: previews.path)) }
            func tiles() throws -> Set<String> { try all().filter { $0.contains(".grid_edits_") } }
            // What Grid does with a tile that stays on screen.
            func show(_ photo: Photo) async throws -> Imaging.Preview {
                var tile = try await app.thumbnail(photo)
                if !tile.settled, app.needsFit(photo), let settled = try await app.settledThumbnail(photo, after: tile) { tile = settled }
                await app.tilesSaved()
                return tile
            }

            let plain = try app.projectPicture([added])?.key
            let quick = try await app.thumbnail(edited(0.5))
            await app.tilesSaved()
            if app.needsFit(added) {
                try expect(try !quick.settled && tiles().isEmpty, "Grid never saves the quick picture of \(name)")
            }
            let drawn = try await show(edited(0.5)), first = try tiles()
            try expect(drawn.settled && first.count == 1, "Grid saves its finished picture of \(name)")
            try expect(try await app.thumbnail(edited(0.5)).settled, "a finished \(name) isn't drawn again when you scroll back")
            let preset = try app.projectPicture([edited(0.5)])?.key
            try expect(preset != nil && preset != plain, "the project's picture shows the edits of \(name) once Grid has")

            // The next start, with the drive away.
            try files.moveItem(at: drive, to: away)
            app = start()
            let shown = try await app.thumbnail(edited(0.5)), distance = try codes(drawn.image, shown.image)
            // Noise and coloured stripes, the hardest things for a JPEG. Real photos are about 2 away.
            try expect(shown.settled && shown.source == .rendered && distance < 4, "the next start shows the saved picture of \(name), \(distance) of 255 from the one drawn")
            if app.needsFit(added) { try expect(try distance < codes(quick.image, shown.image), "the saved picture of \(name) is the finished one") }
            let offline = try await app.thumbnail(edited(0.75))
            await app.tilesSaved()
            if added.isRaw {
                try expect(offline.outdated, "a new edit of \(name) is marked out of date while its drive is away")
                try expect(try tiles() == first, "Grid never saves what stands in for \(name) while its drive is away")
            }
            try files.moveItem(at: away, to: drive)

            // An edit replaces the picture this session drew, never one from an earlier session.
            app = start()
            for file in try tiles().subtracting(first) { try files.removeItem(at: previews.appending(path: file)) }
            _ = try await show(edited(0.5))
            _ = try await show(edited(1))
            let second = try tiles().subtracting(first)
            try expect(try second.count == 1 && tiles().isSuperset(of: first), "an edit of \(name) keeps the picture from an earlier session")
            _ = try await app.thumbnail(edited(1, copy: true))
            await app.tilesSaved()
            _ = try await show(edited(1.5))
            let third = try tiles().subtracting(first).subtracting(second)
            try expect(try third.count == 1 && tiles().isSuperset(of: second), "a virtual copy of \(name) keeps its picture")
            _ = try await show(edited(1.5, copy: true))
            try expect(try tiles() == first.union(third), "an edit of \(name) replaces the picture before it")
            if added.isRaw {
                try expect([edited(1.5), added].allSatisfy { app.engineProxy($0).map { files.fileExists(atPath: $0.path) } == true }, "a finished picture never replaces the RAW picture it was drawn from")
            }
            _ = try await show(edited(1))
            try expect(try tiles() == first.union(second).union(third), "Undo saves the earlier picture of \(name) again")

            // Try asks for looks nobody has applied.
            let kept = try all()
            _ = try await app.trialPreview(edited(2))
            _ = try await app.trialRender(edited(2))
            await app.tilesSaved()
            try expect(try all() == kept, "Try saves nothing for \(name)")

            // A changed original, a name that can't be written and a folder that is gone.
            app = start()
            if added.isRaw {
                let original = try Data(contentsOf: source)
                try (original + [0]).write(to: source)
                _ = try? await show(edited(2.5))
                try expect(try all() == kept, "a changed \(name) saves nothing")
                try original.write(to: source)
                app = start()
            }
            let others = try tiles()
            _ = try await show(edited(3))
            guard let blocked = try tiles().subtracting(others).first.map({ previews.appending(path: $0) }) else { throw Failure("No saved tile") }
            try files.removeItem(at: blocked)
            app = start()
            try files.createDirectory(at: blocked, withIntermediateDirectories: false)
            try expect(try await show(edited(3)).settled, "Grid shows \(name) if its picture can't be saved")
            try files.removeItem(at: previews)
            try expect(try await show(edited(3.5)).settled && !files.fileExists(atPath: previews.path), "Grid shows \(name) without a folder for previews")
        }
        try await brushedTileCheck(root)
        try await quietTileCheck(root)
    }

    /// At ISO 6400 this camera needs no finer picture, but only its original says so.
    private static func quietTileCheck(_ root: URL) async throws {
        let files = FileManager.default, folder = root.appending(path: "Tiles " + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let source = folder.appending(path: "quiet.dng")
        var data = try noisyDNG
        // Every directory with an ISO.
        while let iso = data.range(of: Data([0x27, 0x88, 3, 0, 1, 0, 0, 0, 0x00, 0x64])) { data.replaceSubrange(iso.upperBound - 1..<iso.upperBound, with: [0x19]) }
        try data.write(to: source)
        let viewer = Imaging(previews: folder)
        var photo = try await viewer.ingest(source)
        try expect(try await viewer.prepareEngine(photo) == .ready && !viewer.needsFit(photo), "The quiet DNG uses the ordinary RAW preview")
        try await checkRAWWhites(photo, engine: viewer, folder: folder)

        photo.edits.exposure = 0.5
        // The first start saves the larger picture. The next one has it, but no tile.
        let before = Imaging(previews: folder)
        _ = try await before.thumbnail(photo)
        await before.tilesSaved()
        for name in try files.contentsOfDirectory(atPath: folder.path) where name.contains(".grid_edits_") { try files.removeItem(at: folder.appending(path: name)) }
        let app = Imaging(previews: folder), quick = try await app.thumbnail(photo)
        try expect(photo.cameraSettings.iso == 6400 && !quick.settled && app.needsFit(photo), "Grid can't tell from the ISO whether a photo is finished")
        let finished = try await app.settledThumbnail(photo, after: quick)
        await app.tilesSaved()
        try expect(try finished?.settled == true && files.contentsOfDirectory(atPath: folder.path).contains { $0.contains(".grid_edits_") },
                   "Grid saves a photo that its original calls finished")
        try files.removeItem(at: source)
        try expect(try await Imaging(previews: folder).thumbnail(photo).settled, "and doesn't open that original at the next start")
    }

    /// Only the original can show a brush. Its picture has to be there when the drive isn't.
    private static func brushedTileCheck(_ root: URL) async throws {
        let files = FileManager.default, folder = root.appending(path: "Tiles " + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let source = folder.appending(path: "brushed.jpg")
        try fixture(at: source, stripes: true)
        let library = try Project.open(folder.appending(path: "Tiles.flowstate"), cache: folder, create: true)
        let app = Imaging(previews: library.previews, alone: { true })
        var photo = try await app.ingest(source)
        try library.save([photo])
        let brush = try await app.brush(photo, target: .new)
        try brush.down(BrushTip(radius: 0.2, feather: 0.5, flow: 1))
        try brush.input(CGPoint(x: 30, y: 30), in: CGSize(width: 90, height: 60))
        photo = try brush.lift()
        let exposure = MaskSlider.all.first { $0.name == "Exposure" }!
        photo.edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, -3), to: photo.edits.masks).record
        try library.save([photo])
        let plain = try await app.thumbnail(app.ingest(source)), drawn = try await app.preview(photo, edge: 640)

        // Two projects share the same previews. The one missing its paint opens first.
        let file = folder.appending(path: "Damaged.flowstate")
        let damaged = try Project.open(file, cache: folder, create: true)
        try damaged.save([photo])
        try run(file, "DELETE FROM brush_nodes")
        guard let broken = try damaged.load().first, broken.edits.masks?.maskWarning != nil else { throw Failure("Expected missing paint") }
        func reopen(_ picture: Photo) async throws -> CGImage {
            let reader = Imaging(previews: library.previews, alone: { true })
            let tile = try await reader.thumbnail(picture)
            await reader.tilesSaved()
            return tile.image
        }
        let reader = Imaging(previews: library.previews)
        let before = try Set(files.contentsOfDirectory(atPath: library.previews.path))
        _ = try await reopen(broken)
        try await reader.saveLoupe(broken)
        let after = try Set(files.contentsOfDirectory(atPath: library.previews.path))
        for _ in 0..<2 {
            guard let intact = try library.load().first else { throw Failure("Missing brushed photo") }
            let difference = try codes(drawn, await reopen(intact))
            try expect(difference < 4, "missing paint in another project leaves the intact brush visible, \(difference) of 255")
        }
        try expect(before == after, "Grid and Loupe save no picture with missing paint")
        try expect(try await reader.savedThumbnail(broken) == nil, "a missing brush never borrows the intact tile")
        try expect(try reader.projectPicture([broken])?.key != reader.projectPicture([photo])?.key, "the damaged project's picture cannot borrow the brush")

        guard let tile = try files.contentsOfDirectory(at: library.previews, includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.contains(".grid_edits_") && $0.pathExtension == "jpg" }) else { throw Failure("Missing saved brush") }
        let bytes = try Data(contentsOf: tile)
        try bytes.prefix(bytes.count / 2).write(to: tile)
        try expect(try await reader.savedThumbnail(photo) == nil, "a half-written JPEG is never a finished Grid picture")
        _ = try await reopen(photo)
        try files.removeItem(at: source)
        let shown = try? await Imaging(previews: library.previews, alone: { true }).thumbnail(photo)
        guard let shown else { throw Failure("FAIL a brushed JPEG has no picture in Grid while its drive is away") }
        try expect(try shown.source == .rendered && codes(drawn, shown.image) < min(4, codes(drawn, plain.image)), "a brushed JPEG keeps its picture in Grid while its drive is away")
        let frame = try await Imaging(previews: library.previews).canvas(photo, revision: 0)
        try expect(try frame.source == .offline && codes(drawn, frame.image()) < 4,
                   "Loupe identifies and shows the saved brush from Grid while the drive is away")
        try files.removeItem(at: tile)
        do {
            _ = try await Imaging(previews: library.previews).canvas(photo, revision: 0)
            throw Failure("Loupe substituted an unpainted photo")
        } catch let reason as Failure where reason.localizedDescription.contains("Reconnect the original") {}
    }

    /// The mean difference of two pictures, in 8-bit steps.
    static func codes(_ first: CGImage, _ second: CGImage) throws -> Double {
        func pixels(_ image: CGImage) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            guard let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("No canvas") }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return bytes
        }
        guard first.width == second.width, first.height == second.height else { return 255 }
        let a = try pixels(first), b = try pixels(second)
        var sum = 0
        for i in a.indices where i % 4 != 3 { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(first.width * first.height * 3)
    }
}
