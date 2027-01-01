import Foundation
import Grain
import ImageIO
import UniformTypeIdentifiers

extension Checks {
    static func importChecks(root: URL, engine: Imaging) async throws {
        for ext in Imaging.raw {
            let file = root.appending(path: "camera." + ext.uppercased())
            let options = Imaging.referenceOptions(file) as? [CFString: String]
            guard let hint = options?[kCGImageSourceTypeIdentifierHint], let type = UTType(hint),
                  type.conforms(to: .rawImage), type.tags[.filenameExtension]?.contains(ext) == true else {
                throw Failure("Add could mistake a .\(ext) for a TIFF.")
            }
        }
        print("PASS Add identifies all \(Imaging.raw.count) RAW file types from the camera extension")
        let originals = ["ILCE-7.ARW", "ILCE-7M4.ARW", "ILCE-7R.ARW", "Other.DNG"].map { root.resolvingSymlinksInPath().appending(path: $0) }
        for file in originals {
            try syntheticDNG(model: file.deletingPathExtension().lastPathComponent, at: file)
        }
        let offered = try await engine.contents(of: originals)
        let recovery = try await engine.files(in: originals)
        try expect(Set(offered.photos) == Set(originals) && offered.others.isEmpty && Set(recovery) == Set(originals),
                   "Import and relinking find ARWs and DNGs from other cameras")
        for file in originals { try FileManager.default.removeItem(at: file) }
        let manager = FileManager.default
        let shoot = root.appending(path: ".shoot")
        let cardA = shoot.appending(path: "Card A")
        let cardB = shoot.appending(path: "Card B")
        let folderA = shoot.appending(path: "Alex")
        let folderB = shoot.appending(path: "Sam")
        let folderC = shoot.appending(path: "Third")
        for dir in [cardA, cardB, folderA, folderB, folderC] {
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let seed = shoot.appending(path: "seed.jpg")
        func frame(_ card: URL, stripes: Bool) throws -> URL {
            let file = card.appending(path: "IMG_1001.jpg")
            try fixture(at: seed, stripes: stripes)
            guard let source = CGImageSourceCreateWithURL(seed as CFURL, nil),
                  let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Failure("Cannot prepare artist metadata.") }
            let metadata: [CFString: Any] = [
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Alex"],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:12 09:42:18"]
            ]
            CGImageDestinationAddImageFromSource(target, source, 0, metadata as CFDictionary)
            guard CGImageDestinationFinalize(target) else { throw Failure("Cannot write artist metadata.") }
            return file
        }

