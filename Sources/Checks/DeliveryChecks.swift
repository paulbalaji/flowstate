import Foundation
import Grain
import ImageIO

extension Checks {
    @MainActor static func dngReplacement(_ photo: Photo, engine: Imaging, folder: URL) async throws {
        let out = folder.appending(path: "Replace DNG")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let copy = out.appending(path: photo.url.lastPathComponent)
        var options = ExportOptions()
        (options.format, options.conflict) = (.raw, .replace)
        for edited in [false, true] {
            let xml = """
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:HasCrop="False" \(edited ? #"c:Exposure2012="+1.50""# : "")/>
            </r:RDF>
            """
            let project = try Catalogue.fixture(at: folder.appending(path: "Receipt-\(edited)"))
            let journal = Catalogue.Journal(project)
            let file = project.previews.appending(path: photo.name)
            try syntheticDNG(model: "Synthetic", at: file, xmp: xml)
            let earlier = try await engine.ingest(file)
            try project.save([earlier])
            let previous = try Data(contentsOf: file)
            let sent = try await engine.deliver(options.plan([earlier])[0], folder: out, options: options, journal: journal)
            try expect(sent.written == [copy] && sent.warnings.isEmpty, "A DNG export has a receipt")
            let unknown = try await engine.prepareExport([photo], catalogue: [photo], folder: out, options: options)
            try expect(unknown.replacements.isEmpty && unknown.warning?.contains("Choose Number") == true,
                       "Without a match or receipt, Replace explains how to keep both RAW files")
            let batch = try await engine.prepareExport([photo], catalogue: [photo], folder: out, options: options, journal: journal) {
                _ in throw POSIXError(.ENOTSUP)
            }
            try expect(batch.replacements == [copy.lastPathComponent] && batch.replacedEdits == (edited ? 1 : 0),
                       "Replace warns only for a DNG with edits")
            if !edited { try FileManager.default.removeItem(at: copy) }
            else {
                let result = try await engine.export(batch)
                let backup = out.appending(path: copy.deletingPathExtension().lastPathComponent + "-2.DNG")
                try expect(try result.first?.retainedPrevious == true && Data(contentsOf: backup) == previous &&
                           Data(contentsOf: copy) == Data(contentsOf: photo.url), "Replace keeps the edited DNG intact without a Trash")
            }
        }
    }

