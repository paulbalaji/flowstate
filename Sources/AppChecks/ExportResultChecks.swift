import AppKit
import CryptoKit
import os
import SwiftUI
@testable import Flowstate
@testable import Grain

/// An even grey Bayer DNG that flowstate can develop. Its header has the fields of `Checks.syntheticDNG`.
func greyDNG(_ level: UInt16) throws -> Data {
    guard let packed = Data(base64Encoded: """
        8/TUYuBgYGAQZ/jHwMLAyAAFjFA2M5AJYzMBESMzmC0AkoKyQZgNylZuYGDgZ2Ri4AKylYACAlC2DpAtCDVnAZAQQtIrisQWQ7JLHMZm4GHobWIG\
        CQExE0NfEyPQpSANjExCxyBsoFIGYRgbqEnkGMReMyBb6hgz3EzZYxAz/9szMCge42LgBLIdgAIax1hBXmXoALKjoOpFoUERXJlXkpFakpmMlTW1\
        DuhLdQaGr4f//wfR7W8gtPItCO3hCZGfzwihdZggNMcPiLyPJoQPCwF0DAA=
        """) else { throw Failure("Invalid grey DNG") }
    var file = try (packed as NSData).decompressed(using: .zlib) as Data
    for _ in 0..<768 * 512 { withUnsafeBytes(of: level.littleEndian) { file.append(contentsOf: $0) } }
    return file
}

enum ExportResultRun: String { case formats, conflicts, stops }