        let a = try frame(cardA, stripes: true)
        let b = try frame(cardB, stripes: false)
        // Compare the entire verified record, including the artist discovered during Add.
        let add = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [])
        let previewOnly = root.appending(path: "preview.ARW")
        try fixture(at: previewOnly, stripes: true)
        let previewRow = try await add.list([previewOnly])[0]
        do {
            _ = try await engine.reference(previewRow)
            throw Failure("Add counted a JPEG preview as an ARW")
        } catch is UnsupportedByEngine {
            print("PASS Add refuses an ARW with only a readable preview")
        }
        try manager.removeItem(at: previewOnly)
        // Use a checked model so Add takes the embedded preview path.
        let damaged = root.appending(path: "preview.dng")
        for cut in [true, false] {
            try syntheticDNG(model: "Leica Q3", at: damaged, pattern: cut ? [0, 1, 1, 2] : [2, 2, 2, 2])
            if cut { try Data(contentsOf: damaged).dropLast().write(to: damaged) }
            guard let row = try await add.list([damaged]).first else { throw Failure("Missing DNG") }
            do {
                _ = try await engine.admitReference(row)
                throw Failure("Add counted an unreadable DNG")
            } catch is UnsupportedByEngine where !cut {
            } catch let error as Failure where cut && error.localizedDescription == "This RAW file is damaged or incomplete." {}
        }
        try manager.removeItem(at: damaged)
        let pending = try await add.list([a])[0]
        let verified = try await engine.reference(pending)
        var edited = pending
        edited.photographer = "Assistant"
        edited.copyright = "Studio"
        edited.editKeywords("Proof", replacing: [])
        edited.albums.insert("Session")
        edited.flag = .pick
        edited.rating = 4
        edited.edits.exposure = 1
        let model = PhotoModel()
        model.update([pending], at: [0])
        let undo = model.inverse([pending], slots: [0], replacingWith: [edited], editsOnly: false)
        let completed = verified.restoringChanges(from: edited)
        let restored = try model.resolve(undo, in: [completed]).1[0]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try expect(try verified.photographer == "Alex" && completed.photographer == "Assistant" &&
                   encoder.encode(restored) == encoder.encode(verified), "Undo during Add restores the whole verified record")

        // A flat, single-component lossless JPEG. Each zero bit codes a
        // zero difference from the previous pixel (predictor 1).
        let lossless = shoot.appending(path: "Lossless")
        try manager.createDirectory(at: lossless, withIntermediateDirectories: false)
        for depth: UInt8 in [8, 12, 16] {
            let file = shoot.appending(path: "lossless-\(depth).jpg")
            var data = Data([0xff, 0xd8, 0xff, 0xc4, 0, 20, 0, 1])
            data.append(Data(count: 16))
            data += [0xff, 0xc3, 0, 11, depth, 3, 0, 4, 0, 1, 1, 0x11, 0,
                     0xff, 0xda, 0, 8, 1, 1, 0, 1, 0, 0]
            data.append(Data(count: 1024 * 768 / 8))
            data += [0xff, 0xd9]
            try data.write(to: file)
            let listed = try await add.list([file])[0]
            let tile = try await engine.thumbnail(listed).image
            let photo = try await engine.reference(listed)
            let full = try await engine.ingest(file, copyTo: lossless)
            var options = ExportOptions()
            options.prefix = "output-\(depth)"
            let report = try await engine.deliver(options.plan([photo])[0], folder: lossless, options: options)
            try expect(tile.width == 640 && photo.digest == full.digest && full.width == 1024 && report.written.count == 1,
                       "Grid, Add, Copy and Export open \(depth)-bit lossless JPEGs")
        }

        // ImageIO can still make a thumbnail from the early scans of a progressive JPEG.
        let progressive = shoot.appending(path: "progressive.jpg")
        try fixture(at: progressive, stripes: true, progressive: true)
        let bytes = try Data(contentsOf: progressive)
        try (bytes + [0]).write(to: progressive)
        let adding = try await add.list([progressive])[0]
        let preview = try await engine.exportPreview(adding, options: ExportOptions())
        let added = try await engine.reference(adding)
        let finished = try await engine.exportPreview(added, options: ExportOptions())
        try expect(adding.needsDetails && preview.width == 900 && finished.width == preview.width,
                   "Export previews a photo during and after Add")
        try bytes.write(to: progressive)
        do {
            _ = try await engine.exportPreview(added, options: ExportOptions())
            throw Failure("Export preview accepted a changed original")
        } catch let failure as Failure {
            try expect(failure.errorDescription == "Original changed since import. Locate the original file in Library.",
                       "Export preview warns when the original really changed")
        }
        let cut = shoot.appending(path: "cut.jpg")
        try bytes.dropLast(100).write(to: cut)
        do {
            _ = try await engine.reference(add.list([cut])[0])
            throw Failure("Added a truncated progressive JPEG")
        } catch let failure as Failure {
            try expect(failure.errorDescription == "The JPEG is damaged or incomplete.", "Add refuses a truncated progressive JPEG")
        }
        await engine.finishAdding()
        let originalA = try Data(contentsOf: a)
        let originalB = try Data(contentsOf: b)
        let library = try Project.fixture(at: shoot)
        // Simulate a drive reporting a different canonical spelling after
        // publishing the copy but before a failed project save is retried.
        let card = cardA.appending(path: "A\u{30A}.jpg")
        try manager.copyItem(at: a, to: card)
        let copies = shoot.appending(path: "Retry")
        let retryDB = try Project.fixture(at: copies)
        let initial = try await ImportBatch(engine: engine, destination: copies, photographer: "", library: [])
        do {
            guard let item = try await initial.transfer(card) else { throw Failure("Missing transfer") }
            _ = try await initial.open(item) { _, _ in throw Failure("Catalogue write refused") }
            throw Failure("Import ignored a failed catalogue save")
        } catch let error as Failure where error.errorDescription == "Catalogue write refused" {}
        let target = copies.appending(path: card.lastPathComponent)
        let alternate = URL(string: copies.absoluteString + "/%E2%84%AB.jpg")!
        let temporary = copies.appending(path: "temporary.jpg")
        try manager.moveItem(at: target, to: temporary)
        try manager.moveItem(at: temporary, to: alternate)
        // An HFSX volume can keep the two spellings as separate files.
        if !manager.fileExists(atPath: target.path) { try manager.linkItem(at: alternate, to: target) }
        let retry = try await ImportBatch(engine: engine, destination: copies, photographer: "", library: [])
        guard let recovered = try await retry.add(card) else { throw Failure("Retry skipped an uncatalogued copy") }
        try retryDB.save([recovered])
        let repeated = try await ImportBatch(engine: engine, destination: copies, photographer: "", library: retryDB.load())
        let duplicate = try await repeated.add(card)
        try expect(try retryDB.load().map(\.digest) == [recovered.digest] &&
                   duplicate == nil && Data(contentsOf: target) == originalA, "retry registers the normalised copy exactly once")
        try manager.removeItem(at: card)

        let batchA = try await ImportBatch(engine: engine, destination: folderA, photographer: "  ", library: [])
        do {
            guard let item = try await batchA.transfer(a) else { throw Failure("Missing transfer") }
            _ = try await batchA.open(item) { _, _ in throw Failure("Catalogue write refused") }
            throw Failure("Import ignored a failed catalogue save")
        } catch let error as Failure where error.errorDescription == "Catalogue write refused" {}
        guard let alex = try await batchA.add(a) else { throw Failure("Missing first frame") }
        try expect(alex.photographer == "Alex", "embedded artist fallback")

        let batchB = try await ImportBatch(engine: engine, destination: folderB, photographer: "  Taylor  ", library: [alex])
        guard var sam = try await batchB.add(b) else { throw Failure("Missing second frame") }
        try expect(sam.name == alex.name && !sam.capture.isEmpty && sam.capture == alex.capture &&
                   sam.digest != alex.digest && sam.photographer == "Taylor", "matching filename and time preserve distinct frames and credit override")
        try library.save([alex, sam])
        sam.photographer = "Sam"
        sam.rating = 5
        sam.edits.exposure = 1.5
        try library.save([sam])
        let reopened = try Project.fixture(at: shoot).load()
        try expect(reopened.filter { $0.matches("sam") }.map(\.id) == [sam.id] &&
                   reopened.filter { $0.matches("alex") }.map(\.id) == [alex.id] &&
                   !reopened.contains { $0.matches("Taylor") }, "corrected photographer persists and filters independently")
        try expect(try Data(contentsOf: a) == originalA && Data(contentsOf: b) == originalB &&
                   Data(contentsOf: alex.url) == originalA && Data(contentsOf: sam.url) == originalB,
                   "credit correction preserves both sources and copies")

        let renamed = cardA.appending(path: "renamed.jpg")
        try manager.copyItem(at: a, to: renamed)
        let next = try await ImportBatch(engine: engine, destination: folderC, photographer: "", library: reopened)
        let third = folderC.appending(path: renamed.lastPathComponent)
        try expect(try await next.add(renamed)?.url == third && Data(contentsOf: third) == originalA,
                   "a catalogue copy elsewhere cannot suppress transfer to the chosen folder")
        try manager.removeItem(at: third)

        try originalA.write(to: sam.url)
        let references = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: reopened)
        try await expectError("changed catalogue path refused") { _ = try await references.add(sam.url) }
        let retained = try library.load().first { $0.id == sam.id }
        try expect(retained?.edits == sam.edits && retained?.rating == 5 && retained?.digest == sam.digest,
                   "replacement preserves original edits and fingerprint")
        try expect(try await next.add(b)?.digest == sam.digest, "stale catalogue fingerprint cannot suppress transfer")
        try manager.removeItem(at: alex.url)
        let offline = try await ImportBatch(engine: engine, destination: folderC, photographer: "", library: reopened)
        try expect(try await offline.add(renamed)?.digest == alex.digest, "offline catalogue copy cannot suppress transfer")
        let referenced = try await engine.ingest(a)
        let copy = try await ImportBatch(engine: engine, destination: folderA, photographer: "", library: [referenced])
        try expect(try await copy.add(a)?.url == alex.url, "referenced card photo can still be copied")
    }
}
