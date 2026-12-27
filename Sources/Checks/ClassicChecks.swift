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
          CREATE TABLE Adobe_images(id_local,id_global,rootFile,masterImage,rating,pick,colorLabels,captureTime,fileWidth,fileHeight,orientation);
          INSERT INTO Adobe_images VALUES(1,'A',1,NULL,NULL,1,'Red','2026-04-20T05:12:09',900,600,'AB'),
            (2,'B',2,NULL,0,-1,NULL,'2026-04-20T05:12:09',900,600,'BC'),(3,'C',1,1,3,0,NULL,'',900,600,'AB');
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
                   plan.photos.map(\.albums) == [["Coast"], []] && report.offline == 1 && report.copies == 1 &&
                   report.labels == 1 && report.edits == 1 && report.rules == 1 && plan.left == 1 &&
                   plan.photos.allSatisfy { $0.edits == Edits() } && plan.photos[0].classicNote?.skipped.isEmpty == false,
                   "Classic reads committed WAL ratings and separates folders, copies and unsupported edits without touching source files")
        // Another addition occupied the second path after review. The first
        // insert and its ledger entry must disappear when the second fails.
        let occupied = try Catalogue(at: root.appending(path: "Occupied"))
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
          INSERT INTO Adobe_images VALUES(4,'D',4,NULL,3,0,NULL,'',50,50,'AB');
          """)
        let output = root.appending(path: ".classic-export")
        let fresh = try Catalogue(at: output)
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