/// The mark on a photo, the summary and VoiceOver say what a look into the folder shows.
@MainActor func checkExportResults(_ root: URL, _ run: ExportResultRun) throws -> Bool {
    guard hasSession else { return false }
    let manager = FileManager.default, base = root.resolvingSymlinksInPath().appending(path: "ExportResults " + run.rawValue, directoryHint: .isDirectory)
    try manager.createDirectory(at: base, withIntermediateDirectories: true)
    func finished<T: Sendable>(_ failure: String, _ work: @escaping @MainActor () async throws -> T) throws -> T {
        var result: Result<T, Error>?
        Task { do { result = .success(try await work()) } catch { result = .failure(error) } }
        try waitFor(failure) { result != nil }
        guard let result else { throw Failure(failure) }
        return try result.get()
    }
    let engine = Imaging(previews: base)
    func photo(_ name: String, _ bytes: Data, matching partner: Photo? = nil) throws -> Photo {
        let url = base.appending(path: name)
        try bytes.write(to: url)
        let photo = try finished("Cannot add \(name)") { try await engine.ingest(url) }
        guard let partner else { return photo }
        guard var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] else {
            throw Failure("Expected a photo record")
        }
        record["camera"] = partner.camera
        record["capture"] = partner.capture
        return try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
    }
    let only = try photo("only.jpg", plainPicture(768, 512, white: 0.4))
    let raw = try photo("pair.dng", shot(greyDNG(6000), shutter: 100, time: "2026:04:20 05:12:09"))
    guard !raw.camera.isEmpty, !raw.capture.isEmpty else { throw Failure("The paired RAW needs its camera and capture time.") }
    let jpeg = try photo("pair.jpg", plainPicture(768, 512, white: 0.6), matching: raw)
    let solo = try photo("solo.dng", greyDNG(3000))
    var copy = solo.copyVersion()
    copy.edits.exposure = 1
    let project = try Project.fixture(at: base.appending(path: "Project"))
    let jpg = base.appending(path: "stem.jpg"), dng = base.appending(path: "stem.dng")
    try manager.copyItem(at: jpeg.url, to: jpg)
    try manager.copyItem(at: raw.url, to: dng)
    let a = try workspacePhoto(jpg, bytes: Data(contentsOf: jpg), camera: "A", width: 768, height: 512)
    let b = try workspacePhoto(dng, bytes: Data(contentsOf: dng), camera: "B", width: 768, height: 512)
    try manager.createDirectory(at: base.appending(path: "Other"), withIntermediateDirectories: true)
    let other = try photo("Other/stem.jpg", plainPicture(768, 512, white: 0.3))
    typealias Item = (photos: [Photo], stem: String)
    var more = [Item]()
    if run == .formats {
        for name in ["second", "third"] {
            for (from, ext, camera) in [(jpeg, "jpg", "A"), (raw, "dng", "B")] {
                let url = base.appending(path: name + "." + ext)
                try manager.copyItem(at: from.url, to: url)
                try more.append(([workspacePhoto(url, bytes: Data(contentsOf: url), camera: camera, width: 768, height: 512)], name + (ext == "dng" ? "-2" : "")))
            }
        }
    }
    try project.save([only, jpeg, raw, solo, copy, a, b, other] + more.flatMap(\.photos))
    let stage = try Stage(Library(project: project)), lib = stage.lib
    defer { stage.close(); lib.previousExport = nil }

    /// Another file under the same name has another number, whatever is in it.
    func files(_ folder: URL) throws -> [String: Int] {
        try manager.contentsOfDirectory(atPath: folder.path).reduce(into: [:]) { files, name in
            files[name] = try manager.attributesOfItem(atPath: folder.appending(path: name).path)[.systemFileNumber] as? Int
        }
    }
    func words(_ value: String) -> String {
        value.replacingOccurrences(of: "Export status, ", with: "").replacingOccurrences(of: "On screen, ", with: "").components(separatedBy: " · ")[0]
    }
    /// What each photo's mark tells VoiceOver. One photo has its mark above the picture, several have them on their thumbnails.
    func marks(_ items: [Item]) throws -> [String] {
        let names = items.flatMap(\.photos).map(\.name)
        try waitFor("No report: \(stage.state)") { lib.exportSummary != nil && stage.spoken.frame("Done").width > 0 }
        try nextTurn("The report did not finish drawing")
        if items.count == 1 { return stage.spoken.labels.filter { $0.hasPrefix("Export status, ") } }
        return stage.spoken.all().filter { names.contains(stage.spoken.label($0)) }.compactMap { stage.spoken.read($0, "accessibilityValue") as? String }
    }

    var problems = [String]()
    func export(_ items: [Item], _ format: ExportFormat, to folder: URL, conflict: ExportConflict = .replace) throws -> [String] {
        var options = ExportOptions()
        (options.format, options.conflict) = (format, conflict)
        let before = try files(folder), photos = items.flatMap(\.photos)
        let batch = try finished("No export plan") {
            try await lib.worker.prepareExport(photos, project: lib.photos, folder: folder, options: options,
                                               journal: Project.Journal(lib.project)) { try FileManager.default.removeItem(at: $0) }
        }
        lib.export(batch)
        if lib.replacement != nil { lib.confirmReplacement() }
        lib.show(.export)
        try waitFor("Export did not finish") { lib.job == nil }
        if let summary = lib.exportSummary {
            // Every file that was to be written stands in one number, and only one that is all of its photo counts as a photo.
            let outputs = items.reduce(0) { $0 + (format == .both && $1.photos.contains(where: \.isRaw) ? 2 : 1) }, sum = summary.tally.reduce(0) { $0 + $1.number }
            if sum != outputs || summary.countsPhotos && sum != PhotoCount(photos).photos {
                problems.append("\(summary.counts) adds up to \(sum) for \(outputs) files from \(PhotoCount(photos).label)")
            }
        }
        let written = try files(folder).filter { before[$0.key] != $0.value }.map(\.key)
        for name in written {
            let digest = try SHA256.hash(data: Data(contentsOf: folder.appending(path: name))).map { String(format: "%02x", $0) }.joined()
            guard try finished("No answer from the project", { await Project.Journal(lib.project).hasExported(digest) }) else {
                throw Failure("Find Exported Edit has no record of \(name)")
            }
        }
        return written
    }
    /// Everything expected here comes from the folder and the photos, nothing from the report.
    func check(_ what: String, _ items: [Item], _ format: ExportFormat, to folder: URL) throws {
        let written = try export(items, format, to: folder)
        var expected = [String](), skipped = 0, without = 0
        for item in items {
            let hasRaw = item.photos.contains(where: \.isRaw)
            let asked = (format.includesJPEG ? [("JPEG", "jpg")] : []) + (format.includesOriginal ? [("RAW", "dng")] : [])
            let made = asked.filter { written.contains(item.stem + "." + $0.1) }.map(\.0), left = asked.map(\.0).filter { !made.contains($0) }
            if format == .both && !hasRaw { without += 1 }
            skipped += left.count - (format == .both && !hasRaw ? 1 : 0)
            expected.append(made.isEmpty ? "Skipped" : left.isEmpty ? "Exported" : "\(made[0]) exported, " + (hasRaw ? "\(left[0]) skipped" : "no RAW"))
        }
        func count(_ n: Int) -> String { format == .both ? (n == 1 ? "1 file" : "\(n) files") : PhotoCount(files: n, pairs: 0).short }
        let title = written.isEmpty ? "Nothing exported" : skipped == 0 ? "Exported" : format == .both ? "Some files skipped" : "Some photos skipped"
        let counts = written.isEmpty ? count(skipped) + " skipped"
            : count(written.count) + " exported" + (skipped > 0 ? "  ·  \(skipped) skipped" : "")
                + (without > 0 ? "  ·  \(PhotoCount(files: without, pairs: 0).short) without RAW" : "")
        let spoken = try marks(items), summary = lib.exportSummary
        let row = "\(what), \(format.rawValue), wrote \(written.sorted())"
        if spoken.map(words) != expected { problems.append("\(row): the marks say \(spoken) instead of \(expected)") }
        if summary?.title != title || summary?.counts != counts || !stage.spoken.texts.contains(title) || !stage.spoken.texts.contains(counts) {
            problems.append("\(row): the summary says \(summary?.title ?? "nothing"), \(summary?.counts ?? "") instead of \(title), \(counts)")
        }
        let numbers = (written.isEmpty ? [] : [written.count]) + (skipped > 0 ? [skipped] : []), heavy = lib.heavyNumbers.map { lib.status[$0] }
        if heavy != numbers.map { "\($0)" } { problems.append("\(row): \(heavy) carry the weight in \(lib.status)") }
        lib.cancelPresentation()
    }
    func folder(_ name: String) throws -> URL {
        let url = base.appending(path: name, directoryHint: .isDirectory)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    let items: [(String, Item)] = [("JPEG only", ([only], "only")), ("RAW and JPEG", ([jpeg, raw], "pair")),
                                   ("RAW only", ([solo], "solo")), ("virtual copy", ([copy], "solo"))]
    func result() throws -> Bool {
        if !problems.isEmpty { throw Failure("\(problems.count) wrong\n" + problems.joined(separator: "\n")) }
        return true
    }
    if run == .formats {
        for format in [ExportFormat.jpeg, .raw, .both] {
            for (name, item) in items { try check(name, [item], format, to: folder("\(name) \(format.rawValue)")) }
            // Again into the same folder. Every file there is an earlier export and makes way.
            try check("RAW and JPEG again", [items[1].1], format, to: folder("RAW and JPEG \(format.rawValue)"))
            try check("a mixed shoot", items.map { $0.0 == "virtual copy" ? ([copy], "solo-2") : $0.1 }, format, to: folder("Mixed \(format.rawValue)"))
        }
        // Add can leave different camera details on two siblings. Keep both edits, but count the RAW only once.
        let separate: [Item] = [([a], "stem"), ([b], "stem-2"), ([other], "stem-3")]
        let written = try export(separate, .both, to: folder("Separate siblings"))
        let summary = lib.exportSummary
        guard written.count == 4, written.contains("stem-2.dng"), summary?.counts == "4 files exported  ·  1 photo without RAW",
              summary?.total == PhotoCount(files: 3, pairs: 1),
              summary?.outcomes[a.id] == .exported, summary?.outcomes[other.id]?.words == "JPEG exported, no RAW" else {
            throw Failure("Separate siblings wrote \(written), reported \(summary?.counts ?? "")")
        }
        lib.cancelPresentation()
        // As JPEGs they can end differently. That's one photo in two numbers, so all of them count files and nothing is drawn per photo.
        let half = try folder("Half a pair")
        try Data([1]).write(to: half.appending(path: "stem.jpg"))
        let rest = try export([([a], "stem"), ([b], "stem-2")], .jpeg, to: half, conflict: .skip), one = lib.exportSummary
        guard rest == ["stem-2.jpg"], one?.counts == "1 file exported  ·  1 skipped", one?.total == PhotoCount(files: 2, pairs: 1), one?.countsPhotos == false else {
            throw Failure("Half a pair wrote \(rest), reported \(one?.counts ?? "nothing")")
        }
        lib.cancelPresentation()
        let again = try folder("Pairs again"), several = separate.prefix(2) + more + [([only], "only")]
        guard try export(Array(several), .jpeg, to: again, conflict: .skip).count == 7 else { throw Failure("Expected seven JPEGs") }
        lib.cancelPresentation()
        try manager.removeItem(at: again.appending(path: "stem-2.jpg"))
        let missing = try export(Array(several), .jpeg, to: again, conflict: .skip), last = lib.exportSummary
        guard missing == ["stem-2.jpg"], last?.counts == "1 file exported  ·  6 skipped", last?.total == PhotoCount(files: 7, pairs: 3), last?.countsPhotos == false else {
            throw Failure("Pairs again wrote \(missing), reported \(last?.counts ?? "nothing")")
        }
        // A large export needs more room beside the longest title than the panel has.
        if let last {
            let large = Library.ExportSummary(title: "Exported with warnings", batch: last.batch, total: PhotoCount(files: 24_690, pairs: 12_345), counts: last.counts,
                                              tally: last.tally, remarks: [], countsPhotos: false, groups: last.groups, details: last.details, outcomes: last.outcomes)
            let panel = try SpokenView(ExportResults(lib: lib, summary: large).padding(Style.margin).frame(width: 336, height: 600), size: CGSize(width: 336, height: 600))
            defer { panel.close() }
            let cut = panel.cutCounts(size: Style.body)
            guard panel.texts.contains(large.total.label), cut.isEmpty else { throw Failure("The report cuts off \(cut)") }
        }
        return try result()
    }

    if run == .stops {
        // Stop lands when a file is in its folder and nobody has heard of it yet, once for each file.
        // Before it can go to the Trash, the previous file has already made way.
        let photos = [jpeg, raw, solo], out = try folder("Stops")
        let outputs = [(jpeg, "pair.jpg"), (raw, "pair.dng"), (solo, "solo.jpg"), (solo, "solo.dng")]
        guard try export([items[1].1, items[2].1], .both, to: out).count == outputs.count else { throw Failure("Expected four files") }
        lib.cancelPresentation()
        var options = ExportOptions()
        (options.format, options.conflict) = (.both, .replace)
        for stop in 1...outputs.count {
            let before = try files(out), replaced = OSAllocatedUnfairLock(initialState: 0), settings = options
            let batch = try finished("No export plan") {
                try await lib.worker.prepareExport(photos, project: lib.photos, folder: out, options: settings, journal: Project.Journal(lib.project)) { previous in
                    if replaced.withLock({ $0 += 1; return $0 }) == stop {
                        for _ in 0..<30_000 where !Task.isCancelled { usleep(1000) }
                        // Slow to stop, as while a large photo opens. No drive is waiting.
                        if stop == 1 { usleep(2_000_000) }
                    }
                    try FileManager.default.removeItem(at: previous)
                }
            }
            lib.export(batch)
            lib.confirmReplacement()
            try waitFor("The export did not reach file \(stop)") { replaced.withLock { $0 } == stop }
            try stage.click("Stop")
            if stop == 1 {
                try waitFor("Stop says \(lib.progressMessage)") { stage.spoken.contains("Stopping…") }
                try stage.click("Stop")
            }
            try waitFor("The export did not stop") { lib.job == nil }
            try nextTurn("The marks did not finish drawing")
            let after = try files(out), left = outputs.filter { before[$0.1] == after[$0.1] }
            let labels = stage.spoken.labels, marked = Set(photos.map(\.name).filter { name in labels.contains { $0.contains(name + " · Not exported") } })
            let row = "Stop at file \(stop), without a new file \(left.map(\.1))"
            if left.count != outputs.count - stop { problems.append("\(row): one file at a time") }
            if marked != Set(left.map(\.0.name)) { problems.append("\(row): Not exported is on \(marked.sorted())") }
            // After the last file nothing was left to stop.
            let counts = left.isEmpty ? PhotoCount.fileLabel(stop) + " exported" : "Cancelled  ·  " + PhotoCount.fileLabel(stop) + " exported  ·  \(left.count) unfinished"
            if lib.status != counts || stage.spoken.contains("Export cancelled") == left.isEmpty {
                problems.append("\(row): the window says \(lib.status)")
            }
            if !left.isEmpty {
                try stage.click("Export cancelled")
                try waitFor("The report did not open") { stage.spoken.contains("Done") }
                try stage.click("Done")
            }
        }
        return try result()
    }

    // Replace with one of the two files protected, then with both.
    let unknown = try folder("Unknown RAW"), linked = try folder("Linked JPEG"), both = try folder("Both protected")
    func stranger(_ folder: URL) throws { try Data([2]).write(to: folder.appending(path: "pair.dng")) }
    func link(_ folder: URL) throws { try manager.createSymbolicLink(at: folder.appending(path: "pair.jpg"), withDestinationURL: only.url) }
    try stranger(unknown)
    try Data([1]).write(to: unknown.appending(path: "pair.jpg"))
    try check("an unknown RAW stays", [items[1].1], .both, to: unknown)
    _ = try export([items[1].1], .raw, to: linked)
    lib.cancelPresentation()
    try link(linked)
    try check("a linked JPEG stays", [items[1].1], .both, to: linked)
    try stranger(both)
    try link(both)
    try check("both files stay", [items[1].1], .both, to: both)
    try check("a JPEG makes way", [items[0].1], .both, to: folder("JPEG only JPEG + RAW"))

    // A failure wins, and Try Again still knows what the first attempt left out.
    for (place, first, second) in [(try folder("Failed RAW"), ["pair.jpg"], "Exported"), (try folder("Failed RAW, linked JPEG"), [], "RAW exported, JPEG skipped")] {
        if first.isEmpty { try link(place) }
        let bytes = try Data(contentsOf: raw.url)
        try Data([3]).write(to: raw.url)
        let written = try export([items[1].1], .both, to: place)
        let failed = try marks([items[1].1])
        if written != first || failed.map(words) != ["Failed"] || lib.exportSummary?.title != "Export incomplete" {
            problems.append("a changed RAW, wrote \(written): the mark says \(failed), the summary \(lib.exportSummary?.title ?? "nothing")")
        }
        try bytes.write(to: raw.url)
        try stage.spoken.press("Try Again")
        lib.show(.export)
        try waitFor("Try Again did not finish") { lib.job == nil && lib.exportSummary?.retry == nil }
        let again = try marks([items[1].1])
        if try files(place)["pair.dng"] == nil || again.map(words) != [second] { problems.append("Try Again in \(place.lastPathComponent): the mark says \(again) instead of \(second)") }
        lib.cancelPresentation()
    }

    // Stop after the first file of a pair.
    var options = ExportOptions()
    options.format = .both
    var pair = try options.plan([jpeg, raw])[0]
    pair.didPublish = { _ in withUnsafeCurrentTask { $0?.cancel() } }
    let stopped = try folder("Stopped"), delivery = pair, settings = options
    let outcome = ExportOutcome(try finished("Stop did not finish") { try await lib.worker.deliver(delivery, folder: stopped, options: settings) })
    if try files(stopped).keys.sorted() != ["pair.jpg"] || outcome.description != "JPEG exported, RAW cancelled" {
        problems.append("Stop after \(try files(stopped).keys.sorted()): the mark says \(outcome.description)")
    }

    // Show in Library must not select a different RAW at a skipped edit’s path.
    lib.change([jpeg.id, raw.id], editsOnly: true) { $0.edits.exposure = 1 }
    _ = try export([items[1].1], .jpeg, to: folder("Skipped edit"))
    guard let skipped = lib.exportSummary, lib.remainingSkippedRaw(in: skipped) == [raw.id] else {
        throw Failure("Expected the edited RAW in the report")
    }
    let replaced = try Project.fixture(at: base.appending(path: "Replaced RAW"))
    try replaced.save([try workspacePhoto(raw.url, bytes: greyDNG(8000))])
    let otherLibrary = try Library(project: replaced)
    defer { otherLibrary.stopMonitoring() }
    if !otherLibrary.remainingSkippedRaw(in: skipped).isEmpty {
        problems.append("Show in Library offered a different RAW at the same path")
    }
    lib.cancelPresentation()
    lib.change([jpeg.id, raw.id], editsOnly: true) { $0.edits.exposure = 0 }

    // The JPEG is back on disk but no longer belongs to this project.
    let retry = try folder("Removed JPEG"), fresh = try folder("RAW alone")
    let away = base.appending(path: "away.jpg")
    try manager.moveItem(at: jpeg.url, to: away)
    _ = try export([items[1].1], .jpeg, to: retry)
    try waitFor("No failed JPEG") { stage.spoken.contains("Show in Library") }
    try stage.click("Show in Library")
    try manager.moveItem(at: away, to: jpeg.url)
    guard lib.active?.id == jpeg.id else { throw Failure("Expected the failed JPEG") }
    let actions = try SpokenView(VStack { ProjectActions(projects: Projects(library: lib), library: lib) },
                                 size: CGSize(width: 400, height: 700))
    defer { actions.close() }
    try actions.press("Remove Photo from Project…")
    try waitFor("Remove did not ask") { stage.spoken.contains("Remove") }
    try stage.click("Remove")
    try waitFor("No report after removal") { stage.spoken.contains("Export incomplete") }
    try stage.click("Export incomplete")
    try waitFor("No retry for the remaining RAW") { stage.spoken.contains("Try Again") }
    try stage.click("Try Again")
    try waitFor("Retry did not finish") { lib.job == nil }
    guard lib.error == nil, lib.exportSummary == nil else { throw Failure(lib.error ?? "Retry failed") }
    _ = try export([([raw], "pair")], .jpeg, to: fresh)
    guard try Data(contentsOf: retry.appending(path: "pair.jpg")) == Data(contentsOf: fresh.appending(path: "pair.jpg")) else {
        throw Failure("Try Again used the removed JPEG instead of the remaining RAW")
    }

    // A different photo at an old path must not inherit the failed export,
    // even when Locate Original subsequently changes its path.
    lib.cancelPresentation()
    let reused = try folder("Reused"), moved = base.appending(path: "New.jpg")
    _ = lib.select([only.id], current: only.id)
    lib.monochrome()
    try manager.moveItem(at: only.url, to: base.appending(path: "Offline.jpg"))
    _ = try export([items[0].1], .jpeg, to: reused)
    if lib.exportSummary?.counts != "1 photo failed" { problems.append("Nothing but a failure leads with \(lib.exportSummary?.counts ?? "nothing")") }
    try waitFor("No report for the offline photo") { stage.spoken.contains("Show in Library") }
    try stage.click("Show in Library")
    try actions.press("Remove Photo from Project…")
    try waitFor("Remove did not ask") { stage.spoken.contains("Remove") }
    try stage.click("Remove")
    try waitFor("The old photo was not removed") { !lib.photos.contains { $0.id == only.id } }
    try plainPicture(768, 512, white: 0.8).write(to: only.url)
    lib.ingest([only.url], destination: nil, photographer: "")
    try waitFor("The replacement was not added") { lib.job == nil && lib.photos.contains { $0.id == only.id && !$0.needsDetails } }
    guard let replacement = lib.photos.first(where: { $0.id == only.id }), replacement.digest != only.digest,
          let report = lib.exportSummary else { throw Failure("Expected a different photo and the original report") }
    if lib.canRetry(report) { problems.append("Try Again offered a different photo at the same path") }
    func inherits(_ name: String) throws -> Bool {
        try waitFor("No \(name) in Library") { stage.spoken.labels.contains { $0.contains(name) } }
        return stage.spoken.labels.contains { $0.contains(name + " · Not exported") }
    }
    if try inherits(replacement.name) { problems.append("A different photo at the same path says Not exported") }
    try manager.moveItem(at: replacement.url, to: moved)
    lib.applyRelinks([replacement.url: try project.relinkForCheck(replacement, to: moved)])
    if try inherits(moved.lastPathComponent) { problems.append("Locate Original gave Not exported to a different photo") }
    try stage.click("Export incomplete")
    try waitFor("The original report did not reopen") { stage.spoken.contains("Done") }
    if stage.spoken.contains("Try Again") || !stage.spoken.texts.contains("No photos left to retry in this project.")
        || lib.exportSummary?.groups.first?.items.first?.source.url != only.url {
        problems.append("Locate Original gave the failed export to a different photo")
    }

    // Check Originals can accept a new TIFF rating without changing the picture.
    lib.cancelPresentation()
    let returned = try folder("Rated DNG"), originals = try folder("Offline DNGs")
    for photo in [raw, solo] { try manager.moveItem(at: photo.url, to: originals.appending(path: photo.name)) }
    let failed = try export([([raw], "pair"), ([solo], "solo")], .jpeg, to: returned)
    guard failed.isEmpty, lib.exportSummary?.groups.flatMap(\.items).count == 2 else {
        throw Failure("Expected two missing DNGs")
    }
    try stage.click("Show in Library")
    try waitFor("Still checking the missing DNGs") { !lib.checkingOriginals }
    var rated = try Data(contentsOf: originals.appending(path: raw.name))
    // Copy the DNG's current directory to the end, inserting Rating (0x4746) in tag order.
    guard rated.count >= 8, rated.prefix(4) == Data([73, 73, 42, 0]) else { throw Failure("Unexpected DNG header") }
    let offset = rated.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))) }
    guard offset + 2 <= rated.count else { throw Failure("Missing DNG directory") }
    func tag(at index: Int) -> UInt16 { UInt16(rated[index]) | UInt16(rated[index + 1]) << 8 }
    let count = tag(at: offset), start = offset + 2, end = start + Int(count) * 12
    guard count < UInt16.max, end + 4 <= rated.count else { throw Failure("Incomplete DNG directory") }
    let insert: Int = stride(from: start, to: end, by: 12).first(where: { tag(at: $0) > 0x4746 }) ?? end
    var directory = withUnsafeBytes(of: (count + 1).littleEndian) { Data($0) }
    directory.append(rated[start..<insert])
    directory.append(contentsOf: [0x46, 0x47, 3, 0, 1, 0, 0, 0, 4, 0, 0, 0])
    directory.append(rated[insert..<(end + 4)])
    withUnsafeBytes(of: UInt32(rated.count).littleEndian) { rated.replaceSubrange(4..<8, with: $0) }
    try (rated + directory).write(to: raw.url, options: .atomic)
    try manager.moveItem(at: originals.appending(path: solo.name), to: solo.url)
    try pressCheckOriginals(lib, using: actions.press)
    try waitFor("Check Originals did not accept the DNG rating") {
        !lib.checkingOriginals && lib.originalIssues[raw.url] == nil && lib.originalIssues[solo.url] == nil
            && lib.photos.contains { $0.id == raw.id && $0.digest != raw.digest && $0.dngDigest == raw.dngDigest }
    }
    try stage.click("Export incomplete")
    try waitFor("No retry for the two DNGs") { stage.spoken.contains("Try Again") }
    try waitFor("The report did not finish its picture") { stage.spoken.views(NSProgressIndicator.self).isEmpty }
    if stage.spoken.texts.contains(Failure.changedOriginal.localizedDescription) {
        problems.append("The report asks to locate a DNG that Check Originals accepted")
    }
    try stage.click("Try Again")
    try waitFor("Retry after Check Originals did not finish") { lib.job == nil }
    let written = try files(returned).keys.sorted()
    if written != ["pair.jpg", "solo.jpg"] { problems.append("Try Again after a DNG rating wrote \(written)") }
    return try result()
}

