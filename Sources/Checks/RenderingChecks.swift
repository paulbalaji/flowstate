import CoreGraphics
import Foundation
import Grain
import ImageIO
import SQLite3

extension Checks {
    // Stands in for the build that replaces this one.
    private static let nextVersion = Rendering.current + 1

    @MainActor static func renderingChecks(root: URL) async throws {
        let folder = root.appending(path: "Rendering")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await recordChecks(folder)
        try await existingCatalogueChecks(folder)
        try await switchChecks(folder)
        try await decoderChecks(folder)
        try await offlineEditChecks(folder)
        try await lensOnlyChecks(folder)
        try await profileChecks(folder)
        try nameChecks()
        try await secondVersionChecks(folder)
    }

    private static func recordChecks(_ folder: URL) async throws {
        let file = folder.appending(path: "Records.flowstate")
        let source = folder.appending(path: "records.jpg")
        try fixture(at: source, stripes: false)
        let engine = Imaging(previews: folder)
        var photo = try await engine.ingest(source)
        photo.edits.basic = BasicEdits()
        photo.edits.basic?.shadows = 18
        photo.edits.tint = 7
        try Catalogue.project(file, cache: folder, create: true).save([photo])
        try run(file, "UPDATE photos SET record=json_set(record,'$.future',42,'$.edits.basic.future',17)")
        photo.edits = Edits()
        try Catalogue.project(file, cache: folder).save([photo])
        let values = try text(file, """
            SELECT json_array(json_extract(record,'$.future'),json_extract(record,'$.edits.basic.future'),
                              json_extract(record,'$.edits.basic.shadows'),json_extract(record,'$.edits.tint')) FROM photos
            """)
        try expect(values == "[42,17,0,null]", "reset clears known fields and retains unknown controls")

        let saved = SavedFilter(name: "Saved")
        try Catalogue.project(file, cache: folder).saveFilters([saved])
        try run(file, "UPDATE saved_filters SET record=json_set(record,'$[0].metadata.future',19)")
        try Catalogue.project(file, cache: folder).saveFilters([SavedFilter(name: "Another"), saved])
        try expect(try text(file, "SELECT json_extract(record,'$[1].metadata.future') FROM saved_filters") == "19",
                   "adding another smart collection preserves unknown filter options")

        try run(file, "DROP TABLE saved_filters; UPDATE photos SET path='wrong'")
        let before = try Data(contentsOf: file)
        do {
            _ = try Catalogue.project(file, cache: folder).loadUpdated()
            throw Failure("Opened a photo under another key")
        } catch let error as Failure where error.errorDescription == "A photo does not match its catalogue entry." {}
        try expect(try Data(contentsOf: file) == before, "failed open rolls back schema changes")
    }

