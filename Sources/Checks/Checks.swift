import CoreGraphics
import Foundation
@testable import Grain
import ImageIO
import UniformTypeIdentifiers

@main struct Checks {
    static func expect(_ ok: Bool, _ label: String) throws {
        guard ok else { throw Failure("FAIL \(label)") }
        print("PASS", label)
    }

    static func expectError(_ label: String, isolation: isolated (any Actor)? = #isolation,
                            _ operation: () async throws -> Void) async throws {
        do { try await operation() }
        catch { print("PASS", label); return }
        throw Failure("FAIL \(label)")
    }

    static func fixture(at url: URL, stripes: Bool, width: Int = 900, height: Int = 600, progressive: Bool = false) throws {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.5, green: 0.3, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if stripes {
            context.setFillColor(gray: 0.1, alpha: 1)
            for x in stride(from: 0, to: width, by: 20) {
                context.fill(CGRect(x: x, y: 0, width: 10, height: height))
            }
        }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        var metadata: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test Camera"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifExposureTime: 0.01,
                                            kCGImagePropertyExifDateTimeOriginal: "2026:04:20 05:12:09"]
        ]
        if progressive { metadata[kCGImagePropertyJFIFDictionary] = [kCGImagePropertyJFIFIsProgressive: true] }
        CGImageDestinationAddImage(destination, context.makeImage()!, metadata as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure("Fixture creation failed") }
    }

    static func run(home: URL) async throws {
        let manager = FileManager.default
        // Classic and the recursive scan share the same DCIM folder, separate from this run's Trash.
        let root = home.appending(path: "Files"), card = root.appending(path: "DCIM")
        let out = root.appending(path: "Output")
        for dir in [card, out] { try manager.createDirectory(at: dir, withIntermediateDirectories: true) }
        let library = try Project.fixture(at: root.appending(path: ".library"))
        let engine = Imaging(previews: library.previews)
        let input = card.appending(path: "sample.JPG")
        let flat = card.appending(path: "plain.jpg")
        try fixture(at: input, stripes: true)
        try fixture(at: flat, stripes: false)
        try await classicChecks(root)
        // Simulate a Lightroom JPEG with a Camera Raw packet in APP1.
        let packet = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Exposure2012="+1.23"/>
        </rdf:RDF></x:xmpmeta>
        """
        let payload = Data(("http://ns.adobe.com/xap/1.0/\0" + packet).utf8)
        var original = try Data(contentsOf: input)
        let header = Data([0xff, 0xe1, UInt8((payload.count + 2) >> 8), UInt8(truncatingIfNeeded: payload.count + 2)])
        original.insert(contentsOf: header + payload, at: 2)
        try original.write(to: input)
        let tagged = CGImageSourceCreateWithURL(input as CFURL, nil)!
        try expect(CGImageSourceCopyMetadataAtIndex(tagged, 0, nil).flatMap {
            CGImageMetadataCopyStringValueWithPath($0, nil, "crs:Exposure2012" as CFString)
        } != nil, "fixture contains readable Develop metadata")
        for path in CommandLine.arguments.dropFirst() {
            let sample = try await engine.ingest(URL(fileURLWithPath: path))
            print("Sample", sample.format, sample.width, sample.height)
        }
        try Data([0, 1]).write(to: card.appending(path: "file.txt"))
        let files = try await engine.files(in: [root, input])
        try expect(files.count == 2, "recursive scan ignores unrelated files and overlapping paths")
        var photo = try await engine.ingest(input)
        try await photoBudgetChecks(engine, photo: photo)
        try await photoBudgetCancellationChecks(engine, photo: photo)
        try await stampChecks(photo, engine: engine, root: root)
        try timeChecks(photo)
        try await cardChecks()
        try await filterChecks(photo, engine: engine)
        try await projectChecks(photo, root: root)
        try await projectListChecks(photo, root: root)
        try await earlierProjectChecks(engine, root: root)
        try await projectReadChecks(photo, root: root)
        try projectPictureChecks(photo, root: root)
        try await backupChecks(root: root)
        try await presetChecks(photo, engine: engine)
        try await curveChecks(engine: engine)
        try await colourChecks(engine: engine)
        try await grayMixerPixelChecks(engine: engine)
        try await finishingChecks(engine: engine)
        try savedRepairChecks(photo, root)
        try syncChecks(photo)
        try sliderChecks()
        try layoutChecks()
        try await shortcutChecks()
        try await previewIdentityChecks(root: root)
        try await comparisonTIFFChecks(photo, engine: engine, root: root)
        try await exportFailureChecks(engine: engine, root: root)
        try await exportSizeChecks(engine: engine, root: root)
        try await panoramaChecks(home)
        try await doubleChecks(home)
        try await mergedFileChecks(home)
        try await engineChecks(photo, root: root)
        try await savedTileChecks(root)
        try await canvasChecks(root)
        try await sharedPictureChecks(root)
        try await identityReplayChecks(root: root)
        try await originalAuditChecks(root: root)
        try await discoveryChecks(root: root)
        try await folderRecoveryChecks(photo, root: root)
        try await moveReviewChecks(photo, root: root)
        try await relocationChecks(photo, root: root)
        try await shootReplayChecks(root: root)
        try await basicChecks(photo, engine: engine)
        try await importChecks(root: root, engine: engine)
        let plain = try await engine.ingest(flat)
        let person = out.appending(path: "Photographer")
        try manager.createDirectory(at: person, withIntermediateDirectories: true)
        let batch = try await ImportBatch(engine: engine, destination: person, photographer: "Alex", library: [])
        let credited = try await batch.add(input)
        try expect(credited?.photographer == "Alex" && credited?.matches("Alex") == true, "assign and search photographer")
        try expect(try await batch.add(input) == nil, "repeated source in same batch")
        let renamed = card.appending(path: "renamed.jpg")
        try manager.copyItem(at: input, to: renamed)
        let next = try await ImportBatch(engine: engine, destination: person, photographer: "", library: [])
        try expect(try await next.add(renamed) == nil, "renamed duplicate in uncatalogued destination")
        let other = root.appending(path: "Other")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        let conflict = other.appending(path: input.lastPathComponent)
        try manager.copyItem(at: flat, to: conflict)
        try await expectError("different image with same name") { _ = try await next.add(conflict) }
        try expect(try Data(contentsOf: person.appending(path: input.lastPathComponent)) == original, "destination unchanged on conflict")
        let reference = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [photo])
        try expect(try await reference.add(input) == nil, "repeated in-place import")
        try expect(try await reference.add(renamed)?.digest == photo.digest, "different in-place paths remain reviewable")
        let copy = try await engine.ingest(input, copyTo: root)
        try expect(try Data(contentsOf: copy.url) == original && copy.digest == photo.digest && plain.digest != photo.digest,
                   "copy from card and exact duplicate detection")
        try await expectError("copy collision") { _ = try await engine.ingest(input, copyTo: root) }
        try expect(photo.camera == "Test Camera" && photo.matches("camera sample") && photo.settings.contains("1/100"), "EXIF and search")
        try library.save([photo, plain, copy])
        photo.edits.exposure = 0.7
        photo.edits.warmth = 300
        photo.edits.saturation = 0.8
        photo.edits.contrast = 1.1
        photo.edits.crop = .square
        photo.rating = 4
        photo.flag = .pick
        photo.albums.insert("Trip")
        try library.save([photo])
        let reopened = try Project.fixture(at: root.appending(path: ".library")).load()
        try expect(reopened.count == 3 && reopened.first?.edits == photo.edits && reopened.first?.rating == 4
                   && reopened.first?.flag == .pick && reopened.first?.matches("trip") == true, "catalogue round trip and upsert")
        let preview = try await engine.preview(photo, edge: 500)
        try expect(preview.width == preview.height, "edited preview crop")
        let before = try await engine.preview(photo, edge: 500, original: true)
        try expect(before.width == 500 && before.height == 333, "original preview bypasses edits")
        var options = ExportOptions()
        options.prefix = "trip"
        options.longEdge = 300
        func deliver(_ item: Photo, _ settings: ExportOptions) async throws -> DeliveryReport {
            let plan = try settings.plan([item])
            return try await engine.deliver(plan[0], folder: out, options: settings)
        }
        let initial = try await deliver(photo, options)
        guard let result = initial.written.first else { throw Failure("Expected JPEG output") }
        let rendered = try await engine.ingest(result)
        try expect(result.lastPathComponent == "trip-0001.jpg" && rendered.width == 300 && rendered.height == 300,
                   "JPEG resize and numbered filename")
        try expect(rendered.camera.isEmpty, "export drops source metadata")
        let encoded = try Data(contentsOf: result)
        try expect(encoded.range(of: Data("camera-raw-settings".utf8)) == nil &&
                   encoded.range(of: Data("Exposure2012".utf8)) == nil, "JPEG omits embedded Develop settings")
        let siblings = try manager.contentsOfDirectory(at: card, includingPropertiesForKeys: nil)
        try expect(!siblings.contains { ["xmp", "acr"].contains($0.pathExtension.lowercased()) },
                   "catalogue edits create no sidecars")
        try expect(try await deliver(photo, options).skipped.count == 1, "no overwrite")
        var curved = photo
        var curve = CurveEdits()
        curve.composite.place(CurvePoint(0.5, 0.85))
        curved.edits.curves = curve
        try expect(try await engine.preview(curved, edge: 500).dataProvider?.data != preview.dataProvider?.data,
                   "point curve changes preview")
        var curveOptions = options
        curveOptions.prefix = "curve"
        guard let curveFile = try await deliver(curved, curveOptions).written.first else {
            throw Failure("Expected curve export")
        }
        try expect(try Data(contentsOf: curveFile) != encoded, "point curve changes JPEG export")
        options.prefix = "../escape"
        try await expectError("no path traversal") { _ = try options.plan([photo]) }
        try expect(try Data(contentsOf: input) == original, "original bytes preserved")
        options = ExportOptions()
        photo.edits = Edits()
        photo.edits.turns = 1
        guard let rotated = try await deliver(photo, options).written.first else { throw Failure("Expected rotated JPEG") }
        let rotatedPhoto = try await engine.ingest(rotated)
        try expect(rotatedPhoto.width == 600 && rotatedPhoto.height == 900, "full-size rotation")
        try await checkDelivery(engine: engine, jpeg: photo, plain: plain, folder: out, other: other)
        try Data([1, 2]).write(to: flat)
        try expect(try await deliver(plain, options).failed.count == 1, "changed source")
        try await expectError("invalid source") { _ = try await engine.ingest(flat) }
        try manager.removeItem(at: input)
        let cached = try await engine.preview(photo, edge: 300)
        try expect(cached.height == 300, "cached preview survives disconnected source")
        options.prefix = "offline"
        let missing = try await deliver(photo, options)
        try expect(missing.failed.count == 1 && missing.failed[0].hasSuffix("Can’t read the original. Reconnect the drive or locate the original in Library."),
                   "missing original: \(missing.failed)")
    }

    // No disk collation required. Keep A.JPG and a.JPG distinct throughout.
    static func pairChecks(_ folder: URL, engine: Imaging) async throws {
        func photo(_ name: String, camera: String = "iPhone 18 Pro", capture: String = "2026:01:31 23:58:00") -> Photo {
            Photo(url: folder.appending(path: name), digest: name, width: 900, height: 600,
                  camera: camera, lens: "", capture: capture, settings: "", correctable: false)
        }
        var raw = photo("A.DNG")
        raw.edits = raw.initialEdits
        let jpeg = photo("a.JPG"), other = photo("B.JPG")
        let expected = try ExportOptions().plan([raw, jpeg])
        try expect(raw.edits.finishing?.chroma == 25 && !raw.developed && expected.first?.photoIDs == [jpeg.id],
                   "a ProRAW record at its start leaves the JPEG in the pair")
        let pairOutput = folder.appending(path: "Pair counts")
        try FileManager.default.createDirectory(at: pairOutput, withIntermediateDirectories: true)
        for (sibling, reason) in [(photo("a.JPG", camera: ""), "the camera is missing"),
                                  (photo("a.JPG", capture: ""), "the time is missing"),
                                  (photo("a.JPG", camera: "Nikon ZR"), "the cameras differ"),
                                  (photo("a.JPG", capture: "2026:02:01 00:00:00"), "the times differ")] {
            let selection = [raw, sibling], options = ExportOptions()
            let example = try await options.example(selection)
            let batch = try await engine.prepareExport(selection, project: selection, folder: pairOutput, options: options)
            try expect(example.count == 2 && example.selection.partner(of: raw) == nil &&
                       batch.photoCount == PhotoCount(files: 2, pairs: 0) && batch.preview.files.count == 2,
                       "the Export dialogue and plan count two separate photos when \(reason)")
        }
        let selection = [raw, jpeg], jpegOptions = ExportOptions()
        let example = try await jpegOptions.example(selection)
        let pairedBatch = try await engine.prepareExport(selection, project: selection, folder: pairOutput, options: jpegOptions)
        try expect(example.count == 1 && example.selection.partner(of: raw) == jpeg.id &&
                   pairedBatch.photoCount.photos == 1 && pairedBatch.preview.files.count == 1,
                   "the Export dialogue and plan count one photo from a healthy pair")
        var edited = [raw, jpeg, other, photo("B.dng"), photo("C.JPG")]
        for i in edited.indices { edited[i].edits.exposure = 1 }
        var options = ExportOptions()
        let paired = try await DeliveryBatch.preview(edited, options: options)
        options.format = .tiff
        let tiffs = try await DeliveryBatch.preview(edited, options: options)
        try expect(paired.skippedRaw == [raw.id, edited[3].id] && tiffs.skippedRaw.isEmpty,
                   "one skipped RAW per edited pair for JPEG only")
        let stack = StackPlan([raw, jpeg, other], slots: [0, 1, 2], manualTop: 0)
        try expect(stack.shots == 2, "a mixed-case pair is one shot in a stack")
        let ambiguous = [raw, jpeg, photo("A.JPG")]
        let three = [photo("A.tif"), raw, jpeg]
        for (items, count) in [(ambiguous, 3), (three, 3), (Array(three.dropFirst()), 1), ([raw, jpeg, jpeg.copyVersion()], 2)] {
            let plan = try ExportOptions().plan(items)
            let selection = try await ExportOptions().example(items).selection
            let names = plan.flatMap(\.filenames).map { $0.lowercased() }
            try expect(PhotoCount(items).photos == count && plan.count == count && Set(names).count == count &&
                       (selection.partner(of: raw) == jpeg.id) == (count < 3),
                       "the remaining files agree on pairs and filenames: \(items.map(\.name))")
        }
        let batch = try await ImportBatch(engine: engine, destination: folder, photographer: "", library: [])
        let copy = try await batch.plan(ambiguous.map(\.url))
        try expect(Set(copy.items.map(\.name)).count == 3, "case variants get separate copy destinations")
    }

    // Use opaque bytes under RAW extensions to exercise copying without claiming a RAW decode.
    static func checkDelivery(engine: Imaging, jpeg: Photo, plain: Photo, folder: URL, other: URL) async throws {
        func standIn(_ source: Photo, at url: URL, size: (Int, Int)? = nil) throws -> Photo {
            try FileManager.default.copyItem(at: source.url, to: url)
            let data = try JSONEncoder().encode(source)
            guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure("Expected a photo record")
            }
            fields["correctable"] = true
            fields["url"] = url.absoluteString
            if let size { fields["width"] = size.0; fields["height"] = size.1 }
            return try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        }

        let dng = try standIn(jpeg, at: jpeg.url.deletingPathExtension().appendingPathExtension("DNG"))
        try await pairChecks(folder, engine: engine)
        let cr3 = try standIn(plain, at: other.appending(path: "sample.CR3"))
        try await dngReplacement(dng, engine: engine, folder: folder)
        var large = try standIn(plain, at: plain.url.deletingPathExtension().appendingPathExtension("DNG"), size: (9520, 6336))
        var small = plain
        small.edits = Edits()
        large.edits.exposure = 1
        var proofs = ExportOptions()
        proofs.longEdge = 2048
        let another = try standIn(large, at: other.appending(path: "another.DNG"))
        let heavy = try await engine.prepareExport([small, large, another], project: [], folder: folder, options: proofs)
        small.edits.exposure = 1
        let light = try await engine.prepareExport([large, small, jpeg], project: [], folder: folder, options: proofs)
        try expect(heavy.count == 2 && heavy.workers(memory: 8 << 30) == 1 &&
                   heavy.workers(memory: 16 << 30) == 2 && light.workers(memory: 8 << 30) == 2,
                   "two 60 MP RAWs share 16 GB but take turns on 8 GB, even when resized")
        try await checkJPEGSize(engine: engine, jpeg: jpeg, dng: dng, folder: folder)
        try await conflictChecks(jpeg, engine: engine, folder: folder)
        try await volumeChecks(jpeg, engine: engine)
        try await receiptChecks(jpeg, raw: dng, engine: engine, folder: folder)
        try await lookupChecks(folder)
        try await deliveryCredit(jpeg, engine: engine, folder: folder)
        try await checkResizeBorders(engine: engine, flat: plain, folder: folder)
        var options = ExportOptions()
        options.format = .raw
        let rawPlan = try options.plan([plain, dng, cr3])
        for format in ExportFormat.allCases {
            for selected in [[jpeg, plain, cr3, dng], [plain, jpeg, dng, cr3, dng.copyVersion()], [plain]] {
                var settings = ExportOptions()
                settings.format = format
                let sample = try await settings.example(selected)
                for prefix in ["", "Cafe\u{301}"] {
                    settings.prefix = prefix
                    settings.startNumber = 9999
                    let actual = try settings.plan(selected).flatMap(\.filenames)
                    guard try sample.filenames(settings) == Array(actual.prefix(2)), sample.count == actual.count else {
                        throw Failure("Wrong export example or file count for \(format.rawValue)")
                    }
                }
            }
        }
        print("PASS filename examples match complete deliveries across formats, pairs and copies")
        var last = ExportOptions()
        last.prefix = "Proof"
        last.startNumber = .max - 1
        let sample = try await last.example([plain, jpeg, cr3])
        do {
            _ = try sample.filenames(last)
            throw Failure("Example missed an overflow after the second file")
        } catch let error as Failure where error.errorDescription == "Choose a positive start number that fits the whole sequence." {}
        try expect(rawPlan.map(\.filenames) == [[], ["sample.DNG"], ["sample-2.CR3"]], "duplicate stems on two cards")
        let numbered = try standIn(plain, at: other.appending(path: "Sample-2.DNG"))
        let repeatedStem = try standIn(plain, at: other.appending(path: "sample.NEF"))
        let numberedAgain = try standIn(plain, at: other.appending(path: "Sample-2.CR3"))
        let names = try options.plan([dng, numbered, cr3, numberedAgain, repeatedStem])
        try expect(names.map(\.filenames) == [["sample.DNG"], ["Sample-2.DNG"], ["sample-3.CR3"],
                                             ["Sample-2-2.CR3"], ["sample-4.NEF"]], "reserved suffixes across cards")
        let skipped = try await engine.deliver(rawPlan[0], folder: folder, options: options)
        try expect(skipped.skipped.count == 1 && skipped.written.isEmpty, "JPEG-only frame skipped in RAW mode")
        let raw = try await engine.deliver(rawPlan[2], folder: folder, options: options)
        try expect(try raw.written.count == 1 && Data(contentsOf: raw.written[0]) == Data(contentsOf: cr3.url),
                   "unchanged CR3 stand-in")
        options.format = .tiff
        let tiffs = try options.plan([dng, jpeg, plain])
        try expect(tiffs.map(\.filenames) == [["sample.tif"], ["plain.tif"]], "a RAW and its JPEG make one TIFF")
        let refused = try await engine.deliver(tiffs[0], folder: folder, options: options)
        try expect(refused.failed.count == 1 && refused.failed[0].hasSuffix(UnsupportedByEngine().localizedDescription) &&
                   refused.written.isEmpty, "a TIFF that cannot be drawn fails with its reason")
        let drawn = try await engine.deliver(tiffs[1], folder: folder, options: options)
        let tiff = try drawn.written.first.map { try Data(contentsOf: $0) }.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        try expect(tiff?.bitsPerComponent == 16 && tiff.map { max($0.width, $0.height) } == max(plain.width, plain.height),
                   "a JPEG exports a full-size 16-bit TIFF")
        options.format = .both
        options.prefix = "pair"
        options.longEdge = 360
        let plan = try options.plan([dng, jpeg, plain])
        try expect(plan.map(\.filenames) == [["pair-0001.jpg", "pair-0001.DNG"], ["pair-0002.jpg"]], "pair selected siblings once")
        var numbering = options
        numbering.padSequence = false
        numbering.startNumber = 9
        try expect(try numbering.plan([dng, jpeg, plain]).map(\.filenames) ==
                   [["pair-9.jpg", "pair-9.DNG"], ["pair-10.jpg"]], "custom sequence advances once per delivery")
        numbering.startNumber = 0
        try await expectError("reject zero start number") { _ = try numbering.plan([plain]) }
        numbering.startNumber = .max
        try await expectError("reject batch sequence overflow") { _ = try numbering.plan([jpeg, plain]) }
        let pair = try await engine.deliver(plan[0], folder: folder, options: options)
        try expect(try raw.renderedFile == nil && pair.renderedFile?.verifiedURL() == pair.written[0],
                   "only the rendered JPEG in a pair can be opened after export")
        try expect(try pair.written.count == 2 && Data(contentsOf: pair.written[1]) == Data(contentsOf: dng.url),
                   "paired DNG stand-in unchanged")
        let made = try await engine.ingest(pair.written[0])
        try expect(made.width == 240 && made.height == 360, "paired JPEG retains rotation and resize")
        let repeated = try await engine.deliver(plan[0], folder: folder, options: options)
        try expect(repeated.skipped.count == 2 && repeated.written.isEmpty && repeated.renderedFile == nil,
                   "existing pairs stay out of post-processing")
        let single = try await engine.deliver(plan[1], folder: folder, options: options)
        try expect(single.written.count == 1 && single.skipped.isEmpty && single.exported == [.jpeg] && single.withoutRaw?.id == plain.id,
                   "JPEG + RAW of a photo without a RAW skips no file")
        guard let rendered = single.renderedFile else { throw Failure("Missing rendered JPEG") }
        try Data([5]).write(to: single.written[0], options: .atomic)
        try await expectError("a replaced JPEG is never sent to a post-processor") { _ = try rendered.verifiedURL() }
        options.prefix = "changed"
        try Data([9]).write(to: dng.url)
        // The changed RAW gives a deterministic failure if pairing correctly
        // chooses the only edited sibling, regardless of selection order.
        let xmp = folder.appending(path: "Pair.xmp")
        let xml = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:ColorNoiseReduction="0"/>
        </r:RDF>
        """
        try Data(xml.utf8).write(to: xmp)
        guard let preset = Preset.discover(in: [xmp]).presets.first else { throw Failure("Missing paired preset.") }
        var negative = dng, renderedSibling = jpeg
        negative.edits = negative.initialEdits
        renderedSibling.edits = renderedSibling.initialEdits
        var paired = ExportOptions()
        func checkSource(_ label: String, raw: Bool, skipped: Bool = false) async throws {
            let wanted = raw ? negative : renderedSibling
            for (index, pair) in [[negative, renderedSibling], [renderedSibling, negative]].enumerated() {
                paired.prefix = "\(label)-\(index)"
                let planned = try paired.plan(pair)
                try expect(planned.count == 1 && planned.first?.photoIDs == [wanted.id],
                           "\(label) chooses the \(raw ? "RAW" : "JPEG") in order \(index)")
                let preview = try await DeliveryBatch.preview(pair, options: paired)
                let checked = try await engine.prepareExport(pair, project: [], folder: folder, options: paired)
                for item in pair {
                    try expect((preview.paired[item.id] ?? item).id == wanted.id &&
                               (checked.preview.paired[item.id] ?? item).id == wanted.id &&
                               preview.names[item.id] == planned[0].filenames.first,
                               "\(label) previews the delivered source with and without a destination")
                }
                let report = try await engine.deliver(planned[0], folder: folder, options: paired)
                let omitted: Set<Photo.ID> = skipped ? [negative.id] : []
                try expect(preview.skippedRaw == omitted && checked.skippedRaw == omitted &&
                           report.skippedRaw == omitted.first, "\(label) identifies skipped RAW edits before and after export")
                if raw {
                    try expect(report.failed.first?.hasSuffix("Original changed since import. Locate the original file in Library.") == true &&
                               report.written.isEmpty, "\(label) checks the edited RAW")
                    guard let retry = checked.retry([report]) else { throw Failure("Missing retry") }
                    let both = retry.updating { item in
                        var changed = item
                        if !changed.isRaw { changed.edits.exposure = 1 }
                        return changed
                    }
                    try expect(both.skippedRaw == [negative.id] && both.pictures.first?.id == renderedSibling.id,
                               "Try Again uses the newly edited JPEG and warns about the RAW")
                    for resetRaw in [true, false] {
                        let refreshed = both.updating { item in
                            var changed = item
                            if changed.isRaw == resetRaw { changed.edits = changed.initialEdits }
                            return changed
                        }
                        try expect(refreshed.skippedRaw.isEmpty &&
                                   refreshed.pictures.first?.id == (resetRaw ? renderedSibling.id : negative.id),
                                   "Try Again follows the remaining edit after a reset")
                    }
                } else {
                    try expect(report.failed.isEmpty && report.written.count == 1, "\(label) delivers the JPEG")
                }
            }
        }
        try await checkSource("default", raw: false)
        preset.apply(to: &negative)
        try expect(negative.edits.finishing?.chroma == 0 && negative.developed, "Colour Noise off changes the RAW")
        try await checkSource("Colour Noise off", raw: true)
        var start = negative
        start.edits = start.initialEdits
        for previous in [nil, start.edits] {
            let sync = try negative.edits.applying(to: [start], fromRaw: true, groups: [.colorNoise], previous: previous)
            try expect(sync.changes.first?.edits == negative.edits, "Sync preserves explicit zero on a RAW")
        }
        let reopened = try JSONDecoder().decode(Photo.self, from: JSONEncoder().encode(negative))
        try expect(reopened.edits.finishing?.chroma == 0 && reopened.developed, "Colour Noise stays off in the saved RAW record")
        renderedSibling.edits.exposure = 1
        try await checkSource("both edited", raw: false, skipped: true)
        renderedSibling.edits = renderedSibling.initialEdits
        try await checkSource("JPEG reset", raw: true)
        negative.edits = negative.initialEdits
        try await checkSource("both reset", raw: false)
        preset.apply(to: &renderedSibling)
        // Presets often retain subordinate controls even when the effect is off.
        let inactive = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
            c:Sharpness="0" c:SharpenRadius="2" c:LuminanceNoiseReductionDetail="75"
            c:ColorNoiseReductionSmoothness="30" c:ColorGradeShadowHue="120"
            c:ParametricShadowSplit="20" c:VignetteMidpoint="60"
            c:PostCropVignetteFeather="25" c:GrainSize="55"/>
        </r:RDF>
        """
        try Data(inactive.utf8).write(to: xmp)
        guard let dormant = Preset.discover(in: [xmp]).presets.first else { throw Failure("Missing preset.") }
        negative.edits = Edits()
        var styled = FinishingEdits()
        styled.grainType = .nightColour
        negative.edits.finishing = styled
        dormant.apply(to: &negative)
        try expect(negative.edits.finishing?.grainType == .standard, "Lightroom grain uses Standard")
        dormant.apply(to: &renderedSibling)
        try expect(renderedSibling.edits.modifiedGroups == [.sharpening, .luminanceNoise, .colorNoise,
                    .grading, .parametricCurve, .lensVignette, .vignette, .grain],
                   "inactive controls stay available for sync")
        renderedSibling.edits.white = WhiteBalance(4200, 15)
        try await checkSource("saved settings on both", raw: true)
        renderedSibling.edits = renderedSibling.initialEdits
        try await checkSource("saved settings on RAW", raw: true)
        renderedSibling.edits = Edits()
        let recipe = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
            c:Exposure2012="0" c:Contrast2012="0" c:Highlights2012="0" c:Shadows2012="0"
            c:Whites2012="0" c:Blacks2012="0" c:Clarity2012="0" c:Texture="0" c:Dehaze="0"
            c:Vibrance="0" c:Saturation="0" c:Sharpness="0" c:LuminanceSmoothing="0"
            c:ColorNoiseReduction="0" c:LensProfileEnable="0" c:AutoLateralCA="0"
            c:ProcessVersion="15.4" c:CameraProfile="Adobe Standard" c:WhiteBalance="As Shot"/>
        </r:RDF>
        """
        try Data(recipe.utf8).write(to: xmp)
        guard let reset = Preset.discover(in: [xmp]).presets.first else { throw Failure("Missing neutral preset.") }
        negative.edits = Edits()
        reset.apply(to: &negative)
        reset.apply(to: &renderedSibling)
        try expect(negative.developed && !renderedSibling.developed, "Neutral preset changes RAW defaults only")
        try await checkSource("neutral preset on both", raw: true)
        negative.edits = negative.initialEdits
        renderedSibling.edits = renderedSibling.initialEdits
        negative.edits.vibrance = 0
        try await checkSource("explicit zero", raw: false)
        negative.edits.lens = false
        try await checkSource("lens off", raw: false)
        var mix = ColourEdits()
        mix.setGrayMixer("Blue", value: -35)
        negative.edits = negative.initialEdits
        negative.edits.colour = mix
        try await checkSource("saved monochrome mix", raw: false)
        negative.edits.basic = BasicEdits()
        negative.edits.basic?.profile = .mono
        renderedSibling.edits.colour = mix
        try await checkSource("mix on both", raw: true)
        let changed = try await engine.prepareExport([jpeg, dng], project: [], folder: folder, options: options)
        let partial = try await engine.export(changed)[0]
        try expect(try partial.renderedFile?.verifiedURL() == partial.written.first && partial.written.count == 1 && partial.failed.count == 1 &&
                   !FileManager.default.fileExists(atPath: folder.appending(path: "changed-0001.DNG").path),
                   "changed RAW fails independently without publishing bad bytes")
        guard let retry = changed.retry([partial]) else { throw Failure("Lost RAW from partial pair") }
        try FileManager.default.removeItem(at: dng.url)
        try FileManager.default.copyItem(at: jpeg.url, to: dng.url)
        let recovered = try await engine.export(retry)[0]
        try expect(try recovered.written.map(\.lastPathComponent) == ["changed-0001.DNG"] &&
                   recovered.skipped.isEmpty && recovered.failed.isEmpty &&
                   Data(contentsOf: recovered.written[0]) == Data(contentsOf: jpeg.url),
                   "retry delivers just the missing RAW without revisiting its finished JPEG")
        try FileManager.default.removeItem(at: cr3.url)
        options.prefix = "missing"
        let missing = try await engine.deliver(options.plan([cr3])[0], folder: folder, options: options)
        try expect(missing.failed.count == 2 && missing.written.isEmpty && missing.renderedFile == nil, "missing RAW fails both outputs")
    }

    static func checkResizeBorders(engine: Imaging, flat: Photo, folder: URL) async throws {
        var options = ExportOptions()
        var level: Int?
        for edge in [900, 512, 1] {
            options.prefix = "flat-\(edge)"
            options.longEdge = edge
            let report = try await engine.deliver(options.plan([flat])[0], folder: folder, options: options)
            guard let url = report.written.first,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw Failure("Expected a flat JPEG.")
            }
            let w = image.width, h = image.height
            var pixels = [UInt8](repeating: 0, count: w * h)
            try pixels.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                    throw Failure("Cannot sample JPEG brightness.")
                }
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            let reference = level ?? Int(pixels[(h / 2) * w + w / 2])
            level = reference
            try expect(max(w, h) == edge && pixels.allSatisfy { abs(Int($0) - reference) <= 4 },
                       "flat JPEG has no bright border at \(edge) px")
        }
    }

    static func checkJPEGColour(engine: Imaging, folder: URL) async throws {
        let canvas = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        canvas.setFillColor(red: 197 / 255, green: 189 / 255, blue: 187 / 255, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let url = folder.appending(path: "pale-pink.jpg")
        var options = ExportOptions()
        options.quality = 0.1
        try await engine.writeRenderedJPEG(canvas.makeImage()!, to: url, options: options)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("Missing pink JPEG.") }
        let rgb = try patch(image, at: CGPoint(x: 0.5, y: 0.5))
        try expect(rgb[0] - rgb[1] >= 4, "pale pink stays pink at minimum JPEG quality")
    }

    static func checkJPEGSize(engine: Imaging, jpeg: Photo, dng: Photo, folder: URL) async throws {
        try await checkJPEGColour(engine: engine, folder: folder)
        let largest = Int.max / 1000
        try expect(ExportOptions.byteLimit(kilobytes: 1) == 1000 &&
                   ExportOptions.byteLimit(kilobytes: largest) == largest * 1000 &&
                   ExportOptions.byteLimit(kilobytes: largest + 1) == nil &&
                   ExportOptions.byteLimit(kilobytes: 0) == nil &&
                   ExportOptions.byteLimit(kilobytes: -1) == nil, "decimal JPEG limits reject invalid and overflowing sizes")

        func encode(_ prefix: String, _ settings: ExportOptions) async throws -> Data {
            var options = settings
            options.prefix = prefix
            let report = try await engine.deliver(options.plan([jpeg])[0], folder: folder, options: options)
            guard report.failed.isEmpty, let url = try report.renderedFile?.verifiedURL(), report.written == [url] else {
                throw Failure("Expected a rendered JPEG for \(prefix).")
            }
            return try Data(contentsOf: url)
        }

        var options = ExportOptions()
        options.longEdge = 513
        let normal = try await encode("normal", options)
        options.maxJPEGBytes = normal.count
        try expect(try await encode("exact", options) == normal, "exact byte limit preserves the requested JPEG quality")
        options.maxJPEGBytes = normal.count * 2
        try expect(try await encode("ample", options) == normal, "ample byte limit does not raise JPEG quality")

        // Derive the budget from this platform's encoder, independent of ImageIO version.
        var minimum = options
        minimum.maxJPEGBytes = nil
        minimum.quality = 0.1
        let smallest = try await encode("minimum", minimum)
        minimum.maxJPEGBytes = smallest.count - 1
        minimum.prefix = "below-floor"
        let floor = try await engine.deliver(minimum.plan([jpeg])[0], folder: folder, options: minimum)
        try expect(floor.failed.count == 1 && floor.written.isEmpty && floor.renderedFile == nil,
                   "JPEG size limit never lowers quality below ten percent")
        let limit = (normal.count + smallest.count) / 2
        options.maxJPEGBytes = limit
        let data = try await encode("limited", options)
        try expect(data.count <= limit && limit < normal.count, "tight JPEG limit reduces encoded size")
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("Invalid limited JPEG.") }
        try expect(image.width == 342 && image.height == 513, "limited JPEG retains rotation and custom long edge")
        try expect(data.range(of: Data("Test Camera".utf8)) == nil &&
                   data.range(of: Data("Exposure2012".utf8)) == nil, "limited JPEG omits source camera and Develop settings")

        options.format = .both
        options.prefix = "impossible"
        options.maxJPEGBytes = 1
        let report = try await engine.deliver(options.plan([jpeg, dng])[0], folder: folder, options: options)
        try expect(report.failed.count == 1 && report.renderedFile == nil &&
                   !FileManager.default.fileExists(atPath: folder.appending(path: "impossible-0001.jpg").path),
                   "unattainable JPEG limit leaves no output or handoff")
        try expect(try report.written == [folder.appending(path: "impossible-0001.DNG")] &&
                   Data(contentsOf: report.written[0]) == Data(contentsOf: dng.url),
                   "paired RAW copy remains byte-identical when JPEG cannot fit")
    }

    /// Some checks take long and share nothing, so they run beside others, each with a folder and an engine of its own.
    static func apart(file: StaticString = #fileID, line: Int = #line, _ checks: @Sendable (URL, Imaging) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = ContinuousClock.now
        try await checks(root, Imaging(previews: try Project.fixture(at: root.appending(path: ".library")).previews))
        // A group can include a whole editing session, notably cameraNoiseChecks. Report it even then.
        let took = start.duration(to: .now)
        if took > .seconds(30) { print("SLOW \(took.components.seconds) s · \(file):\(line)") }
    }

    static func pictureChecks() async throws {
        async let crops: Void = apart { try await CropChecks.run($0, engine: $1) }
        async let noise: Void = apart { root, _ in try await cameraNoiseChecks(root) }
        async let versions: Void = apart { root, _ in try await renderingChecks(root: root) }
        async let stale: Void = staleChecks()
        try await subjectChecks()
        try await brushChecks()
        try await maskPlaceCheck()
        try await maskTurnCheck()
        try await maskGuardOnPicture()
        _ = try await (crops, versions, stale, noise)
    }

    static func fileChecks(root: URL) async throws {
        async let settings: Void = apart { root, _ in try await editSettingsChecks(root: root) }
        // Pictures, but the file checks leave a core to spare for them.
        async let tools: Void = apart { try await EditToolChecks.run($0, engine: $1) }
        try await run(home: root)
        _ = try await (settings, tools)
    }

    static func main() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        // Only the earlier-project child needs the home its parent prepared.
        let child = CommandLine.arguments.dropFirst().first == "--move-earlier"
        guard child ? ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]?.isEmpty == false : setenv("FLOWSTATE_HOME", root.path, 1) == 0 else {
            print("FAIL Cannot give the checks a private home")
            exit(1)
        }
        reportCrashesHere()
        setvbuf(stdout, nil, _IOLBF, 0) // A log shows each line at its own time.
        do {
            defer { try? FileManager.default.removeItem(at: root) }
            if CommandLine.arguments.dropFirst().first == "--export-memory" { return try await exportMemory() }
            if CommandLine.arguments.dropFirst().first == "--cli-parity" {
                return try await cliParity(Array(CommandLine.arguments.dropFirst(2)), in: root)
            }
            if CommandLine.arguments.dropFirst().first == "--cli-warm" {
                return try await cliWarm(Array(CommandLine.arguments.dropFirst(2)), in: root)
            }
            if CommandLine.arguments.dropFirst().first == "--brush-timing" { return try await brushTiming() }
            if CommandLine.arguments.dropFirst().first == "--brush-crash" { return try await brushCrash() }
            if CommandLine.arguments.dropFirst().first == "--move-earlier" { return try await moveEarlierProject() }
            if realFile { return try await realFileCheck() }
            if CommandLine.arguments.dropFirst().first == "--subject-only" {
                try await subjectChecks()
                return try await subjectFiles()
            }
            if CommandLine.arguments.dropFirst().first == "--noise-only" { return try await apart { root, _ in try await cameraNoiseChecks(root) } }
            if CommandLine.arguments.dropFirst().first == "--small-only" { return try await apart { root, _ in try await smallNoiseChecks(root) } }
            if CommandLine.arguments.dropFirst().first == "--shared-picture-only" {
                return try await apart { root, _ in try await sharedPictureChecks(root) }
            }
            if CommandLine.arguments.dropFirst().first == "--brush-only" {
                try await subjectChecks()
                return try await brushChecks()
            }
            if CommandLine.arguments.dropFirst().first == "--stale-only" { return try await staleChecks() }
            // Neither half reads what the other made. FLOWSTATE_PART=0/2 runs the pictures and the rendering versions, 1/2 the files.
            let part = ProcessInfo.processInfo.environment["FLOWSTATE_PART"]
            if part != "0/2" {
                try await photoBudgetWakeCheck()
                try await silentReadChecks()
                // The time of the last edit belongs to the whole process. No other slider may move yet.
                try await apart { _, engine in try await waitsForEdits(engine) }
            }
            // Memory counts for the whole process, so nothing else may run yet.
            if part != "1/2" {
                try await gridMemoryChecks()
                try await auditMemoryChecks()
                try await exportMemoryChecks()
                try await apart { root, _ in try await smallNoiseChecks(root) }
            }
            switch part {
            case nil:
                async let pictures: Void = pictureChecks()
                try await fileChecks(root: root)
                try await pictures
            case "0/2": try await pictureChecks()
            case "1/2": try await fileChecks(root: root)
            case let part?: throw Failure("FLOWSTATE_PART is \(part), not 0/2 or 1/2")
            }
        }
        catch {
            // An error from macOS does not say so itself. The last PASS above tells how far the checks came.
            let text = error.localizedDescription
            print(text.hasPrefix("FAIL") ? text : "FAIL \(text)")
            exit(1)
        }
    }
}
