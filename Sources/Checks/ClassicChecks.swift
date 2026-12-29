import Foundation
import Grain
import SQLite3

extension Checks {
    @MainActor static func classicChecks(_ root: URL) async throws {
        let source = root.appending(path: "Test.lrcat")
        let project = root.appending(path: "Library.flowstate")
        let destination = try Catalogue.project(project, cache: root, create: true)
        var db: OpaquePointer?
        guard sqlite3_open(source.path, &db) == SQLITE_OK else { throw Failure("Cannot create fixture.") }
        defer { sqlite3_close(db) }
        func sql(_ statement: String) throws {
            guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
                throw Failure(String(cString: sqlite3_errmsg(db)))
            }
        }
        let path = root.path.replacingOccurrences(of: "'", with: "''")
        try sql("""
          PRAGMA journal_mode=WAL;
          CREATE TABLE Adobe_variablesTable(name,value);
          INSERT INTO Adobe_variablesTable VALUES('Adobe_DBVersion','1504001');
          CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
          INSERT INTO AgLibraryRootFolder VALUES(1,'\(path)/');
          CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
          INSERT INTO AgLibraryFolder VALUES(1,1,'DCIM/'),(2,1,'Away/');
          CREATE TABLE AgLibraryFile(id_local,folder,baseName,extension);
          INSERT INTO AgLibraryFile VALUES(1,1,'sample','JPG'),(2,2,'sample','JPG');
          CREATE TABLE Adobe_images(id_local,id_global,rootFile,masterImage,rating,pick,colorLabels,captureTime,fileWidth,fileHeight,orientation,copyName);
          INSERT INTO Adobe_images VALUES(1,'A',1,NULL,NULL,1,'Red','2026-04-20T05:12:09',900,600,'AB',NULL),
            (2,'B',2,NULL,0,-1,NULL,'2026-04-20T05:12:09',900,600,'BC',NULL),(3,'C',1,2,3,0,NULL,'',900,600,'AB','Wrong file');
          CREATE TABLE AgLibraryCollection(id_local,name,creationId,systemOnly);
          INSERT INTO AgLibraryCollection VALUES(1,'Coast','com.adobe.ag.library.collection',0),
            (2,'Private','com.adobe.ag.library.collection',1),(3,'Five','com.adobe.ag.library.smart_collection',0);
          CREATE TABLE AgLibraryCollectionImage(image,collection);
          INSERT INTO AgLibraryCollectionImage VALUES(1,1),(1,2),(1,3),(3,1);
          CREATE TABLE Adobe_imageDevelopSettings(hasDevelopAdjustmentsEx,hasDevelopAdjustments,hasMasks,hasBigData,hasRetouch,image,text);
          INSERT INTO Adobe_imageDevelopSettings VALUES
            (1,NULL,0,0,NULL,1,'s={ProcessVersion="11.0", Exposure2012=5}'),
            (-1,NULL,0,0,NULL,2,'s={ProcessVersion="15.4", Exposure2012=3}');
          CREATE TABLE Adobe_libraryImageDevelopSnapshot(image);
          CREATE TABLE Adobe_libraryImageDevelopHistoryStep(image);
          CREATE TABLE AgLibraryFolderStack(stack);
          CREATE TABLE AgLibraryCollectionStack(stack);
          CREATE TABLE AgLibraryDuplicateStack(stack);
          CREATE TABLE AgLibraryKeywordImage(image);
          CREATE TABLE AgLibraryIPTC(caption);
          CREATE TABLE Adobe_AdditionalMetadata(xmp);
          PRAGMA wal_checkpoint(TRUNCATE);
          UPDATE Adobe_images SET rating=5 WHERE id_local=1;
          """)
        let files = [source, URL(fileURLWithPath: source.path + "-wal"), root.appending(path: "DCIM/sample.JPG")]
        let before = try files.map { try Data(contentsOf: $0) }
        let plan = try await destination.reviewClassic(source, existing: [])
        let report = plan.report
        try expect(try files.map { try Data(contentsOf: $0) } == before && plan.photos.count == 2 &&
                   plan.photos.map(\.rating) == [5, 0] && plan.photos.map(\.flag) == [.pick, .reject] &&
                   plan.photos.map(\.albums) == [["Coast"], []] && report.offline == 1 && report.broken_links == 1 && report.copies == 0 &&
                   report.labels == 1 && report.edits == 1 && report.rules == 1 && plan.left == 1 &&
                   plan.photos.allSatisfy { $0.edits == Edits() } && plan.photos[0].classicNote?.skipped.isEmpty == false,
                   "Classic reads committed WAL ratings and separates folders, copies and unsupported edits without touching source files")