    // Version 1 catalogues hold edited JPEG and RAW photos, some with the original away.
    @MainActor private static func secondVersionChecks(_ folder: URL) async throws {
        let manager = FileManager.default, cache = folder.appending(path: "Second")
        let file = folder.appending(path: "Second.flowstate")
        let library = try Catalogue.project(file, cache: cache, create: true, rendering: 1)
        let engine = Imaging(previews: library.previews)
        var photos = [Photo]()
        for (index, name) in ["here.jpg", "here.dng", "away.jpg", "away.dng"].enumerated() {
            let url = folder.appending(path: "second-" + name)
            if name.hasSuffix("dng") { try syntheticDNG(model: "RICOH GR III", at: url) } else { try fixture(at: url, stripes: index == 0) }
            // Another byte at the end gives each file its own hash and preview.
            try (Data(contentsOf: url) + Data([UInt8(index)])).write(to: url)
            var photo = try await engine.ingest(url)
            photo.edits = edited(photo)[index % 2].edits
            photo.edits.basic = BasicEdits()
            photo.edits.basic?.highlights = -30
            photo.rating = index + 1
            photo.albums = ["Set"]
            photos.append(photo)
        }
        try library.save(photos)
        // As a version 1 build leaves them: its number beside each record, and its preview names.
        try run(file, #"UPDATE photos SET rendering='{"version":1}'"#)
        let first = try library.load()
        for (now, before) in zip(photos, first) {
            try manager.moveItem(at: library.previews.appending(path: previewFile(now, "1")),
                                 to: library.previews.appending(path: previewFile(before, "1")))
        }
        for photo in first[2...] { try manager.removeItem(at: photo.url) }
        let before = try storedPhotos(file)

        let copy = folder.appending(path: "SecondCopy.flowstate")
        try manager.copyItem(at: file, to: copy)
        let opened = try Catalogue.project(copy, cache: cache), moved = try opened.loadUpdated()
        try expect(before.count == 4 && storedPhotos(copy) == before && storedPhotos(file) == before, "the second version changes no record")
        try expect(moved.map(\.id) == first.map(\.id) && moved.map(\.edits) == photos.map(\.edits) && moved.map(\.rating) == [1, 2, 3, 4] &&
                   moved.allSatisfy { $0.renderingVersion == 2 && $0.albums == ["Set"] } &&
                   moved.map(\.rendering?.earlier?.version) == [1, 1, 1, 1] &&
                   moved.map(\.rendering?.earlier?.edits) == photos.map(\.edits),
                   "edited JPEG, RAW and offline photos move to the second version with their edits")
        let next = Imaging(previews: opened.previews)
        for (index, photo) in moved.enumerated() {
            for edge in [640, 2048] {
                let shown = try await next.load(photo, edge: edge)
                try expect(shown.outdated == (index > 1), "\(photo.name) shows \(index > 1 ? "its older preview, marked" : "a new preview") at \(edge)")
            }
        }
    }

    // A project exactly as builds before versions wrote it: two columns and no
    // version in the record.
    @MainActor private static func existingCatalogueChecks(_ folder: URL) async throws {
        let cache = folder.appending(path: "Existing")
        let source = folder.appending(path: "existing.dng")
        try syntheticDNG(model: "RICOH GR III", at: source)
        let file = folder.appending(path: "Existing.flowstate")
        let digest = try await Imaging(previews: folder).ingest(source).digest
        func record(_ edits: String, _ copy: String = "") -> String {
            """
            {"url":"\(source.absoluteString)","digest":"\(digest)","width":768,"height":512,"camera":"RICOH GR III",\
            "lens":"","capture":"","settings":"","tags":[],"focus":1,"correctable":false,"requiresLensWarp":false,\(copy)\
            "flag":"pick","rating":3,"photographer":"","albums":["Set"],"edits":{\(edits),\
            "centerX":0.5,"centerY":0.5,"lens":true}}
            """
        }
        let master = record(#""exposure":0.8,"contrast":1,"saturation":1,"warmth":0,"crop":"1:1","turns":0"#)
        let proof = record(#""exposure":-0.4,"contrast":1.1,"saturation":0.9,"warmth":250,"crop":"Original","turns":1"#,
                           #""virtualCopy":"proof","#)
        let copyID = "version:5:proof:\(source.path)"
        try run(file, """
            PRAGMA application_id=1397183054;
            CREATE TABLE photos(path TEXT PRIMARY KEY, record TEXT NOT NULL);
            INSERT INTO photos VALUES('\(source.path)','\(master)'),('\(copyID)','\(proof)');
            """)

        let copy = folder.appending(path: "Moved.flowstate")
        try FileManager.default.copyItem(at: file, to: copy)
        let library = try Catalogue.project(file, cache: cache)
        let written = try library.load()
        try expect(written.map(\.id.value) == [source.path, copyID] && written.allSatisfy { $0.renderingVersion == 1 && $0.rendering == nil },
                   "photos and virtual copies in an existing catalogue have the first version")
        let photos = try library.loadUpdated()
        try expect(photos.map(\.renderingVersion) == [Rendering.current, Rendering.current] && photos.map(\.edits) == written.map(\.edits) &&
                   photos.map(\.rendering?.earlier?.edits) == written.map(\.edits), "opening it moves both and keeps their edits")
        let stored = "SELECT group_concat(record || rendering, '|') FROM (SELECT * FROM photos ORDER BY rowid)"
        let once = try text(file, stored)
        _ = try Catalogue.project(file, cache: cache).loadUpdated()
        try expect(try text(file, stored) == once, "opening it again rewrites no photo")

        // What main drew from these edits at 880aeb5, before versions existed, on
        // macOS 27.3 (26C62). Mean RGB on a 4 × 4 grid. This covers reading them too.
        let pictures = folder.appending(path: "Pictures")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: false)
        let engine = Imaging(previews: pictures)
        let pinned: [[UInt8]] = [
            [
             196, 165, 171, 228, 203, 208, 244, 223, 227, 252, 236, 239,
             196, 165, 171, 228, 203, 208, 244, 223, 227, 252, 236, 239,
             196, 165, 171, 228, 203, 208, 244, 223, 227, 252, 236, 239,
             196, 165, 171, 228, 203, 208, 244, 223, 227, 252, 236, 239
            ],
            [
             56, 30, 35, 56, 30, 35, 56, 30, 35, 56, 30, 35,
             162, 126, 132, 162, 126, 132, 162, 126, 132, 162, 126, 132,
             204, 173, 177, 204, 173, 177, 204, 173, 177, 204, 173, 177,
             227, 200, 203, 227, 200, 203, 227, 200, 203, 227, 200, 203
            ]
        ]
        // The next version must not change these edits either.
        let moved = try Catalogue.project(copy, cache: cache, rendering: nextVersion).loadUpdated()
        for (n, photo) in (photos + moved).enumerated() {
            let i = n % 2
            let file = try await exported(photo, engine, folder)
            for (name, image) in [("export", file), ("preview", try await engine.preview(photo, edge: 2048))] {
                let found = grid(image)
                let worst = zip(found, pinned[i]).map { abs(Int($0) - Int($1)) }.max() ?? 255
                // Another macOS may round differently. The edits here move the grid by far more.
                try expect(found.count == pinned[i].count && worst <= 6 && (image.width, image.height) == [(512, 512), (512, 768)][i],
                           "\(name) \(n) matches the picture from before versions, worst level \(worst)")
            }
        }

        // Only the preview an older build left is available offline.
        let offline = folder.appending(path: "existing-offline.dng")
        try FileManager.default.moveItem(at: source, to: offline)
        let legacy = library.previews.appending(path: "\(digest)-1.jpg")
        try fixture(at: legacy, stripes: true)
        for edge in [640, 2048] {
            let old = try await Imaging(previews: library.previews).load(photos[0], edge: edge)
            try expect(old.outdated && FileManager.default.fileExists(atPath: legacy.path),
                       "a preview from an unknown macOS is marked and kept offline at \(edge)")
        }
        try FileManager.default.moveItem(at: offline, to: source)
        let fresh = try await Imaging(previews: library.previews).load(photos[0], edge: 640)
        let photo = previewFile(photos[0], "1")
        // The older one stays for other projects that may still need it offline.
        try expect(!fresh.outdated && FileManager.default.fileExists(atPath: library.previews.appending(path: photo).path) &&
                   FileManager.default.fileExists(atPath: legacy.path), "reconnecting draws a new preview and keeps the older one")
    }

    private static func edited(_ photo: Photo) -> [Photo] {
        var master = photo, proof = photo
        master.edits.exposure = 0.8
        master.edits.crop = .square
        proof.virtualCopy = "proof"
        proof.edits.exposure = -0.4
        proof.edits.contrast = 1.1
        proof.edits.saturation = 0.9
        proof.edits.warmth = 250
        proof.edits.turns = 1
        return [master, proof]
    }

    // The step that replaces Apple RAW, with this build's renderer standing in for the next one.
    @MainActor private static func switchChecks(_ folder: URL) async throws {
        let manager = FileManager.default
        let file = folder.appending(path: "Switch.flowstate")
        let source = folder.appending(path: "switch.dng"), away = folder.appending(path: "switch-away.dng")
        try syntheticDNG(model: "RICOH GR III", at: source)
        let cache = folder.appending(path: "Switch")
        let library = try Catalogue.project(file, cache: cache, create: true)
        let engine = Imaging(previews: library.previews)
        let photos = edited(try await engine.ingest(source))
        try expect(photos[0].rendering?.version == Rendering.current, "import records the current version")
        try library.save(photos)
        // While Apple RAW is still here, keep the finished picture of one photo.
        let shown = try await engine.preview(photos[0], edge: 2048)
        try await engine.keepPreview(photos[0])

        let stored = "SELECT group_concat(record || ifnull(rendering, ''), '|') FROM photos"
        let before = try text(file, stored)
        try run(file, "CREATE TRIGGER fail BEFORE UPDATE ON photos WHEN NEW.path LIKE 'version:%' BEGIN SELECT RAISE(ABORT, 'injected failure'); END")
        do {
            _ = try Catalogue.project(file, cache: cache, rendering: nextVersion).loadUpdated()
            throw Failure("A failed update was ignored")
        } catch let error as Failure where error.localizedDescription.contains("injected failure") {}
        try expect(try text(file, stored) == before, "a failed update reaches the caller and changes no photo")
        try run(file, "DROP TRIGGER fail")

        let moved = try Catalogue.project(file, cache: cache, rendering: nextVersion).loadUpdated()
        for rows in [moved, try Catalogue.project(file, cache: cache, rendering: nextVersion).load()] {
            try expect(rows.map(\.renderingVersion) == [nextVersion, nextVersion] && rows.map(\.edits) == photos.map(\.edits) &&
                       rows.map(\.rendering?.earlier?.version) == [Rendering.current, Rendering.current] &&
                       rows.map(\.rendering?.earlier?.edits) == photos.map(\.edits),
                       "one update moves every photo and keeps the earlier edits")
        }

        // An older build decodes the record without the version and writes it back.
        try run(file, "UPDATE photos SET record=json_set(json_remove(record,'$.rendering'),'$.rating',4,'$.edits.contrast',1.3)")
        let returned = try Catalogue.project(file, cache: cache, rendering: nextVersion).load()
        try expect(returned.map(\.renderingVersion) == [nextVersion, nextVersion] && returned.allSatisfy { $0.rating == 4 && $0.edits.contrast == 1.3 } &&
                   returned.map(\.rendering?.earlier?.edits) == photos.map(\.edits),
                   "a save from an older build keeps the version, old edits and its own changes")
        // The saved format itself, so a renamed field cannot lose old edits.
        try run(file, """
            UPDATE photos SET rendering='{"version":\(nextVersion),"earlier":{"version":1,"edits":{"exposure":0.7,"contrast":1.1,\
            "saturation":0.9,"warmth":250,"tint":12,"crop":"1:1","centerX":0.5,"centerY":0.4,"turns":1,"lens":false}}}'
            """)
        let written = try Catalogue.project(file, cache: cache, rendering: nextVersion).load()[0].rendering?.earlier?.edits
        try expect(written?.exposure == 0.7 && written?.tint == 12 && written?.crop == .square && written?.centerY == 0.4 &&
                   written?.lens == false, "earlier edits read back from a saved catalogue")

        // This build must leave that catalogue alone, even if it cannot decode the
        // photos. Without this table, opening it would write.
        try run(file, "DROP TABLE saved_filters; UPDATE photos SET record=json_set(record,'$.edits.basic','from a later build')")
        do {
            _ = try JSONDecoder().decode(Photo.self, from: Data(text(file, "SELECT record FROM photos").utf8))
            throw Failure("Expected a record this build cannot decode")
        } catch is DecodingError {}
        let bytes = try Data(contentsOf: file), home = folder.appending(path: "Home")
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        try manager.copyItem(at: file, to: home.appending(path: "Catalogue.sqlite"))
        let backup = folder.appending(path: "Refused.flowstate")
        let refused: [(String, () async throws -> Void)] = [
            ("project", { _ = try Catalogue.project(file, cache: cache) }),
            ("default catalogue", { _ = try Catalogue(at: home) }),
            ("backup", { try await Catalogue.restore(from: file, to: backup) })
        ]
        for (name, open) in refused {
            do {
                try await open()
                throw Failure("Opened a newer \(name)")
            } catch {
                try expect(error.localizedDescription ==
                           "A newer version of flowstate updated this catalogue. Open it with that version.",
                           "a newer \(name) is refused, found \(error.localizedDescription)")
            }
        }
        try expect(try Data(contentsOf: file) == bytes && Data(contentsOf: home.appending(path: "Catalogue.sqlite")) == bytes &&
                   !manager.fileExists(atPath: backup.path), "and its bytes stay the same")

        // Offline, the next renderer shows the last picture Apple RAW made.
        try manager.moveItem(at: source, to: away)
        let next = Imaging(previews: library.previews)
        let last = try await next.load(moved[0], edge: 2048)
        try expect(last.outdated && last.image.width == shown.width && close(last.image, shown),
                   "an offline photo keeps its last edited picture after the switch")
        let approximate = try await next.load(moved[1], edge: 640)
        try expect(approximate.outdated, "without one it shows the edits on an older neutral picture, marked")
        try manager.moveItem(at: away, to: source)
        let old = library.previews.appending(path: previewFile(photos[0], "1"))
        let fresh = try await next.load(moved[0], edge: 640)
        try expect(!fresh.outdated && manager.fileExists(atPath: old.path) &&
                   manager.fileExists(atPath: library.previews.appending(path: previewFile(moved[0], "1")).path),
                   "the next renderer draws its own picture and keeps the older one")
    }

    @MainActor private static func decoderChecks(_ folder: URL) async throws {
        let manager = FileManager.default
        let cache = folder.appending(path: "Decoder")
        try manager.createDirectory(at: cache, withIntermediateDirectories: false)
        let source = folder.appending(path: "decoder.dng"), away = folder.appending(path: "away.dng")
        try syntheticDNG(model: "RICOH GR III", at: source)
        let photo = try await Imaging(previews: cache, rawDecoder: "26A1").ingest(source)
        let old = cache.appending(path: previewFile(photo, "1", decoder: "26A1"))
        // Mark the old picture, so reuse is visible in the pixels.
        try fixture(at: old, stripes: true)

        try manager.moveItem(at: source, to: away)
        let updated = Imaging(previews: cache, rawDecoder: "26B2")
        let same = try await Imaging(previews: cache, rawDecoder: "26A1").load(photo, edge: 640)
        let stale = try await updated.load(photo, edge: 640)
        try expect(!same.outdated && stale.outdated && close(same.image, stale.image) &&
                   updated.cachedPreview(photo, edge: 640) == nil,
                   "after a macOS update an offline original shows its older preview, marked")
        var next = photo
        next.updateRendering(to: nextVersion)
        let crossed = try await Imaging(previews: cache, rawDecoder: "26A1").load(next, edge: 640)
        try expect(crossed.outdated, "another version's preview is always marked")
        let newer = folder.appending(path: "NewerOnly")
        try manager.createDirectory(at: newer, withIntermediateDirectories: false)
        try manager.copyItem(at: old, to: newer.appending(path: previewFile(next, "1", decoder: "26A1")))
        let earlier = Imaging(previews: newer, rawDecoder: "26A1")
        try await expectError("an earlier version never borrows a newer preview") { _ = try await earlier.load(photo, edge: 640) }
        try await expectError("an update needs a current preview to keep") { try await updated.keepPreview(photo) }
        var edited = photo
        edited.edits.exposure = 0.8
        try await expectError("an update never keeps an offline approximation of a RAW edit") {
            try await Imaging(previews: cache, rawDecoder: "26A1").keepPreview(edited)
        }

        // Another file at the same path must not hide the photo's own picture.
        try fixture(at: source, stripes: false)
        let replaced = try await updated.load(photo, edge: 640)
        try expect(replaced.outdated && close(replaced.image, stale.image), "a changed original still shows its older preview, marked")
        try expect(manager.fileExists(atPath: old.path), "and never deletes it")
        try manager.removeItem(at: source)

        try manager.moveItem(at: away, to: source)
        // Rewriting the original while it is drawn must not replace or delete a preview.
        let original = try Data(contentsOf: source), names = try manager.contentsOfDirectory(atPath: cache.path)
        let busy = Imaging(previews: cache, rawDecoder: "26B2") { _ in try? original.write(to: source); return nil }
        let swapped = try await busy.load(photo, edge: 640)
        try expect(try swapped.outdated && close(swapped.image, stale.image) &&
                   Set(manager.contentsOfDirectory(atPath: cache.path)) == Set(names),
                   "an original that changes while it is drawn leaves every preview alone")
        let fresh = try await updated.load(photo, edge: 640)
        try expect(!fresh.outdated && !close(fresh.image, stale.image) && !manager.fileExists(atPath: old.path) &&
                   manager.fileExists(atPath: cache.appending(path: previewFile(photo, "1", decoder: "26B2")).path),
                   "a reconnected original is drawn again and replaces the older preview")

        // JPEG originals never used the RAW decoder, so their existing previews still count.
        let picture = folder.appending(path: "picture.jpg")
        try fixture(at: picture, stripes: false)
        let jpeg = try await updated.ingest(picture)
        let existing = cache.appending(path: previewFile(jpeg, "1"))
        try fixture(at: existing, stripes: true)
        let reused = try await Imaging(previews: cache, rawDecoder: "26C3").load(jpeg, edge: 640)
        try expect(!reused.outdated && !close(reused.image, saved(picture, edge: 640)),
                   "a JPEG original keeps its existing preview after a macOS update")
    }

    @MainActor private static func offlineEditChecks(_ folder: URL) async throws {
        let cache = folder.appending(path: "OfflineEdits")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        let source = folder.appending(path: "offline-edits.dng")
        try syntheticDNG(model: "RICOH GR III", at: source)
        let engine = Imaging(previews: cache)
        let neutral = try await engine.ingest(source)
        let photo = edited(neutral)[0]
        let names = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        try await engine.keepPreview(photo)
        guard let kept = try FileManager.default.contentsOfDirectory(atPath: cache.path).first(where: { !names.contains($0) }) else {
            throw Failure("No kept preview")
        }
        // Mark the finished picture, so using it is visible in the pixels.
        try fixture(at: cache.appending(path: kept), stripes: true)
        try FileManager.default.removeItem(at: source)
        var changed = photo
        changed.edits.exposure = 0.9
        for edge in [512, 2048] {
            let offline = Imaging(previews: cache)
            let finished = try await offline.load(photo, edge: edge)
            let marked = try saved(cache.appending(path: kept), edge: edge)
            try expect(!finished.outdated && close(finished.image, marked), "an offline RAW shows its finished picture at \(edge)")
            let approximate = try await offline.load(changed, edge: edge)
            try expect(approximate.outdated && approximate.image.width == approximate.image.height,
                       "other edits are approximated and marked at \(edge)")
            let before = try await offline.load(photo, edge: edge, original: true), plain = try await offline.load(neutral, edge: edge)
            try expect(!before.outdated && !plain.outdated && close(before.image, plain.image), "unedited pictures are not marked at \(edge)")
        }
    }

    // Turning lens correction off is an edit too, and has no picture from import.
    @MainActor private static func lensOnlyChecks(_ folder: URL) async throws {
        let cache = folder.appending(path: "LensOnly")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        let source = folder.appending(path: "lens-only.dng")
        try syntheticDNG(model: "RICOH GR III", at: source)
        let imported = try await Imaging(previews: cache).ingest(source)
        guard var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(imported)) as? [String: Any] else {
            throw Failure("Expected a photo record.")
        }
        record["correctable"] = true
        var photo = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
        photo.edits.lens = false
        try await Imaging(previews: cache).keepPreview(photo)
        try FileManager.default.removeItem(at: source)
        for edge in [640, 2048] {
            let kept = try await Imaging(previews: cache).load(photo, edge: edge)
            var moved = photo
            moved.updateRendering(to: nextVersion)
            let after = try await Imaging(previews: cache).load(moved, edge: edge)
            try expect(!kept.outdated && after.outdated && close(kept.image, after.image),
                       "a photo with only lens correction off keeps its picture offline at \(edge)")
        }
    }

    // These photos have no profile, so supply one as the next renderer will.
    @MainActor private static func profileChecks(_ folder: URL) async throws {
        let manager = FileManager.default
        let cache = folder.appending(path: "Profile")
        try manager.createDirectory(at: cache, withIntermediateDirectories: false)
        let source = folder.appending(path: "profile.dng"), away = folder.appending(path: "profile-away.dng")
        try syntheticDNG(model: "RICOH GR III", at: source)
        func engine(_ contents: [String?], name: String = "Adobe Color") -> Imaging {
            let profile = ProfileIdentity(name: name, contents: contents.map { $0.map { Data($0.utf8) } })
            return Imaging(previews: cache) { _ in profile }
        }
        let photo = try await engine(["ab", "c"]).ingest(source)
        let broken = engine(["ab", nil])
        _ = try await broken.load(photo, edge: 640)
        try expect(broken.cachedPreview(photo, edge: 640) == nil, "a picture without its profile is never kept as current")

        try manager.moveItem(at: source, to: away)
        let same = try await engine(["ab", "c"]).load(photo, edge: 640)
        try expect(!same.outdated, "a preview with the same profile is current")
        for contents in [["a", "bc"], ["ab"], ["ab", nil]] {
            let other = try await engine(contents).load(photo, edge: 640)
            try expect(other.outdated, "a changed or missing profile marks the preview, \(contents.count) files")
        }
        try await expectError("another profile's preview is never borrowed") {
            _ = try await engine(["ab", "c"], name: "Adobe Monochrome").load(photo, edge: 640)
        }
        // Only another macOS build replaces a preview. Two projects can share a photo
        // that is offline in one of them, under another profile.
        try manager.moveItem(at: away, to: source)
        func previews() throws -> Set<String> { Set(try manager.contentsOfDirectory(atPath: cache.path)) }
        let before = try previews()
        _ = try await engine(["new"]).load(photo, edge: 640)
        _ = try await engine(["ab", "c"], name: "Adobe Monochrome").load(photo, edge: 640)
        try expect(try previews().isSuperset(of: before) && previews().count == before.count + 2,
                   "drawing another profile deletes no preview")

        // The switch brings the first profiles. Apple RAW's pictures have none.
        for file in try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil) { try manager.removeItem(at: file) }
        var moved = try await Imaging(previews: cache).ingest(source)
        try manager.removeItem(at: source)
        moved.updateRendering(to: nextVersion)
        let older = try await engine(["ab", "c"]).load(moved, edge: 640)
        try expect(older.outdated, "the first renderer with profiles still finds pictures made without one")
    }

