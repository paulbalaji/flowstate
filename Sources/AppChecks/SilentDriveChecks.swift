@testable import Flowstate
import Foundation
@testable import Grain
import GrainZig
import os

/// A drive that answers only when it's told to. Knows who asked, and which originals it has lost.
private final class TestDrive: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (silent: false, missing: Set<URL>(), asked: 0, onMain: 0))
    private let answer = DispatchSemaphore(value: 0)
    let presence: OriginalPresence
    var asked: Int { state.withLock(\.asked) }
    var onMain: Int { state.withLock(\.onMain) }

    init() {
        let look = OSAllocatedUnfairLock<(@Sendable (URL) -> Bool)?>(initialState: nil)
        presence = OriginalPresence { url in look.withLock { $0 }?(url) ?? true }
        look.withLock { $0 = { [weak self] in self?.exists($0) ?? true } }
    }

    func exists(_ url: URL) -> Bool {
        let main = Thread.isMainThread
        let silent = state.withLock { state in
            state.asked += 1
            if main { state.onMain += 1 }
            return state.silent
        }
        if silent, !main { answer.wait() }
        return state.withLock { !$0.missing.contains(url) }
    }

    func fallSilent() { state.withLock { $0.silent = true } }

    /// Everyone who waits gets an answer, and whoever asks later gets one at once.
    func speak(missing: Set<URL> = []) {
        let asked = state.withLock { state in
            (state.silent, state.missing) = (false, missing)
            return state.asked
        }
        for _ in 0..<asked { answer.signal() }
    }
}

