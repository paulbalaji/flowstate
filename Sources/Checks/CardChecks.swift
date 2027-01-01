import CryptoKit
import Foundation
import os
@testable import Grain

extension Checks {
    /// The same card again, in every way a person can choose the folders. The card C has one shot: shot.dng, shot.jpg and shot.xmp.
    /// F, S and T are three drives, M and N the folders F and T on drive S. "F" is the whole shot there, "F.jpg" its JPEG and "F-2.jpg" the one with a number.
    /// `ticked` is how Import starts. `byHand` ticks a photo that Import marks as already in. `from` is a drive that Copy reads instead of the card.
    private static func cardAgain(_ root: URL, engine: Imaging, jpeg: Data) async throws {
        let manager = FileManager.default, photos = ["dng", "jpg"], shot = photos + ["xmp"], raw = jpeg + Data([1])
        let bytes = ["dng": raw, "jpg": jpeg, "xmp": Data([2])], other = Data(repeating: 7, count: jpeg.count)
        var wrong = [String](), trials = 0
        func again(_ what: String, copies: String = "F S", project: String = "F", after change: ((String) -> URL) throws -> Void = { _ in },
                   from source: String = "C", to folders: String, ticked: Bool = false, byHand: Bool = false, rows: String = "", files: String = "") async throws {
            trials += 1
            let base = root.appending(path: "Again \(trials)")
            defer { try? manager.removeItem(at: base) }
            func url(_ short: String) -> URL {
                let parts = short.split(separator: "."), name = String(parts[0].prefix(1)), drive = base.appending(path: ["M": "S/F", "N": "S/T"][name] ?? name)
                return parts.count == 1 ? drive : drive.appending(path: "shot" + parts[0].dropFirst() + "." + parts[1])
            }
            func list(_ text: String, _ formats: [String]) -> [String] {
                text.split(separator: " ").flatMap { part in part.contains(".") ? [String(part)] : formats.map { part + "." + $0 } }.sorted()
            }
            func contents() throws -> [String: Data] {
                var found = [String: Data]()
                for drive in ["F", "S", "T", "M", "N"] {
                    for name in (try? manager.contentsOfDirectory(atPath: url(drive).path)) ?? [] where name.hasPrefix("shot") {
                        found[drive + name.dropFirst(4)] = try Data(contentsOf: url(drive).appending(path: name))
                    }
                }
                return found
            }
            let drives = ["C", "F", "S", "T"].map(url)
            for drive in drives + ["M", "N"].map(url) { try manager.createDirectory(at: drive, withIntermediateDirectories: true) }
            for file in list("C " + copies, shot) { try bytes[url(file).pathExtension]!.write(to: url(file)) }
            var receipts = OriginalAudit.Receipts()
            let saved = try list(project, photos).map { file in
                let photo = Photo(url: url(file), digest: try Imaging.digest(url(file)), width: 900, height: 600, camera: "Test Camera",
                                  lens: "", capture: "2026:04:20 05:12:09", settings: "", correctable: false)
                receipts[photo.url] = try FileStamp(photo.url).map { ($0, photo.digest) }
                return photo
            }
            try change(url)
            let card = try manager.contentsOfDirectory(atPath: url(source).path).sorted().map { url(source).appending(path: $0) }
                .filter { photos.contains($0.pathExtension) }
            let before = try contents(), chosen = folders.split(separator: " ").map { url(String($0)) }
            try await CardImport.$testDrives.withValue(drives) {
                let known = try await ImportedPhotos.find(card, in: saved, audit: OriginalAudit(cache: base, receipts: receipts),
                                                          onCard: { $0.path == drives[0].path }) { _, _ in }.known
                if (known[card[0]] == nil) != ticked { wrong.append("\(what): Import starts \(ticked ? "without" : "with") a tick") }
                var batches = [ImportBatch]()
                for folder in chosen { batches.append(try await ImportBatch(engine: engine, destination: folder, photographer: "", library: saved)) }
                let second = chosen.count > 1 ? batches[1] : nil
                let plan = try await batches[0].plan(card, second: second, wanted: byHand && second == nil ? Set(known.keys) : [])
                var progress = ImportBatch.Plan.Progress(plan), failures = plan.failures
                for file in plan.items {
                    let result = try await batches[0].copy(file, second: second)
                    failures += result.failures
                    progress.finish(file, original: result.item, failed: !result.failures.isEmpty)
                }
                for item in progress.ready where item.url.pathExtension == "jpg" {
                    if try await batches[0].open(item, publish: { _, _ in true }) == nil { failures.append("can't open \(item.url.lastPathComponent)") }
                }
                for batch in batches { failures += await batch.recheck().map(\.path) }
                let after = try contents(), written = after.keys.filter { before[$0] == nil }.sorted()
                let added = progress.ready.map { $0.url.deletingLastPathComponent().lastPathComponent + $0.url.lastPathComponent.dropFirst(4) }.sorted()
                if !failures.isEmpty { wrong.append("\(what): \(failures)") }
                if added != list(rows, photos) { wrong.append("\(what): rows \(added), not \(list(rows, photos))") }
                if written != list(files, shot) { wrong.append("\(what): files \(written), not \(list(files, shot))") }
                if !before.allSatisfy({ after[$0.key] == $0.value }) || !written.allSatisfy({ after[$0] == bytes[url($0).pathExtension] }) {
                    wrong.append("\(what): a file was replaced or damaged")
                }
            }
        }
        func lose(_ url: (String) -> URL) throws { for ext in shot { try manager.removeItem(at: url("F." + ext)) } }
        func unplug(_ url: (String) -> URL) throws { try manager.moveItem(at: url("F"), to: url("F").appendingPathExtension("away")) }
        func unplugWithoutXMP(_ url: (String) -> URL) throws {
            try unplug(url)
            for card in ["C", "S"] { try manager.removeItem(at: url(card + ".xmp")) }
        }
        func edit(_ url: (String) -> URL) throws { try (jpeg + Data([7])).write(to: url("F.jpg")) }
        func ruin(_ url: (String) -> URL) throws {
            try manager.removeItem(at: url("F.dng"))
            try Data(count: jpeg.count).write(to: url("F.jpg"))
        }

        try await again("a new card", copies: "", project: "", to: "F", ticked: true, rows: "F", files: "F")
        try await again("a new card with a second copy", copies: "", project: "", to: "F S", ticked: true, rows: "F", files: "F S")
        try await again("a card with every shot twice", copies: "C+", project: "", to: "F S", ticked: true, rows: "F F+", files: "F F+ S S+")
        try await again("only on the card so far", copies: "", project: "C", to: "F", ticked: true, rows: "F", files: "F")

        // The project has the photo and can read it.
        for folders in ["F S", "S F", "F", "S", "T", "T S"] { try await again("the same card to \(folders)", to: folders) }
        try await again("no second copy yet", copies: "F", to: "T S", files: "S")
        try await again("the second copy is in the folder of the same name", copies: "F M", to: "T N")
        try await again("and lacks its XMP", copies: "F M.dng M.jpg", to: "T N", files: "N")
        try await again("ticked by hand for another folder", to: "T", byHand: true, rows: "T", files: "T")
        try await again("ticked by hand for the backup", to: "S", byHand: true)
        try await again("the XMP beside the original is gone", after: { try manager.removeItem(at: $0("F.xmp")) }, to: "T", ticked: true, files: "T")

        // Its drive is away. Import marks it, and a tick by hand is a new entry. Nobody can look for an XMP beside it, so
        // a photo with one on the card keeps its tick.
        for (folders, rows, files) in [("T S", "T", "T"), ("T", "T", "T"), ("S", "S", "")] {
            try await again("the drive is away, to \(folders)", after: unplugWithoutXMP, to: folders, byHand: true, rows: rows,
                            files: files.isEmpty ? "" : "T.dng T.jpg")
            try await again("the drive is away and the card has an XMP, to \(folders)", after: unplug, to: folders, ticked: true, rows: rows, files: files)
        }

        // The drive is there, the photo isn't.
        for folders in ["F", "F S", "S F"] { try await again("lost, back to \(folders)", after: lose, to: folders, ticked: true, files: "F") }
        try await again("lost, to another folder", after: lose, to: "T", ticked: true, rows: "T", files: "T")
        try await again("lost, to the backup", after: lose, to: "S", ticked: true, rows: "S")
        try await again("the RAW is lost and the JPEG holds zeros", after: ruin, to: "T", ticked: true, rows: "T", files: "T")
        try await again("another JPEG in its place", after: { try other.write(to: $0("F.jpg")) }, to: "T", ticked: true, rows: "T.jpg", files: "T")

        // Only the RAW is in the project, in a third folder. Its JPEG comes in on its own.
        try await again("only the RAW", copies: "T.dng", project: "T.dng", to: "F S", ticked: true, rows: "F.jpg", files: "F S")
        try await again("only the RAW, and it has changed", copies: "T.dng", project: "T.dng", after: { try Data(repeating: 7, count: raw.count).write(to: $0("T.dng")) },
                        to: "F S", ticked: true, rows: "F", files: "F S")
        try await again("the pair in two folders", copies: "F S T.dng", project: "T.dng F.jpg", to: "T", files: "T.jpg T.xmp")

        // Added where they are, on a drive of their own. Or Copy reads the backup instead of the card.
        try await again("added where they are", copies: "T", project: "T", to: "F S", files: "S")
        try await again("added where they are, that drive is away", copies: "T", project: "T", after: { try manager.moveItem(at: $0("T"), to: $0("T").appendingPathExtension("away")) },
                        to: "F S", ticked: true, rows: "F", files: "F S")
        try await again("from the backup", from: "S", to: "F T", files: "T")
        try await again("from the backup, the drive is away", after: unplugWithoutXMP, from: "S", to: "T", byHand: true, rows: "T", files: "T.dng T.jpg")
        try await again("from the backup, lost", after: lose, from: "S", to: "F", ticked: true, files: "F")

        // Stop fell between the two halves of the pair, or before both.
        for folders in ["F S", "S F", "S", "F"] { try await again("stopped, to \(folders)", project: "F.dng", to: folders, ticked: true, rows: "F.jpg") }
        try await again("stopped, the JPEG and XMP are gone", project: "F.dng", after: { for ext in ["jpg", "xmp"] { try manager.removeItem(at: $0("F." + ext)) } },
                        to: "S F", ticked: true, rows: "F.jpg", files: "F.jpg F.xmp")
        try await again("stopped, the drive is away", project: "F.dng", after: unplug, to: "S", ticked: true, rows: "S")
        for (folders, rows) in [("F S", "F"), ("S F", "S"), ("S", "S")] {
            try await again("copied but not added, to \(folders)", project: "", to: folders, ticked: true, rows: rows)
        }
        for (folders, rows, files) in [("F", "F-2.jpg", "F-2"), ("F S", "F-2.jpg", "F-2"), ("S F", "S.jpg", "F-2"), ("S", "S.jpg", "")] {
            try await again("stopped, then the JPEG was edited, to \(folders)", project: "F.dng", after: edit, to: folders, ticked: true, rows: rows, files: files)
        }
        guard wrong.isEmpty else { throw Failure("FAIL the same card again:\n" + wrong.joined(separator: "\n")) }
        print("PASS the same card again, \(trials) ways: ticks, rows and files")
    }

