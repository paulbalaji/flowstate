import Foundation
import Grain

extension Checks {
    // Stop after saving just one member of a verified pair. A newly
    // opened project must finish the shot in the same folder.
    private static func stoppedPair(_ root: URL, engine: Imaging) async throws {
        let manager = FileManager.default
        let card = root.appending(path: "Card"), first = root.appending(path: "First"), second = root.appending(path: "Second")
        let third = root.appending(path: "Third")
        for folder in [card, first, second, third] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        let raw = card.appending(path: "shot.dng"), jpeg = card.appending(path: "shot.jpg")
        try syntheticDNG(model: "Synthetic", at: raw)
        try fixture(at: jpeg, stripes: true)
        try Data([1]).write(to: card.appending(path: "shot.xmp"))
        func run(_ project: URL, _ a: URL, _ b: URL?, stop: Bool = false) async throws -> [URL] {
            let db = try Project.fixture(at: project)
            let saved = try db.load()
            let batch = try await ImportBatch(engine: engine, destination: a, photographer: "", library: saved)
            var backup: ImportBatch?
            if let b { backup = try await ImportBatch(engine: engine, destination: b, photographer: "", library: saved) }
            let plan = try await CardImport.$testDrives.withValue([card, first, second, third]) {
                try await batch.plan([raw, jpeg], second: backup)
            }
            var progress = ImportBatch.Plan.Progress(plan), failures = plan.failures
            for file in plan.items {
                let result = try await batch.copy(file, second: backup)
                failures += result.failures
                progress.finish(file, original: result.item, failed: !result.failures.isEmpty)
            }
            guard failures.isEmpty else {
                throw Failure("Unexpected pair report: " + failures.joined())
            }
            for item in progress.ready {
                guard let photo = try await batch.open(item, publish: { _ in true }) else { throw Failure("Could not open the pair") }
                try db.admit(photo)
                if stop { break }
            }
            var changed = await batch.recheck()
            if let backup { changed += await backup.recheck() }
            guard changed.isEmpty else { throw Failure("The saved pair no longer matches its receipts") }
            return try db.load().map(\.url)
        }
        let original = first.appending(path: "shot.dng"), pair = [original, first.appending(path: "shot.jpg")]
        let thirdRaw = third.appending(path: "shot.dng"), prior = root.appending(path: "Prior")
        try manager.copyItem(at: raw, to: thirdRaw)
        try Project.fixture(at: prior).admit(try await engine.ingest(thirdRaw))
        try expect(try await run(prior, first, second) == [thirdRaw, pair[1]], "a RAW elsewhere does not block a new JPEG")

        let project = root.appending(path: "Stopped")
        try expect(try await run(project, first, second, stop: true) == [original], "Stop saved only the RAW")
        for (a, b) in [(second, first), (first, second), (second, nil)] {
            try expect(try await run(project, a, b) == pair, "retry in either order keeps the stopped pair together")
        }
        let backup = root.appending(path: "Backup")
        _ = try await run(backup, first, second, stop: true)
        try expect(try await run(backup, second, nil) == pair, "choosing the backup alone finishes the original pair")

        let retry = root.appending(path: "Offline"), away = root.appending(path: "Away")
        let separate = [original, second.appending(path: "shot.jpg")]
        _ = try await run(retry, first, second, stop: true)
        try manager.moveItem(at: first, to: away)
        try expect(try await run(retry, second, nil) == separate, "a missing folder cannot block a healthy JPEG")
        try manager.moveItem(at: away, to: first)

        let restore = root.appending(path: "Restore"), xmp = first.appending(path: "shot.xmp")
        _ = try await run(restore, first, second, stop: true)
        try manager.removeItem(at: xmp)
        try manager.removeItem(at: pair[1])
        try expect(try await run(restore, second, first) == pair && Data(contentsOf: xmp) == Data([1]),
                   "the second destination can restore the missing JPEG and XMP beside the RAW")

        let changed = root.appending(path: "Changed")
        _ = try await run(changed, first, second, stop: true)
        let edited = try Data(contentsOf: jpeg) + Data([7])
        try edited.write(to: pair[1])
        for (a, b) in [(second, first), (first, second), (second, nil), (first, nil)] {
            try expect(try await run(changed, a, b) == separate && Data(contentsOf: pair[1]) == edited
                       && Data(contentsOf: first.appending(path: "shot-2.jpg")) == Data(contentsOf: jpeg),
                       "a changed copy is preserved and the card JPEG still enters the project")
        }
    }