/// Unrelated files occupy every name except the missing original at the far end of Grid.
@MainActor func checkExportCollisions(_ root: URL) throws -> Bool {
    let base = root.appending(path: "Collisions"), out = base.appending(path: "Out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let bytes = try workspaceJPEG()
    let photos = try (1...66).map { i in
        let name = String(format: "Frame%02d.jpg", i), url = base.appending(path: name)
        if i < 66 {
            try bytes.write(to: url)
            if i < 65 { try Data([1]).write(to: out.appending(path: name)) }
        }
        return try workspacePhoto(url, bytes: bytes, width: 24, height: 16)
    }
    let project = try Project.fixture(at: base.appending(path: "Project"))
    try project.save(photos)
    let stage = try Stage(Library(project: project)), lib = stage.lib
    defer { stage.close(); lib.previousExport = nil }
    stage.window.setContentSize(WorkspaceLayout.minimum)
    var planned: Result<DeliveryBatch, Error>?
    Task {
        do { planned = .success(try await lib.worker.prepareExport(photos, project: photos, folder: out, options: ExportOptions())) }
        catch { planned = .failure(error) }
    }
    try waitFor("No collision plan") { planned != nil }
    guard let batch = try planned?.get() else { throw Failure("No plan") }
    guard batch.existingFiles == "64 files already exist.", batch.warning?.contains("Choose Number") == true else {
        throw Failure("Existing names in preview: \(batch.existingFiles ?? "none"), \(batch.warning ?? "none")")
    }
    // One more name was taken after the preview.
    try Data([2]).write(to: out.appending(path: "Frame65.jpg"))
    lib.export(batch)
    lib.show(.export)
    try waitFor("Missing export report") { lib.job == nil && stage.spoken.contains("Show in Library") }
    var faults = [String]()
    for photo in [photos[0], photos[64]] {
        let mark = lib.exportSummary?.outcomes[photo.id]?.description ?? ""
        if !mark.contains("A file with this name already exists.") { faults.append(mark) }
    }
    let text = stage.spoken.all().compactMap { item -> String? in
        guard stage.spoken.read(item, "accessibilityRole") as? String == "AXStaticText" else { return nil }
        return stage.spoken.read(item, "accessibilityValue") as? String
    }.joined(separator: "\n")
    if !text.contains("65 files already existed. Choose Number in Export to keep both.") ||
        text.components(separatedBy: "Choose Number").count != 2 ||
        !photos.allSatisfy({ text.contains($0.name) }) { faults.append("Ungrouped skips or missing names: \(text.prefix(220))") }
    try stage.click("Show in Library")
    try waitFor("No Grid") { lib.sheet == nil && stage.spoken.contains("Loupe") }
    try waitFor("The failed photo is out of view: \(stage.state)") {
        guard lib.active?.name == "Frame66.jpg",
              let tile = stage.spoken.all().first(where: { stage.spoken.label($0).hasPrefix("Frame66.jpg") }) else { return false }
        let frame = stage.spoken.frame(of: tile)
        return !frame.isEmpty && stage.window.frame.contains(frame) && (lib.gridPosition ?? 0) > 0.9
    }
    if !faults.isEmpty { throw Failure(faults.joined(separator: " | ")) }
    let missing = photos[65], moved = base.appending(path: "Found.jpg")
    try bytes.write(to: moved)
    lib.applyRelinks([missing.url: try project.relinkForCheck(missing, to: moved)])
    try stage.click("Export incomplete")
    try waitFor("No retry for the reconnected photo") { stage.spoken.contains("Try Again") }
    guard let summary = lib.exportSummary, summary.groups.first?.items.first?.source.url == moved,
          summary.outcomes[PathKey(moved.path)] != nil else { throw Failure("The report lost the reconnected photo") }
    try stage.click("Try Again")
    try waitFor("Retry did not finish") { lib.job == nil }
    guard lib.exportSummary == nil, FileManager.default.fileExists(atPath: out.appending(path: missing.name).path) else {
        throw Failure("Try Again lost the recovered original or its export name")
    }
    return true
}