        // The only five-star rating lives in the WAL. Damage the first
        // frame's checksum without changing the frame length or WAL header.
        let damaged = root.appending(path: "Damaged.lrcat")
        try before[0].write(to: damaged)
        let wal = URL(fileURLWithPath: damaged.path + "-wal")
        for byte in [24, 32 + 16, 32 + 8] {
            var log = before[1]
            log[byte] ^= 1
            // A stale salt normally ends the log. A later commit with
            // current salts proves this is damage within the active log.
            if byte == 32 + 8 { log.append(before[1].dropFirst(32)) }
            try log.write(to: wal)
            do {
                _ = try await destination.reviewClassic(damaged, existing: [])
                throw Failure("Accepted a damaged log.")
            } catch let error as Failure {
                try expect(error.errorDescription == "Open this catalogue in Lightroom, close it and try again.",
                           "Classic refuses a damaged log at byte \(byte) instead of importing stale ratings")
            }
        }
        var tail = Data(before[1].dropFirst(32))
        tail[8] ^= 1
        try (before[1] + tail).write(to: wal)
        let reused = try await destination.reviewClassic(damaged, existing: [])
        try expect(reused.photos.first?.rating == 5, "Classic keeps committed ratings before a previous log’s tail")

        try sql("UPDATE Adobe_imageDevelopSettings SET image='broken' WHERE image=1")
        let orphan = try await destination.reviewClassic(source, existing: [])
        try expect(orphan.report.orphan_edits == 1 && orphan.report.edits == 0 && orphan.photos.count == 2,
                   "Classic counts unlinked edits without applying them to another photo")
        try sql("UPDATE Adobe_imageDevelopSettings SET image=1 WHERE image='broken'")

        try sql("UPDATE Adobe_images SET masterImage='broken' WHERE id_local=1")
        let broken = try await destination.reviewClassic(source, existing: [])
        try expect(broken.report.broken_links == 2 && broken.report.copies == 0 && broken.photos.count == 1,
                   "Classic counts broken parent links separately from virtual copies")
        try sql("UPDATE Adobe_images SET masterImage=NULL WHERE id_local=1")

        // Another shoot occupies the exact same path before review.
        // Test a size mismatch and a date mismatch separately.
        try sql("UPDATE Adobe_images SET fileWidth=3000,fileHeight=2000 WHERE id_local=1")
        let mismatch = try await destination.reviewClassic(source, existing: [])
        try sql("UPDATE Adobe_images SET fileWidth=900,fileHeight=600,captureTime='2026-04-20T05:12:09' WHERE id_local=1")
        try expect(mismatch.report.mismatched == 1 && mismatch.photos.map(\.id) == [plan.photos[1].id],
                   "Classic leaves out the wrong photo at the expected path before transferring edits")
        try sql("UPDATE Adobe_images SET captureTime='2025-11-12T01:02:03' WHERE id_local=1")
        let otherDay = try await destination.reviewClassic(source, existing: [])
        try sql("UPDATE Adobe_images SET fileWidth=600,fileHeight=900,captureTime='2026-04-20T06:12:08.900' WHERE id_local=1")
        let turned = try await destination.reviewClassic(source, existing: [])
        try sql("UPDATE Adobe_images SET fileWidth=900,fileHeight=600,captureTime='2026-04-20T05:12:09' WHERE id_local=1")
        try expect(otherDay.report.mismatched == 1 && turned.photos.count == 2,
                   "Classic distinguishes another shoot from rotation, time zone and rounded seconds")