    static func cardChecks() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let shoot = root.appending(path: "Shoot")
        let cardA = root.appending(path: "Card A")
        let cardB = root.appending(path: "Card B")
        for folder in [shoot, cardA.appending(path: "DCIM"), cardB.appending(path: "DCIM")] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        guard let first = CardImport.cameraFolder(on: cardA), let second = CardImport.cameraFolder(on: cardB) else {
            throw Failure("Missing synthetic camera folders.")
        }
        try expect(CardImport.cameraFolder(on: shoot) == nil, "ignore volumes without a DCIM folder")
        let a = first.appending(path: "IMG_1001.jpg")
        let b = second.appending(path: "IMG_1001.jpg")
        try fixture(at: a, stripes: true)
        try fixture(at: b, stripes: false)
        let bytesA = try Data(contentsOf: a)
        let bytesB = try Data(contentsOf: b)
        let preview = try CardImport.destination(in: shoot, photographer: " Alex ")
        try expect(preview.lastPathComponent == "Alex" && !manager.fileExists(atPath: preview.path),
                   "photographer destination preview creates nothing")
        let invalid = ["", "  ", "..", "one/two", "one:two", ".hidden", "one\ntwo"]
        try expect(invalid.allSatisfy { (try? CardImport.destination(in: shoot, photographer: $0)) == nil },
                   "invalid photographer paths rejected")
        try await expectError("destination cannot be on the source card") {
            _ = try CardImport.prepare(in: first, photographer: "Alex", cards: [cardA])
        }
        try await expectError("photographer name cannot target a mounted card") {
            _ = try CardImport.prepare(in: root, photographer: "Card A", cards: [cardA])
        }
        let link = shoot.appending(path: "Shortcut")
        try manager.createSymbolicLink(at: link, withDestinationURL: first)
        try await expectError("photographer folder cannot redirect writes to card") {
            _ = try CardImport.prepare(in: shoot, photographer: "Shortcut", cards: [cardA])
        }

        let alex = try CardImport.prepare(in: shoot, photographer: "Alex", cards: [cardA])
        let sam = try CardImport.prepare(in: shoot, photographer: "Sam", cards: [cardB])
        let engine = Imaging(previews: try Project.fixture(at: root.appending(path: "Library")).previews)
        try await stoppedPair(root.appending(path: "Pair"), engine: engine)
        try await copyChecks(root, engine: engine, jpeg: bytesA)
        let one = try await ImportBatch(engine: engine, destination: alex, photographer: "Alex", library: [])
        guard let photo = try await one.add(a) else { throw Failure("First card skipped.") }
        let two = try await ImportBatch(engine: engine, destination: sam, photographer: "Sam", library: [photo])
        guard let other = try await two.add(b) else { throw Failure("Second card skipped.") }
        try expect(try photo.photographer == "Alex" && other.photographer == "Sam" &&
                   Data(contentsOf: alex.appending(path: a.lastPathComponent)) == bytesA &&
                   Data(contentsOf: sam.appending(path: b.lastPathComponent)) == bytesB,
                   "two photographers keep distinct files with the same name")

        let audit = try await ImportBatch(engine: engine, destination: alex, photographer: "Alex", library: [photo])
        let plan = try await audit.plan([a])
        let checked = try await audit.copy(plan.items[0], second: nil)
        try bytesB.write(to: photo.url, options: .atomic)
        let changedCopies = await audit.recheck()
        try expect(checked.failures.isEmpty && changedCopies == [photo.url],
                   "a replaced duplicate cannot count as a copy at the end of import")
        try bytesA.write(to: photo.url, options: .atomic)