    @MainActor static func deliveryCredit(_ source: Photo, engine: Imaging, folder: URL) async throws {
        let tagged = folder.appending(path: "location.jpg")
        guard let input = CGImageSourceCreateWithURL(source.url as CFURL, nil),
              let pixels = CGImageSourceCreateImageAtIndex(input, 0, nil),
              let writer = CGImageDestinationCreateWithURL(tagged as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw Failure("Cannot prepare location fixture.")
        }
        let metadata: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 30, kCGImagePropertyGPSLongitudeRef: "E"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifBodySerialNumber: "Secret123",
                kCGImagePropertyExifDateTimeOriginal: "2024:02:29 23:59:59",
                kCGImagePropertyExifDateTimeDigitized: "2024:02:29 23:59:59",
                kCGImagePropertyExifOffsetTimeOriginal: "+05:45", kCGImagePropertyExifOffsetTimeDigitized: "+05:45",
                kCGImagePropertyExifSubsecTimeOriginal: "071", kCGImagePropertyExifSubsecTimeDigitized: "071"
            ],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test Camera"]
        ]
        CGImageDestinationAddImage(writer, pixels, metadata as CFDictionary)
        guard CGImageDestinationFinalize(writer), let file = CGImageSourceCreateWithURL(tagged as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyGPSDictionary] != nil,
              (props[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifBodySerialNumber] as? String == "Secret123"
        else { throw Failure("Missing GPS or serial number in the test original.") }
        var photo = try await engine.ingest(tagged)
        TimeCorrection.shift(seconds: 7200).apply(to: &photo)
        photo.edits = source.edits
        photo.photographer = "François"
        photo.copyright = "© North Press"
        photo.editKeywords("Coast, Water, coast, Cafe\u{301}, Café, Musée", replacing: [])
        photo.editKeywords("", replacing: ["Muse\u{301}e"])
        let catalogue = try Catalogue.fixture(at: folder.appending(path: "Credits"))
        try catalogue.save([photo])
        guard let saved = try catalogue.load().first else { throw Failure("Lost credited photo.") }
        try expect(saved.matches("press François water Cafe\u{301}") && !saved.matches("Musée") &&
                   saved.keywords == ["Coast", "Water", "Café"] && saved.keywords.last?.utf8.elementsEqual("Café".utf8) == true,
                   "catalogue preserves searchable credit, copyright and keywords")
        var settings = ExportOptions()
        settings.includeCredit = true
        settings.maxJPEGBytes = 200_000
        settings.longEdge = 777
        settings.conflict = .number
        settings.prefix = "Proof"
        let presets = try ExportPreset.change([], name: "Proofs", settings: settings)
        let renamed = try ExportPreset.change(presets, original: "Proofs", name: "Web")
        let reloaded = try ExportPreset.load(JSONEncoder().encode(renamed))
        try expect(reloaded.first?.settings == settings, "rename and reload keep size, naming and privacy choices")
        settings.includeCredit = false
        let privateSet = try ExportPreset.change(reloaded, original: "Web", name: "Web", settings: settings)
        try expect(privateSet.first?.settings == settings, "update a saved preset to omit attribution")
        do {
            _ = try ExportPreset.change(privateSet, name: "web", settings: presets[0].settings)
            throw Failure("Overwrote a saved preset.")
        } catch let failure as Failure where failure.errorDescription == "An export preset already has that name." {
            try expect(try ExportPreset.change(privateSet, original: "Web").isEmpty, "delete just the chosen preset")
        }
        let cafe = try ExportPreset.change([], name: "Café", settings: settings)
        for duplicate in ["Cafe\u{301}", "CAFÉ", "cAfE\u{301}"] {
            do {
                _ = try ExportPreset.change(cafe, name: duplicate, settings: presets[0].settings)
                throw Failure("Accepted a duplicate preset with different privacy settings.")
            } catch let failure as Failure where failure.errorDescription == "An export preset already has that name." {}
        }
        let unique = try ExportPreset.change(cafe, name: "Cafe", settings: presets[0].settings)
        try expect(unique.count == 2, "preset names distinguish accents but reject case and composition duplicates")
        let duplicate = try ExportPreset.change([], name: "CAFE\u{301}", settings: presets[0].settings)
        do {
            _ = try ExportPreset.load(JSONEncoder().encode(cafe + duplicate))
            throw Failure("Loaded ambiguous export privacy settings.")
        } catch let failure as Failure where failure.errorDescription == "An export preset already has that name." {}
        let journal = Catalogue.Journal(catalogue)
        for format in [ExportFormat.jpeg, .tiff] {
            for include in [false, true] {
                var options = include ? reloaded[0].settings : privateSet[0].settings
                options.format = format
                options.prefix = include ? "credited" : "private"
                let report = try await engine.deliver(options.plan([saved])[0], folder: folder, options: options, journal: journal)
                guard let file = report.written.first,
                      let image = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] else {
                    throw Failure("Missing \(format) export. \(report.failed)")
                }
                let hit = try await journal.findOriginal(file, in: [saved], engine: engine).matches.first
                try expect(hit?.exact == true && hit?.record?.settings == options, "receipt matches the finished \(format) file")
                let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
                let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
                let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                if format == .jpeg {
                    try expect(exif?[kCGImagePropertyExifPixelXDimension] as? Int == properties[kCGImagePropertyPixelWidth] as? Int
                               && exif?[kCGImagePropertyExifPixelYDimension] as? Int == properties[kCGImagePropertyPixelHeight] as? Int,
                               "JPEG EXIF dimensions match the exported pixels")
                }
                try expect(exif?[kCGImagePropertyExifDateTimeOriginal] as? String == "2024:03:01 01:59:59"
                           && exif?[kCGImagePropertyExifDateTimeDigitized] as? String == "2024:03:01 01:59:59"
                           && exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String == "+05:45"
                           && exif?[kCGImagePropertyExifOffsetTimeDigitized] as? String == "+05:45"
                           && exif?[kCGImagePropertyExifSubsecTimeOriginal] as? String == "071"
                           && exif?[kCGImagePropertyExifSubsecTimeDigitized] as? String == "071"
                           && tiff?[kCGImagePropertyTIFFDateTime] == nil,
                           "\(format) carries the shifted clock, zone and fractions regardless of credit")
                let tags = CGImageSourceCopyMetadataAtIndex(image, 0, nil)
                let packet = tags.flatMap { CGImageMetadataCreateXMPData($0, nil) }
                    .map { String(decoding: $0 as Data, as: UTF8.self) } ?? ""
                try expect(iptc?[kCGImagePropertyIPTCCredit] as? String == (include ? photo.photographer : nil)
                           && iptc?[kCGImagePropertyIPTCCopyrightNotice] as? String == (include ? photo.copyright : nil)
                           && iptc?[kCGImagePropertyIPTCKeywords] as? [String] == (include ? photo.keywords : nil)
                           && properties[kCGImagePropertyGPSDictionary] == nil && exif?[kCGImagePropertyExifBodySerialNumber] == nil
                           && tiff?[kCGImagePropertyTIFFModel] == nil && !packet.contains("camera-raw-settings")
                           && !packet.contains("SerialNumber") && !packet.contains("GPSLatitude"),
                           "\(format) includes only requested catalogue fields (credit enabled \(include))")
            }
        }
        // Check the metadata as written by this Mac, including fields which
        // ImageIO adds only to larger images.
        let wide = folder.appending(path: "wide.jpg")
        try fixture(at: wide, stripes: true, width: 4200, height: 128)
        var credited = try await engine.ingest(wide)
        credited.photographer = photo.photographer
        credited.copyright = photo.copyright
        for edge in [4096, 4200] {
            var options = ExportOptions()
            options.includeCredit = true
            options.longEdge = edge
            var reference: NSDictionary?
            for quality in [1, options.quality, 0.1] {
                options.prefix = UUID().uuidString
                options.quality = quality
                let receipt = try await engine.deliver(options.plan([credited])[0], folder: folder, options: options)
                guard let file = try receipt.renderedFile?.verifiedURL(),
                      let image = CGImageSourceCreateWithData(try Data(contentsOf: file) as CFData, nil),
                      let fields = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) else { throw Failure("Missing JPEG credit.") }
                if edge > 4096 {
                    let tiff = (fields as NSDictionary)[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                    try expect(tiff?[kCGImagePropertyTIFFArtist] as? String == credited.photographer, "Large JPEG keeps Artist at \(quality)")
                }
                if let reference {
                    try expect(reference.isEqual(fields), "JPEG metadata matches maximum quality at \(edge) px and \(quality)")
                } else {
                    reference = fields as NSDictionary
                }
            }
        }
        photo.editKeywords((0..<4000).map { "keyword-\($0)" }.joined(separator: ","), replacing: photo.keywords)
        var large = ExportOptions()
        large.includeCredit = true
        large.prefix = "many-keywords"
        let report = try await engine.deliver(large.plan([photo])[0], folder: folder, options: large)
        guard let file = try report.renderedFile?.verifiedURL(),
              let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] else {
            throw Failure("Missing JPEG with a large keyword list. \(report.failed)")
        }
        try expect(try Data(contentsOf: file).range(of: Data("keyword-3999".utf8)) != nil &&
                   exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2024:03:01 01:59:59",
                   "keywords that exceed the IPTC limit survive in XMP alongside the capture time")
    }

    @MainActor static func retryOriginalChecks(_ source: Photo, engine: Imaging, folder: URL, sensitive: Bool = false) async throws {
        enum Change { case added, hardLink, symbolicFile, symbolicFolder, relinked, moved, distinctCase }
        let files = FileManager.default
        let changes: [Change] = sensitive ? [.distinctCase] : [.added, .hardLink, .symbolicFile, .symbolicFolder, .relinked, .moved]
        for change in changes {
            let root = folder.appending(path: "Retry-\(change)")
            let db = try Catalogue.fixture(at: root)
            let input = root.appending(path: "Source.jpg")
            let bytes = try Data(contentsOf: source.url)
            try bytes.write(to: input)
            var photo = try await engine.ingest(input)
            photo.edits.exposure = 1
            try db.save([photo])
            try files.removeItem(at: input)
            let target = root.appending(path: "Café-0001.jpg")
            let previous = root.appending(path: "Camera.jpg")
            try fixture(at: target, stripes: true)
            let original = try Data(contentsOf: target)
            var options = ExportOptions()
            options.prefix = "Café"
            options.conflict = .replace
            let plan = try await engine.prepareExport([photo], catalogue: [photo], folder: root, options: options) { _ in
                throw POSIXError(.ENOTSUP)
            }
            let journal = Catalogue.Journal(db)
            let failed = try await engine.export(plan, journal: journal)
            guard plan.replacements == [target.lastPathComponent], let retry = plan.retry(failed) else {
                throw Failure("Missing offline replacement")
            }
            try bytes.write(to: input)
            let camera: URL
            switch change {
            case .added:
                camera = root.appending(path: "Cafe\u{301}-0001.jpg")
            case .hardLink:
                camera = previous
                try files.linkItem(at: target, to: camera)
            case .symbolicFile:
                camera = previous
                try files.createSymbolicLink(at: camera, withDestinationURL: target)
            case .symbolicFolder:
                let alias = folder.appending(path: "Alias")
                try files.createSymbolicLink(at: alias, withDestinationURL: root)
                camera = alias.appending(path: target.lastPathComponent)
            case .relinked, .moved:
                try original.write(to: previous)
                let old = try await engine.ingest(previous)
                try db.save([old])
                if change == .moved { try files.removeItem(at: target); try files.moveItem(at: previous, to: target) }
                else { try files.removeItem(at: previous) }
                camera = target
                try await db.relink(old, to: camera)
            case .distinctCase:
                camera = root.appending(path: "CAFÉ-0001.JPG")
                try original.write(to: camera, options: .withoutOverwriting)
            }
            if change != .relinked && change != .moved { try db.save([try await engine.ingest(camera)]) }
            func inode() throws -> NSNumber? {
                try files.attributesOfItem(atPath: camera.path)[.systemFileNumber] as? NSNumber
            }
            let before = try inode()
            let result = try await engine.export(retry, journal: journal)[0]
            try expect(try result.failed == [target.lastPathComponent + " · Original photo protected."] &&
                       result.written.isEmpty && before != nil && inode() == before &&
                       Data(contentsOf: camera) == original && Data(contentsOf: target) == original,
                       "Retry protects the original in place after \(change)")
        }
    }

    @MainActor static func liveOriginalChecks(_ source: Photo, engine: Imaging, folder: URL) async throws {
        let root = folder.appending(path: "Live")
        let db = try Catalogue.fixture(at: root)
        let photos = [source] + (1...3).map { _ in source.copyVersion() }
        try db.save(photos)
        var options = ExportOptions()
        options.prefix = "Proof"
        options.conflict = .replace
        let files = FileManager.default
        let targets = try options.plan(photos).flatMap(\.filenames).map { root.appending(path: $0) }
        for url in targets { try fixture(at: url, stripes: true) }
        let original = try Data(contentsOf: targets[1])
        var camera = try await engine.ingest(targets[1])
        // Confirmed replacements run in order, one file per progress callback.
        let batch = try await engine.prepareExport(photos, catalogue: photos, folder: root, options: options) { _ in
            throw POSIXError(.ENOTSUP)
        }
        var errorDuringChange: Error?
        let reports = try await engine.export(batch, journal: Catalogue.Journal(db)) { count, _, _ in
            do {
                switch count {
                case 1: try db.save([camera])
                case 2:
                    try files.removeItem(at: camera.url)
                    camera = try await db.relink(camera, to: targets[2])[0]
                case 3:
                    try files.removeItem(at: targets[3])
                    try files.moveItem(at: camera.url, to: targets[3])
                    camera = try await db.relink(camera, to: targets[3])[0]
                default: break
                }
            } catch { errorDuringChange = error }
        }
        if let errorDuringChange { throw errorDuringChange }
        try expect(try reports.flatMap(\.written) == [targets[0]] &&
                   reports.flatMap(\.failed) == targets.dropFirst().map { $0.lastPathComponent + " · Original photo protected." } &&
                   Data(contentsOf: camera.url) == original,
                   "Replace protects the same original through Add, relink and move during one export")
    }

    @MainActor static func linkedOriginalChecks(_ source: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        let root = folder.appending(path: "Linked")
        let db = try Catalogue.fixture(at: root)
        let originals = root.appending(path: "Originals")
        try files.createDirectory(at: originals, withIntermediateDirectories: false)
        let camera = originals.appending(path: "Camera.jpg")
        let target = root.appending(path: "Print-0001.jpg")
        try fixture(at: camera, stripes: true)
        let photos = [source, try await engine.ingest(camera)]
        let originalBytes = try Data(contentsOf: camera)
        try fixture(at: target, stripes: true, width: 180)
        let bytes = try Data(contentsOf: target)
        try db.save(photos)
        func prepare(_ conflict: ExportConflict) async throws -> DeliveryBatch {
            var options = ExportOptions()
            options.prefix = "Print"
            options.conflict = conflict
            return try await engine.prepareExport([source], catalogue: photos, folder: root, options: options) { _ in
                throw POSIXError(.ENOTSUP)
            }
        }
        let confirmed = try await prepare(.replace)
        // The catalogue and confirmed file stay unchanged. Only the folder
        // holding the original now points at the confirmed file.
        try files.removeItem(at: camera)
        try files.createSymbolicLink(at: camera, withDestinationURL: target)
        let report = try await engine.export(confirmed, journal: Catalogue.Journal(db))[0]
        try expect(try confirmed.replacements == [target.lastPathComponent] && report.written.isEmpty &&
                   report.failed == ["Print-0001.jpg · Original photo protected."] && Data(contentsOf: camera) == bytes,
                   "Replace checks for new links in a previously inspected folder")

        // The original's link does not change; only a directory in its target moves.
        let bridge = root.appending(path: "Bridge", directoryHint: .isDirectory)
        for useJournal in [false, true] {
            try files.createDirectory(at: bridge, withIntermediateDirectories: false)
            try originalBytes.write(to: bridge.appending(path: target.lastPathComponent))
            try files.removeItem(at: camera)
            try files.createSymbolicLink(at: camera, withDestinationURL: bridge.appending(path: target.lastPathComponent))
            let redirected = try await prepare(.replace)
            try files.moveItem(at: bridge, to: root.appending(path: useJournal ? "HiddenJournal" : "HiddenNoJournal"))
            try files.createSymbolicLink(at: bridge, withDestinationURL: root)
            let protected = try await engine.export(redirected, journal: useJournal ? Catalogue.Journal(db) : nil)[0]
            try expect(try redirected.replacements == [target.lastPathComponent] && protected.written.isEmpty &&
                       protected.failed == ["Print-0001.jpg · Original photo protected."] && Data(contentsOf: camera) == bytes,
                       "Replace protects a linked original after its target directory moves")
            try files.removeItem(at: bridge)
        }
        try files.createSymbolicLink(at: bridge, withDestinationURL: root)

        try files.setAttributes([.posixPermissions: 0o100], ofItemAtPath: originals.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: originals.path) }
        do {
            _ = try await prepare(.replace)
            throw Failure("Replace accepted an unreadable folder of originals")
        } catch let failure as Failure {
            try expect(failure.errorDescription == "Cannot replace files because the photos in “Originals” could not be checked.",
                       "Replace refuses when a folder can be searched but not listed")
        }
        let skipped = try await engine.export(prepare(.skip), journal: Catalogue.Journal(db))[0]
        let numbered = try await engine.export(prepare(.number), journal: Catalogue.Journal(db))[0]
        try expect(try skipped.skipped == ["Print-0001.jpg · " + ExportConflict.skipped] &&
                   numbered.written == [root.appending(path: "Print-0001-2.jpg")] && Data(contentsOf: camera) == bytes,
                   "Skip and Add a number still deliver safely without listing the folder")
    }

    // Moving a photo in Finder leaves the project with its old path, in a folder that still exists.
    // That folder can also become a link to the new one, in the moment before a file is replaced.
    @MainActor static func misplacedOriginalChecks(_ source: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        for raw in [false, true] {
            let root = folder.appending(path: "Misplaced-\(raw)")
            let db = try Catalogue.fixture(at: root)
            func make(_ name: String) throws -> URL {
                let url = root.appending(path: name, directoryHint: .isDirectory)
                try files.createDirectory(at: url, withIntermediateDirectories: false)
                return url
            }
            let name = raw ? "DSC_0001.dng" : "DSC_0001.jpg"
            let shoot = try make("Shoot").appending(path: name), chosen = try make("Chosen"), later = try make("Later").appending(path: name)
            if raw {
                try noisyDNG.write(to: shoot)
                try (noisyDNG + [0, 0]).write(to: later)
            } else {
                try fixture(at: shoot, stripes: true)
                try fixture(at: later, stripes: false)
            }
            let bytes = try Data(contentsOf: shoot)
            let twin = try make("Twin").appending(path: name)
            try bytes.write(to: twin)
            let first = try await engine.ingest(shoot), second = try await engine.ingest(later)
            let third = try await engine.ingest(twin), version = first.copyVersion()
            let catalogue = [first, second, third, version]
            try db.save(catalogue)
            func export(_ photo: Photo) async throws -> (asked: [String], report: DeliveryReport) {
                var options = ExportOptions()
                options.format = raw ? .raw : .jpeg
                options.conflict = .replace
                let batch = try await engine.prepareExport([photo], catalogue: catalogue, folder: chosen, options: options) {
                    try FileManager.default.removeItem(at: $0)
                }
                return (batch.replacements, try await engine.export(batch, journal: Catalogue.Journal(db))[0])
            }
            let target = chosen.appending(path: name)
            // An earlier export makes way for the same photo and for another one.
            for photo in [first, first, second, first] { _ = try await export(photo) }
            let other = try await export(second)
            try expect(other.asked == [name] && other.report.written == [target], "Replace takes an earlier export, RAW \(raw)")
            try files.removeItem(at: target)
            try files.moveItem(at: shoot, to: target)
            let moved = try await export(second)
            try expect(try moved.asked.isEmpty && moved.report.written.isEmpty && Data(contentsOf: target) == bytes &&
                       moved.report.skipped == [name + " · Original photo protected."],
                       "Replace protects an original that was moved in Finder, RAW \(raw)")
        }
    }

    @MainActor static func movedOriginalWithoutJournal(_ source: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        let root = folder.appending(path: "MovedNoJournal")
        let shoot = root.appending(path: "Shoot"), chosen = root.appending(path: "Chosen")
        for url in [shoot, chosen] { try files.createDirectory(at: url, withIntermediateDirectories: true) }
        let before = shoot.appending(path: "Print-0001.jpg"), after = chosen.appending(path: "Print-0001.jpg")
        var options = ExportOptions()
        options.prefix = "Print"
        let firstExport = try await engine.prepareExport([source], catalogue: [source], folder: shoot, options: options)
        let firstReport = try await engine.export(firstExport)[0]
        try expect(firstReport.written == [before], "An earlier flowstate export is the original in the moved-photo check")
        let bytes = try Data(contentsOf: before)
        let photos = [source, try await engine.ingest(before)]
        try files.moveItem(at: before, to: after)
        options.conflict = .replace
        let batch = try await engine.prepareExport([source], catalogue: photos, folder: chosen, options: options)
        let report = try await engine.export(batch)[0]
        try expect(try batch.replacements.isEmpty && report.written.isEmpty &&
                   report.skipped == ["Print-0001.jpg · Original photo protected."] && Data(contentsOf: after) == bytes,
                   "Replace protects a Finder-moved earlier export without a journal")
    }

    static func conflictChecks(_ source: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        try await retryOriginalChecks(source, engine: engine, folder: folder)
        try await liveOriginalChecks(source, engine: engine, folder: folder)
        try await linkedOriginalChecks(source, engine: engine, folder: folder)
        try await misplacedOriginalChecks(source, engine: engine, folder: folder)
        try await movedOriginalWithoutJournal(source, engine: engine, folder: folder)
        let root = folder.appending(path: "conflicts")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let existing = root.appending(path: "Job-0001.jpg")
        let old = Data("previous".utf8)
        var options = ExportOptions()
        options.prefix = "Job"
        options.conflict = .replace
        func prepare(_ others: [Photo] = [], _ directory: URL? = nil) async throws -> DeliveryBatch {
            try await engine.prepareExport([source], catalogue: others, folder: directory ?? root, options: options)
        }
        let original = try Data(contentsOf: source.url)
        for hard in [false, true] {
            if hard { try files.linkItem(at: source.url, to: existing) }
            else { try files.createSymbolicLink(at: existing, withDestinationURL: source.url) }
            let guarded = try await prepare()
            let reports = try await engine.export(guarded)
            let reason = hard ? "Original photo protected." : "Cannot replace links or folders."
            try expect(try guarded.replacements.isEmpty && reports[0].skipped == ["Job-0001.jpg · " + reason]
                       && Data(contentsOf: source.url) == original, "protected original through a \(hard ? "hard" : "symbolic") link")
            try files.removeItem(at: existing)
        }
        try files.copyItem(at: source.url, to: existing)
        let other = try await engine.ingest(existing)
        let alias = folder.appending(path: "linked-folder")
        try files.createSymbolicLink(at: alias, withDestinationURL: root)
        options.prefix = "job"
        let protected = try await prepare([other], alias)
        let guarded = try await engine.export(protected)
        try expect(try protected.replacements.isEmpty && guarded[0].skipped == ["job-0001.jpg · Original photo protected."]
                   && Data(contentsOf: existing) == original, "unselected catalogue photo protected across folder alias and case")
        options.prefix = "Job"
        try files.removeItem(at: existing)
        for policy in [ExportConflict.skip, .number] {
            options.conflict = policy
            let report = try await engine.export(prepare([other]))[0]
            try expect(!files.fileExists(atPath: existing.path) && (policy == .skip
                       ? report.skipped == ["Job-0001.jpg · Original photo protected."]
                       : report.written.first?.lastPathComponent == "Job-0001-2.jpg"), "reserve missing original for \(policy)")
            for file in report.written { try files.removeItem(at: file) }
        }
        options.conflict = .replace
        try files.createDirectory(at: existing, withIntermediateDirectories: false)
        let unrelated = try await engine.export(prepare([other], folder))[0]
        try expect(unrelated.written.count == 1, "an inaccessible original elsewhere cannot block an export")
        try files.removeItem(at: existing)
        try old.write(to: existing)
        let replacement = try await prepare()
        try expect(replacement.replacements == ["Job-0001.jpg"], "ordinary output needs confirmation")
        try Data([9]).write(to: existing, options: .atomic)
        let stale = try await engine.export(replacement)
        try expect(try stale[0].failed == ["Job-0001.jpg · File changed since confirmation."]
                   && Data(contentsOf: existing) == Data([9]), "confirmation cannot replace a later arrival")
        guard let retry = replacement.retry(stale) else { throw Failure("Missing failed replacement") }
        let refused = try await engine.export(retry)
        try expect(try refused[0].failed == stale[0].failed && Data(contentsOf: existing) == Data([9]),
                   "retry cannot replace a file that appeared after confirmation")
        let saved = root.appending(path: "previous")
        let clash = try await engine.prepareExport([source], catalogue: [], folder: root, options: options) { url in
            try FileManager.default.moveItem(at: url, to: saved)
            // The new file must already be present when the previous one goes to Trash.
            guard try Data(contentsOf: existing).count > 500 else { throw Failure("Empty destination") }
            try old.write(to: existing, options: .atomic)
        }
        let blocked = try await engine.export(clash)[0]
        try expect(try blocked.written.isEmpty && blocked.failed.first?.contains("Previous file is in the Trash.") == true &&
                   Data(contentsOf: existing) == old && Data(contentsOf: saved) == Data([9]),
                   "replacement never vacates the destination and detects later changes")
        let second = root.appending(path: "next.jpg")
        try original.write(to: second)
        let next = try await engine.ingest(second)
        let batch = try await engine.prepareExport([source, next], catalogue: [], folder: root, options: options) { _ in
            throw POSIXError(.ENOTSUP)
        }
        let stopped = try await Task {
            try await engine.export(batch) { _, _, _ in withUnsafeCurrentTask { $0?.cancel() } }
        }.value
        let backup = root.appending(path: "Job-0001-2.jpg")
        try expect(try stopped.flatMap(\.written).map(\.lastPathComponent) == ["Job-0001.jpg"] &&
                   stopped[0].replaced.values.first?.contains(backup.lastPathComponent) == true &&
                   Data(contentsOf: backup) == old && Data(contentsOf: existing).count > 500 &&
                   !files.fileExists(atPath: root.appending(path: "Job-0002.jpg").path),
                   "stopping a batch reports the completed replacement and leaves the next file alone")
        guard let remaining = batch.retry(stopped) else { throw Failure("Lost unfinished export") }
        let finished = try await engine.export(remaining)
        try expect(try stopped.flatMap(\.missing).map(\.source.id) == [next.id] &&
                   finished.flatMap(\.written).map(\.lastPathComponent) == ["Job-0002.jpg"] &&
                   remaining.retry(finished) == nil && Data(contentsOf: backup) == old,
                   "retry keeps the interrupted sequence and leaves the completed replacement alone")
        options.conflict = .number
        let numbered = try await engine.export(prepare())
        try expect(numbered[0].written.first?.lastPathComponent == "Job-0001-3.jpg", "numbering preserves existing files")
        options.conflict = .replace
        let last = Data("most recent".utf8)
        try last.write(to: existing)
        let numberedBytes = try Data(contentsOf: numbered[0].written[0])
        let noTrash = try await engine.prepareExport([source], catalogue: [], folder: root, options: options) { _ in
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: ".Trashes/501"])
        }
        let kept = try await engine.export(noTrash)[0]
        let free = root.appending(path: "Job-0001-4.jpg")
        try expect(try kept.written == [existing] && kept.failed.isEmpty && Data(contentsOf: existing).count > 500 &&
                   kept.replaced[existing]?.contains(free.lastPathComponent) == true && Data(contentsOf: free) == last &&
                   Data(contentsOf: backup) == old && Data(contentsOf: numbered[0].written[0]) == numberedBytes,
                   "a missing Trash keeps the old export under a free number without overwriting other files")
        options.prefix = ""
        let same = try await prepare([], source.url.deletingLastPathComponent())
        try expect(same.replacements.isEmpty, "same-folder export cannot replace its own source")
    }
}
