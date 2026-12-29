import CryptoKit
import Foundation
import Grain

extension Checks {
    @MainActor static func originalAuditChecks(root: URL) async throws {
        let files = FileManager.default
        let folder = root.appending(path: "OriginalAudit")
        let cache = folder.appending(path: "AuditCache")
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try await clockRecognition(folder)
        let project = folder.appending(path: "Studio.flowstate")
        let catalogue = try Catalogue.project(project, cache: folder, create: true)
        let viewer = Imaging(previews: catalogue.previews)
        let source = folder.appending(path: "first-original.jpg")
        let twin = folder.appending(path: "second-original.jpg")
        try fixture(at: source, stripes: true)
        try files.copyItem(at: source, to: twin)
        let bytes = try Data(contentsOf: source)
        var changed = bytes
        changed[0] ^= 1
        let master = try await viewer.ingest(source)
        try await dngAuditChecks(master, folder: folder)
        var proof = master
        proof.virtualCopy = "proof"
        proof.edits.exposure = -1
        let duplicate = try await viewer.ingest(twin)
        let rows = [master, proof, duplicate]
        try catalogue.save(rows)

        guard let stamp = try FileStamp(source) else { throw Failure("Missing original after Add") }
        let fresh = OriginalAudit(cache: cache, receipts: [source: (stamp, master.digest)])
        try expect(await fresh.intact(rows) == [source: stamp],
                   "Import recognises a just-added original before the first audit finishes")

        try expect(try await OriginalAudit(cache: cache).review(rows).issues.isEmpty,
                   "uncached audit accepts identical originals at independent paths")
        let entries = try files.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        guard entries.count == 1, let index = entries.first else { throw Failure("Missing audit cache") }
        let contents = try String(contentsOf: index, encoding: .utf8)
        try expect(!contents.contains(source.lastPathComponent) && !contents.contains(twin.lastPathComponent),
                   "persistent verification cache omits original filenames")
        try changed.write(to: source, options: .atomic)
        try expect(await fresh.intact([master]).isEmpty, "a receipt cannot hide a replaced original")
        let expected: [URL: OriginalIssue] = [source: .changed]
        try expect(try await OriginalAudit(cache: cache).review(rows).issues == expected,
                   "reopened audit detects a same-length replacement once for master and version")
        try expect(try await OriginalAudit(cache: cache).review(rows).issues == expected,
                   "a changed original stays flagged when the next launch uses the saved index")
        try Data("invalid JSON".utf8).write(to: index)
        let audit = OriginalAudit(cache: cache)
        try expect(try await audit.review(rows).issues == expected, "damaged audit cache falls back to verifying bytes")
        try bytes.write(to: source, options: .atomic)
        try expect(try await audit.review(rows).issues.isEmpty, "returning the correct bytes clears the changed status")

        // Keep the inode, size and modification time fixed. A full verification
        // must read the original even if the quick scan can reuse a file stamp.
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        _ = try await audit.review(rows).issues
        let handle = try FileHandle(forWritingTo: source)
        try handle.write(contentsOf: changed.prefix(1))
        try handle.close()
        try files.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        try expect(try await audit.review(rows, verifyAll: true).issues == expected,
                   "full verification catches an in-place edit with preserved size and modification date")
        try expect(try Data(contentsOf: source) == changed && Data(contentsOf: twin) == bytes,
                   "verification leaves both originals untouched")

        let moved = folder.appending(path: "renamed.jpg")
        try bytes.write(to: source, options: .atomic)
        try files.moveItem(at: source, to: moved)
        try files.removeItem(at: twin)
        try files.createDirectory(at: twin, withIntermediateDirectories: false)
        try expect(try await audit.review(rows).issues == [source: .offline, twin: .unreadable],
                   "missing and non-file originals have distinct issues even with identical digests")
        try files.removeItem(at: twin)
        try bytes.write(to: twin)
        try expect(try await audit.review(rows).issues == [source: .offline], "returning a file clears only its own issue")

        try await catalogue.relink(proof, to: moved)
        try changed.write(to: source)
        let reopened = try Catalogue.project(project, cache: folder).load()
        let current = try await audit.review(reopened).issues
        try expect(reopened.map(\.url) == [moved, moved, twin] && current.isEmpty,
                   "a reused path cannot keep a stale warning after the family reconnects")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await audit.review(reopened).issues
        }
        do {
            try await cancelled.value
            throw Failure("Cancelled audit returned a result")
        } catch is CancellationError { print("PASS cancellation stops a warm original audit") }
    }

    @MainActor private static func clockRecognition(_ folder: URL) async throws {
        let db = try Catalogue.fixture(at: folder.appending(path: "Clock"))
        let audit = OriginalAudit(cache: db.previews)
        let engine = Imaging(previews: db.previews)
        let file = folder.appending(path: "Clock.dng")
        var bytes = try noisyDNG
        try bytes.write(to: file)
        let photo = try await engine.ingest(file)
        try expect(photo.rawClock != nil, "Add keeps the camera clock from its first read")
        guard var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] else {
            throw Failure("Expected a photo record")
        }
        record["rawClock"] = nil
        let legacy = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
        try db.save([legacy, legacy.copyVersion()])
        let old = try db.load()
        let routine = try await audit.review(old)
        try expect(routine.updates.isEmpty, "ordinary monitoring leaves an older project’s clock alone")
        let baseline = try await audit.review(old, verifyAll: true)
        _ = try db.acceptDNGUpdates(baseline.updates, for: old)
        let saved = try db.load()
        try expect(old.allSatisfy { $0.rawClock == nil } && saved.count == 2 && saved.allSatisfy { $0.rawClock == photo.rawClock },
                   "a verified read fills an older project’s clock on every version")
        guard let field = bytes.range(of: Data(photo.capture.utf8)), field.count == 19 else { throw Failure("Missing fixture clock") }
        bytes.replaceSubrange(field, with: "2025:03:02 01:02:03".utf8)
        try bytes.write(to: file, options: .atomic)
        let changed = try await audit.review(saved, verifyAll: true)
        try expect(changed.issues.isEmpty && changed.updates.isEmpty && saved.allSatisfy { $0.digest == photo.digest },
                   "a different camera clock preserves the original checksum and both versions")
        let elsewhere = folder.appending(path: "Moved")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let moved = elsewhere.appending(path: photo.name)
        try bytes.write(to: moved)
        let known = try await ImportedPhotos.find([moved], in: saved, audit: audit, onCard: { _ in false }) { _, _ in }
        try expect(known[moved]?.url == file, "Already in recognises a corrected RAW by its original checksum")
        try FileManager.default.removeItem(at: file)
        let matches = try await FolderRecovery.scan([photo], candidates: [moved], catalogue: saved)
        let moves = try await VerifiedMove.verify([(photo, moved)])
        try expect(matches.first?.candidates == [moved] && matches.first?.canReconnect == true && moves.count == 1, "Locate finds the photo after a clock change")
        try FileManager.default.moveItem(at: moved, to: file)
        bytes[field.lowerBound] = 0x20
        try bytes.write(to: file, options: .atomic)
        let interrupted = try await audit.review(saved, verifyAll: true)
        try expect(interrupted.issues.isEmpty && interrupted.updates.isEmpty, "an interrupted clock change still identifies the photograph")
        bytes[bytes.endIndex - 16] ^= 1
        try bytes.write(to: file, options: .atomic)
        let damaged = try await audit.review(saved, verifyAll: true)
        try expect(damaged.issues[file] == .changed && damaged.updates.isEmpty, "a changed clock never hides a changed picture byte")
    }

    @MainActor private static func dngAuditChecks(_ template: Photo, folder: URL) async throws {
        let db = try Catalogue.fixture(at: folder.appending(path: "DNG"))
        let audit = OriginalAudit(cache: db.previews)
        let file = folder.appending(path: "legacy.dng")
        let bytes = try acceptedDNG
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(template)) as? [String: Any] ?? [:]
        fields["url"] = file.absoluteString
        fields["digest"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let legacy = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        let family = [legacy, legacy.copyVersion()]
        try db.save(family)
        let padded = bytes + [0, 0]
        try padded.write(to: file)
        let unknown = try await audit.review(family)
        try expect(unknown.issues == [file: .changed] && unknown.updates.isEmpty, "a changed DNG cannot supply its own baseline")

        try bytes.write(to: file, options: .atomic)
        let matched = try await audit.review(family)
        var current = try db.acceptDNGUpdates(matched.updates, for: family)
        let model = PhotoModel()
        model.update(current, at: [0, 1])
        var edit = current[1]
        edit.edits.exposure = 1
        let inverse = model.inverse(current, slots: [1], replacingWith: [edit], editsOnly: true)
        current[1] = edit
        try db.save([edit])
        try padded.write(to: file, options: .atomic)
        let stale = try await audit.review(current)
        try padded.write(to: file, options: .atomic)
        do {
            _ = try db.acceptDNGUpdates(stale.updates, for: current)
            throw Failure("Accepted a swapped DNG")
        } catch let failure as Failure {
            try expect(failure.errorDescription == "Original changed since import. Locate the original file in Library." &&
                       (try db.load()).allSatisfy { $0.digest == legacy.digest }, "a swapped DNG rolls back every version")
        }
        let fresh = try await audit.review(current)
        _ = try db.acceptDNGUpdates(fresh.updates, for: current)
        let saved = try db.load()
        model.update(saved, at: [0, 1])
        let restored = try model.resolve(inverse, in: saved).1[0]
        try expect(saved[0].digest != legacy.digest && saved[1].digest == saved[0].digest && saved[1].edits == edit.edits &&
                   restored.digest == saved[0].digest && restored.edits == legacy.edits,
                   "DNG metadata follows the virtual copy through Undo without changing the edit")
        model.remove([0, 1])
    }
}
