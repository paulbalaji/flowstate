import Foundation
import Grain
import ImageIO
import UniformTypeIdentifiers

extension Checks {
    static func filterChecks(_ sample: Photo, engine: Imaging) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try await engine.preview(sample, edge: 128)
        func frame(_ name: String, serial: String?, iso: Int, at time: String, model: String = "Test Body",
                   speed: Int? = nil, index: Int? = nil, fraction: String? = nil) async throws -> Photo {
            let file = folder.appending(path: name + ".jpg")
            guard let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Failure("Cannot write metadata fixture.") }
            var properties = [CFString: Any]()
            if let serial {
                properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFModel: model]
                var exif: [CFString: Any] = [
                    kCGImagePropertyExifBodySerialNumber: serial,
                    kCGImagePropertyExifLensModel: "Test Zoom", kCGImagePropertyExifFocalLength: 28.5,
                    kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifExposureTime: 0.004,
                    kCGImagePropertyExifISOSpeedRatings: [iso], kCGImagePropertyExifDateTimeOriginal: time
                ]
                exif[kCGImagePropertyExifSubsecTimeOriginal] = fraction
                exif[kCGImagePropertyExifISOSpeed] = speed
                exif[kCGImagePropertyExifRecommendedExposureIndex] = index
                properties[kCGImagePropertyExifDictionary] = exif
            }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw Failure("Invalid metadata fixture.") }
            return try await engine.ingest(file)
        }

        let start = "2026:01:31 23:58:00", end = "2026:02:01 00:05:00"
        var first = try await frame("A1", serial: "001", iso: 80, at: start)
        var second = try await frame("A2", serial: "001", iso: 400, at: end)
        var other = try await frame("B1", serial: "002", iso: 400, at: end)
        let empty = try await frame("NoData", serial: nil, iso: 0, at: "")

        // A hidden original must stay addressable after relinking, backing up
        // and filtering the stack down to just the chosen frame.
        var burst = [
            try await frame("Last", serial: "001", iso: 80, at: end, fraction: "150"),
            try await frame("First", serial: "001", iso: 80, at: "2026:02:01 00:04:59", fraction: "80"),
            try await frame("Middle", serial: "001", iso: 80, at: end, fraction: "00"),
            try await frame("After", serial: "001", iso: 80, at: end, fraction: "500001"),
            try await frame("Other", serial: "002", iso: 80, at: end, fraction: "10")
        ]
        let plan = StackPlan(burst, slots: Array(burst.indices))
        try expect(plan.members.map(\.slot) == [1, 2, 0], "only consecutive shots from the same body form a burst")
        for member in plan.members { burst[member.slot].stack = member.stack }
        burst[0].rating = 5
        let library = try Catalogue.fixture(at: folder.appending(path: "Bursts"))
        try library.save(burst)
        let moved = folder.appending(path: "Moved.jpg")
        try FileManager.default.moveItem(at: burst[0].url, to: moved)
        _ = try await library.relink(burst[0], to: moved)
        let backup = folder.appending(path: "Bursts.flowstate")
        try await library.backup(to: backup)
        let saved = try Catalogue.project(backup, cache: folder.appending(path: "Preview")).load()
        let projection = PhotoModel()
        projection.update(saved, at: Array(saved.indices))
        let closed = projection.query(SavedFilter(name: "")).slots
        try expect(closed == [1, 3, 4] && projection.find(saved[0].id, visible: true) == nil &&
                   saved[0].url == moved && saved[0].stack == burst[0].stack && saved[0].copyVersion().stack == nil,
                   "a closed stack selects only the top and survives backup and relocation")
        try expect(projection.query(SavedFilter(name: "", stars: 5)).slots == [0],
                   "a filter reveals the matching member when the top is excluded")
        projection.expand(at: 0, true)
        try expect(projection.query(SavedFilter(name: "")).slots == [1, 2, 0, 3, 4],
                   "expanded stack restores every frame in capture order")

        var reference = first, target = second
        reference.edits.exposure = 0.5
        target.edits.exposure = 3
        try expect(target.matchedExposure(to: reference) == .matched(-1.82),
                   "matching ISO 400 to ISO 80 replaces the target edit with the adjusted reference")
        var mixed = try await frame("C1", serial: "003", iso: 160, at: end, model: "Other Body")
        try expect(mixed.camera != first.camera && mixed.matchedExposure(to: reference) == .matched(-0.5),
                   "different camera models use the same capture arithmetic")
        mixed.exif?.shutter = 0.002
        mixed.exif?.aperture = 5.6
        try expect(mixed.matchedExposure(to: reference) == .matched(2.5), "shutter and ISO cancel before aperture")
        mixed.exif?.shutter = 0.00025
        try expect(mixed.matchedExposure(to: reference) == .outOfRange, "skip matches beyond the slider")
        mixed.exif?.iso = nil
        try expect(mixed.matchedExposure(to: reference) == .missingMetadata &&
                   target.matchedExposure(to: empty) == .missingMetadata, "incomplete settings on either side skip the match")

        let high = try await frame("High", serial: "001", iso: 65_535, at: start, speed: 102_400)
        let higher = try await frame("Higher", serial: "001", iso: 65_535, at: start, index: 204_800)
        let unknown = try await frame("Unknown", serial: "001", iso: 65_535, at: start)
        try expect(high.exif?.iso == 102_400 && higher.exif?.iso == 204_800 &&
                   higher.matchedExposure(to: high) == .matched(-1), "read high ISO from JPEG speed and exposure index")
        try expect(unknown.exif?.iso == nil && unknown.matchedExposure(to: high) == .missingMetadata,
                   "a saturated JPEG ISO rating alone cannot determine exposure")

        first.flag = .pick
        second.flag = .pick
        other.flag = .reject
        let all = [first, second, other, empty]
        try expect(first.exif?.serial == "001" && first.matches("001") &&
                   MetadataField.focalLength.value(of: first) == .number(28.5) &&
                   MetadataField.aperture.value(of: first) == .number(2.8) &&
                   MetadataField.shutter.value(of: first) == .number(0.004) && first.settings.contains("1/250 s"),
                   "ingest structured EXIF and keep serial leading zeroes")
        var phone = first
        phone.exif?.aperture = 1.79986
        try expect(phone.cameraSettings.display.contains("ƒ/1.8  ·") &&
                   MetadataField.aperture.value(of: phone) == .number(1.79986) &&
                   MetadataField.aperture.label(.number(0.94992)) == "ƒ/0.95" &&
                   MetadataField.aperture.label(.number(4)) == "ƒ/4",
                   "round the displayed aperture without rounding the EXIF or filter value")
        var filter = MetadataFilter()
        try expect(filter.counts(for: .camera, in: all) == [.text("Test Body"): 3, .missing: 1] &&
                   filter.counts(for: .body, in: all) == [.text("Test Body · 001"): 2, .text("Test Body · 002"): 1, .missing: 1],
                   "individual body counts within one camera model")
        try expect(MetadataField.allCases.filter { $0 != .flag }.allSatisfy { $0.value(of: empty) == .missing },
                   "absent EXIF yields missing values")
        filter.select(.iso, value: .missing)
        try expect(all.filter { filter.matches($0) }.map(\.id) == [empty.id], "missing EXIF can be selected")
        filter.select(.iso, value: .number(400), through: .number(80))
        filter.select(.capture, value: .text(start), through: .text(end))
        filter.select(.camera, value: .text("Test Body"))
        filter.select(.body, value: .text("Test Body · 001"))
        filter.select(.lens, value: .text("Test Zoom"))
        try expect(all.filter { filter.matches($0) }.map(\.id) == [first.id, second.id] &&
                   filter.counts(for: .body, in: all).count == 2,
                   "combine inclusive numeric and date ranges with camera, lens and body filters")
        filter.select(.flag, value: .text("Picked"))
        filter.select(.iso, value: .number(400))
        try expect(filter.counts(for: .body, in: all) == [.text("Test Body · 001"): 1] &&
                   filter.counts(for: .iso, in: all) == [.number(80): 1, .number(400): 1],
                   "counts apply all other constraints, including flags")
        var corrected = all
        for i in corrected.indices where filter.matches(corrected[i]) {
            TimeCorrection.shift(seconds: 60).apply(to: &corrected[i])
        }
        try expect(corrected.map(\.displayCapture) == [start, "2026:02:01 00:06:00", end, ""] &&
                   !corrected.contains(where: { filter.matches($0) }), "time correction updates only matches and moves them outside the range")
        filter.ranges.removeAll()
        try expect(corrected.allSatisfy { filter.matches($0) }, "clear all metadata filters")

        let stats = ShootingStats(all, by: .iso)
        try expect(stats.overall.total == 4 && stats.overall.picks == 2 && stats.overall.keeperRate == 0.5 &&
                   stats.rejected == 1 && stats.unflagged == 1 && stats.counts[.missing]?.total == 1 &&
                   stats.counts[.number(400)]?.total == 2 && stats.counts[.number(400)]?.keeperRate == 0.5,
                   "keeper rate includes unflagged photos and counts missing EXIF")
        let noMetadata = ShootingStats([empty], by: .lens)
        let noPhotos = ShootingStats([], by: .aperture)
        try expect(noMetadata.counts[.missing]?.keeperRate == 0 && noPhotos.overall.keeperRate == nil &&
                   noPhotos.counts.isEmpty, "untagged and empty views have distinct denominators")
        filter.select(.body, value: MetadataField.body.value(of: first))
        let scoped = all.filter { filter.matches($0) }
        for field in [MetadataField.camera, .body, .lens, .iso, .focalLength, .aperture, .shutter] {
            let grouped = ShootingStats(scoped, by: field)
            guard grouped.counts.values.reduce(0, { $0 + $1.total }) == 2, grouped.overall.keeperRate == 1 else {
                throw Failure("Incorrect filtered counts for " + field.rawValue)
            }
        }
        try expect(scoped.count == 2, "each statistics group uses only the filtered photos")

        filter.select(.camera, value: .text("Test Body"))
        filter.select(.capture, value: .text(start), through: .text(end))
        let smart = SavedFilter(name: "Birds", search: "bird", credit: "Sam", stars: 4, exact: true, metadata: filter)
        let project = folder.appending(path: "Project")
        let catalogue = try Catalogue.fixture(at: project)
        try catalogue.saveFilters([smart])
        let reopened = try Catalogue.fixture(at: project).savedFilters()
        try expect(reopened == [smart] && reopened.first?.metadata.matches(first) == true &&
                   reopened.first?.metadata.matches(other) == false, "smart collection saves camera, time, search, credit and rating")
        let independent = try Catalogue.fixture(at: folder.appending(path: "Independent"))
        try expect(try independent.savedFilters().isEmpty, "smart collections are project specific")
        var tagged = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any] ?? [:]
        tagged["tags"] = ["bird"]
        var later = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: tagged))
        later.rating = 4
        later.photographer = "Sam"
        try expect(!smart.matches(later), "automatic labels cannot put unrelated photos in a saved collection")
        later.albums.insert("Birds")
        try expect(smart.matches(later) && !smart.matches(first), "saved filters match new photos with the requested collection and credit")
        later.rating = 5
        try expect(!smart.matches(later), "saved exact rating excludes higher ratings")
        try catalogue.saveFilters([])
        try expect(try Catalogue.fixture(at: project).savedFilters().isEmpty, "deleting a smart collection survives reopen")

        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any] ?? [:]
        legacy["exif"] = nil
        legacy["settings"] = "28 mm  ·  ƒ/1.79986  ·  1/250 s  ·  ISO 80"
        let old = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: legacy))
        try expect(old.exif == nil && MetadataField.body.value(of: old) == .missing &&
                   MetadataField.focalLength.value(of: old) == .number(28) && MetadataField.iso.value(of: old) == .number(80) &&
                   old.cameraSettings.display == "28 mm  ·  ƒ/1.8  ·  1/250 s  ·  ISO 80" &&
                   MetadataField.aperture.value(of: old) == .number(1.79986) && MetadataField.shutter.value(of: old) == .number(0.004),
                   "older catalogues use stored display values without inventing a serial")
    }
}
