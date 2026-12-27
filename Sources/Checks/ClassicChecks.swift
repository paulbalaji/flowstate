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
          CREATE TABLE Adobe_images(id_local,id_global,rootFile,masterImage,rating,pick,colorLabels,captureTime,fileWidth,fileHeight);
          INSERT INTO Adobe_images VALUES(1,'A',1,NULL,NULL,1,'Red','2026-04-20T05:12:09',900,600),
            (2,'B',2,NULL,0,-1,NULL,'2026-04-20T05:12:09',900,600),(3,'C',1,1,3,0,NULL,'',900,600);
          CREATE TABLE AgLibraryCollection(id_local,name,creationId,systemOnly);
          INSERT INTO AgLibraryCollection VALUES(1,'Coast','com.adobe.ag.library.collection',0),
            (2,'Private','com.adobe.ag.library.collection',1),(3,'Five','com.adobe.ag.library.smart_collection',0);
          CREATE TABLE AgLibraryCollectionImage(image,collection);
          INSERT INTO AgLibraryCollectionImage VALUES(1,1),(1,2),(1,3),(3,1);
          CREATE TABLE Adobe_imageDevelopSettings(hasDevelopAdjustmentsEx,hasDevelopAdjustments,hasMasks,hasBigData,hasRetouch);
          INSERT INTO Adobe_imageDevelopSettings VALUES(1,NULL,0,0,NULL);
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
                   report.labels == 1 && report.edits == 1 && report.rules == 1,
                   "Classic reads committed WAL ratings and separates folders, copies and unsupported edits without touching source files")
        // Another addition occupied the second path after review. The first
        // insert and its ledger entry must disappear when the second fails.
        let occupied = try Catalogue(at: root.appending(path: "Occupied"))
        var prior = plan.photos[1]
        prior.rating = 4
        try occupied.save([prior])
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
          INSERT INTO AgLibraryFile VALUES(4,2,'extra','jpg');
          INSERT INTO Adobe_images VALUES(4,'D',4,NULL,3,0,NULL,'',50,50);
          """)
        let repeatPlan = try await destination.reviewClassic(source, existing: [])
        try await destination.importClassic(repeatPlan) { _ in }
        let final = try Catalogue.project(project, cache: root).loadUpdated()
        try expect(repeatPlan.report.skipped == 2 && final.count == 3 && final[0].rating == 2 &&
                   final[0].edits.exposure == 1 && final[2].name == "extra.jpg",
                   "Classic repeat after Redo adds only new photos and preserves local edits on reopen")
        photo.edits = Edits()
        try destination.save([photo])
        var stored: OpaquePointer?
        guard sqlite3_open_v2(project.path, &stored, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw Failure("Cannot inspect project.") }
        defer { sqlite3_close(stored) }
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        try expect(sqlite3_prepare_v2(stored, "SELECT id FROM classic_imports WHERE edited", -1, &query, nil) == SQLITE_OK &&
                   sqlite3_step(query) == SQLITE_ROW && String(cString: sqlite3_column_text(query, 0)) == "A" &&
                   sqlite3_step(query) == SQLITE_DONE,
                   "Only the photo edited here remains protected after resetting Develop")
        try sql("UPDATE Adobe_variablesTable SET value='9999999'")
        do {
            _ = try await destination.reviewClassic(source, existing: final)
            throw Failure("Accepted an unfamiliar catalogue.")
        } catch let error as Failure {
            try expect(error.errorDescription == "This version of the Lightroom catalogue isn’t supported yet. Nothing was imported.",
                       "Classic rejects an unknown version before importing")
        }
    }
}