        // The second catalogue gives the same online file a different ID.
        let capitalised = root.appending(path: "DCIM/SAMPLE.JPG")
        if try FileStamp(files[2]) == FileStamp(capitalised) {
            try sql("UPDATE AgLibraryFile SET baseName='SAMPLE' WHERE id_local=1; UPDATE Adobe_images SET id_global='Z' WHERE id_local=1")
            let second = try await destination.reviewClassic(source, existing: plan.photos)
            try sql("UPDATE AgLibraryFile SET baseName='sample' WHERE id_local=1; UPDATE Adobe_images SET id_global='A' WHERE id_local=1")
            try expect(second.photos.isEmpty, "Classic does not add a second copy of the same original under different capitalisation")
        }

        for name in ["Café", "Cafe\u{301}"] {
            let accented = root.appending(path: "DCIM/\(name).JPG")
            try fixture(at: accented, stripes: false)
            defer { try? FileManager.default.removeItem(at: accented) }
            try sql("UPDATE AgLibraryFile SET baseName='\(name)' WHERE id_local=1")
            let named = try await destination.reviewClassic(source, existing: [])
            try sql("UPDATE AgLibraryFile SET baseName='sample' WHERE id_local=1")
            try expect(try named.photos.count == 2 && named.photos[0].rating == 5 &&
                       FileStamp(named.photos[0].url) == FileStamp(accented),
                       "Classic keeps the photo and rating under either accent spelling")
        }

        let alias = root.appending(path: "DCIM/link.JPG")
        try FileManager.default.linkItem(at: files[2], to: alias)
        defer { try? FileManager.default.removeItem(at: alias) }
        try sql("""
          INSERT INTO AgLibraryFile VALUES(9,1,'link','JPG');
          INSERT INTO Adobe_images (id_local,id_global,rootFile,rating,pick,captureTime,fileWidth,fileHeight,orientation)
            VALUES(9,'Later',9,4,0,'',900,600,'AB');
          INSERT INTO Adobe_imageDevelopSettings VALUES(1,NULL,0,0,NULL,9,'s={ProcessVersion="15.4", Exposure2012=2}');
          """)
        let aliases = try await destination.reviewClassic(source, existing: [])
        try sql("DELETE FROM AgLibraryFile WHERE id_local=9; DELETE FROM Adobe_images WHERE id_local=9; DELETE FROM Adobe_imageDevelopSettings WHERE image=9")
        try expect(aliases.report.duplicates == 1 && aliases.photos.count == 2 && aliases.photos.last?.rating == 4 &&
                   aliases.photos.last?.edits.exposure == 2 && aliases.left == 0,
                   "Classic counts one file once and keeps the later entry’s edits and rating")

        try sql("""
          UPDATE Adobe_images SET orientation='BC' WHERE id_local=1;
          UPDATE Adobe_imageDevelopSettings SET text='s={ProcessVersion="15.4",
            CropLeft=0.2, CropTop=0.15, CropRight=0.7, CropBottom=0.85}' WHERE image=1;
          """)
        let catalogueTurn = try await destination.reviewClassic(source, existing: []).photos[0]
        let sent = try catalogueTurn.edits.lightroomSettings(width: 900, height: 600, orientation: 1)
        let packet = try XMLDocument(data: sent.xmp)
        func field(_ name: String) throws -> Double? {
            try packet.nodes(forXPath: "//@*[local-name()='\(name)']").first?.stringValue.flatMap(Double.init)
        }
        try expect(try catalogueTurn.edits.turns == 1 && field("Orientation") == 6 &&
                   field("CropLeft") == 0.2 && field("CropTop") == 0.15 && field("CropRight") == 0.7 && field("CropBottom") == 0.85,
                   "Classic keeps the sensor crop and catalogue turn relative to an upright original")
        try sql("UPDATE Adobe_images SET orientation='AB' WHERE id_local=1")