    // Kept pictures are found by their edits, so their names must outlive new settings.
    private static func nameChecks() throws {
        var edits = Edits()
        edits.exposure = 0.8
        edits.crop = .square
        var finishing = FinishingEdits(), colour = ColourEdits(), control = ColourControl()
        finishing.grain = 20
        control.hue = 10
        colour.mixer = ["Red": control]
        edits.curves = CurveEdits()
        edits.curves?.shadows = 12
        edits.curves?.composite.place(CurvePoint(0.25, 0.5))
        edits.framing = CropFraming(rect: [0.1, 0, 1, 1], angle: 2)
        (edits.finishing, edits.colour) = (finishing, colour)
        let today = try PreviewKey.json(edits), defaults = try PreviewKey.json(PreviewKey.defaults)
        // A later build adds a setting to every group, always at its default.
        func extended(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(extended) }
            guard var fields = value as? [String: Any] else { return value }
            for (name, field) in fields { fields[name] = extended(field) }
            fields["added"] = 7.5
            return fields
        }
        let name = PreviewKey.picture(edits: today, defaults: defaults)
        try expect(name == PreviewKey.picture(edits: extended(today), defaults: extended(defaults)),
                   "new settings at their defaults keep the names of finished pictures")
        try expect(name == "edits_fb5c709e4c236f4cfebde87c1a7f210c", "finished pictures from this build keep their names, found \(name)")
        edits.colour?.mixer["Red"]?.hue = 11
        try expect(try name != PreviewKey.picture(edits: PreviewKey.json(edits), defaults: defaults), "a changed setting is another picture")
        var turned = Edits()
        turned.framing = CropFraming(rect: [0, 0, 1, 1], angle: 45)
        try expect(try PreviewKey.picture(edits: PreviewKey.json(turned), defaults: defaults) !=
                       PreviewKey.picture(edits: PreviewKey.json(Edits()), defaults: defaults),
                   "a full-frame crop at 45 degrees is not an uncropped picture")
    }

    private static func exported(_ photo: Photo, _ engine: Imaging, _ folder: URL) async throws -> CGImage {
        var options = ExportOptions()
        options.prefix = UUID().uuidString
        let report = try await engine.deliver(options.plan([photo])[0], folder: folder, options: options)
        guard let file = report.written.first else { throw Failure(report.failed.joined()) }
        return try saved(file, edge: 768)
    }

    // Kept previews are JPEGs, so compare within compression error.
    private static func close(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height else { return false }
        let sum = zip(levels(a), levels(b)).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(sum) < 3 * Double(a.width * a.height * 3)
    }

    private static func saved(_ file: URL, edge: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: edge
              ] as CFDictionary) else { throw Failure("Cannot read \(file.lastPathComponent)") }
        return image
    }

    private static func levels(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                      bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    // Mean RGB of 16 equal blocks, row by row.
    private static func grid(_ image: CGImage) -> [UInt8] {
        let bytes = levels(image), side = 4
        var sums = [Int](repeating: 0, count: side * side * 3), counts = [Int](repeating: 0, count: side * side)
        for y in 0..<image.height { for x in 0..<image.width {
            let block = y * side / image.height * side + x * side / image.width
            counts[block] += 1
            for c in 0..<3 { sums[block * 3 + c] += Int(bytes[(y * image.width + x) * 4 + c]) }
        } }
        return sums.indices.map { UInt8(sums[$0] / counts[$0 / 3]) }
    }

    private static func run(_ file: URL, _ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(String(cString: sqlite3_errmsg(db)))
        }
    }

    // Every record in row order without its version. The order of the keys is not
    // stable between two writes, so sort them before comparing.
    private static func storedPhotos(_ file: URL) throws -> [String] {
        let sql = "SELECT json_group_array(json(json_remove(record, '$.rendering'))) FROM (SELECT * FROM photos ORDER BY rowid)"
        guard let records = try JSONSerialization.jsonObject(with: Data(text(file, sql).utf8)) as? [Any] else { throw Failure("Cannot read the records.") }
        return try records.map { try String(decoding: JSONSerialization.data(withJSONObject: $0, options: .sortedKeys), as: UTF8.self) }
    }

    private static func text(_ file: URL, _ sql: String) throws -> String {
        var db: OpaquePointer?, row: OpaquePointer?
        defer { sqlite3_finalize(row); sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_prepare_v2(db, sql, -1, &row, nil) == SQLITE_OK,
              sqlite3_step(row) == SQLITE_ROW, let text = sqlite3_column_text(row, 0) else { throw Failure("Cannot read the catalogue.") }
        return String(cString: text)
    }
}