        // Simulate a competing writer on either destination after the plan
        // was made. The other copy must still finish.
        let xmp = a.deletingPathExtension().appendingPathExtension("XMP")
        try Data([1]).write(to: xmp)
        for failPrimary in [false, true] {
            let dirs = (0...1).map { _ in shoot.appending(path: UUID().uuidString) }
            for dir in dirs { try manager.createDirectory(at: dir, withIntermediateDirectories: false) }
            let primary = try await ImportBatch(engine: engine, destination: dirs[0], photographer: "", library: [])
            let backup = try await ImportBatch(engine: engine, destination: dirs[1], photographer: "", library: [])
            let planned = try await primary.plan([a], second: backup)
            let conflict = dirs[failPrimary ? 0 : 1].appending(path: a.lastPathComponent)
            let good = dirs[failPrimary ? 1 : 0].appending(path: a.lastPathComponent)
            try bytesB.write(to: conflict)
            let result = try await primary.copy(planned.items[0], second: backup)
            let reason = POSIXError(.EEXIST).localizedDescription
            let label = failPrimary ? "Destination" : "Second copy"
            try expect(try result.failures == ["\(a.path) · \(label) \(conflict.deletingLastPathComponent().path) · \(reason)"]
                       && Data(contentsOf: conflict) == bytesB && Data(contentsOf: good) == bytesA,
                       "a failed drive reports the conflict without blocking the other copy")
            let sidecar = try await primary.copy(planned.items[1], second: backup)
            let refused = conflict.deletingPathExtension().appendingPathExtension("XMP")
            let accepted = good.deletingPathExtension().appendingPathExtension("XMP")
            try expect(try sidecar.failures == ["\(xmp.path) · \(label) \(refused.deletingLastPathComponent().path) · The matching original was not verified."]
                       && !manager.fileExists(atPath: refused.path) && Data(contentsOf: accepted) == Data([1]),
                       "only the drive with the verified photo receives the sidecar")
        }
        let next = first.appending(path: "IMG_1002.jpg"), folder = shoot.appending(path: "Safety")
        try bytesB.write(to: next)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let copying = try await ImportBatch(engine: engine, destination: folder, photographer: "", library: [])
        let order = try await copying.plan([a, next])
        try expect(order.items.map(\.url) == [a, xmp, next], "an XMP file is copied right after its photo")
        var progress = ImportBatch.Plan.Progress(order)
        for item in order.items {
            let result = try await copying.copy(item, second: nil)
            guard result.failures.isEmpty else { throw Failure("Copy failed") }
            progress.finish(item, original: result.item, failed: false)
            if item.url == a {
                try expect(progress.ready.isEmpty && progress.waiting.map(\.source) == [a] && progress.missing.map(\.url) == [xmp, next],
                           "Stop before the XMP names the checked photo separately")
            }
        }
        try expect(progress.ready.map(\.source) == [a, next] && progress.missing.isEmpty, "complete shots open in order")
        try manager.removeItem(at: next)