        // The straight segment between these two knots crosses (70, 65).
        // Adding flat ends changes its tangents and darkens the shadows.
        try sql("""
          UPDATE Adobe_imageDevelopSettings SET text='s={ProcessVersion="15.4", CameraProfile="Adobe Color",
            ToneCurvePV2012={10,10,250,230}}' WHERE image=1
          """)
        let inset = try await destination.reviewClassic(source, existing: []).photos[0]
        try sql("UPDATE Adobe_imageDevelopSettings SET text='s={ProcessVersion=\"11.0\", Exposure2012=5}' WHERE image=1")
        let tone = inset.edits.curves?.composite.sample(70.0 / 255) ?? 0
        try expect(abs(tone * 255 - 65) < 0.001 && inset.edits.curves?.composite.sample(0) == 10.0 / 255,
                   "Classic holds the first output until the first knot, then follows the original slope")

        try sql("""
          UPDATE AgLibraryFile SET extension='DNG' WHERE id_local=2;
          UPDATE Adobe_imageDevelopSettings SET hasDevelopAdjustmentsEx=-1,
            text='s={ProcessVersion="15.4", Sharpness=40, ColorNoiseReduction=25}' WHERE image=2
          """)
        let defaults = try await destination.reviewClassic(source, existing: []).photos[1]
        try sql("UPDATE Adobe_imageDevelopSettings SET hasDevelopAdjustmentsEx=1, text='s={ProcessVersion=\"15.4\", Exposure2012=3}' WHERE image=2")
        let edited = try await destination.reviewClassic(source, existing: []).photos[1]
        try sql("UPDATE Adobe_imageDevelopSettings SET hasDevelopAdjustmentsEx=-1 WHERE image=2; UPDATE AgLibraryFile SET extension='JPG' WHERE id_local=2")
        try expect(defaults.edits == defaults.initialEdits && defaults.edits.finishing?.chroma == 25 &&
                   defaults.edits.finishing?.sharpen == 0 && defaults.classicNote == nil &&
                   edited.edits.exposure == 3 && (edited.edits.finishing?.chroma ?? 0) == 0,
                   "Untouched RAWs use Add defaults while edited RAWs preserve zero colour noise reduction")