/// Paste, Sync, Auto Sync, presets and Try on 50 photos whose drive says nothing. The edit is there at once, nothing asks
/// the drive on the main thread, and a late reply never changes the edits or their Undo steps.
@MainActor func checkSilentOriginals(_ root: URL) throws {
    let folder = root.appending(path: "Silent originals"), jpeg = try workspaceJPEG()
    func open(_ name: String, _ count: Int) throws -> (Library, UndoManager, TestDrive) {
        let place = folder.appending(path: name)
        let project = try Project.fixture(at: place)
        try project.save((0..<count).map { i in
            let url = place.appending(path: String(format: "%03d.jpg", i)), bytes = jpeg + Data([UInt8(i)])
            try bytes.write(to: url)
            return try workspacePhoto(url, bytes: bytes, width: 24, height: 16)
        })
        let lib = try Library(project: project), undo = UndoManager(), drive = TestDrive()
        undo.groupsByEvent = false
        lib.undo = undo
        lib.presence = drive.presence
        lib.startMonitoring()
        try waitFor("The first look at the originals never ends") { !lib.checkingOriginals }
        return (lib, undo, drive)
    }
    func step(_ undo: UndoManager, _ action: () throws -> Void) rethrows {
        undo.beginUndoGrouping()
        try action()
        undo.endUndoGrouping()
    }
    func saved(_ lib: Library) throws -> [Double] { try lib.project.savedPhotos().sorted { $0.url.path < $1.url.path }.map(\.edits.exposure) }
    func shown(_ lib: Library) -> [Double] { lib.photos.sorted { $0.url.path < $1.url.path }.map(\.edits.exposure) }
    func expect(_ lib: Library, _ exposures: [Double], _ name: String) throws {
        let kept = try saved(lib)
        guard shown(lib) == exposures, kept == exposures, lib.error == nil else {
            throw Failure("\(name): shown \(shown(lib)), saved \(kept), \(lib.error ?? "no error")")
        }
    }
    do {
        let (lib, undo, drive) = try open("Paste", 51)
        defer { drive.speak(); lib.stopMonitoring() }
        lib.select(lib.photos[0])
        step(undo) { lib.change([lib.photos[0].id], editsOnly: true) { $0.edits.exposure = 1 } }
        lib.beginSettings(.copySettings)
        lib.confirmSettings([.exposure])
        let others = Array(lib.photos.dropFirst()), lost = Set([others[2].url, others[6].url])
        lib.select(others[0])
        lib.selected = Set(others.map(\.id))
        let before = shown(lib), all = Array(repeating: 1.0, count: 51)
        drive.fallSilent()
        step(undo) { lib.paste() }
        try expect(lib, all, "Paste waits for a silent drive")
        guard lib.status == "Pasted settings to 50 photos" else { throw Failure("Paste says \(lib.status)") }
        try nextTurn("The window waits for a silent drive")
        try waitFor("Paste never asks the drive") { drive.asked > 0 }
        // A second edit before the drive answers. Both edits must survive.
        let brighter = lib.photos[1]
        lib.send(.develop)
        lib.autoSync = true
        step(undo) {
            var edits = brighter.edits
            edits.exposure = 2
            lib.commit(brighter, edits)
        }
        let bright = [1.0] + Array(repeating: 2.0, count: 50)
        try expect(lib, bright, "Auto Sync waits for a silent drive")
        // The background audit checks the files independently of the edit.
        for url in lost { try FileManager.default.removeItem(at: url) }
        drive.speak(missing: lost)
        try waitFor("No word about the missing originals") { lib.progressMessage == "2 originals are missing. Your edits are saved." }
        try expect(lib, bright, "Missing originals lost Auto Sync")
        undo.undo()
        try expect(lib, all, "Undo Auto Sync after a silent drive")
        guard !lib.progressMessage.contains("Your edits are saved") else { throw Failure("Undo kept the missing originals message") }
        undo.undo()
        try expect(lib, before, "Undo Paste after a silent drive")
        undo.redo()
        try expect(lib, all, "Redo Paste after a silent drive")
        undo.redo()
        try expect(lib, bright, "Redo Auto Sync after a silent drive")
        guard drive.onMain == 0 else { throw Failure("Asked for \(drive.onMain) originals on the main thread") }
        print("PASS Paste and Auto Sync on 50 photos never wait for a silent drive")
    }

    do {
        let (lib, _, _) = try open("Waiting", 1)
        lib.stopMonitoring()
        let photos = lib.photos, out = folder.appending(path: "Export")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let batch = try result("Planning the export") {
            try await lib.worker.prepareExport(photos, project: photos, folder: out, options: ExportOptions())
        }
        let gate = DispatchSemaphore(value: 0)
        PhotoBudget.asking = { url in
            guard url == photos[0].url else { return }
            Task { await PhotoBudget.simulateSilence(.seconds(4)) }
            gate.wait()
        }
        defer { PhotoBudget.asking = { _ in }; gate.signal() }
        lib.export(batch)
        try waitFor("No drive named during Export") { lib.progressMessage == "Waiting for this Mac" }
        lib.stopJob()
        try waitFor("Stop waited for the drive") { lib.job == nil }
        guard !lib.progressMessage.hasPrefix("Waiting for "), try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty else {
            throw Failure("Cancelled export left a file or message")
        }
        print("PASS Export names the drive and Stop leaves while it is still asleep")
    }

    let xmp = #"<r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="+0.50"/></r:RDF>"#
    let preset = try Preset(url: folder.appending(path: "Light.xmp"), data: Data(xmp.utf8), source: SG_XMP)
    do {
        let (lib, undo, drive) = try open("Preset", 3)
        defer { drive.speak(); lib.stopMonitoring() }
        lib.select(lib.photos[0])
        lib.selectAll()
        drive.fallSilent()
        step(undo) { lib.apply(preset, to: lib.selected) }
        try expect(lib, [0.5, 0.5, 0.5], "A preset waits for a silent drive")
        step(undo) { lib.change(lib.selected, editsOnly: true) { $0.edits.turns = 1 } }
        guard lib.photos.allSatisfy({ $0.edits.turns == 1 }), drive.onMain == 0 else { throw Failure("Rotate waits for a silent drive") }
        undo.undo()
        undo.undo()
        try expect(lib, [0, 0, 0], "Undo before a silent drive answers")
        drive.speak()

        // Try keeps its dialogue open until the drive has answered. Esc leaves.
        let silent = DispatchSemaphore(value: 0), url = lib.photos[2].url
        lib.tryPreset(preset)
        guard let session = lib.presetTrial else { throw Failure("No Try") }
        try waitFor("Try is not ready") { session.summary.can_apply }
        PhotoBudget.asking = { asked in
            guard asked == url else { return }
            Task { await PhotoBudget.simulateSilence(.seconds(4)) }
            silent.wait()
        }
        defer { PhotoBudget.asking = { _ in }; for _ in 0..<4 { silent.signal() } }
        lib.applyTrial()
        try nextTurn("Apply waits for a silent drive")
        try waitFor("Try doesn’t say what it waits for") { session.driveWait.message == "Waiting for this Mac" }
        guard lib.presetTrial === session, session.checking else { throw Failure("Apply went ahead without the drive") }
        lib.cancelPresentation()
        guard lib.presetTrial == nil else { throw Failure("Esc doesn’t leave Try while a drive says nothing") }
        PhotoBudget.asking = { _ in }
        for _ in 0..<4 { silent.signal() }
        try waitFor("The drive’s answer never arrives") { !session.checking }
        try expect(lib, [0, 0, 0], "Try was applied after Esc")
        print("PASS presets, Rotate and Try never wait for a silent drive")
    }
    do {
        let (lib, undo, drive) = try open("Kept", 1)
        defer { drive.speak(); lib.stopMonitoring() }
        let photo = lib.photos[0]
        lib.select(photo)
        drive.fallSilent()
        step(undo) { lib.apply(preset, to: lib.selected) }
        try waitFor("No preset check") { drive.asked == 1 }
        var edits = lib.photos[0].edits
        edits.exposure = 2
        edits.turns = 1
        step(undo) { lib.saveGesture(lib.photos[0], edits) }
        try expect(lib, [2], "gesture")
        let xml = xmp.replacingOccurrences(of: "/>", with: #" c:PerspectiveRotate="-4.2" c:PerspectiveScale="116" c:PerspectiveX="-5.4"/>"#)
        let tilt = try Preset(url: folder.appending(path: "Tilt.xmp"), data: Data(xml.utf8), source: SG_XMP)
        step(undo) { lib.apply(tilt, to: lib.selected) }
        let notice = lib.status
        guard notice.contains("Scale") else { throw Failure("No word about Scale: \(notice)") }
        let away = folder.appending(path: "Away.jpg")
        try FileManager.default.moveItem(at: photo.url, to: away)
        drive.speak(missing: [photo.url])
        try waitFor("No missing original after the last preset") {
            lib.progressMessage.contains("1 original is missing. Your edits are saved.") && lib.issue(for: photo) == .offline
        }
        guard lib.status.contains(notice) else { throw Failure("The drive hid “\(notice)” with “\(lib.status)”") }
        drive.speak()
        try FileManager.default.moveItem(at: away, to: photo.url)
        try waitFor("The returning original still appears missing") {
            lib.issue(for: photo) == nil && !lib.status.contains("original is missing")
        }
        guard lib.status == notice else { throw Failure("Reconnecting lost “\(notice)”: \(lib.status)") }
        try expect(lib, [0.5], "The drive undid the second preset")
        undo.undo()
        try expect(lib, [2], "Undo did not restore the slider")
        undo.undo()
        try expect(lib, [0.5], "Undo did not restore the first preset")
        undo.redo()
        try expect(lib, [2], "Redo lost the slider")
    }
    do {
        let (lib, undo, drive) = try open("Copy", 1)
        defer { drive.speak(); lib.stopMonitoring() }
        let photo = lib.photos[0]
        lib.select(photo)
        drive.fallSilent()
        step(undo) { lib.apply(preset, to: lib.selected) }
        step(undo) { lib.createCopy() }
        // A dialogue holds the audit until after the drive has returned.
        lib.beginSettings(.copySettings)
        drive.speak(missing: [photo.url])
        try waitFor("No word about the missing original") { lib.progressMessage == "1 original is missing. Your edits are saved." }
        try expect(lib, [0.5, 0.5], "Creating a copy lost the original’s edit")
        drive.speak()
        lib.sheet = nil
        lib.monitor?.resume()
        try waitFor("A drive back before the first audit left its missing message") {
            !lib.status.contains("original is missing")
        }
    }
    do {
        let (lib, undo, drive) = try open("Close", 1)
        defer { drive.speak(); lib.stopMonitoring() }
        let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
        guard setenv("FLOWSTATE_HOME", folder.path, 1) == 0 else { throw Failure("Cannot isolate project") }
        defer { if let previous { setenv("FLOWSTATE_HOME", previous, 1) } else { unsetenv("FLOWSTATE_HOME") } }
        let projects = Projects(library: lib)
        let photo = lib.photos[0]
        lib.select(photo)
        drive.fallSilent()
        // The preset must wait for the rating's acknowledgement, even on a fast disk.
        step(undo) { lib.change { $0.rating = 4 } }
        step(undo) { lib.apply(preset, to: lib.selected) }
        projects.open(lib.project.file)
        guard lib.closed else { throw Failure("Cannot close") }
        try FileManager.default.removeItem(at: photo.url)
        drive.speak(missing: [photo.url])
        try waitFor("Reopening after the last edit") { !projects.opening }
        guard let reopened = projects.library, reopened !== lib, reopened.photos.first?.rating == 4 else {
            throw Failure(lib.error ?? "Reopening lost the rating")
        }
        projects.shown()
        reopened.startMonitoring()
        defer { reopened.stopMonitoring() }
        try waitFor("Not offline") { reopened.issue(for: photo) == .offline }
        try expect(reopened, [0.5], "Closing before a reply lost an edit")
    }
    do {
        let place = folder.appending(path: "Two drives")
        let project = try Project.fixture(at: place)
        let card = place.appending(path: "Card", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let mounted = Photo.mountedVolumes()
        Photo.updateVolumes(mounted + [card])
        defer { Photo.updateVolumes(mounted) }
        let first = place.appending(path: "one.jpg"), second = card.appending(path: "two.jpg")
        guard Photo.drive(first) != Photo.drive(second) else { throw Failure("Only one drive") }
        try project.save([first, second].enumerated().map { i, url in
            let bytes = jpeg + Data([UInt8(i)])
            try bytes.write(to: url)
            return try workspacePhoto(url, bytes: bytes, width: 24, height: 16)
        })
        let lib = try Library(project: project), undo = UndoManager(), drive = TestDrive()
        undo.groupsByEvent = false
        lib.undo = undo
        lib.presence = OriginalPresence { url in url == second && drive.exists(url) }
        lib.startMonitoring()
        defer { drive.speak(); lib.stopMonitoring() }
        try waitFor("Checking originals") { !lib.checkingOriginals }
        lib.select(lib.photos[0])
        lib.selectAll()
        drive.fallSilent()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        try project.saves.submit("the project") { _ in
            guard gate.wait(timeout: .now() + 30) == .success else { throw Failure("The project drive did not return") }
        }
        step(undo) { lib.apply(preset, to: lib.selected) }
        var answered = false
        lib.presence.ask([first]) { _ in answered = true }
        try waitFor("No first drive") { answered && drive.asked > 0 }
        guard !lib.progressMessage.contains("Your edits are saved") else { throw Failure("Announced a partial count") }
        for url in [first, second] { try FileManager.default.removeItem(at: url) }
        drive.speak(missing: [second])
        try waitFor("No combined notice while saving") { lib.progressMessage.hasPrefix("2 originals are missing.") }
        guard lib.progressMessage == "2 originals are missing. Saving…" else { throw Failure("Before commit: \(lib.progressMessage)") }
        gate.signal()
        try waitFor("No combined notice") { lib.progressMessage == "2 originals are missing. Your edits are saved." }
        let reading = DispatchSemaphore(value: 0)
        defer { reading.signal() }
        let read = Task {
            try await project.saves.perform { _ in _ = reading.wait(timeout: .now() + 30) }
        }
        try waitFor("No project read") { project.saves.running }
        guard lib.progressMessage == "2 originals are missing. Your edits are saved." else {
            throw Failure("During read: \(lib.progressMessage)")
        }
        reading.signal()
        try result("Project read did not finish") { try await read.value }
        undo.undo()
        guard !lib.progressMessage.contains("originals are missing") else { throw Failure("Undo kept the notice") }
        try expect(lib, [0, 0], "Undo across drives")
        print("PASS one notice across drives until Undo")
    }
    print("PASS late replies preserve edits, Undo, virtual copies and reopened photos")
}
