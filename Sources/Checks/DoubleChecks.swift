import CryptoKit
import Foundation
@testable import Grain

extension Checks {
    /// A merged file gets its name once the app's own reader has opened it.
    static func mergedFileChecks(_ root: URL) async throws {
        let manager = FileManager.default, folder = root.appending(path: "Merged")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "One.dng")
        try syntheticDNG(model: "", at: url)
        let bytes = try Data(contentsOf: url), digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let photo = Photo(url: url, digest: digest, width: 6000, height: 4000, camera: "", lens: "", capture: "", settings: "", correctable: false)
        var refusal = ""
        do {
            _ = try await Imaging(previews: root.appending(path: "Merged previews")).saveMerged(
                [photo], as: "One-Panorama", avoiding: [], open: { _, original in try EngineFrame(original) }
            ) { _, _, _, fd in
                try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: Data("no photo".utf8))
            }
        } catch { refusal = error.localizedDescription }
        try expect(refusal == "The new file can’t be opened. Nothing has changed." && manager.contentsOfDirectory(atPath: folder.path) == ["One.dng"],
                   "a merged file that the app couldn’t open never gets a name: \(refusal)")

        let pair = ["Q-1", "Q-2"].map { folder.appending(path: $0 + ".dng") }
        for file in pair { try syntheticDNG(model: "LEICA QX", at: file) }
        let previews = root.appending(path: "Merged previews"), engine = Imaging(previews: previews)
        try manager.createDirectory(at: previews, withIntermediateDirectories: true)
        var lights = [DoubleExposure.Light]()
        for file in pair { lights.append(try await engine.light(engine.ingest(file))) }
        let double = DoubleExposure(lights[0], lights[1], kind: .double, amount: 0.5, place: .init())
        // DNGs of this camera usually hold a preview.
        let made = try await engine.merge(double, avoiding: []).url
        var file = try Data(contentsOf: made)
        while let name = file.range(of: Data("LEICA QX".utf8)) { file.replaceSubrange(name, with: "LEICA Q3".utf8) }
        try file.write(to: made)
        let add = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [])
        guard let row = try await add.list([made]).first else { throw Failure("No double exposure") }
        let added = try await engine.admitReference(row)
        try expect(added.camera == "LEICA Q3" && added.width == 768 && !manager.fileExists(atPath: previews.appending(path: previewFile(added, "embedded")).path)
                   && manager.fileExists(atPath: previews.appending(path: Imaging.engineKey(added).file!).path),
                   "the first picture of a merged file comes from flowstate’s own engine")
        for memory in [8, 16] as [UInt64] {
            let engine = Imaging(previews: previews, memory: memory << 30)
            try await engine.engine.prepareOriginal(added, imaging: engine)
            let held = await engine.engine.hasOriginal
            _ = try await engine.lights(lights[0].photo)
            let now = await engine.engine.hasOriginal
            try expect(held && now == (memory == 16), "with \(memory) GB the window \(memory == 8 ? "takes" : "leaves") Develop the photo that it keeps for its zoom")
        }
        // Noise works on the sensor's samples, which a double exposure takes as its camera left them.
        let noisy = ["N-1", "N-2"].map { folder.appending(path: $0 + ".dng") }
        for file in noisy { try syntheticDNG(model: "", at: file, noise: (0.002, 0.000_02), grain: 400) }
        var files = [Data]()
        for noise in [0, 80.0] {
            var lights = [DoubleExposure.Light]()
            for file in noisy {
                var photo = try await engine.ingest(file)
                photo.edits.finishing?.luminance = noise
                try expect(photo.edits.cameraNoise.mixed == (noise > 0), "Noise at \(noise) cleans the samples")
                lights.append(try await engine.light(photo))
            }
            files.append(try Data(contentsOf: try await engine.merge(DoubleExposure(lights[0], lights[1], kind: .double, amount: 0.5, place: .init()), avoiding: []).url))
        }
        try expect(files[0] == files[1], "Noise of the two photos stays out of their double exposure")
        let large = CGSize(width: 11_648, height: 8_736)
        try expect(DoubleExposure.refusal(large, .double, memory: 48 << 30) == nil && DoubleExposure.refusal(CGSize(width: 9504, height: 6336), .sandwich, memory: 8 << 30) == nil
                   && DoubleExposure.refusal(large, .double, memory: 8 << 30)
                   == "This double exposure would have about 102 megapixels. This Mac can open about 66. Choose a smaller photo for the frame.",
                   "a double exposure that this Mac could not open is refused before the merge: \(DoubleExposure.refusal(large, .double, memory: 8 << 30) ?? "allowed")")
    }

    /// What Update does with the photo in the project, and with the file that it had.
    static func doubleChecks(_ root: URL) async throws {
        let manager = FileManager.default, root = root.appending(path: "Double")
        func sum(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        func file(_ amount: Double) throws -> (data: Data, recipe: DoubleExposure.Recipe) {
            let recipe = DoubleExposure.Recipe(amount: amount, x: 0, y: 0, size: 1, sandwich: false, photos: [.init(sha256: "aa", name: "One.CR3", turns: 0), .init(sha256: "bb", name: "Two.NEF", turns: 1)])
            let record = Data("flowstate double exposure\0{\"recipe\":".utf8) + (try JSONEncoder().encode(recipe)) + Data("}".utf8)
            // A little endian TIFF with DNGPrivateData and nothing else
            func long(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
            return (Data("II*\0".utf8) + long(8) + Data([1, 0, 0x34, 0xc6, 1, 0]) + long(record.count) + long(26) + long(0) + record, recipe)
        }
        func photo(_ url: URL, _ data: Data = Data(), _ recipe: DoubleExposure.Recipe? = nil) -> Photo {
            var photo = Photo(url: url, digest: sum(data), width: 6000, height: 4000, camera: "", lens: "", capture: "", settings: "", correctable: false)
            photo.recipe = recipe
            return photo
        }
        let before = try file(0.7), after = try file(0.3), name = "One-Two.dng"
        try expect(MergedFile.recipe(before.data) == before.recipe && MergedFile.recipe(after.data) == after.recipe && MergedFile.recipe(Data("II*\0".utf8)) == nil, "a file says how it was made")

        var older = photo(root.appending(path: name), before.data, before.recipe), fresh = photo(root.appending(path: name), after.data, after.recipe)
        (older.rendering, older.edits.exposure, fresh.rendering) = (Rendering(version: 8), 1, Rendering())
        older.updateRendering(to: 10)
        let now = older.updated(from: fresh)
        try expect(older.rendering?.earlier?.version == 8 && now.rendering == older.rendering && now.edits.exposure == 1 && now.recipe == after.recipe,
                   "Update leaves a photo its rendering version and what it was before")

        // Its name stays what it was, without the number of an earlier Update. A name of its own may end in one.
        for (name, written, stem) in [("One-Two", nil, "One-Two"), ("One-Two-2", nil, "One-Two"), ("Two-One-13", nil, "Two-One"), ("Cover", "One-Two", "Cover"), ("Cover-2", "Cover", "Cover"),
                                      ("Cover-2", "One-Two", "Cover-2"), ("One-Two-Three", nil, "One-Two-Three")] as [(String, String?, String)] {
            var named = photo(root.appending(path: name + ".dng"), before.data, before.recipe)
            named.written = written.map { .init(digest: "", stem: $0) }
            try expect(DoubleExposure.stem(of: named) == stem, "\(name) becomes \(DoubleExposure.stem(of: named))")
        }
        var burst = before.recipe
        burst = .init(amount: 0.7, x: 0, y: 0, size: 1, sandwich: false, photos: [.init(sha256: "aa", name: "IMG-1.CR3", turns: 0), .init(sha256: "bb", name: "IMG-2.CR3", turns: 0)])
        try expect(DoubleExposure.stem(of: photo(root.appending(path: "IMG-1-IMG-2.dng"), before.data, burst)) == "IMG-1-IMG-2", "a number of the photo’s own stays in the name")

        // The file that Update leaves behind
        let previews = root.appending(path: "Previews"), engine = Imaging(previews: previews, alone: { true })
        try manager.createDirectory(at: previews, withIntermediateDirectories: true)
        func leaves(_ label: String, _ expected: PublishedFile.Place, _ others: (URL) throws -> [Photo] = { _ in [] }, photo changed: (inout Photo) throws -> Void = { _ in },
                    prepare: (URL) throws -> Void = { _ in }) async throws {
            let folder = root.appending(path: label), url = folder.appending(path: name), trash = root.deletingLastPathComponent().appending(path: "Trash")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try before.data.write(to: url)
            var old = photo(url, before.data, before.recipe)
            old.written = .init(digest: old.digest, stem: "One-Two")
            try changed(&old)
            try prepare(url)
            let thrown = (try? manager.contentsOfDirectory(atPath: trash.path).count) ?? 0, bytes = try? Data(contentsOf: url)
            let project = [photo(folder.appending(path: "One.CR3")), photo(folder.appending(path: "One-Two-2.dng"), after.data, after.recipe)] + (try others(folder))
            // One picture of it was drawn since the project was opened, one before. Another project may still show that one.
            let pictures = ["1", "2"].map { previews.appending(path: "\(old.digest)-v1.raw3.none.edits_\(String(repeating: $0, count: 32)).jpg") }
            for picture in pictures { try Data([1]).write(to: picture) }
            await engine.saved.show(pictures[0], for: old, new: true)
            let place = await engine.clear(old, in: project)
            try expect(pictures.map { manager.fileExists(atPath: $0.path) } == [expected != .trashed, true], "only what was drawn here of the earlier file, \(label), goes with it")
            setenv("FLOWSTATE_HOME", root.deletingLastPathComponent().path, 1)
            let now = (try? manager.contentsOfDirectory(atPath: trash.path).count) ?? 0
            try expect(place == expected && now == thrown + (expected == .trashed ? 1 : 0) && (try? Data(contentsOf: url)) == (expected == .left ? bytes : nil), "after Update the earlier file, \(label), is \(place)")
        }
        func link(_ place: String, to url: URL) throws -> URL {
            let link = root.appending(path: place)
            try manager.createSymbolicLink(at: link, withDestinationURL: url)
            return link
        }
        try await leaves("written here", .trashed)
        try await leaves("beside one that differs in case", .trashed) { [photo($0.appending(path: "one-two.CR3"))] }
        try await leaves("with photos on a drive that is away", .trashed) { _ in [photo(URL(filePath: "/Volumes/Away/Shoot/\(name)")), photo(root.appending(path: "Nowhere/\(name)"))] }
        try await leaves("no longer there", .gone, prepare: { try manager.removeItem(at: $0) })
        try await leaves("written by another project", .left, photo: { $0.written = nil })
        try await leaves("with what another app wrote into it", .left, prepare: { try (before.data + Data([0])).write(to: $0) })
        try await leaves("with what another app wrote and the project knows", .left, photo: { $0.digest = sum(before.data + Data([0])) }, prepare: { try (before.data + Data([0])).write(to: $0) })
        try await leaves("with a second name", .left, prepare: { try manager.linkItem(at: $0, to: root.appending(path: "Second name.dng")) })
        try await leaves("in a linked folder", .left, photo: {
            let written = $0.written
            $0 = photo(try link("Linked own", to: root).appending(path: "in a linked folder/\(name)"), before.data, before.recipe)
            $0.written = written
        })
        try await leaves("a link itself", .left, prepare: { url in
            let real = root.appending(path: "Real.dng")
            try manager.moveItem(at: url, to: real)
            try manager.createSymbolicLink(at: url, withDestinationURL: real)
        })
        try await leaves("that is another photo through a linked folder", .left) { [photo(try link("Linked other", to: $0).appending(path: name))] }
        try await leaves("that is another photo through a link", .left) { [photo(try link("Linked file.dng", to: $0.appending(path: name)))] }
        try await leaves("without a Trash", .left, prepare: { setenv("FLOWSTATE_HOME", $0.path, 1) })

        try await moveChecks(root, photo(root.appending(path: name), before.data, before.recipe), photo(root.appending(path: "One-Two-2.dng"), after.data, after.recipe),
                             beside: photo(root.appending(path: "Other.dng"), before.data))

        // The frame can be another photo afterwards.
        let wide = CGSize(width: 6000, height: 4000), upright = CGSize(width: 4000, height: 6000)
        var edits = Edits()
        edits.exposure = 1
        edits.setCrop(CropShape.square.applied(to: CropFrame(photo: wide)).turned(to: 3))
        let stood = edits.fitted(from: wide, to: upright), crop = stood.cropFrame(photo: upright), old = edits.cropFrame(photo: wide)
        try expect(edits.fitted(from: wide, to: CGSize(width: 3000, height: 2000)) == edits, "a frame of the same shape leaves every edit as it was")
        try expect(abs(crop.ratio - 1) < 0.005 && crop.degrees == old.degrees && abs(crop.centre.x / 4000 - old.centre.x / 6000) < 0.01 && abs(crop.centre.y / 6000 - old.centre.y / 4000) < 0.01
                   && stood.exposure == 1, "a square crop stays square on an upright frame: \(crop)")
    }

    /// Update moves a photo and its virtual copies on in one save, or not at all.
    @MainActor private static func moveChecks(_ root: URL, _ old: Photo, _ new: Photo, beside other: Photo) async throws {
        let db = try Project.fixture(at: root.appending(path: "Move"))
        var master = old, file = new
        (master.exif, master.correctedCapture, master.requiresLensWarp) = (CameraSettings(legacy: "50 mm f/2"), "2026-01-01", true)
        (master.dngDigest, file.dngDigest) = (String(repeating: "1", count: 64), String(repeating: "2", count: 64))
        (master.written, file.written) = (.init(digest: old.digest, stem: "One-Two"), .init(digest: new.digest, stem: "One-Two"))
        master.edits.exposure = 1
        var copy = master.copyVersion()
        copy.edits.exposure = -1
        try db.save([master, copy, other])
        try await Project.Journal(db).record(copy, options: ExportOptions(), digest: Data(repeating: 7, count: 32), filename: "One-Two.jpg", bytes: 1, picture: nil)
        let moved = [master, copy].map { $0.updated(from: file) }
        try expect(moved.map(\.url) == [new.url, new.url] && moved.map(\.edits.exposure) == [1, -1] && moved.allSatisfy { $0.exif == nil && $0.written == file.written && $0.recipe == new.recipe },
                   "a photo moves on with its edits and everything that the new file says")

        // Another photo already has the name that its virtual copy needs.
        try db.save([moved[1]])
        let whole = try db.load()
        do {
            try db.move([master, copy], to: moved)
            throw Failure("A taken name was moved over")
        } catch { try expect(error.localizedDescription.hasPrefix("Couldn’t save One-Two-2.dng. "), "a move that can’t be saved says \(error.localizedDescription)") }
        try expect(db.load() == whole && !db.removedOriginals().contains(old.digest), "a move that can’t be saved leaves the photo, its virtual copy and what was removed")
        _ = try db.remove([moved[1]], forgetting: true)

        try db.hide(new.digest)
        try db.move([master, copy], to: moved)
        try await db.saves.drain()
        let now = try db.load()
        try expect(now == moved + [other] && now.map(\.dngDigest) == [file.dngDigest, file.dngDigest, nil], "the project has the new file for both, in their places, and nothing of the old one")
        try expect(db.removedOriginals() == [old.digest], "a tracked folder offers neither file")
        let record = try db.records(digest: String(repeating: "07", count: 32))
        try expect(record.count == 1 && PathKey(record[0].owner) == moved[1].id && record[0].photo.digest == old.digest, "an export before Update still belongs to its virtual copy, with the file of that time")
    }
}