        // Another addition occupied the second path after review. The first
        // insert and its ledger entry must disappear when the second fails.
        let occupied = try Catalogue.fixture(at: root.appending(path: "Occupied"))
        var collision = plan.photos[1]
        collision.rating = 4
        try occupied.save([collision])
        do {
            try await occupied.importClassic(plan) { _ in }
            throw Failure("Replaced an existing photo.")
        } catch let error as Failure {
            let saved = try occupied.load()
            let retry = try await occupied.reviewClassic(source, existing: saved)
            try expect(error.errorDescription == "UNIQUE constraint failed: photos.path" &&
                       saved.count == 1 && saved[0].rating == 4 && retry.photos.map(\.id) == [plan.photos[0].id],
                       "A collision on the second photo rolls back the first without replacing the existing rating")
        }
        let cancelled = Task { @MainActor in
            try await destination.importClassic(plan) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await cancelled.value
            throw Failure("Cancelled import committed.")
        } catch is CancellationError {}
        try expect(try destination.load().isEmpty, "Classic cancellation leaves no imported photos")
        try await destination.importClassic(plan) { _ in }
        let loaded = try destination.load()
        try expect(loaded.map(\.id) == plan.photos.map(\.id), "Classic retains same-named offline and online originals")
        let removed = try destination.remove(loaded, undoClassic: true)
        let again = try await destination.reviewClassic(source, existing: [])
        try expect(try destination.load().isEmpty && again.photos.count == 2, "Undo Import releases photos and their source identities together")
        try destination.restore(removed, as: loaded)
        var photo = try destination.load()[0]
        photo.edits.exposure = 1
        photo.rating = 2
        try destination.save([photo])
        try sql("""
          UPDATE Adobe_images SET rating=1;
          UPDATE Adobe_imageDevelopSettings SET hasDevelopAdjustmentsEx=1,
            text='s={ProcessVersion="15.4", Exposure2012=-1, CameraProfile="Adobe Color", CropLeft=0.211, CropTop=0.121,
                     CropRight=0.541, CropBottom=0.742, CropAngle=-4.25, PostCropVignetteStyle=0,
                     MaskGroupBasedCorrections={{Exposure2012=4}}}';
          INSERT INTO AgLibraryFile VALUES(4,2,'extra','jpg');
          INSERT INTO Adobe_images VALUES(4,'D',4,NULL,3,0,NULL,'',50,50,'AB',NULL);
          """)
        let output = root.appending(path: ".classic-export")
        let fresh = try Catalogue.fixture(at: output)
        let complete = try await fresh.reviewClassic(source, existing: [])
        try await fresh.importClassic(complete) { _ in }
        let online = try fresh.load()[0]
        let engine = Imaging(previews: fresh.previews)
        let original = try await engine.ingest(online.url)
        let finished = original.restoringChanges(from: online)
        var options = ExportOptions()
        options.prefix = "classic"
        let export = try await engine.deliver(options.plan([finished])[0], folder: output, options: options)
        guard let rendered = export.written.first else { throw Failure("Missing Classic export.") }
        let result = try await engine.ingest(rendered)
        try expect(online.edits.exposure == -1 && finished.classicNote == complete.photos[0].classicNote &&
                   finished.edits.framing?.angle == -4.25 && result.width < original.width && result.height < original.height,
                   "A new photo retains its Classic edits and note through completion and exports the crop")
        let prior = try destination.load()
        let repeatPlan = try await destination.reviewClassic(source, existing: prior)
        try await destination.importClassic(repeatPlan) { _ in }
        let final = try Catalogue.project(project, cache: root).loadUpdated()
        try expect(repeatPlan.report.skipped == 1 && repeatPlan.report.updated == 1 && final.count == 3 && final[0].rating == 2 &&
                   final[0].edits.exposure == 1 && final[2].name == "extra.jpg" && repeatPlan.partial == 1 &&
                   final[1].edits.exposure == -1 && final[1].edits.framing == CropFraming.fromSensor(
                    rect: [0.211, 0.121, 0.541, 0.742], angle: -4.25, width: 900, height: 600, orientation: 6) &&
                   final[1].edits.framing?.angle == -4.25 && final[1].classicNote?.skipped.count == 2 &&
                   final[1].classicNote?.adapted.count == 1,
                   "Classic brings an offline crop and omissions alongside new photos, preserving local edits on reopen")
        photo.edits = Edits()
        try destination.save([photo])
        let mixed = try destination.remove([final[2]], undoClassic: true, restoringEdits: [prior[1]])
        let undone = try destination.load()
        let redoPlan = try await destination.reviewClassic(source, existing: undone)
        try expect(undone.count == 2 && undone[1].edits == Edits() && undone[1].classicNote == nil &&
                   redoPlan.updates.map(\.id) == [prior[1].id] && redoPlan.photos.count == 1,
                   "Undo restores edit eligibility and notes without making a local reset eligible")
        try destination.restore(mixed, as: [final[2]], reapplyingEdits: [final[1]])
        let redone = try destination.load()
        let repeated = try await destination.reviewClassic(source, existing: redone)
        try expect(repeated.count == 0 && redone[1].edits == final[1].edits &&
                   redone[1].classicNote == final[1].classicNote && redone[0].edits == Edits(),
                   "Redo restores the transferred edits once and leaves the local reset alone")
        try sql("""
          INSERT INTO Adobe_imageDevelopSettings VALUES(1,NULL,0,0,NULL,4,
            's={ProcessVersion="15.4",Exposure2012=2,ColorNoiseReduction=0}');
          """)
        let only = try await destination.reviewClassic(source, existing: redone)
        try await destination.importClassic(only) { _ in }
        let updated = try destination.load()
        try expect(only.photos.isEmpty && only.updates.count == 1 && updated[2].edits.exposure == 2,
                   "An edits-only run updates a previously imported photo")
        _ = try destination.remove([], undoClassic: true, restoringEdits: [redone[2]])
        var local = redone[2]
        local.edits.exposure = 0.5
        try destination.save([local])
        local.edits = Edits()
        try destination.save([local])
        do {
            try await destination.importClassic(only) { _ in }
            throw Failure("Replaced a local reset after review.")
        } catch let error as Failure {
            try expect(try error.errorDescription == "The imported photos changed. Try again." &&
                       destination.load()[2].edits == Edits(), "The commit rechecks eligibility after an edit and reset")
        }
        try sql("""
          UPDATE Adobe_imageDevelopSettings SET hasDevelopAdjustmentsEx=0 WHERE image=4;
          INSERT INTO Adobe_images VALUES
            (5,'E',1,1,4,-1,NULL,'',900,600,'AB','Evening'),
            (6,'F',1,1,2,0,NULL,'',900,600,'AB','Evening'),
            (7,'G',1,5,3,0,NULL,'',900,600,'AB','Nested'),
            (8,'H',1,10,3,0,NULL,'',900,600,'AB','Missing');
          INSERT INTO Adobe_imageDevelopSettings VALUES
            (1,NULL,0,0,NULL,5,'s={ProcessVersion="15.4", Exposure2012=1.5}');
          INSERT INTO AgLibraryCollectionImage VALUES(5,1);
          """)
        let copies = try await fresh.reviewClassic(source, existing: fresh.load())
        try await fresh.importClassic(copies) { _ in }
        let family = try fresh.load().filter { $0.url == online.url }
        try expect(copies.report.broken_links == 3 && copies.report.copies == 0 && copies.report.added_copies == 2 && family.count == 3 &&
                   Set(family.map(\.id)).count == 3 && family.allSatisfy { $0.digest == online.digest } &&
                   family.map(\.copyName) == [nil, "Evening", "Evening"] && family.map(\.rating) == [1, 4, 2] &&
                   family.map(\.flag) == [.pick, .reject, .none] && family.map(\.albums) == [["Coast"], ["Coast"], []] &&
                   family[0].edits.exposure == -1 && family[1].edits.exposure == 1.5 && family[2].edits == Edits(),
                   "Classic imports independent same-named copies only for the matching original and file")
        let removedCopies = try fresh.remove(copies.photos, undoClassic: true)
        let retryCopies = try await fresh.reviewClassic(source, existing: fresh.load())
        try expect(retryCopies.photos.count == 2 && retryCopies.photos.allSatisfy { $0.virtualCopy != nil },
                   "Undo of a later import releases only the copies")
        try fresh.restore(removedCopies, as: copies.photos)
        let restored = try fresh.load()
        let repeatCopies = try await fresh.reviewClassic(source, existing: restored)
        try expect(repeatCopies.count == 0 && restored.suffix(2).map(\.id) == copies.photos.map(\.id) &&
                   restored.suffix(2).map(\.edits) == copies.photos.map(\.edits),
                   "Redo restores copy identities and edits without duplicating them on repeat import")
        try sql("INSERT INTO Adobe_imageDevelopSettings SELECT * FROM Adobe_imageDevelopSettings WHERE image=4")
        do {
            _ = try await destination.reviewClassic(source, existing: updated)
            throw Failure("Accepted duplicate settings.")
        } catch let error as Failure {
            try expect(error.errorDescription == "Couldn’t read the Lightroom catalogue. Choose a complete catalogue or backup. Nothing was imported.",
                       "Classic refuses ambiguous current settings")
        }
        try sql("UPDATE Adobe_variablesTable SET value='9999999'")
        do {
            _ = try await destination.reviewClassic(source, existing: final)
            throw Failure("Accepted an unfamiliar catalogue.")
        } catch let error as Failure {
            try expect(error.errorDescription == "flowstate couldn’t recognise this catalogue. We’ve tested Lightroom Classic 16.1. Nothing was imported.",
                       "Classic rejects an unknown version before importing")
        }
    }
}
