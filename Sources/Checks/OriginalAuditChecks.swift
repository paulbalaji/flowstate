import CryptoKit
import Foundation
import Grain
import ImageIO
import os

extension Checks {
    @MainActor static func originalAuditChecks(root: URL) async throws {
        let files = FileManager.default
        let folder = root.appending(path: "OriginalAudit")
        let cache = folder.appending(path: "AuditCache")
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try await clockRecognition(folder)
        let projectFile = folder.appending(path: "Studio.flowstate")
        let project = try Project.open(projectFile, cache: folder, create: true)
        let viewer = Imaging(previews: project.previews)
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
        try project.save(rows)

        guard let stamp = try FileStamp(source) else { throw Failure("Missing original after Add") }
        let fresh = OriginalAudit(cache: cache, receipts: [source: (stamp, master.digest)])
        let checked = await fresh.checked(rows)
        try expect(checked[source]?.stamp == stamp && checked[source]?.intact == true && checked[twin]?.intact == nil,
                   "Import recognises a just-added original before the first audit finishes")

        try expect(try await OriginalAudit(cache: cache).review(rows).issues.isEmpty,
                   "uncached audit accepts identical originals at independent paths")
        let entries = try files.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        guard entries.count == 1, let index = entries.first else { throw Failure("Missing audit cache") }
        let contents = try String(contentsOf: index, encoding: .utf8)
        try expect(!contents.contains(source.lastPathComponent) && !contents.contains(twin.lastPathComponent),
                   "persistent verification cache omits original filenames")
        try changed.write(to: source, options: .atomic)
        try expect(await fresh.checked([master])[source]?.intact == nil, "a receipt cannot hide a replaced original")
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

        try await project.relink(proof, to: moved)
        try changed.write(to: source)
        let reopened = try Project.open(projectFile, cache: folder).load()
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
        let db = try Project.fixture(at: folder.appending(path: "Clock"))
        let audit = OriginalAudit(cache: db.previews)
        let engine = Imaging(previews: db.previews)
        let file = folder.appending(path: "Clock.dng")
        let original = try noisyDNG
        var bytes = original
        try bytes.write(to: file)
        let photo = try await engine.ingest(file)
        try db.save([photo, photo.copyVersion()])
        let saved = try db.load()
        _ = try await audit.review(saved, verifyAll: true)
        guard let field = bytes.range(of: Data(photo.capture.utf8)), field.count == 19 else { throw Failure("Missing fixture clock") }
        bytes.replaceSubrange(field, with: "2026:05:01 11:00:00".utf8)
        try bytes.write(to: file, options: .atomic)
        let changed = try await audit.review(saved, verifyAll: true)
        try expect(changed.issues.isEmpty && changed.updates.isEmpty && saved.allSatisfy { $0.digest == photo.digest },
                   "a different camera clock preserves the original checksum and both versions")
        let elsewhere = folder.appending(path: "Moved")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let moved = elsewhere.appending(path: photo.name)
        try bytes.write(to: moved)
        let known = try await ImportedPhotos.find([moved], in: saved, audit: audit, onCard: { _ in false }) { _, _ in }.known
        try expect(known[moved]?.url == file, "Already in recognises a corrected RAW by its original checksum")
        try FileManager.default.removeItem(at: file)
        let matches = try await FolderRecovery.scan([photo], candidates: [moved], project: saved)
        let moves = try await VerifiedMove.verify([(photo, moved)])
        try expect(matches.first?.candidates == [moved] && matches.first?.canReconnect == true && moves.count == 1, "Locate finds the photo after a clock change")
        let linked = try await db.relink(photo, to: moved)
        let files = FileManager.default
        let output = folder.appending(path: "Delivery")
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        func send(_ source: Photo, _ format: ExportFormat) async throws -> DeliveryReport {
            var options = ExportOptions()
            options.format = format
            options.conflict = .replace
            options.longEdge = 1024
            let batch = try await engine.prepareExport([source], project: db.load(), folder: output, options: options) {
                try FileManager.default.removeItem(at: $0)
            }
            return try await engine.export(batch, journal: Project.Journal(db))[0]
        }
        var version = linked[0]
        TimeCorrection.shift(seconds: 3600).apply(to: &version)
        let repeated = try await send(version, .raw)
        let target = output.appending(path: photo.name)
        try expect(try repeated.warnings.isEmpty && Data(contentsOf: target) == bytes, "exporting the file’s own correction is exact and silent")
        TimeCorrection.shift(seconds: 3600).apply(to: &version)
        let pair = try await send(version, .both)
        try expect(pair.written.count == 2 && pair.warnings.isEmpty, "a second correction exports both files without warnings")
        for url in pair.written {
            guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] else { throw Failure("Missing export metadata") }
            try expect(exif[kCGImagePropertyExifDateTimeOriginal] as? String == "2026:05:01 12:00:00" &&
                       exif[kCGImagePropertyExifSubsecTimeOriginal] as? String == "071",
                       "a second correction keeps noon and fractions in \(url.pathExtension)")
        }
        // One earlier pair, with and without picture checksums for the other photos.
        // Half share a second with no settings. The others differ in ISO.
        func clockBytes(_ count: Int, pictures: Bool = true, foreign: Bool = false) async throws -> Int {
            var project = [version]
            var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(version)) as? [String: Any] ?? [:]
            for i in 1..<count {
                record["url"] = elsewhere.appending(path: "Other-\(i).dng").absoluteString
                record["digest"] = SHA256.hash(data: Data(String(i).utf8)).map { String(format: "%02x", $0) }.joined()
                record["dngDigest"] = pictures ? record["digest"] : nil
                record["capture"] = i <= 151 ? "2026:05:01 08:00:00" : String(format: "2026:05:01 09:%02d:%02d", i / 60, i % 60)
                var other = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
                if i > 151 { other.exif?.iso = 200 } else { other.exif = nil }
                project.append(other)
            }
            var options = ExportOptions()
            options.format = .both
            options.conflict = .replace
            let total = OSAllocatedUnfairLock(initialState: 0)
            PhotoBudget.clockBytes = { n in total.withLock { $0 += n } }
            defer { PhotoBudget.clockBytes = nil }
            let plan = try await engine.prepareExport([version], project: project, folder: output, options: options)
            if foreign {
                try expect(plan.replacements.count == 1 && !plan.replacements.contains(photo.name),
                           "Replace leaves an unknown RAW alone and still offers the JPEG")
            } else {
                try expect(plan.replacements.count == 2, "Replace offers both files in a project of \(count)")
            }
            return total.withLock { $0 }
        }
        let small = try await clockBytes(2)
        let large = try await clockBytes(302)
        try expect(small == original.count && large == small,
                   "Replace hashes one restored clock in projects of 2 and 302 (\(small) and \(large) bytes)")
        let ambiguous = try await clockBytes(302, pictures: false)
        try expect(ambiguous == original.count * 2, "Replace verifies the other possible second without picture checksums")
        let prior = try Data(contentsOf: target)
        var unrelated = prior + [0]
        unrelated[prior.count - 16] ^= 1
        try unrelated.write(to: target, options: .atomic)
        let foreign = try await clockBytes(302, pictures: false, foreign: true)
        try expect(foreign == unrelated.count * 2,
                   "Replace keeps missing settings, skips different ISO values and hashes each date once (\(foreign) bytes)")
        let add = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: linked)
        try files.moveItem(at: target, to: file)
        guard var rated = try await add.list([file]).first else { throw Failure("Missing unfinished Add") }
        rated.rating = 5
        try files.moveItem(at: file, to: target)
        let located = try await VerifiedMove.verify([(rated, target)])
        var replace = ExportOptions()
        replace.format = .raw
        replace.conflict = .replace
        let stopped = try await engine.prepareExport([version], project: linked + [rated], folder: output, options: replace)
        try expect(located.count == 1 && stopped.replacements.isEmpty, "Replace protects an original Locate recognises after Add stopped")
        try prior.write(to: target, options: .atomic)
        let imported = try await engine.ingest(moved)
        // A second import at 11:00, without a picture checksum. Its path is
        // now empty, and the online master's clock is 10:00.
        var twin = try JSONSerialization.jsonObject(with: JSONEncoder().encode(imported)) as? [String: Any] ?? [:]
        twin["url"] = file.absoluteString
        twin["dngDigest"] = nil
        let missing = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: twin))
        for candidate in [original, prior] {
            try candidate.write(to: target, options: .atomic)
            let plan = try await engine.prepareExport([version], project: [version, missing], folder: output, options: replace)
            try expect(plan.replacements.isEmpty, "Replace protects a second owner even when the online master matches first")
        }
        try files.moveItem(at: moved, to: file)
        let found = try await VerifiedMove.verify([(imported, target)])
        try expect(found.count == 1, "Locate recognises a correction of an imported corrected file")
        try files.moveItem(at: file, to: moved)
        TimeCorrection.reset.apply(to: &version)
        let reset = try await send(version, .raw)
        try expect(try reset.warnings.isEmpty && Data(contentsOf: target) == original, "reset restores 10:00 and leaves the conversion date alone")
        try files.removeItem(at: target)
        try (bytes + [0, 0]).write(to: file)
        let other = try await engine.ingest(file)
        let virtual = other.copyVersion()
        try db.save([other, virtual])
        try files.moveItem(at: moved, to: target)
        for candidate in [version, other, virtual] {
            let protected = try await send(candidate, .raw)
            try expect(try protected.written.isEmpty && protected.skipped == [photo.name + " · Original photo protected."] &&
                       Data(contentsOf: target) == bytes, "Replace protects a corrected original moved after Locate, virtual copy \(candidate.virtualCopy != nil)")
        }

        try files.removeItem(at: elsewhere)
        do {
            _ = try await send(virtual, .raw)
            throw Failure("Replace accepted an offline folder")
        } catch let failure as Failure {
            try expect(try failure.errorDescription == "Cannot replace files because the photos in “Moved” could not be checked." &&
                       Data(contentsOf: target) == bytes, "Replace leaves the moved original alone with the drive offline")
        }
        // After a DNG rewrite the accepted digest describes 11:00, while
        // Reset still means the imported 10:00. Both versions share the file.
        try files.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try files.moveItem(at: target, to: moved)
        let revised = bytes + [1, 0]
        try revised.write(to: moved, options: .atomic)
        let review = try await audit.review(linked, verifyAll: true)
        try expect(review.issues.isEmpty && review.updates.count == 1, "Check Originals accepts a rewritten located DNG")
        let family = try db.acceptDNGUpdates(review.updates, for: linked)
        for var edit in family {
            TimeCorrection.reset.apply(to: &edit)
            let report = try await send(edit, .raw)
            try expect(try report.written == [target] && report.warnings.isEmpty && Data(contentsOf: target) == original + [1, 0],
                       "Reset writes the imported clock after a DNG metadata edit")
        }
        var noon = revised
        noon.replaceSubrange(field, with: "2026:05:01 12:00:00".utf8)
        try noon.write(to: moved, options: .atomic)
        try files.removeItem(at: target)
        try files.moveItem(at: moved, to: target)
        for candidate in [family[0], virtual] {
            let protected = try await send(candidate, .raw)
            try expect(try protected.skipped == [photo.name + " · Original photo protected."] && Data(contentsOf: target) == noon,
                       "Replace protects a moved DNG after both a metadata edit and a clock change")
        }
        let recovered = try await FolderRecovery.scan([family[0]], candidates: [target], project: db.load())
        try expect(recovered.first?.canReconnect == true, "Locate recognises a new time after a DNG metadata edit")
        // Nobody has read this RAW’s pixels yet, and the new metadata doesn’t change that.
        try db.save([family[0]], unread: family[0].digest)
        let rejoined = try await db.relink(family[0], to: target)
        let reopened = try db.load().filter { $0.url == target }
        let accepted = SHA256.hash(data: noon).map { String(format: "%02x", $0) }.joined()
        try expect(rejoined.count == 2 && reopened.count == 2 && (rejoined + reopened).allSatisfy {
            $0.digest == accepted && $0.capture == photo.capture
        }, "Locate accepts the verified DNG rewrite for both versions without changing Reset")
        try expect(try db.unreadOriginals() == [accepted: ""], "a RAW that nobody has read yet stays unread after Locate")
        // Remove DateTimeOriginal from the fixture's four-entry EXIF directory.
        var undated = noon
        guard let tag = undated.range(of: Data([3, 0x90, 2, 0, 20, 0, 0, 0])) else { throw Failure("Missing EXIF date") }
        let at = tag.lowerBound
        undated[at - 14] = 3
        undated.replaceSubrange(at..<at + 28, with: noon[at + 12..<at + 40])
        try undated.write(to: target, options: .atomic)
        let removed = try await audit.review(rejoined, verifyAll: true)
        let acceptedDateRemoval = try db.acceptDNGUpdates(removed.updates, for: rejoined)
        var pairOptions = ExportOptions()
        pairOptions.format = .both
        pairOptions.longEdge = 1024
        let result = try await engine.deliver(pairOptions.plan([acceptedDateRemoval[0]])[0], folder: elsewhere, options: pairOptions)
        try expect(try result.written.count == 2 && result.warnings == [.init(photo.name, "No capture time. Copied unchanged.")] &&
                   Data(contentsOf: moved) == undated, "Export names a RAW copy missing the project's date after Check Originals")
        bytes[field.lowerBound] = 0x20
        try bytes.write(to: file, options: .atomic)
        let interrupted = try await audit.review(saved, verifyAll: true)
        try expect(interrupted.issues[file] == .changed && interrupted.updates.isEmpty, "Check Originals flags a garbled date")
        let broken = folder.appending(path: "Already broken.dng")
        try bytes.write(to: broken)
        let baseline = try await engine.ingest(broken)
        try (bytes + [0, 0]).write(to: broken)
        let rewritten = try await audit.review([baseline], verifyAll: true)
        try expect(baseline.dngDigest != nil && rewritten.issues.isEmpty && rewritten.updates[broken] != nil,
                   "a malformed clock at import still lets Check Originals recognise a rewritten DNG")
        // A malformed primary date cannot be rewritten, even with a valid
        // project time. Export the unmodified bytes and name the file.
        guard var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] else {
            throw Failure("Expected a photo record")
        }
        record["digest"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var malformed = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
        var raw = ExportOptions()
        raw.format = .raw
        raw.prefix = "Plain"
        let plain = try await engine.deliver(raw.plan([malformed])[0], folder: output, options: raw)
        try expect(try plain.warnings.isEmpty && plain.written.count == 1 && Data(contentsOf: plain.written[0]) == bytes,
                   "a plain RAW without a readable date needs no clock warning")
        TimeCorrection.shift(seconds: 60).apply(to: &malformed)
        raw.prefix = "Fallback"
        let fallback = try await engine.deliver(raw.plan([malformed])[0], folder: output, options: raw)
        try expect(try fallback.written.count == 1 && fallback.warnings == [.init("Fallback-0001.dng", "Couldn’t update the capture time. Copied unchanged.")] &&
                   Data(contentsOf: fallback.written[0]) == bytes, "an unsafe date yields a named, unchanged copy")
        bytes.replaceSubrange(field, with: "2026:05:01 11:00:00".utf8)
        bytes[bytes.endIndex - 16] ^= 1
        try bytes.write(to: file, options: .atomic)
        let damaged = try await audit.review(saved, verifyAll: true)
        try expect(damaged.issues[file] == .changed && damaged.updates.isEmpty, "a changed clock never hides a changed picture byte")
    }

    @MainActor private static func dngAuditChecks(_ template: Photo, folder: URL) async throws {
        let db = try Project.fixture(at: folder.appending(path: "DNG"))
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

    /// A changed RAW is read whole, here as long as a merged photo of 32 megapixels.
    static func auditMemoryChecks() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), file = folder.appending(path: "long.dng")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try syntheticDNG(model: "", at: file)
        let photo = try await Imaging(previews: folder).ingest(file), long = try FileHandle(forWritingTo: file)
        for length in [0, 200_000_000] as [UInt64] { try long.truncate(atOffset: length) }
        try long.close()
        let before = try megabytes(), issues = try await OriginalAudit(cache: folder).review([photo]).issues, kept = try megabytes() - before
        try expect(issues == [file: .changed] && kept < 50, "checking a RAW of 200 MB leaves \(Int(kept)) MB behind, at most 50")
    }
}