        // DROP 1 has the photo and its XMP file. The card comes back for DROP 2, with a second copy.
        let main = shoot.appending(path: "Main"), spare = shoot.appending(path: "Spare")
        func made(_ folder: URL) throws -> URL { try manager.createDirectory(at: folder, withIntermediateDirectories: true); return folder }
        let drop1 = try made(main.appending(path: "DROP 1")), drop2 = try made(main.appending(path: "DROP 2"))
        let sidecar = try Data(contentsOf: xmp)
        try manager.copyItem(at: a, to: drop1.appending(path: a.lastPathComponent))
        try sidecar.write(to: drop1.appending(path: "IMG_1001.XMP"))
        let listing = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [])
        let earlier = try await engine.reference(listing.list([drop1.appending(path: a.lastPathComponent)])[0])
        func again(to folder: URL, second: URL?, wanted: Set<URL> = [], project: [Photo]? = nil) async throws -> (failures: [String], opened: Int) {
            let primary = try await ImportBatch(engine: engine, destination: folder, photographer: "", library: project ?? [earlier])
            var backup: ImportBatch?
            if let second { backup = try await ImportBatch(engine: engine, destination: second, photographer: "", library: [earlier]) }
            let plan = try await CardImport.$testDrives.withValue([main, spare]) { try await primary.plan([a], second: backup, wanted: wanted) }
            var failures = plan.failures, progress = ImportBatch.Plan.Progress(plan)
            for item in plan.items {
                let result = try await primary.copy(item, second: backup)
                failures += result.failures
                progress.finish(item, original: result.item, failed: !result.failures.isEmpty)
            }
            failures += await primary.recheck().map(\.path)
            if let backup { failures += await backup.recheck().map(\.path) }
            guard progress.missing.isEmpty == failures.isEmpty else { throw Failure("Wrong count of missing photos") }
            return (failures, progress.ready.count)
        }
        func names(_ folder: URL) throws -> [String] { try manager.contentsOfDirectory(atPath: folder.path).sorted() }
        let family = ["IMG_1001.XMP", "IMG_1001.jpg"]
        let plain = try await again(to: drop2, second: nil)
        try expect(try plain == ([], 0) && names(drop2).isEmpty, "a photo that the project has in another folder is not copied again")

        // Another editor saves the card sidecar after Copy has checked the photo.
        do {
            let batch = try await ImportBatch(engine: engine, destination: drop2, photographer: "", library: [earlier])
            let familyPlan = try await batch.plan([a])
            guard familyPlan.items.map(\.url) == [a, xmp] else { throw Failure("Missing card sidecar") }
            let image = try await batch.copy(familyPlan.items[0], second: nil)
            guard image.failures.isEmpty else { throw Failure("Could not check the first photo") }
            let revised = Data([2, 3])
            try revised.write(to: xmp, options: .atomic)
            var failed = false
            do { failed = try await !batch.copy(familyPlan.items[1], second: nil).failures.isEmpty }
            catch { failed = true }
            let changed = await batch.recheck()
            let saved = try? Data(contentsOf: drop2.appending(path: xmp.lastPathComponent))
            try expect(failed || !changed.isEmpty || saved == revised, "a changed card XMP cannot be counted as already copied")
            try sidecar.write(to: xmp, options: .atomic)
            for name in try names(drop2) { try manager.removeItem(at: drop2.appending(path: name)) }
        }

        // In doubt it is copied: a photo that the project only has on the card, a missing original, or one with other contents.
        let onCard = try await engine.reference(listing.list([a])[0]), original = drop1.appending(path: "IMG_1001.jpg"), away = shoot.appending(path: "away.jpg")
        func copies(_ what: String, project: [Photo]? = nil) async throws {
            let result = try await again(to: drop2, second: nil, project: project)
            try expect(try result == ([], 1) && names(drop2) == family, what)
            for name in family { try manager.removeItem(at: drop2.appending(path: name)) }
        }
        try await copies("a photo that the project only has on the card is copied", project: [onCard])
        try manager.moveItem(at: original, to: away)
        try await copies("a photo whose original is missing is copied")
        try Data(repeating: 7, count: bytesA.count).write(to: original)
        try await copies("a photo whose original has other contents is copied")
        try manager.removeItem(at: original)
        try manager.moveItem(at: away, to: original)

        let spare2 = try made(spare.appending(path: "DROP 2"))
        let gap = try await again(to: drop2, second: spare2)
        try expect(try gap == ([], 0) && names(drop2).isEmpty && names(spare2) == family, "a missing second copy is added without a new first copy")
        let reversedCopy = try await again(to: spare2, second: drop1)
        try expect(try reversedCopy == ([], 0) && names(spare2) == family && names(drop1) == family,
                   "swapping the drives cannot add a backup beside its original")
        let alone = try await again(to: spare2, second: nil)
        try expect(alone == ([], 0), "choosing the backup alone does not add another entry")
        try manager.moveItem(at: original, to: away)
        let offlineOriginal = try await again(to: spare2, second: nil)
        try expect(offlineOriginal == ([], 0), "an offline original still owns its entry")
        let restoring = try await again(to: spare2, second: drop1)
        try expect(try restoring == ([], 0) && Data(contentsOf: original) == bytesA,
                   "restoring the original on the second drive keeps its project entry")
        try manager.removeItem(at: away)
        try manager.moveItem(at: spare2, to: spare.appending(path: "DROP 1"))
        let fresh2 = try made(spare.appending(path: "DROP 2"))
        let mirrored = try await again(to: drop2, second: fresh2)
        try expect(try mirrored == ([], 0) && names(fresh2).isEmpty, "a second copy in the folder of the same name counts")
        try Data([9]).write(to: spare.appending(path: "DROP 1/IMG_1001.XMP"), options: .atomic)
        let half = try await again(to: drop2, second: fresh2)
        try expect(try half == ([], 0) && names(drop2).isEmpty && names(fresh2) == family, "a second copy without its XMP file is made again")
        let asked = try await again(to: drop2, second: nil, wanted: [a])
        try expect(try asked == ([], 1) && names(drop2) == family, "a photo that somebody ticks again is copied")
        for name in family { try manager.removeItem(at: drop2.appending(path: name)) }
        try manager.removeItem(at: drop1.appending(path: "IMG_1001.XMP"))
        let missing = try await again(to: drop2, second: nil)
        try expect(try missing == ([], 1) && names(drop2) == family, "a photo without its XMP file in the project is copied with it")
        try manager.removeItem(at: xmp)

        let swapped = shoot.appending(path: "Swapped"), otherFolder = shoot.appending(path: "Other")
        for folder in [swapped, otherFolder] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
        let checkedFolder = try await ImportBatch(engine: engine, destination: swapped, photographer: "", library: [])
        try manager.removeItem(at: swapped)
        try manager.createSymbolicLink(at: swapped, withDestinationURL: otherFolder)
        do {
            _ = try await checkedFolder.transfer(a)
            throw Failure("Copy followed a replacement destination")
        } catch let error as Failure where error.errorDescription == "The destination changed during import." {}
        try expect(try manager.contentsOfDirectory(atPath: otherFolder.path).isEmpty, "no copy in a redirected folder")

        let staging = shoot.appending(path: "Staging")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        func partial() -> URL { staging.appending(path: ".flowstate-\(UUID().uuidString).partial") }
        let abandoned = partial(), directory = partial(), symlink = partial(), linkedPartial = partial()
        let unrelated = [".\(UUID().uuidString)", ".flowstate-invalid.partial", abandoned.lastPathComponent + ".jpg"]
        try Data([7]).write(to: abandoned)
        for name in unrelated { try Data([1]).write(to: staging.appending(component: name)) }
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: symlink, withDestinationURL: a)
        try manager.linkItem(at: a, to: linkedPartial)
        let before = Set(try manager.contentsOfDirectory(atPath: staging.path))
        _ = try await ImportBatch(engine: engine, destination: staging, photographer: "", library: [])
        try expect(try Set(manager.contentsOfDirectory(atPath: staging.path)) == before.subtracting([abandoned.lastPathComponent])
                   && Data(contentsOf: a) == bytesA, "retry removes only abandoned flowstate staging files")

        var roots = [shoot]
        if let path = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_CASE_SENSITIVE"] { roots.append(URL(fileURLWithPath: path)) }
        for root in roots {
            let folder = root.appending(path: UUID().uuidString)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: folder) }
            let raw = folder.appending(path: "CAFÉ.CR3")
            let jpg = folder.appending(path: "cafe\u{301}.jpg")
            let xmp = folder.appending(path: "cafe\u{301}.xmp")
            for file in [raw, jpg, xmp] { try Data([2]).write(to: file) }
            let sensitive = try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true
            let alone = try await audit.plan([raw])
            let pair = try await audit.plan([raw, jpg])
            try expect(alone.items.count == (sensitive ? 1 : 2) && pair.items.count == 3,
                       "the volume decides which spelling belongs to a RAW and JPEG pair")
        }

        // Before a whole file is read, only a photo without any doubt no longer needs the card.
        let evidence = root.appending(path: "Evidence")
        try manager.createDirectory(at: evidence, withIntermediateDirectories: false)
        func imported(_ files: [URL], _ photos: [Photo]) async throws -> Set<URL> {
            _ = try await OriginalAudit(cache: evidence).review(photos)
            return try await Set(ImportedPhotos.find(files, in: photos, audit: OriginalAudit(cache: evidence),
                                                     onCard: { $0.path.hasPrefix(cardA.path) }) { _, _ in }.known.keys)
        }
        let stranger = first.appending(path: "new.jpg")
        try manager.copyItem(at: a, to: stranger)
        let unread = try await ImportedPhotos.find([a], in: [photo], audit: OriginalAudit(cache: evidence)) { _, _ in }.known
        let back = try await imported([a, stranger], [photo]), added = try await imported([photo.url], [photo])
        try expect(try await imported([a], []).isEmpty && unread.isEmpty && back == [a] && added == [photo.url],
                   "a card that comes back shows which photos are in the catalogue")
        let same = try Data(contentsOf: a)
        try (same + Data([0])).write(to: a)
        try expect(try await imported([a], [photo]).isEmpty, "a file of another size counts as new")
        var later = same
        guard let time = later.range(of: Data("05:12:09".utf8)) else { throw Failure("Missing capture time") }
        later[time.upperBound - 1] = UInt8(ascii: "8")
        try later.write(to: a)
        try expect(try await imported([a], [photo]).isEmpty, "a photo from another second counts as new")
        try same.write(to: a)
        try manager.removeItem(at: stranger)
        let place = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [])
        let left = try await engine.reference(place.list([a])[0])
        try expect(try await imported([a], [left]).isEmpty, "a photo that is still only on the card counts as new")

        // A RAW and its JPEG count as new until both are in the project.
        let partner = first.appending(path: "IMG_1001.dng")
        try Data([1]).write(to: partner)
        let pairAlone = try await imported([a], [photo]), pairMissing = try await imported([a, partner], [photo])
        try expect(pairAlone == [a] && pairMissing.isEmpty, "a photo waits for the other format of the same shot")
        let partialPair = try await ImportedPhotos.find([partner, a], in: [photo], audit: OriginalAudit(cache: evidence),
                                                 onCard: { $0.path.hasPrefix(cardA.path) }) { _, _ in }
        try expect(partialPair.jpeg == [partner: a] && partialPair.partial == [a], "Add keeps the pair ticked and adds just the missing RAW")
        try manager.removeItem(at: partner)

        let offline = root.appending(path: "Offline")
        try manager.moveItem(at: cardA, to: offline)
        try await expectError("disconnected card cannot start import") {
            _ = try CardImport.prepare(in: shoot, photographer: "Alex", cards: [cardA])
        }
        try manager.moveItem(at: offline, to: cardA)
        let again = try CardImport.prepare(in: shoot, photographer: "Alex", cards: [cardA])
        let retry = try await ImportBatch(engine: engine, destination: again, photographer: "Alex", library: [photo, other])
        try expect(try await retry.add(a) == nil, "reconnected card skips completed transfer")

        // The verified copy can survive a cancellation or a failed project save.
        let recovered = try Project.fixture(at: root.appending(path: "Retry"))
        let renamed = first.appending(path: "renamed.jpg")
        try manager.copyItem(at: a, to: renamed)
        try manager.copyItem(at: a, to: again.appending(path: renamed.lastPathComponent))
        let resume = try await ImportBatch(engine: engine, destination: again, photographer: "Alex", library: recovered.load())
        for batch in [resume, retry] {
            for failDirectory in [false, true] {
                do {
                    _ = try await batch.add(a) { fd in
                        var info = stat()
                        guard fstat(fd, &info) == 0 else { throw Failure("Invalid retry descriptor") }
                        if (info.st_mode & S_IFMT == S_IFDIR) == failDirectory { throw POSIXError(.EIO) }
                        try Imaging.flush(fd)
                    }
                    throw Failure("Retry accepted a copy after a failed flush")
                } catch POSIXError.EIO {}
            }
        }
        for batch in [resume, retry] {
            do {
                _ = try await batch.add(a) { fd in
                    try Imaging.flush(fd)
                    try bytesB.write(to: a, options: .atomic)
                }
                throw Failure("Retry accepted a replaced source")
            } catch let error as Failure {
                try expect(error.errorDescription == "The original changed during import.", "recheck card before accepting a duplicate")
            }
            try bytesA.write(to: a, options: .atomic)
        }
        // A card may only reveal its rounded modification time after a flush.
        guard let missing = try await resume.add(a, flush: { fd in
            try Imaging.flush(fd)
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Failure("Missing copy") }
            if info.st_mode & S_IFMT == S_IFREG {
                let rounded = timespec(tv_sec: info.st_mtimespec.tv_sec & ~1, tv_nsec: 0)
                guard futimens(fd, [info.st_atimespec, rounded]) == 0 else { throw Failure("Cannot round copy time") }
            }
        }) else { throw Failure("Retry skipped an uncatalogued card copy.") }
        try expect(try missing.url == photo.url && missing.digest == photo.digest && missing.photographer == "Alex" &&
                   Data(contentsOf: a) == bytesA && Data(contentsOf: missing.url) == bytesA,
                   "retry recovers the matching copy in place with photographer credit")
        try expect(try await resume.add(renamed) == nil, "recover only one record for identical copies in a batch")
        try recovered.save([missing])
        let saved = try Project.fixture(at: root.appending(path: "Retry")).load()
        let repeatBatch = try await ImportBatch(engine: engine, destination: again, photographer: "Alex", library: saved)
        let duplicate = try await repeatBatch.add(a)
        try expect(saved.count == 1 && saved.first?.id == photo.id && duplicate == nil,
                   "a recovered transfer stays unique after reopening")

        // The first lookup also indexes every other destination of this size.
        let changed = first.appending(path: "changed.jpg")
        var altered = bytesA
        guard let tag = altered.range(of: Data("Test Camera".utf8)) else { throw Failure("Missing camera tag.") }
        altered[tag.lowerBound] ^= 1
        try altered.write(to: changed)
        let removed = again.appending(path: changed.lastPathComponent)
        try manager.copyItem(at: changed, to: removed)
        let stale = try await ImportBatch(engine: engine, destination: again, photographer: "Alex", library: [])
        _ = try await stale.add(a)
        try manager.removeItem(at: removed)
        let recopied = try await stale.add(changed)
        try expect(try recopied?.url == removed && Data(contentsOf: removed) == altered,
                   "a removed same-size destination cannot suppress the next transfer")

        let linked = shoot.appending(path: "Linked")
        try manager.createDirectory(at: linked, withIntermediateDirectories: false)
        try manager.linkItem(at: a, to: linked.appending(path: a.lastPathComponent))
        let alias = try await ImportBatch(engine: engine, destination: linked, photographer: "Alex", library: [])
        do {
            _ = try await alias.add(a)
            throw Failure("A hard link counted as an independent card copy.")
        } catch POSIXError.EEXIST {}

        let failed = shoot.appending(path: "Failed.jpg")
        let previous = Set(try manager.contentsOfDirectory(atPath: shoot.path))
        do {
            try await Imaging.copyVerified(a, to: failed, expected: photo.digest, copy: { temp in
                try temp.write(contentsOf: bytesA.prefix(100))
                throw CocoaError(.fileWriteOutOfSpace)
            })
            throw Failure("Disk-full simulation should fail.")
        } catch CocoaError.fileWriteOutOfSpace {}
        try expect(try Set(manager.contentsOfDirectory(atPath: shoot.path)) == previous,
                   "out-of-space failure leaves no partial files")
        for failDirectory in [false, true] {
            do {
                try await Imaging.copyVerified(a, to: failed, expected: photo.digest, flush: { fd in
                    var info = stat()
                    guard fstat(fd, &info) == 0 else { throw Failure("Invalid flush descriptor") }
                    let directory = info.st_mode & S_IFMT == S_IFDIR
                    guard manager.fileExists(atPath: failed.path) == directory else { throw Failure("Copy published out of order") }
                    if directory == failDirectory { throw POSIXError(.EIO) }
                    try Imaging.flush(fd)
                })
                throw Failure("Copy succeeded despite a failed flush")
            } catch POSIXError.EIO {}
            try expect(manager.fileExists(atPath: failed.path) == failDirectory, "flush failure reported at publication boundary")
            if failDirectory { try manager.removeItem(at: failed) }
        }
        do {
            try await Imaging.copyVerified(a, to: failed, expected: photo.digest, flush: { fd in
                try Imaging.flush(fd)
                if manager.fileExists(atPath: failed.path) { try bytesB.write(to: failed, options: .atomic) }
            })
            throw Failure("A replacement inherited the verified digest.")
        } catch let error as Failure where error.errorDescription == "The destination changed during import." {}
        try manager.removeItem(at: failed)
        let cancelled = Task {
            try await Imaging.copyVerified(a, to: failed, expected: photo.digest, copy: { temp in
                try temp.write(contentsOf: bytesA)
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            try await cancelled.value
            throw Failure("Cancelled copy should not complete.")
        } catch is CancellationError {}
        try expect(try Set(manager.contentsOfDirectory(atPath: shoot.path)) == previous &&
                   Data(contentsOf: a) == bytesA && Data(contentsOf: b) == bytesB,
                   "cancelled transfer cleans up staging and leaves cards intact")

        try await expectError("another writer can claim the destination while a copy is staged") {
            try await Imaging.copyVerified(a, to: failed, expected: photo.digest, copy: { temporary in
                try temporary.write(contentsOf: bytesA)
                try bytesB.write(to: failed, options: .withoutOverwriting)
            })
        }
        try expect(try Data(contentsOf: failed) == bytesB &&
                   Set(manager.contentsOfDirectory(atPath: shoot.path)) == previous.union([failed.lastPathComponent]),
                   "exclusive publication preserves the competing file and cleans up staging")
    }
}

extension ImportBatch {
    func add(_ file: URL, flush: @Sendable (Int32) throws -> Void = Imaging.flush) async throws -> Photo? {
        guard let original = try await transfer(file, flush: flush) else { return nil }
        return try await open(original) { _ in true }
    }
}
