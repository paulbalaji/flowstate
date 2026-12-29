@testable import Flowstate
import Foundation
import Grain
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
/// the drive on the main thread, and what turns out to be missing goes back to its earlier edits.
@MainActor func checkSilentOriginals(_ root: URL) throws {
    let folder = root.appending(path: "Silent originals"), jpeg = try workspaceJPEG()
    func open(_ name: String, _ count: Int) throws -> (Library, UndoManager, TestDrive) {
        let place = folder.appending(path: name)
        let catalogue = try Catalogue.fixture(at: place)
        try catalogue.save((0..<count).map { i in
            let url = place.appending(path: String(format: "%03d.jpg", i)), bytes = jpeg + Data([UInt8(i)])
            try bytes.write(to: url)
            return try workspacePhoto(url, bytes: bytes, width: 24, height: 16)
        })
        let lib = try Library(catalogue: catalogue), undo = UndoManager(), drive = TestDrive()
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
    func saved(_ lib: Library) throws -> [Double] { try lib.catalogue.load().sorted { $0.url.path < $1.url.path }.map(\.edits.exposure) }
    func shown(_ lib: Library) -> [Double] { lib.photos.sorted { $0.url.path < $1.url.path }.map(\.edits.exposure) }
    func expect(_ lib: Library, _ exposures: [Double], _ name: String) throws {
        let kept = try saved(lib)
        guard shown(lib) == exposures, kept == exposures, lib.error == nil else {
            throw Failure("\(name): shown \(shown(lib)), saved \(kept), \(lib.error ?? "no error")")
        }
    }
    let skipped = { (n: Int) in "Skipped \(n) photos because the originals are offline or couldn’t be read." }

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
        // A second edit before the drive answers. What is missing loses both.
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
        drive.speak(missing: lost)
        var expected = bright
        expected[3] = before[3]
        expected[7] = before[7]
        try waitFor("Missing originals keep an edit: \(lib.status)") { shown(lib) == expected }
        try expect(lib, expected, "Missing originals keep an edit")
        guard lib.status == skipped(2) else { throw Failure("Nobody says what was skipped: \(lib.status)") }
        // Undo and Redo go past them.
        undo.undo()
        var pasted = all
        pasted[3] = before[3]
        pasted[7] = before[7]
        try expect(lib, pasted, "Undo Auto Sync after a silent drive")
        undo.undo()
        try expect(lib, before, "Undo Paste after a silent drive")
        undo.redo()
        try expect(lib, pasted, "Redo Paste after a silent drive")
        guard drive.onMain == 0 else { throw Failure("Asked for \(drive.onMain) originals on the main thread") }
        print("PASS Paste and Auto Sync on 50 photos never wait for a silent drive")
    }

    do {
        let (lib, undo, drive) = try open("One", 3)
        defer { drive.speak(); lib.stopMonitoring() }
        let photo = lib.photos[0]
        lib.select(photo)
        drive.speak(missing: [photo.url])
        step(undo) { lib.change([photo.id], editsOnly: true) { $0.edits.exposure = 1 } }
        try waitFor("One missing original keeps its edit") { lib.photos[0].edits == photo.edits }
        guard !undo.canUndo, lib.status == "Skipped 1 photo because the original is offline or couldn’t be read." else {
            throw Failure("An edit that was taken back leaves an Undo step, or no word: \(lib.status)")
        }
        // A slider let go keeps its edit, with or without its original.
        var edits = photo.edits
        edits.exposure = 3
        let asked = drive.asked
        step(undo) { lib.saveGesture(photo, edits) }
        step(undo) { lib.change([lib.photos[1].id], editsOnly: true) { $0.edits.exposure = 1 } }
        try waitFor("The drive is not asked") { drive.asked > asked }
        try nextTurn("No turn after the answer")
        try expect(lib, [3, 1, 0], "A gesture is lost with its original")
        // The drive goes away after it has confirmed one edit, before the window hears of it. Only the next edit is lost.
        let last = lib.photos[2]
        func asksOnceMore(_ action: () -> Void) throws {
            let asked = drive.asked
            action()
            for _ in 0..<10_000 where drive.asked == asked { usleep(1000) } // Not one turn of the window.
            guard drive.asked == asked + 1 else { throw Failure("The drive is asked \(drive.asked - asked) times") }
        }
        drive.speak()
        try asksOnceMore { step(undo) { lib.change([last.id], editsOnly: true) { $0.edits.exposure = 1 } } }
        try asksOnceMore { lib.presence.ask([last.url]) { _, _ in } } // Asked only once the first answer is on its way.
        drive.speak(missing: [last.url])
        step(undo) { lib.change([last.id], editsOnly: true) { $0.edits.exposure = 2 } }
        try waitFor("A confirmed edit goes with the next one: \(shown(lib))") { shown(lib) == [3, 1, 1] }
        undo.undo()
        try expect(lib, [3, 1, 0], "Undo of a confirmed edit")
        // Another project is open by the time the drive answers.
        drive.fallSilent()
        step(undo) { lib.change([lib.photos[1].id], editsOnly: true) { $0.edits.exposure = 2 } }
        guard lib.close() else { throw Failure("A silent drive keeps the project open") }
        drive.speak(missing: [lib.photos[1].url])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        try expect(lib, [3, 2, 0], "A closed project changed")
        print("PASS a missing original gives up only an edit that was made without it")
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
        PhotoBudget.asking = { asked in if asked == url { silent.wait() } }
        defer { PhotoBudget.asking = { _ in }; for _ in 0..<4 { silent.signal() } }
        lib.applyTrial()
        try nextTurn("Apply waits for a silent drive")
        try waitFor("Try doesn’t say what it waits for") { session.message != nil }
        guard lib.presetTrial === session, session.checking else { throw Failure("Apply went ahead without the drive") }
        lib.cancelPresentation()
        guard lib.presetTrial == nil else { throw Failure("Esc doesn’t leave Try while a drive says nothing") }
        PhotoBudget.asking = { _ in }
        for _ in 0..<4 { silent.signal() }
        try waitFor("The drive’s answer never arrives") { !session.checking }
        try expect(lib, [0, 0, 0], "Try was applied after Esc")
        print("PASS presets, Rotate and Try never wait for a silent drive")
    }
}