    /// A RAW can have a good camera picture and damaged pixels, so it’s in the project like any other. Copying its card
    /// again adds nothing, but says which photos those are, so that the report can name that RAW.
    private static func damagedAgain(_ root: URL, engine: Imaging) async throws {
        let manager = FileManager.default, base = root.appending(path: "Damaged")
        defer { try? manager.removeItem(at: base) }
        let folders = ["Card", "F", "S", "T"].map { base.appending(path: $0) }, names = ["cut.dng", "good.dng"]
        for folder in folders { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        for name in names { try syntheticDNG(model: "Synthetic", at: folders[0].appending(path: name)) }
        let cut = folders[0].appending(path: names[0])
        try Data(contentsOf: cut).dropLast().write(to: cut)
        let project = try names.map { name in
            for folder in folders[1...2] { try manager.copyItem(at: folders[0].appending(path: name), to: folder.appending(path: name)) }
            let file = folders[1].appending(path: name)
            return Photo(url: file, digest: try Imaging.digest(file), width: 768, height: 512, camera: "Synthetic",
                         lens: "", capture: "2026:04:20 05:12:09", settings: "", correctable: false)
        }
        for (round, folder) in [folders[1], folders[3], folders[3]].enumerated() {
            let batch = try await ImportBatch(engine: engine, destination: folder, photographer: "", library: project, cameraFirst: true)
            let second = try await ImportBatch(engine: engine, destination: folders[2], photographer: "", library: project)
            let plan = try await batch.plan(names.map { folders[0].appending(path: $0) }, second: second, wanted: [])
            var rows = 0, unread = [String](), asked = [Photo]()
            for file in plan.items {
                let result = try await batch.copy(file, second: second)
                guard result.failures.isEmpty else { throw Failure("Copy failed: \(result.failures)") }
                if result.item != nil { rows += 1 }
                if let photo = result.known { asked.append(photo) }
            }
            for photo in asked {
                if let reason = try await engine.checkCopiedRAW(photo) { unread.append("\(photo.name) \(reason)") }
            }
            guard rows == 0, unread.count == 1, unread[0].hasPrefix("cut.dng"), asked.map(\.url) == project.map(\.url) else {
                throw Failure("FAIL a damaged RAW copied again, round \(round + 1): \(rows) rows, opened \(asked.map(\.url.lastPathComponent)), named \(unread)")
            }
        }
        print("PASS copying a damaged RAW again names it again")
    }

    /// Import can leave out a photo whose drive is away, and then nobody copies it before the card is formatted. Two
    /// cameras can take a photo with one name in one second, so anything unknown needs the same contents.
    private static func onlyWithEvidence(_ root: URL, jpeg: Data) async throws {
        let manager = FileManager.default, base = root.appending(path: "Only with evidence")
        defer { try? manager.removeItem(at: base) }
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        let card = base.appending(path: "IMG_7001.jpg"), away = URL(fileURLWithPath: "/Volumes/\(UUID().uuidString)/Shoot/IMG_7001.jpg")
        let plain = base.appending(path: "plain.jpg")
        try fixture(at: plain, stripes: false)
        let undated = try Data(contentsOf: plain), hash = PreviewKey.hex(SHA256.hash(data: jpeg)), other = jpeg + Data([0])
        var twin = jpeg
        twin[twin.count - 9] ^= 1
        /// The project has `jpeg`, or `undated` without a second, on a drive that is away. Returns whether Import leaves out `bytes`, and whether it read them.
        func leavesOut(_ bytes: Data, dated: Bool = true, serial: (String?, String?) = (nil, nil), fraction: (String?, String?) = (nil, nil),
                       sized: Bool = true) async throws -> (Bool, read: Bool) {
            try bytes.write(to: card)
            var photo = Photo(url: away, digest: dated ? hash : PreviewKey.hex(SHA256.hash(data: undated)), width: 900, height: 600,
                              camera: dated ? "Test Camera" : "", lens: "", capture: dated ? "2026:04:20 05:12:09" : "", settings: "", correctable: false)
            photo.exif = CameraSettings(serial: serial.0, focalLength: nil, aperture: nil, iso: nil, shutter: nil)
            photo.exif?.subsecond = fraction.0
            var shot = photo
            shot.exif?.serial = serial.1
            shot.exif?.subsecond = fraction.1
            // The audit has seen the original at another path before its drive went.
            let old = base.appending(path: "Original.jpg"), cache = base.appending(path: UUID().uuidString)
            try manager.createDirectory(at: cache, withIntermediateDirectories: true)
            try (dated ? jpeg : undated).write(to: old)
            let receipts = try sized ? [away: (stamp: FileStamp(old)!, hash: photo.digest)] : [:]
            _ = try await OriginalAudit(cache: cache, receipts: receipts).review([photo])
            let header = ImportEstimate.Header(shot), reads = OSAllocatedUnfairLock(initialState: false)
            PhotoBudget.asking = { url in if url == card { reads.withLock { $0 = true } } }
            defer { PhotoBudget.asking = { _ in } }
            let found = try await ImportedPhotos.find([card], in: [photo], audit: OriginalAudit(cache: cache), estimate: ImportEstimate { _ in header },
                                                      onCard: { _ in false }) { _, _ in }.known
            return (found[card]?.offline == true, reads.withLock { $0 })
        }
        let cases: [(String, (Bool, read: Bool), (Bool, read: Bool))] = [
            ("the same photo, no serial number", try await leavesOut(jpeg), (true, true)),
            ("another size, no serial number", try await leavesOut(other), (false, false)),
            ("another photo, size unknown", try await leavesOut(other, sized: false), (false, true)),
            ("another photo, only the card has a serial number", try await leavesOut(other, serial: (nil, "7"), sized: false), (false, true)),
            ("another body", try await leavesOut(jpeg, serial: ("6", "7")), (false, false)),
            ("everything known", try await leavesOut(jpeg, serial: ("7", "7")), (true, false)),
            ("everything known but the size", try await leavesOut(jpeg, serial: ("7", "7"), sized: false), (true, true)),
            ("everything known, to the fraction", try await leavesOut(jpeg, serial: ("7", "7"), fraction: ("100", "100")), (true, false)),
            ("the next photo of a burst", try await leavesOut(twin, serial: ("7", "7"), fraction: ("100", "500")), (false, false)),
            ("only the card has the fraction", try await leavesOut(jpeg, serial: ("7", "7"), fraction: (nil, "500")), (true, true)),
            ("another photo, only the project has the fraction", try await leavesOut(twin, serial: ("7", "7"), fraction: ("100", nil)), (false, true)),
            ("undated", try await leavesOut(undated, dated: false), (true, true)),
            ("another undated photo", try await leavesOut(undated + Data([0]), dated: false, sized: false), (false, true)),
        ]
        // With the original at hand, four places in the file tell. Without a second or a camera, only the whole file does.
        let folder = base.appending(path: "Connected"), here = folder.appending(path: "IMG_7001.jpg"), whole = jpeg + Data(repeating: 5, count: 3 << 20)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try whole.write(to: here)
        func taken(_ time: String, _ camera: String) throws -> Photo {
            Photo(url: here, digest: try Imaging.digest(here), width: 900, height: 600, camera: camera, lens: "", capture: time, settings: "", correctable: false)
        }
        let dated = try taken("2026:04:20 05:12:09", "Test Camera"), timeless = try taken("", "Test Camera"), nameless = try taken("2026:04:20 05:12:09", "")
        let receipts = try [here: (stamp: FileStamp(here)!, hash: dated.digest)], late = 1 << 20 + 4096
        func beside(_ photo: Photo, _ change: (inout Data) -> Void) async throws -> Bool {
            var bytes = whole
            change(&bytes)
            try bytes.write(to: card)
            let header = ImportEstimate.Header(photo)
            return try await ImportedPhotos.find([card], in: [photo], audit: OriginalAudit(cache: base, receipts: receipts), estimate: ImportEstimate { _ in header },
                                                 onCard: { _ in false }) { _, _ in }.known[card] != nil
        }
        func spot(_ bytes: inout Data) { bytes[bytes.count - (200 << 10)] = 1 }
        let connected = [
            ("the same photo", try await beside(dated) { _ in }, true),
            ("another photo", try await beside(dated) { $0[jpeg.count + 9] = 1 }, false),
            ("another picture behind the same megabyte", try await beside(dated) { for i in stride(from: late, to: $0.count, by: 4096) { $0[i] = 1 } }, false),
            ("cut off behind the first megabyte", try await beside(dated) { $0.replaceSubrange(late..., with: Data(count: $0.count - late)) }, false),
            ("cut off near the end", try await beside(dated) { $0.replaceSubrange(($0.count - 9)..., with: Data(count: 9)) }, false),
            ("a small damage on the card", try await beside(dated, spot), true),
            ("undated", try await beside(timeless) { _ in }, true), ("another undated photo", try await beside(timeless, spot), false),
            ("no camera", try await beside(nameless) { _ in }, true), ("another photo without a camera", try await beside(nameless, spot), false),
        ]
        let wrong = cases.filter { $0.1 != $0.2 }.map { "\($0.0): left out \($0.1.0), read \($0.1.read)" }
            + connected.filter { $0.1 != $0.2 }.map { "\($0.0), beside its original: left out \($0.1)" }
        guard wrong.isEmpty else { throw Failure("FAIL already in without evidence:\n" + wrong.joined(separator: "\n")) }
        print("PASS a photo is only already in with evidence, and nobody reads the card if the header has it all")
    }

    /// Loupe crops the saved picture of a RAW itself. A later check of the pixels must not save it cropped.
    private static func previewKeepsItsCrop(_ root: URL) async throws {
        let file = root.appending(path: "Cropped.dng")
        try syntheticDNG(model: "Synthetic", at: file)
        defer { try? FileManager.default.removeItem(at: file) }
        func previews(_ name: String) throws -> URL {
            let folder = root.appending(path: "Crop " + name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        let checked = try previews("checked")
        defer { try? FileManager.default.removeItem(at: checked) }
        var photo = Photo(url: file, digest: try Imaging.digest(file), width: 768, height: 512, camera: "Synthetic",
                          lens: "", capture: "2026:04:20 05:12:09", settings: "", correctable: false)
        photo.rendering = Rendering()
        photo.edits = photo.initialEdits
        photo.edits.exposure = 0.5
        photo.edits.crop = .square
        let reader = Imaging(previews: checked)
        _ = try await reader.checkCopiedRAW(photo)
        guard try !Imaging.exists(reader.file(reader.gridKey(photo))) else { throw Failure("FAIL the check drew an edited tile") }
        // Loupe has to look as if the check had never saved anything.
        for exposure in [0, 0.5] {
            photo.edits.exposure = exposure
            photo.edits.crop = .original
            let fresh = try previews("fresh \(exposure)")
            defer { try? FileManager.default.removeItem(at: fresh) }
            let after = try await Imaging(previews: checked).preview(photo, edge: 2048), clean = try await Imaging(previews: fresh).preview(photo, edge: 2048)
            guard after.width == 768, after.height == 512, let a = after.dataProvider?.data, let b = clean.dataProvider?.data, a as Data == b as Data else {
                throw Failure("FAIL without its crop, Loupe has \(after.width) × \(after.height) after the check, not the picture it draws itself")
            }
        }
        print("PASS reading a cropped RAW later leaves its whole picture for Loupe")
    }

    /// Measures a wait twice. `wall` also grows while the process is stopped or the Mac sleeps, `running` doesn't.
    /// A limit on `running` still fails if the wait itself hangs, because the beats go on.
    private final class RunningClock: Sendable {
        private let beats = OSAllocatedUnfairLock(initialState: (time: Duration.zero, on: true))

        init() {
            Thread.detachNewThread { [beats] in
                var last = ContinuousClock.now
                while beats.withLock({ $0.on }) {
                    Thread.sleep(forTimeInterval: 0.01)
                    let now = ContinuousClock.now, step = min(now - last, .milliseconds(100))
                    beats.withLock { $0.time += step }
                    last = now
                }
            }
        }

        func stop() { beats.withLock { $0.on = false } }

        func measure(_ wait: () async -> Void) async -> (wall: Duration, running: Duration) {
            let before = beats.withLock { $0.time }
            let wall = await ContinuousClock().measure { await wait() }
            return (wall, beats.withLock { $0.time } - before)
        }
    }

    /// New rows and RAW checks give way to a held slider, and the checks also to the second after it.
    private static func waitsForEdits(_ engine: Imaging) async throws {
        let clock = RunningClock()
        defer { clock.stop() }
        PhotoBudget.drag(engine, held: true)
        defer { PhotoBudget.drag(engine, held: false) }
        let row = await clock.measure { await PhotoBudget.rowDuringEdit() }
        async let check = clock.measure { await PhotoBudget.afterEdits() }
        // Nobody can edit for so long that it never gets a turn, and the end of a drag can get lost.
        async let patient = clock.measure { await PhotoBudget.giveWay(for: .seconds(60), atMost: .seconds(2)) }
        try await Task.sleep(for: .milliseconds(300))
        PhotoBudget.drag(engine, held: false)
        let wait = await check, longest = await patient
        // A busy Mac can stretch one wait, hardly three.
        var next = (wall: Duration.seconds(60), running: Duration.seconds(60))
        for _ in 0..<3 {
            PhotoBudget.drag(engine, held: true)
            PhotoBudget.drag(engine, held: false)
            let once = await clock.measure { await PhotoBudget.rowDuringEdit() }
            next = (min(next.wall, once.wall), min(next.running, once.running))
        }
        // Somebody who only looks at photos doesn’t hold it up, but a brush stroke’s last picture does.
        PhotoBudget.drew(ObjectIdentifier(engine), interactive: true)
        let stroke = await clock.measure { await PhotoBudget.afterEdits() }
        PhotoBudget.drew(ObjectIdentifier(engine), interactive: false)
        guard !PhotoBudget.idle else { throw Failure("FAIL Grid’s second reader starts right after a picture") }
        let looking = await clock.measure { await PhotoBudget.afterEdits() }
        guard stroke.wall > .milliseconds(900), looking.running < .milliseconds(500) else {
            throw Failure("FAIL a check waits \(stroke) after a stroke and \(looking) after another photo")
        }
        guard row.wall > .milliseconds(900), next.wall > .milliseconds(150), next.running < .milliseconds(700),
              wait.wall > .milliseconds(1200), longest.wall > .milliseconds(1900), longest.running < .seconds(6) else {
            throw Failure("FAIL a drag during Copy: rows after \(row) and \(next), a check after \(wait) and \(longest)")
        }
        print("PASS rows and RAW checks give way to a drag")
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
        try await cardAgain(root, engine: engine, jpeg: bytesA)
        try await damagedAgain(root, engine: engine)
        try await waitsForEdits(engine)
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
        let changedCopies = await audit.recheck(added: [photo.url])
        try expect(checked.failures.isEmpty && changedCopies.changed == [photo.url] && changedCopies.receipts.isEmpty,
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

        // DROP 1 has the photo and its XMP file.
        let drop1 = shoot.appending(path: "DROP 1"), drop2 = shoot.appending(path: "DROP 2"), sidecar = try Data(contentsOf: xmp)
        for folder in [drop1, drop2] { try manager.createDirectory(at: folder, withIntermediateDirectories: false) }
        try manager.copyItem(at: a, to: drop1.appending(path: a.lastPathComponent))
        try sidecar.write(to: drop1.appending(path: "IMG_1001.XMP"))
        let listing = try await ImportBatch(engine: engine, destination: nil, photographer: "", library: [])
        let earlier = try await engine.reference(listing.list([drop1.appending(path: a.lastPathComponent)])[0])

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
        }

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

        // A drive that isn't connected still has its photos. A folder missing from a connected drive has lost them, and a card gets formatted.
        for (folder, away) in [("/Volumes/\(UUID().uuidString)/Shoot", true), ("/Volumes/\(UUID().uuidString)/DCIM/100TEST", false), (root.path + "/None", false)] {
            let moved = Photo(url: URL(fileURLWithPath: folder).appending(path: a.lastPathComponent), digest: photo.digest, width: 900, height: 600,
                              camera: photo.camera, lens: "", capture: photo.capture, settings: "", correctable: false)
            try expect(try await imported([a], [moved]) == (away ? [a] : []), "Import leaves out a photo only if its drive is away, \(away)")
        }

        // A RAW and its JPEG count as new until both are in the project.
        let partner = first.appending(path: "IMG_1001.dng")
        try Data([1]).write(to: partner)
        let pairAlone = try await imported([a], [photo]), pairMissing = try await imported([a, partner], [photo])
        try expect(pairAlone == [a] && pairMissing.isEmpty, "a photo waits for the other format of the same shot")
        let partialPair = try await ImportedPhotos.find([partner, a], in: [photo], audit: OriginalAudit(cache: evidence),
                                                 onCard: { $0.path.hasPrefix(cardA.path) }) { _, _ in }
        try expect(partialPair.jpeg == [partner: a] && partialPair.partial == [a], "Add keeps the pair ticked and adds just the missing RAW")
        try manager.removeItem(at: partner)

        try await onlyWithEvidence(root, jpeg: same)
        try await previewKeepsItsCrop(root)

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
        return try await open(original) { _, _ in true }
    }
}
