import Foundation
import CryptoKit
import Grain
import GrainZig
import SwiftUI
import SQLite3

// Exercise the packaged executable and its native bridges without opening
// the user's projects, restoring windows or starting the import observers.
@_cdecl("sg_macos_check")
@MainActor public func checkMacHost() -> Int32 {
    do {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func saved() -> NSDictionary {
            CFPreferencesCopyMultiple(nil, "com.paulbalaji.flowstate" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        guard keepSettings(in: root) else { throw Failure("Cannot keep the settings of a test run apart") }
        let before = saved()
        UserDefaults.standard.set(5, forKey: "canvasShade")
        UserDefaults.standard.synchronize()
        guard NSDictionary(contentsOf: root.appending(path: "Settings.plist"))?["canvasShade"] as? Int == 5, saved() == before else {
            throw Failure("A test run saves its settings in the user's")
        }
        print("PASS a test run keeps its settings in its own folder")
        let library = try Library(catalogue: Catalogue(at: root))
        func key(_ input: String) throws {
            guard let action = WorkspaceShortcut.resolve(input, develop: library.develop,
                single: library.develop || library.loupe, cropping: library.cropTool),
                library.send(action) else { throw Failure("Unhandled key \(input)") }
        }
        try key("d")
        guard library.develop, !sg_mark_selection(library.workspace) else { throw Failure("Develop") }
        try key("r")
        guard library.cropTool, library.workspace.inspector else { throw Failure("Crop") }
        try key("w")
        guard library.sampling, !library.cropTool else { throw Failure("White balance") }
        try key("y")
        guard library.compare, library.send(.panels(all: true)),
              !library.workspace.strip, !library.workspace.sidebar else { throw Failure("Compare and panels") }
        try key("g")
        guard !library.develop, !library.sampling, !library.compare,
              sg_mark_selection(library.workspace), !library.send(.copy) else { throw Failure("Grid") }
        print("PASS packaged Zig workspace, macOS shortcuts and temporary SQLite catalogue")
        try checkImportMode()
        try checkReferenceEdits(root)
        print("PASS pending edits survive Add, Undo and Redo")
        try checkCopyRetry(root)
        print("PASS interrupted Copy opens a shared destination once")
        try checkCopyFamilies(root)
        print("PASS repeated names and sidecars stay together on retry")
        try checkSecondCopy(root)
        print("PASS second copy checks physical drives including mounted images")
        try checkCopyFirst(root)
        print("PASS unreadable card originals copied and reported")
        try checkPendingSearch(root)
        print("PASS Select All and rating during first search and refresh")
        try checkMixedDeliveries(root)
        print("PASS 200 mixed RAW and JPEG selections as JPEG, TIFF and Original RAW")
        try checkPhotoKeys(root)
        print("PASS distinct filenames through Auto Sync, Undo, export and collection removal")
        try checkImportConflicts(root)
        print("PASS all import conflicts reported and originals preserved")
        try checkBasicReset(root)
        print("PASS Basic group resets, Auto Sync, Undo and Redo")
        try checkProfileCameras(root)
        print("PASS unedited TIFF command for one Canon photo only")
        try checkDetailReset(root)
        print("PASS explicit RAW detail resets, Auto Sync, Undo and Redo")
        try checkMixers(root)
        print("PASS Colour Mixer and B&W Mix targets, profile changes and resets")
        try checkAdobeProfiles(root)
        print("PASS Adobe profiles through V, Copy, Paste, Sync, Undo and Redo")
        try checkSettings(root)
        print("PASS named subsets, selective Copy, Paste, Sync and Previous across cameras, Undo and Redo")
        try checkCrop(root)
        print("PASS staged Crop, aspect swap, Cancel, Enter, selection, Auto Sync and Undo")
        try checkExposureMatch(root)
        print("PASS Match Total Exposures in Library and Develop, mixed cameras, skips and one-step Undo")
        try checkRelink(library.catalogue, root: root)
        print("PASS tracked folder review, cancellation and selection")
        print("PASS Locate Original preserves undo and redo across moves, reused paths and virtual copies")
        try checkFolders(root: root)
        print("PASS folder tree, scope filters, selection, verified moves and project isolation")
        print(try checkPointer() ? "PASS drag pointers across sliders, release, sheets, focus loss and removal" : "SKIP drag pointers · no macOS GUI session")
        print(try checkSliderMetal() ? "PASS Metal slider pixel readback" : "SKIP no Metal device")
        return 0
    } catch {
        print("FAIL \(error.localizedDescription)")
        return 1
    }
}

private final class PointerWindow: NSWindow {
    var key = true
    var mouse = CGPoint(x: -10, y: -10)
    override var isKeyWindow: Bool { key }
    override var mouseLocationOutsideOfEventStream: NSPoint { mouse }
}

// The window is never shown. It only says where the mouse is and whether it is active.
@MainActor private func checkPointer() throws -> Bool {
    guard CGSessionCopyCurrentDictionary() != nil else { return false }
    _ = NSApplication.shared
    let window = PointerWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40), styleMask: .borderless,
                               backing: .buffered, defer: false)
    func add(_ y: CGFloat) -> PointerView {
        let view = PointerView()
        view.frame = CGRect(x: 0, y: y, width: 80, height: 20)
        window.contentView?.addSubview(view)
        return view
    }
    func expect(_ cursor: NSCursor, _ step: String) throws {
        guard NSCursor.current === cursor else { throw Failure("Pointer after \(step)") }
    }
    let first = add(0), second = add(20), away = window.mouse, event = NSEvent()
    NSCursor.arrow.set()
    first.show(.resizeLeftRight, held: false)
    second.show(.resizeLeftRight, held: false)
    try expect(.arrow, "a view appeared away from the mouse")

    window.mouse = CGPoint(x: 40, y: 10)
    first.mouseEntered(with: event)
    try expect(.resizeLeftRight, "entering a slider")
    window.mouse = CGPoint(x: 40, y: 30)
    second.mouseEntered(with: event)
    first.mouseExited(with: event)
    try expect(.resizeLeftRight, "a late exit from the slider before")
    window.mouse = away
    second.mouseExited(with: event)
    try expect(.arrow, "leaving a slider")

    first.show(.closedHand, held: true)
    first.mouseExited(with: event)
    try expect(.closedHand, "dragging outside")
    window.mouse = CGPoint(x: 40, y: 30)
    second.mouseEntered(with: event)
    try expect(.closedHand, "dragging over another slider")
    window.mouse = away
    first.show(.openHand, held: false)
    try expect(.arrow, "release")

    first.show(.closedHand, held: true)
    first.show(nil, held: false)
    try expect(.arrow, "a sheet disabled the drag")

    first.show(.closedHand, held: true)
    window.key = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    try expect(.arrow, "the window lost focus in a drag")
    first.mouseMoved(with: event)
    try expect(.arrow, "a move in an inactive window")
    window.key = true
    first.mouseMoved(with: event)
    try expect(.closedHand, "the drag resumed")
    first.removeFromSuperview()
    try expect(.arrow, "the view went away in a drag")
    return true
}

func workspacePhoto(_ url: URL, bytes: Data, camera: String = "", width: Int = 1, height: Int = 1, iso: Double? = nil) throws -> Photo {
    var record: [String: Any] = [
        "url": url.absoluteString, "digest": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
        "width": width, "height": height, "camera": camera, "lens": "", "capture": "2026:04:20 05:12:09", "settings": "",
        "tags": [], "correctable": false, "flag": "none", "rating": 0, "photographer": "",
        "albums": ["Set"], "edits": try JSONSerialization.jsonObject(with: JSONEncoder().encode(Edits()))
    ]
    if let iso { record["exif"] = ["iso": iso] }
    return try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: record))
}

private func checkImportMode() throws {
    var mode = ImportMode()
    guard !mode.copy else { throw Failure("Import copies by default") }
    mode.open(card: false)
    guard !mode.copy else { throw Failure("Import copies photos from a folder") }
    mode.open(card: true, reviewing: true)
    guard mode.copy else { throw Failure("Import adds photos from a card without copying them") }
    mode.open(card: false)
    guard !mode.copy else { throw Failure("Import still copies after going from a card to a folder") }
    mode.choose(copy: true)
    mode.open(card: false)
    guard mode.copy else { throw Failure("Import forgets that copies of a folder were asked for") }
    mode.open(card: true)
    mode.open(card: false)
    guard mode.copy else { throw Failure("A card makes Import forget the choice for folders") }
    mode.choose(copy: false)
    mode.open(card: true)
    mode.choose(copy: true)
    mode.open(card: false)
    guard !mode.copy else { throw Failure("Copy on a card counts as a choice for folders") }
    print("PASS Import adds folders in place, copies cards and keeps a chosen Copy")
}

@MainActor private func checkReferenceEdits(_ root: URL) throws {
    let folder = root.appending(path: "References")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48, bitsPerSample: 8,
                                  samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    memset(bitmap.bitmapData!, 80, bitmap.bytesPerRow * 48)
    let bytes = bitmap.representation(using: .jpeg, properties: [:])!
    let files = try (1...30).map { i in
        let file = folder.appending(path: "frame-\(i).jpg")
        try (bytes + Data([UInt8(i)])).write(to: file)
        return file
    }
    let catalogue = try Catalogue(at: root.appending(path: "ReferencesProject"))
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    let last = files[29]
    let original = try Data(contentsOf: last)
    let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
    lib.ingest(files, destination: nil, photographer: "")
    let end = Date(timeIntervalSinceNow: 12)
    var edited = false
    while lib.job != nil, Date() < end {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
        if !edited, lib.visible.count == files.count, let pending = lib.visible.first(where: { $0.id == PathKey(last.path) }),
           pending.digest != hash {
            lib.select(pending)
            lib.change { $0.rating = 4; $0.edits.exposure = 1.25 }
            edited = true
        }
    }
    defer { lib.stopMonitoring() }
    let saved = try Catalogue(at: root.appending(path: "ReferencesProject")).load()
    guard edited, lib.job == nil, lib.current == PathKey(last.path), saved.count == files.count,
          let photo = saved.first(where: { $0.id == PathKey(last.path) }), photo.digest == hash, !photo.needsDetails,
          photo.width == 64, photo.rating == 4, photo.edits.exposure == 1.25,
          try FileManager.default.contentsOfDirectory(atPath: folder.path).count == files.count,
          try Data(contentsOf: last) == original else { throw Failure("Add lost a pending photo or its edits") }
    undo.undo()
    guard lib.active?.rating == 0, lib.active?.digest == hash, lib.active?.width == 64 else {
        throw Failure("Undo replaced the verified identity with the provisional one")
    }
    undo.redo()
    guard lib.active?.rating == 4, lib.active?.digest == hash else { throw Failure("Redo lost the verified edit") }
    for undoFirst in [false, true] {
        let project = root.appending(path: UUID().uuidString)
        let interrupted = try Library(catalogue: Catalogue(at: project))
        defer { interrupted.stopMonitoring() }
        let history = UndoManager()
        interrupted.undo = history
        interrupted.ingest(files, destination: nil, photographer: "")
        var cancelled = false
        let deadline = Date(timeIntervalSinceNow: 12)
        while interrupted.job != nil, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
            guard !cancelled, let item = interrupted.photos.last, item.needsDetails else { continue }
            interrupted.select(item)
            interrupted.change { $0.rating = 5 }
            guard try Catalogue(at: project).load().contains(where: { $0.needsDetails && $0.rating == 5 }) else {
                throw Failure("Lost an edit before Add completed")
            }
            if !undoFirst {
                // Open a separate copy of the saved project, as after a crash.
                let copy = root.appending(path: UUID().uuidString)
                let saved = try Catalogue(at: copy)
                try saved.save(interrupted.photos.filter(\.hasPendingEdits))
                let reopened = try Library(catalogue: saved)
                defer { reopened.stopMonitoring() }
                while reopened.job != nil, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001)) }
                guard let recovered = try saved.load().first, recovered.rating == 5, recovered.digest == hash,
                      !recovered.needsDetails else { throw Failure("Add did not finish a saved edit after reopening") }
            }
            if undoFirst {
                history.undo()
                guard try !Catalogue(at: project).load().contains(where: \.needsDetails) else {
                    throw Failure("Undo kept an unedited provisional photo")
                }
            }
            interrupted.job?.cancel()
            cancelled = true
        }
        let kept = try Catalogue(at: project).load()
        guard cancelled, interrupted.job == nil, !kept.contains(where: \.needsDetails),
              kept.map(\.id) == interrupted.photos.map(\.id), !kept.contains(where: { $0.url == last }) else {
            throw Failure("Cancelling Add kept unfinished photos or lost a completed one")
        }
    }
    if let path = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_CARD"] {
        let card = URL(fileURLWithPath: path)
        guard let dcim = CardImport.cameraFolder(on: card) else { throw Failure("Missing test DCIM") }
        let folder = dcim.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "only.jpg")
        try original.write(to: file, options: .withoutOverwriting)
        func originals() throws -> Set<String> {
            guard let entries = FileManager.default.enumerator(at: card, includingPropertiesForKeys: [.fileSizeKey]) else {
                throw Failure("Cannot check the test volume")
            }
            var matches = Set<String>()
            for case let url as URL in entries where (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == original.count {
                if try Data(contentsOf: url) == original { matches.insert(url.path) }
            }
            return matches
        }
        let before = try originals()
        lib.ingest([file], destination: nil, photographer: "")
        let deadline = Date(timeIntervalSinceNow: 10)
        while lib.job != nil, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        guard lib.job == nil, try originals() == before, before == [file.path],
              try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["only.jpg"],
              try catalogue.load().contains(where: { $0.url == file && $0.digest == hash }) else {
            throw Failure("Add duplicated an original on the volume or lost its reference")
        }
        print("PASS Add left exactly one original in the folder and on the test volume")
    }
}

@MainActor private func checkCopyRetry(_ root: URL) throws {
    let out = root.appending(path: "Retry")
    let lib = try Library(catalogue: Catalogue(at: out))
    defer { lib.stopMonitoring() }
    let files = ["one", "two", "Retry"].map { root.appending(path: "\($0)/same.jpg") }
    let bytes = try Data(contentsOf: root.appending(path: "References/frame-1.jpg"))
    for file in files {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
    }
    lib.ingest(Array(files.prefix(2)), destination: out, photographer: "")
    let end = Date(timeIntervalSinceNow: 10)
    while lib.job != nil, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    guard lib.job == nil, lib.error == nil, lib.photos.map(\.url) == [files[2]],
          try lib.catalogue.load().map(\.url) == [files[2]] else { throw Failure("Duplicate rows after Copy retry") }
}

@MainActor private func checkCopyFamilies(_ root: URL) throws {
    let out = root.appending(path: "Families")
    let lib = try Library(catalogue: Catalogue(at: out))
    var files = [URL]()
    let parts = ["CR3", "jpg", "XmP"]
    for n in 1...2 {
        let folder = root.appending(path: "DCIM/\(n)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (i, ext) in parts.enumerated() {
            let file = folder.appending(path: "IMG_0001.\(ext)")
            try Data([UInt8(n), UInt8(i)]).write(to: file)
            if i < 2 { files.append(file) }
        }
    }
    for selection in [Array(files.prefix(2)), Array(files.suffix(2)), files, Array(files.suffix(2))] {
        lib.ingest(selection, destination: out, photographer: "")
        let end = Date(timeIntervalSinceNow: 10)
        while lib.job != nil, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix("IMG_") }
        let count = selection == Array(files.prefix(2)) ? 1 : 2
        guard lib.job == nil, names.count == count * 3,
              lib.error?.components(separatedBy: "Invalid or unsupported image.").count == selection.count + 1 else {
            throw Failure("Missing or repeated camera family: \(names), \(lib.error ?? lib.status)")
        }
        for n in 1...count {
            let stem = n == 1 ? "IMG_0001" : "IMG_0001-2"
            for (i, ext) in parts.enumerated() {
                guard try Data(contentsOf: out.appending(path: "\(stem).\(ext)")) == Data([UInt8(n), UInt8(i)]) else {
                    throw Failure("An XMP or JPEG was paired with the wrong RAW")
                }
            }
        }
        lib.cancelPresentation()
    }
}

@MainActor private func checkSecondCopy(_ root: URL) throws {
    let out = root.appending(path: "Primary")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
    func refuse(_ first: URL, _ backup: URL, cards: Set<URL> = []) throws {
        do {
            _ = try CardImport.checkDrives(first, backup, cards: cards)
            throw Failure("Two folders on one disk counted as separate drives")
        } catch let error as Failure where error.errorDescription == "Choose another drive for the second copy." {}
    }
    try refuse(out, root)
    let missing = root.appending(path: "Unknown")
    guard try !CardImport.checkDrives(out, missing, cards: []) else { throw Failure("Unknown drive counted as separate") }
    // The test images have distinct APFS containers on the same physical disk.
    guard let path = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_SECOND_DRIVE"] else { return }
    let second = URL(fileURLWithPath: path)
    try refuse(out, second)
    if let source = ProcessInfo.processInfo.environment["FLOWSTATE_TEST_CARD"] {
        let card = URL(fileURLWithPath: source)
        try refuse(missing, second, cards: [card])
        for folder in [card, second, out] {
            do {
                _ = try CardImport.checkDrives(folder, nil, cards: [card])
                throw Failure("The primary copy shares a drive with the card")
            } catch let error as Failure where error.errorDescription == "Choose another drive for the first copy." {}
        }
    }
}

@MainActor private func checkCopyFirst(_ root: URL) throws {
    let folder = root.appending(path: "First")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let lib = try Library(catalogue: Catalogue(at: root.appending(path: "FirstProject")))
    let files = [root.appending(path: "damaged.CR3"), root.appending(path: "other.NEF")]
    for (i, file) in files.enumerated() { try Data([UInt8(i)]).write(to: file) }
    lib.ingest(files, destination: folder, photographer: "")
    let end = Date(timeIntervalSinceNow: 10)
    while lib.job != nil, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    for file in files {
        guard lib.job == nil, lib.error?.contains(file.path) == true,
              lib.error?.contains("Invalid or unsupported image.") == true,
              try Data(contentsOf: folder.appending(path: file.lastPathComponent)) == Data(contentsOf: file) else {
            throw Failure("An unreadable card original was left behind or its failure hidden")
        }
    }
}

@MainActor func checkPendingSearch(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Pending"))
    let wanted = try workspacePhoto(root.appending(path: "wanted.jpg"), bytes: Data([1]))
    let hidden = try workspacePhoto(root.appending(path: "other.jpg"), bytes: Data([2]))
    try catalogue.save([wanted, hidden])
    let lib = try Library(catalogue: catalogue)
    lib.filter.search = "wanted"
    lib.index()
    lib.selected = Set(lib.visible.map(\.id))
    lib.mark { $0.rating = 4 }
    guard try catalogue.load().last?.rating == 0 else { throw Failure("Pending search rated a hidden photo") }
    let end = Date(timeIntervalSinceNow: 5)
    while lib.visible.count != 1, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    guard lib.visible.map(\.id) == [wanted.id] else { throw Failure("Refresh lost the search") }
    lib.mark { $0.rating = 5 }
    guard try catalogue.load().map(\.rating) == [5, 0] else { throw Failure("Search targeted the wrong photo") }
}

func checkMixedDeliveries(_ root: URL) throws {
    var photos = [Photo]()
    for folder in 0..<50 {
        let card = root.appending(path: "card-\(folder)")
        for name in ["single.jpg", "negative.DNG", "pair.jpg", "pair.DNG"] {
            photos.append(try workspacePhoto(card.appending(path: name), bytes: Data([UInt8(photos.count)])))
        }
    }
    for format in [ExportFormat.jpeg, .tiff, .raw] {
        var options = ExportOptions()
        options.format = format
        let names = try options.plan(photos).flatMap(\.filenames)
        let stems = format == .raw ? ["negative", "pair"] : ["single", "negative", "pair"]
        let ext = format == .raw ? "DNG" : (format == .tiff ? "tif" : "jpg")
        var expected = [String]()
        for n in 1...50 {
            let suffix = n == 1 ? "" : "-\(n)"
            for stem in stems { expected.append("\(stem)\(suffix).\(ext)") }
        }
        guard names == expected else { throw Failure("Missing or repeated \(format.rawValue) filename") }
    }
}

@MainActor private func checkPhotoKeys(_ root: URL) throws {
    // The Angstrom sign and A + combining ring are equal as text. A volume
    // can store both spellings as different files in the same folder.
    let home = root.appending(path: "Twins")
    let catalogue = try Catalogue(at: home)
    let composed = URL(string: home.absoluteString + "/%E2%84%AB.jpg")!
    let decomposed = URL(string: home.absoluteString + "/A%CC%8A.jpg")!
    var first = try workspacePhoto(composed, bytes: Data([1]))
    var source = try workspacePhoto(home.appending(path: "active.jpg"), bytes: Data([2]))
    let hidden = try workspacePhoto(decomposed, bytes: Data([3]))
    first.rating = 5
    source.rating = 5
    try catalogue.save([first, source, hidden])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.filter.stars = 5
    lib.select(first)
    lib.select(source, modifiers: .command)
    lib.send(.develop)
    lib.autoSync = true
    var edits = source.edits
    edits.exposure = 1
    undo.beginUndoGrouping()
    lib.commit(source, edits)
    undo.endUndoGrouping()
    guard try catalogue.load().map(\.edits.exposure) == [1, 1, 0] else {
        throw Failure("Auto Sync changed a hidden photo with an equivalent filename")
    }
    undo.undo()
    guard try catalogue.load().map(\.edits.exposure) == [0, 0, 0] else {
        throw Failure("Undo missed the visible photo")
    }
    lib.clearFilters()
    lib.select(first)
    lib.select(hidden, modifiers: .command)
    guard lib.selection.map(\.digest) == [first.digest, hidden.digest], lib.active?.digest == hidden.digest,
          try ExportOptions().plan(lib.selection).count == 2 else {
        throw Failure("Equivalent filenames lost a selection or export")
    }
    undo.beginUndoGrouping()
    lib.change([first.id]) { $0.albums.remove("Set") }
    undo.endUndoGrouping()
    undo.undo()
    // Redo changes the collection before the first search can publish.
    lib.filter.search = "active"
    lib.filter.search = "Å Set"
    undo.redo()
    guard try catalogue.load().map({ $0.albums.contains("Set") }) == [false, true, true] else {
        throw Failure("Removed the wrong collection member")
    }
    let end = Date(timeIntervalSinceNow: 5)
    while lib.visible.count != 1, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    guard lib.visible.map(\.digest) == [hidden.digest], lib.active?.digest == hidden.digest else {
        throw Failure("Search restored a stale collection member or selected the wrong file")
    }
}

@MainActor private func checkImportConflicts(_ root: URL) throws {
    let folder = root.appending(path: "Copies")
    let catalogue = try Catalogue(at: folder)
    let files = (1...7).map { root.appending(path: "conflict-\($0).jpg") }
    let originals = try files.map { file in
        let target = folder.appending(path: file.lastPathComponent)
        try Data([1]).write(to: file)
        // Even an offline catalogue row must keep its path and edits.
        return try workspacePhoto(target, bytes: Data([2]))
    }
    try catalogue.save(originals)
    let lib = try Library(catalogue: catalogue)
    func runImport() {
        lib.ingest(files, destination: folder, photographer: "")
        let end = Date(timeIntervalSinceNow: 10)
        while lib.job != nil, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    }
    let failures = files.map { "\($0.path) · Destination \(folder.path) · Another catalogue entry already uses this destination." }
    runImport()
    guard lib.job == nil, lib.status.contains("7 failed"),
          lib.error?.components(separatedBy: "\n") == [lib.status] + failures,
          originals.allSatisfy({ !FileManager.default.fileExists(atPath: $0.url.path) }) else {
        throw Failure("Import hid a conflict or changed an existing copy")
    }
    lib.cancelPresentation()
    disconnectAfterFirst(lib, name: files[0].lastPathComponent)
    runImport()
    guard lib.job == nil, lib.status.contains("1 failed"), lib.status.contains("Cancelled"),
          lib.error?.components(separatedBy: "\n").prefix(3) == ["Card disconnected.", lib.status, failures[0]] else {
        throw Failure("Card removal lost the first import conflict")
    }
}

// Observation fires just before progress advances to the next file.
@MainActor private func disconnectAfterFirst(_ lib: Library, name: String) {
    _ = withObservationTracking { lib.status } onChange: {
        MainActor.assumeIsolated {
            if lib.status.hasSuffix(name) {
                lib.job?.cancel()
                lib.error = "Card disconnected."
            } else { disconnectAfterFirst(lib, name: name) }
        }
    }
}

@MainActor private func checkCrop(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Crop"))
    var first = try workspacePhoto(root.appending(path: "crop-a.jpg"), bytes: Data([1]))
    first.edits.crop = .classic
    var second = try workspacePhoto(root.appending(path: "crop-b.jpg"), bytes: Data([2]))
    second.edits.crop = .portrait
    second.edits.centerY = 0.3
    second.edits.turns = 2
    second.edits.exposure = -1
    var imported = try workspacePhoto(root.appending(path: "crop-c.jpg"), bytes: Data([3]))
    imported.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 5)
    let original = [first, second, imported].map(\.edits)
    try catalogue.save([first, second, imported])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(first)
    lib.send(.develop)
    func key(_ input: String) throws {
        guard let action = WorkspaceShortcut.resolve(input, develop: lib.develop, single: true, cropping: lib.cropTool),
              lib.send(action) else { throw Failure("Unhandled crop key \(input)") }
    }

    try key("r")
    try key("x")
    guard lib.cropTool, lib.cropPreview(first).edits.crop == .classicPortrait, lib.active?.flag == Flag.none,
          lib.photos.map(\.edits) == original else { throw Failure("Crop swap escaped staging") }
    try key("\u{1b}")
    guard !lib.cropTool, lib.cropEdits == first.edits, !undo.canUndo else { throw Failure("Cancel changed crop") }

    try key("r")
    try key("x")
    lib.select(second)
    try key("\r")
    guard !lib.cropTool, lib.photos.map(\.edits) == original, !undo.canUndo else { throw Failure("Redirected pending crop") }
    lib.select(imported)
    try key("r")
    try key("x")
    guard !lib.canSwapCropAspect, lib.cropEdits == imported.edits, lib.cropEdits.framing != nil else {
        throw Failure("Swap replaced imported framing")
    }
    try key("\r")
    guard !undo.canUndo, try catalogue.load().map(\.edits) == original else { throw Failure("Unchanged crop committed") }

    lib.select(first)
    undo.groupsByEvent = false
    for accept in [false, true] {
        try key("r")
        try key("x")
        let active = lib.photos[0]
        var tone = active.edits
        tone.exposure = accept ? 1 : 0.5
        undo.beginUndoGrouping()
        lib.commit(active, tone)
        undo.endUndoGrouping()
        guard lib.cropPreview(lib.photos[0]).edits.exposure == tone.exposure else { throw Failure("Stale crop preview") }
        if accept {
            undo.beginUndoGrouping()
            try key("\r")
            undo.endUndoGrouping()
            tone.crop = .classicPortrait
        } else {
            try key("\u{1b}")
        }
        guard !lib.cropTool, lib.active?.edits == tone else { throw Failure("Crop overwrote a tone edit") }
    }
    undo.undo()
    guard lib.active?.edits.exposure == 1, lib.active?.edits.crop == .classic else { throw Failure("Enter crop Undo") }
    undo.removeAllActions()
    lib.selected = [first.id, second.id]
    lib.autoSync = true
    let prior = lib.photos.map(\.edits)
    try key("r")
    try key("x")
    lib.cropEdits.centerX = 0.8
    undo.beginUndoGrouping()
    try key("r")
    undo.endUndoGrouping()
    var expected = prior
    for i in 0...1 {
        expected[i].crop = .classicPortrait
        expected[i].centerX = 0.8
    }
    guard !lib.cropTool, lib.photos.map(\.edits) == expected, try catalogue.load().map(\.edits) == expected else {
        throw Failure("Crop Auto Sync changed unrelated fields")
    }
    undo.undo()
    guard !undo.canUndo, try catalogue.load().map(\.edits) == prior else { throw Failure("Crop Auto Sync Undo") }
}

@MainActor private func checkExposureMatch(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Exposure"))
    var items = try (0..<6).map { i in
        var p = try workspacePhoto(root.appending(path: "shot-\(i).jpg"), bytes: Data([UInt8(i)]),
                                   camera: i < 2 ? "A" : "B")
        var metadata = p.cameraSettings
        metadata.aperture = 4
        metadata.shutter = 1.0 / 100
        metadata.iso = 100
        p.exif = metadata
        p.edits.exposure = -0.5
        return p
    }
    items[0].exif?.shutter = 1.0 / 200
    items[0].edits.crop = .portrait
    items[1].edits.exposure = 0.35 // Active photo is not first in import order.
    items[2].exif?.iso = 400
    items[2].edits.tint = 17
    items[2].rating = 4
    items[3].exif?.aperture = nil
    items[4].exif?.shutter = 1.0 / 6400
    try catalogue.save(items)
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(items[1])
    lib.matchTotalExposures()
    guard !undo.canUndo, !lib.hasRecipients else { throw Failure("Matched a single photo") }
    let selection = Set(items.dropLast().map(\.id))
    lib.selected = selection
    lib.current = items[3].id
    lib.matchTotalExposures()
    guard !undo.canUndo, lib.status.contains("Active photo") else { throw Failure("Matched without reference EXIF") }
    lib.current = items[1].id
    var expected = items.map(\.edits)
    expected[0].exposure = 1.35
    expected[2].exposure = -1.65
    for view in [WorkspaceShortcut.grid, .loupe, .develop] {
        lib.send(view)
        lib.autoSync = lib.develop
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        lib.matchTotalExposures()
        undo.endUndoGrouping()
        guard lib.photos.map(\.edits) == expected, try catalogue.load().map(\.edits) == expected,
              lib.status == "Exposure · 2 changed · 1 missing EXIF · 1 outside ±5 EV",
              lib.photos[2].rating == 4, lib.selected == selection, lib.current == items[1].id else {
            throw Failure("Exposure match changed unrelated settings or missed a recipient")
        }
        undo.groupsByEvent = true
        lib.matchTotalExposures()
        guard undo.groupingLevel == 0 else { throw Failure("Repeated exposure match added an undo step") }
        undo.undo()
        guard try catalogue.load().map(\.edits) == items.map(\.edits), !undo.canUndo else {
            throw Failure("Exposure match Undo")
        }
        undo.redo()
        guard try catalogue.load().map(\.edits) == expected else { throw Failure("Exposure match Redo") }
        undo.undo()
    }
}

@MainActor private func checkProfileCameras(_ root: URL) throws {
    let camera = "iPhone 18 Pro"
    let dng = try workspacePhoto(root.appending(path: "phone.DNG"), bytes: Data([4]), camera: camera)
    var first = try workspacePhoto(dng.url, bytes: Data([4]), camera: camera, width: 8064, height: 6048)
    first.edits.exposure = 1
    let jpeg = try workspacePhoto(root.appending(path: "phone.jpg"), bytes: Data([5]), camera: camera, width: 6048, height: 8064)
    guard first.proRAWCandidate, dng.proRAWCandidate, dng.profileCamera == .iphone,
          !jpeg.proRAWCandidate else {
        throw Failure("ProRAW camera or extension")
    }
    let ricoh = try workspacePhoto(root.appending(path: "ricoh.DNG"), bytes: Data([6]), camera: "RICOH GR III       ")
    let other = try workspacePhoto(root.appending(path: "other.DNG"), bytes: Data([7]), camera: "RICOH GR IIIx")
    var nikon = try workspacePhoto(root.appending(path: "nikon.NEF"), bytes: Data([8]), camera: "NIKON ZR")
    guard nikon.profileCamera == nil else { throw Failure("Missing ZR ISO") }
    var exif = nikon.cameraSettings
    exif.iso = 401
    nikon.exif = exif
    guard nikon.profileCamera == nil else { throw Failure("Unsupported ZR ISO") }
    nikon.exif?.iso = 400
    var leica = try workspacePhoto(root.appending(path: "leica.DNG"), bytes: Data([9]), camera: "LEICA Q3",
                                   width: 9520, height: 6336)
    guard leica.profileCamera == nil else { throw Failure("Missing Q3 ISO") }
    leica.exif = leica.cameraSettings
    for iso in [99.0, 50001] {
        leica.exif?.iso = iso
        guard leica.profileCamera == nil else { throw Failure("Unsupported Q3 ISO") }
    }
    leica.exif?.iso = 6400
    var alternate = try workspacePhoto(root.appending(path: "alternate.DNG"), bytes: Data([10]), camera: "LEICA Q3 43",
                                       width: 9520, height: 6336)
    alternate.exif = leica.exif
    guard alternate.profileCamera == nil else { throw Failure("Q3 43 selected for Q3 export") }
    let model = "Canon EOS 5D Mark IV"
    var canon = try workspacePhoto(root.appending(path: "canon.CR2"), bytes: Data([11]), camera: model)
    guard canon.profileCamera == nil else { throw Failure("Missing 5D Mark IV ISO") }
    canon.exif = canon.cameraSettings
    for iso in [99.0, 6401] {
        canon.exif?.iso = iso
        guard canon.profileCamera == nil else { throw Failure("Unsupported 5D Mark IV ISO") }
    }
    canon.exif?.iso = 3200
    var previous = try workspacePhoto(root.appending(path: "previous.CR2"), bytes: Data([12]), camera: "Canon EOS 5D Mark III")
    previous.exif = canon.exif
    guard previous.profileCamera == nil else { throw Failure("5D Mark III selected for 5D Mark IV export") }
    var converted = try workspacePhoto(root.appending(path: "converted.DNG"), bytes: Data([13]), camera: model)
    converted.exif = canon.exif
    guard converted.profileCamera == nil else { throw Failure("Converted DNG selected for 5D Mark IV export") }
    var sony = try workspacePhoto(root.appending(path: "sony.ARW"), bytes: Data([14]), camera: "ILCE-7M4",
                                  width: 7008, height: 4672)
    guard sony.profileCamera == nil else { throw Failure("Missing Sony α7 IV ISO") }
    sony.exif = sony.cameraSettings
    for iso in [99.0, 6401] {
        sony.exif?.iso = iso
        guard sony.profileCamera == nil else { throw Failure("Unsupported Sony α7 IV ISO \(iso)") }
    }
    sony.exif?.iso = 6400
    guard sony.profileCamera == .a7iv else { throw Failure("Sony α7 IV selection at ISO 6400") }
    sony.exif?.iso = 250
    var otherSony = try workspacePhoto(root.appending(path: "other.ARW"), bytes: Data([15]), camera: "ILCE-7RM4",
                                       width: 7008, height: 4672)
    otherSony.exif = sony.exif
    guard otherSony.profileCamera == nil else { throw Failure("α7R IV selected for α7 IV export") }
    var sonyDNG = try workspacePhoto(root.appending(path: "sony.DNG"), bytes: Data([16]), camera: "ILCE-7M4",
                                       width: 7008, height: 4672)
    sonyDNG.exif = sony.exif
    guard sonyDNG.profileCamera == nil else { throw Failure("DNG selected for Sony ARW export") }
    let r6Model = "Canon EOS R6 Mark III"
    var r6 = try workspacePhoto(root.appending(path: "r6.DNG"), bytes: Data([17]), camera: r6Model,
                                width: 6960, height: 4640)
    guard r6.profileCamera == nil else { throw Failure("Missing R6 Mark III ISO") }
    r6.exif = r6.cameraSettings
    r6.exif?.iso = 6401
    guard r6.profileCamera == nil else { throw Failure("Unsupported R6 Mark III ISO") }
    r6.exif?.iso = 200
    var cr3 = try workspacePhoto(root.appending(path: "r6.CR3"), bytes: Data([18]), camera: r6Model,
                                 width: 6960, height: 4640)
    cr3.exif = r6.exif
    cr3.exif?.iso = 99
    guard cr3.profileCamera == nil else { throw Failure("Unsupported R6 Mark III CR3 ISO") }
    cr3.exif?.iso = 6400
    // Every camera with matched exports must also offer an Adobe profile and TIFF.
    for (photo, camera) in [(cr3, ProfileCamera.r6), (r6, .r6), (canon, .canon5d4), (sony, .a7iv), (leica, .q3), (nikon, .zr), (ricoh, .gr3), (first, .iphone)] {
        guard photo.profileCamera == camera, photo.offersEngine else { throw Failure("\(camera.title) \(photo.format) selection") }
    }
    for photo in [other, jpeg] {
        guard photo.profileCamera == nil else { throw Failure("\(photo.name) selection") }
    }
}

@MainActor private func checkDetailReset(_ root: URL) throws {
    let file = root.appending(path: "DisableDetail.xmp")
    let xml = """
    <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
        c:Sharpness="0" c:LuminanceSmoothing="0" c:ColorNoiseReduction="0"/>
    </r:RDF>
    """
    try Data(xml.utf8).write(to: file)
    guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("Detail preset") }
    var first = try workspacePhoto(root.appending(path: "detail-a.dng"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "detail-b.nef"), bytes: Data([2]))
    let jpeg = try workspacePhoto(root.appending(path: "detail-c.jpg"), bytes: Data([3]))
    preset.apply(to: &first)
    preset.apply(to: &second)
    second.edits.exposure = 1
    let catalogue = try Catalogue(at: root.appending(path: "Detail"))
    try catalogue.save([first, second, jpeg])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    lib.select(first)
    lib.selected = [first.id, second.id, jpeg.id]
    lib.send(.develop)
    lib.autoSync = true
    let binding = Binding<FinishingEdits>(get: { lib.active?.edits.finishing ?? FinishingEdits() }, set: { value in
        guard let photo = lib.active else { return }
        var edits = photo.edits
        edits.finishing = value == FinishingEdits() ? nil : value
        lib.commit(photo, edits)
    })
    let controls: [(WritableKeyPath<FinishingEdits, Double>, EditGroup)] = [
        (\.sharpen, .sharpening), (\.luminance, .luminanceNoise), (\.chroma, .colorNoise)
    ]
    var remaining = Set(controls.map { $0.1 })
    guard first.edits.modifiedGroups == remaining else { throw Failure("Missing explicit RAW overrides") }
    for (key, group) in controls {
        func slider() -> DevelopSlider {
            DetailPanel(value: binding, lib: lib, photo: first).amount(group.title, key)
        }
        let before = lib.photos.map(\.edits)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let changed = slider().resetValue()
        undo.endUndoGrouping()
        remaining.remove(group)
        let after = lib.photos.map(\.edits)
        guard changed, lib.active?.edits.modifiedGroups == remaining,
              lib.photos.first(where: { $0.id == second.id })?.edits.modifiedGroups == remaining.union([.exposure]),
              lib.photos.first(where: { $0.id == jpeg.id })?.edits == jpeg.edits else {
            throw Failure("Auto Sync reset of \(group.title)")
        }
        undo.groupsByEvent = true
        guard !slider().resetValue(), undo.groupingLevel == 0 else { throw Failure("Repeated detail reset") }
        undo.undo()
        guard lib.photos.map(\.edits) == before else { throw Failure("Undo detail reset") }
        undo.redo()
        guard lib.photos.map(\.edits) == after else { throw Failure("Redo detail reset") }
    }
}

@MainActor private func checkBasicReset(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Basic"))
    var first = try workspacePhoto(root.appending(path: "first.jpg"), bytes: Data([1]))
    first.edits.exposure = 1
    first.edits.tint = 20
    first.edits.vibrance = 0.15
    var second = try workspacePhoto(root.appending(path: "second.jpg"), bytes: Data([2]))
    second.edits.basic = BasicEdits()
    second.edits.basic?.shadows = 40
    second.edits.basic?.clarity = 12
    second.edits.basic?.profile = .mono
    second.edits.vibrance = 0.25
    second.edits.saturation = 0.8
    second.edits.warmth = 500
    try catalogue.save([first, second])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.select(first)
    lib.selected = [first.id, second.id]
    lib.send(.develop)
    func reset(_ group: BasicGroup) {
        undo.beginUndoGrouping()
        lib.resetBasic(group)
        undo.endUndoGrouping()
    }
    reset(.tone)
    guard lib.active?.edits.exposure == 0, lib.active?.edits.tint == 20,
          lib.photos.first(where: { $0.id == second.id })?.edits == second.edits else {
        throw Failure("Tone reset affected the wrong controls or recipients")
    }
    // The active photo is neutral now. Only the second photo should change.
    lib.autoSync = true
    let prior = lib.photos.map(\.edits)
    reset(.tone)
    var expected = second.edits
    expected.basic?.shadows = 0
    let after = lib.photos.map(\.edits)
    guard lib.photos.first(where: { $0.id == second.id })?.edits == expected,
          lib.history(first.id)?.count == 1, try catalogue.load().map(\.edits) == after else {
        throw Failure("Auto Sync missed a secondary-only Tone adjustment")
    }
    // An explicit empty group would itself add an undo step.
    undo.groupsByEvent = true
    lib.resetBasic(.tone)
    guard undo.groupingLevel == 0 else { throw Failure("Neutral reset registered a change") }
    undo.undo()
    guard lib.photos.map(\.edits) == prior else { throw Failure("No-op reset added an undo step") }
    undo.redo()
    guard lib.photos.map(\.edits) == after else { throw Failure("Group reset redo") }
    // Both photos now have different Presence adjustments.
    undo.groupsByEvent = false
    reset(.presence)
    expected.basic?.clarity = 0
    guard lib.active?.edits.vibrance == nil, lib.active?.edits.basic == nil, lib.active?.edits.tint == 20,
          lib.photos.first(where: { $0.id == second.id })?.edits == expected else {
        throw Failure("Presence reset must preserve hidden Monochrome controls on each recipient")
    }
    undo.undo()
    guard lib.photos.map(\.edits) == after else { throw Failure("One undo must restore both photos") }
    lib.send(.grid)
    lib.send(.loupe)
    undo.beginUndoGrouping()
    lib.commit(first, Edits(), reset: true)
    undo.endUndoGrouping()
    guard !lib.autoSync, try catalogue.load().map(\.edits) == [Edits(), after[1]] else {
        throw Failure("Reset outside Develop changed a second photo")
    }
    let resetPhotos = lib.photos.map(\.edits)
    var writer: OpaquePointer?
    defer { sqlite3_close(writer) }
    guard sqlite3_open(root.appending(path: "Basic/Catalogue.sqlite").path, &writer) == SQLITE_OK else {
        throw Failure("Cannot open test writer")
    }
    for redo in [false, true] {
        guard sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock test catalogue") }
        let before = lib.photos.map(\.edits)
        if redo { undo.redo() } else { undo.undo() }
        guard lib.error == "database is locked", lib.photos.map(\.edits) == before,
              sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Locked edit changed photos") }
        lib.cancelPresentation()
        if redo { undo.redo() } else { undo.undo() }
        guard lib.error == nil, try catalogue.load().map(\.edits) == (redo ? resetPhotos : after) else {
            throw Failure("Failed Undo or Redo lost its retry")
        }
    }
    // The keyboard still reaches Undo while the error is showing.
    for redo in [false, true] {
        guard sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot lock test catalogue") }
        for _ in 1...2 { if redo { undo.redo() } else { undo.undo() } }
        guard sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) == SQLITE_OK else { throw Failure("Cannot unlock test catalogue") }
        lib.cancelPresentation()
        for _ in 1...2 { if redo { undo.redo() } else { undo.undo() } }
        guard lib.error == nil, try catalogue.load().map(\.edits) == (redo ? resetPhotos : prior) else {
            throw Failure("Repeated Undo or Redo lost a step")
        }
    }
}

@MainActor private func checkMixers(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Mixers"))
    let first = try workspacePhoto(root.appending(path: "colour.jpg"), bytes: Data([1]))
    var second = try workspacePhoto(root.appending(path: "mono.jpg"), bytes: Data([2]))
    second.edits.basic = BasicEdits()
    second.edits.basic?.profile = .mono
    try catalogue.save([first, second])
    let lib = try Library(catalogue: catalogue)
    lib.select(first)
    lib.send(.develop)
    let colour = Inspector(lib: lib, photo: first).colourEdits
    let scale = SliderScale(-100...100, digits: 0)
    let hsl = AdjustmentTarget(name: "Colour Mixer/Colour Mixer Luminance/Blue",
                               value: colour.mixer.channel("Blue").luminance, scale: scale)
    let gray = AdjustmentTarget(name: "B&W Mix/Blue", value: colour.grayBand("Blue"), scale: scale)
    func step(_ target: AdjustmentTarget, _ direction: Int) {
        target.available(in: lib)?.step(direction, coarse: false, fine: false, in: lib)
    }
    step(hsl, 1)
    lib.monochrome()
    guard hsl.available(in: lib) == nil else { throw Failure("Hidden HSL target in Monochrome") }
    gray.value.wrappedValue = 12
    lib.monochrome()
    guard lib.active?.edits.basic?.profile == .mono, lib.draft?.edits.colour?.grayMixer == ["Blue": 12] else {
        throw Failure("Switching profiles interrupted a B&W Mix drag")
    }
    lib.draft = nil
    step(gray, -1)
    lib.monochrome()
    guard gray.available(in: lib) == nil, hsl.available(in: lib) != nil,
          lib.active?.edits.colour?.mixer["Blue"]?.luminance == 5,
          lib.active?.edits.colour?.grayMixer == ["Blue": -5] else {
        throw Failure("Switching profiles lost a mixer or enabled a hidden target")
    }
    let saved = lib.photos[0].edits
    lib.select(second)
    step(gray, 1)
    guard lib.active?.edits.colour?.grayMixer == ["Blue": 5] else { throw Failure("Stale B&W Mix binding") }
    step(gray, -1)
    guard try catalogue.load().map(\.edits) == [saved, second.edits] else {
        throw Failure("B&W Mix reset left a neutral record or changed another photo")
    }
}

// The header of a compressed Sony α7 IV file, from the Zig reader's own tests,
// and an empty picture of the right length. Develop can use it up to ISO 250.
private func compressedARW(_ url: URL, iso: Int) throws -> Photo {
    let packed = """
    8/TUYuBgYGBgY/jHwMLACGSBMD8jEwMrkI4AYgEgmxNIxwGxECMzXI0XI0T9AiCR2Q5hZzDAQLC/XyQDg6ePs6uuua8JSId6B0TvLwZkIAK3Fwyg5jdI
    A5lQdoAQAwMzlP2/HuhSKFu5gYFBFMk9Mkjs3iZmBiYgzQSEfU2MQBtAEkCPFEDUgOQEgGyQeAVQQBDJL2JI9opDxRlmfGcUKIaobwAKCBdzgNkdQLb8
    MRaweROAbAUoewaQLXsM6mZ7oH1QM/ng/l7Az6HwQG+GFdiJIAgykOUOKw9QDhQfCcAQcAC6QGxQhQ8DM+3Dx6QA4U7TAg4GRSC9gQkWAAoM1AUA
    """
    guard let data = Data(base64Encoded: packed, options: .ignoreUnknownCharacters) else { throw Failure("Fixture") }
    var header = try (data as NSData).decompressed(using: .zlib) as Data
    header.replaceSubrange(114..<116, with: [UInt8(iso & 255), UInt8(iso >> 8)])
    try header.write(to: url)
    let file = try FileHandle(forWritingTo: url)
    try file.truncate(atOffset: UInt64(header.count + 7040 * 4688))
    try file.close()
    return try workspacePhoto(url, bytes: Data(url.lastPathComponent.utf8), camera: "ILCE-7M4", iso: Double(iso))
}

@MainActor private func checkAdobeProfiles(_ root: URL) throws {
    let catalogue = try Catalogue(at: root.appending(path: "Profiles"))
    let first = try compressedARW(root.appending(path: "a.arw"), iso: 200)
    let second = try compressedARW(root.appending(path: "b.arw"), iso: 200)
    let jpeg = try workspacePhoto(root.appending(path: "c.jpg"), bytes: Data([3]))
    // The camera and ISO fit, but not for a compressed file.
    let high = try compressedARW(root.appending(path: "d.arw"), iso: 800)
    let away = try workspacePhoto(root.appending(path: "away.arw"), bytes: Data([5]), camera: "ILCE-7M4", iso: 200)
    try catalogue.save([first, second, jpeg, high, away])
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    func profiles() -> [Profile] {
        [first, second, jpeg].compactMap { photo in lib.photos.first { $0.id == photo.id }?.edits.profile }
    }
    func grouped(_ action: () -> Void) {
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }
    // A change to an Adobe profile waits for the originals.
    func asked(_ action: () -> Void, meanwhile: () -> Void = {}) throws {
        undo.groupsByEvent = true
        let known = lib.photos.map(\.edits)
        action()
        guard lib.photos.map(\.edits) == known else { throw Failure("Changed before the originals were asked") }
        meanwhile()
        let now = lib.photos.map(\.edits), end = Date(timeIntervalSinceNow: 10)
        lib.status = ""
        while lib.status.isEmpty, lib.photos.map(\.edits) == now, Date() < end {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    guard !lib.profiles(for: jpeg).contains(where: \.usesEngine),
          lib.profiles(for: first).contains(.adobeColor) == (Library.lightroomResources != nil) else {
        throw Failure("Adobe profiles offered to the wrong photo")
    }
    lib.select(first)
    lib.send(.develop)
    guard lib.engineRequest == nil else { throw Failure("Standard asked for an Adobe profile") }
    // Without Lightroom on this Mac no photo can change to an Adobe profile.
    let available = Library.lightroomResources != nil
    let action = { lib.change([first.id]) { $0.edits.profile = .adobeColor } }
    guard available else {
        grouped(action)
        guard profiles() == [.standard, .standard, .standard], lib.status == "Adobe Color isn’t available for 1 photo" else {
            throw Failure("Adobe Color without Lightroom")
        }
        print("SKIPPED Adobe profiles in the workspace. Lightroom Classic is not installed.")
        return
    }
    try asked(action, meanwhile: { lib.change([first.id]) { $0.edits.exposure = 1 } })
    guard profiles() == [.standard, .standard, .standard], lib.active?.edits.exposure == 1,
          lib.status == "The photos changed. Try again." else { throw Failure("An edit was lost while the originals were asked") }
    grouped { lib.change([first.id]) { $0.edits.exposure = 0 } }
    // A slider held down since before the answer, let go after it.
    try asked(action, meanwhile: {
        lib.draft = lib.active
        lib.draft?.edits.exposure = 0.5
    })
    guard profiles() == [.standard, .standard, .standard], lib.status == "The photos changed. Try again.",
          let held = lib.draft else { throw Failure("A profile change during a drag") }
    grouped { lib.commit(held, held.edits) }
    guard lib.active?.edits.exposure == 0.5 else { throw Failure("A drag was lost while the originals were asked") }
    grouped { lib.change([first.id]) { $0.edits.exposure = 0 } }
    try asked(action)
    guard lib.engineRequest != nil else { throw Failure("Adobe Color was not loaded") }
    grouped { lib.monochrome() }
    guard profiles() == [.adobeMonochrome, .standard, .standard] else { throw Failure("V changed the renderer") }
    grouped { lib.monochrome() }
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.profile])
    lib.selected = Set(lib.photos.map(\.id))
    lib.beginSettings(.syncSettings)
    try asked { lib.confirmSettings([.profile]) }
    // The high ISO file and the JPEG cannot use it, and the offline one cannot say.
    guard lib.status == "Adobe Color isn’t available for 2 photos · Adobe Color not applied to 1 offline photo",
          lib.photos.first(where: { $0.id == high.id })?.edits == high.edits,
          lib.photos.first(where: { $0.id == away.id })?.edits == away.edits else {
        throw Failure("Sync to files that cannot use Adobe Color: \(lib.status)")
    }
    let synced: [Profile] = [.adobeColor, .adobeColor, .standard]
    guard profiles() == synced, try catalogue.load().filter({ $0.edits.profile == .adobeColor }).count == 2 else {
        throw Failure("Sync Adobe Color")
    }
    undo.undo()
    guard profiles() == [.adobeColor, .standard, .standard] else { throw Failure("Undo Adobe Color") }
    undo.redo()
    guard profiles() == synced else { throw Failure("Redo Adobe Color") }
    undo.undo()
    lib.select(second)
    // An earlier answer does not count once the drive is gone.
    let parked = second.url.appendingPathExtension("away")
    try FileManager.default.moveItem(at: second.url, to: parked)
    try asked { lib.paste() }
    guard profiles() == [.adobeColor, .standard, .standard],
          lib.status == "Adobe Color not applied to 1 offline photo" else { throw Failure("Paste to a photo that went offline: \(lib.status)") }
    try FileManager.default.moveItem(at: parked, to: second.url)
    try asked { lib.paste() }
    guard profiles() == synced else { throw Failure("Paste Adobe Color") }
    // The photo that cannot use the profile keeps everything that goes with it.
    grouped { lib.change([first.id]) { $0.edits.white = WhiteBalance(4000, 12) } }
    grouped { lib.change([jpeg.id]) { $0.edits.warmth = 700 } }
    lib.select(first)
    lib.beginSettings(.copySettings)
    lib.confirmSettings(Set(EditGroup.allCases))
    lib.selected = [first.id, second.id, jpeg.id]
    grouped { lib.syncImmediately() }
    func edits(_ photo: Photo) -> Edits? { lib.photos.first { $0.id == photo.id }?.edits }
    guard profiles() == synced, edits(second)?.white == WhiteBalance(4000, 12), edits(jpeg)?.warmth == 700,
          edits(jpeg)?.white == nil, lib.status == "Adobe Color isn’t available for 1 photo" else {
        throw Failure("Sync over a photo without Adobe profiles")
    }
}

@MainActor private func checkSettings(_ root: URL) throws {
    let project = root.appending(path: "Settings.flowstate")
    let suite = root.appending(path: "Subsets").path
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("Temporary subset preferences") }
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["Legacy": ["whiteBalance", "unknownField"], "Malformed": 42], forKey: SettingsSubsets.key)
    var other = SettingsSubsets(defaults: defaults)
    var subsets = SettingsSubsets(defaults: defaults)
    subsets.save([.exposure], as: "  Light ")
    subsets.save([.crop], as: "LIGHT")
    subsets.save([.grain], as: "  ")
    subsets.save([], as: "Empty")
    subsets.rename("Legacy", to: "Light")
    subsets.rename("Absent", to: "Missing")
    guard subsets.names == ["Legacy", "Light"], subsets.groups(named: "Light") == [.exposure],
          subsets.groups(named: "Absent").isEmpty else { throw Failure("Invalid subset name or overwrite") }
    other.save([.grain], as: "Texture")
    subsets.rename("Legacy", to: "Colour")
    guard subsets.groups(named: "Texture") == [.grain] else { throw Failure("Rename lost a concurrent save") }
    other.delete("Texture")
    let stored = defaults.dictionary(forKey: SettingsSubsets.key)
    guard stored?["Light"] as? [String] == ["exposure"],
          stored?["Colour"] as? [String] == ["whiteBalance", "unknownField"],
          stored?["Malformed"] as? Int == 42, stored?.count == 3 else {
        throw Failure("Subset changes lost fields or overwrote another picker")
    }
    var source = try workspacePhoto(root.appending(path: "a.jpg"), bytes: Data([1]), camera: "A")
    source.edits.exposure = 1
    source.edits.tint = 12
    source.edits.crop = .square
    var target = try workspacePhoto(root.appending(path: "b.jpg"), bytes: Data([2]), camera: "B")
    target.edits.crop = .portrait
    target.rating = 3
    var sibling = try workspacePhoto(root.appending(path: "c.jpg"), bytes: Data([3]), camera: "A")
    sibling.edits.warmth = 250
    try Catalogue.project(project, cache: root, create: true).save([source, target, sibling])
    let catalogue = try Catalogue.project(project, cache: root)
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager()
    lib.undo = undo
    func checkBatch(_ action: () -> Void, expected: [Edits]) throws {
        let prior = lib.photos.map(\.edits), selection = lib.selected, current = lib.current
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
        undo.groupsByEvent = true
        action()
        guard undo.groupingLevel == 0, lib.photos.map(\.edits) == expected,
              lib.selected == selection, lib.current == current else { throw Failure("Batch targeting or no-op") }
        undo.undo()
        guard lib.photos.map(\.edits) == prior, try catalogue.load().map(\.edits) == prior else {
            throw Failure("Batch Undo")
        }
        undo.redo()
        guard lib.photos.map(\.edits) == expected, try catalogue.load().map(\.edits) == expected,
              lib.photos.map(\.rating) == [0, 3, 0] else { throw Failure("Batch Redo") }
    }

    lib.select(source)
    lib.send(.develop)
    lib.beginSettings(.copySettings)
    subsets = SettingsSubsets(defaults: defaults)
    lib.confirmSettings(subsets.groups(named: "Light"))
    subsets.delete("Light")
    let reopened = SettingsSubsets(defaults: defaults)
    guard reopened.names == ["Colour"], reopened.groups(named: "Colour") == [.whiteBalance] else {
        throw Failure("Subset recall or deletion")
    }
    lib.selected = [target.id, sibling.id]
    lib.beginSettings(.syncSettings)
    guard lib.sheet == nil else { throw Failure("Unselected source offered for Sync") }
    lib.selected = [source.id, target.id, sibling.id]
    lib.beginSettings(.syncSettings)
    lib.subsetAction = .name(original: "Colour")
    lib.cancelPresentation()
    guard lib.sheet == .syncSettings, lib.subsetAction == nil else { throw Failure("Cancel subset rename") }
    lib.cancelPresentation()
    lib.confirmSettings(reopened.groups(named: "Colour"))
    guard lib.previousPhoto == nil, lib.copyGroups == [.exposure], !undo.canUndo else { throw Failure("Cancel Sync") }
    lib.beginSettings(.syncSettings)
    lib.selected.remove(sibling.id)
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.sheet == nil, !undo.canUndo else { throw Failure("Sync redirected to new targets") }
    lib.cancelPresentation()
    lib.selected.insert(sibling.id)
    var b = target.edits, c = sibling.edits
    b.tint = 12
    c.tint = 12
    c.warmth = 0
    try checkBatch({
        lib.beginSettings(.syncSettings)
        lib.confirmSettings(reopened.groups(named: "Colour"))
    }, expected: [source.edits, b, c])
    guard lib.copyGroups == [.whiteBalance], lib.sheet == nil else { throw Failure("Remember Sync choices") }
    undo.undo()
    // Immediate Sync reads the active photo and last confirmed selection of
    // fields, independent of both the clipboard and a cancelled picker.
    lib.current = sibling.id
    lib.beginSettings(.syncSettings)
    lib.cancelPresentation()
    var fromSibling = source.edits, second = target.edits
    fromSibling.warmth = 250
    fromSibling.tint = nil
    second.warmth = 250
    try checkBatch(lib.syncImmediately, expected: [fromSibling, second, sibling.edits])
    guard lib.sheet == nil, lib.copied?.groups == [.exposure] else { throw Failure("Immediate Sync clipboard") }
    undo.undo()
    lib.select(source)
    lib.selected = [source.id, target.id, sibling.id]
    try checkBatch(lib.syncImmediately, expected: [source.edits, b, c])
    lib.select(target)
    lib.selected.insert(sibling.id)
    b.exposure = 1
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    undo.undo()
    lib.autoSync = true
    c.exposure = 1
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    undo.undo()
    lib.autoSync = false
    lib.send(.grid)
    let gridEdits = lib.photos.map(\.edits)
    lib.syncImmediately()
    guard lib.photos.map(\.edits) == gridEdits else { throw Failure("Immediate Sync outside Develop") }
    try checkBatch(lib.paste, expected: [source.edits, b, c])
    lib.select(sibling)
    lib.select(source)
    lib.send(.develop)
    lib.select(source)
    guard lib.previousPhoto?.id == target.id else { throw Failure("Previous counted Grid or repeated views") }
    try checkBatch(lib.applyPrevious, expected: [b, b, c])
    lib.selected.insert(target.id)
    lib.beginSettings(.copySettings)
    lib.current = target.id
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.copied?.groups == [.exposure] else { throw Failure("Copy changed source") }
    lib.cancelPresentation()
    lib.select(source)
    lib.beginSettings(.copySettings)
    undo.undo()
    lib.confirmSettings([.crop])
    guard lib.error != nil, lib.copied?.groups == [.exposure] else { throw Failure("Copy accepted stale edits") }
}

@MainActor private func checkRelink(_ catalogue: Catalogue, root: URL) throws {
    let missing = root.appending(path: "missing.dng")
    let moved = root.appending(path: "renamed.dng").resolvingSymlinksInPath()
    let final = root.appending(path: "final.dng").resolvingSymlinksInPath()
    let data = Data("synthetic original".utf8)
    try data.write(to: moved)
    let master = try workspacePhoto(missing, bytes: data)
    let capture = master.capture
    var copy = master
    copy.virtualCopy = "proof"
    var duplicate = try workspacePhoto(root.appending(path: "second/missing.dng"), bytes: data)
    duplicate.rating = 2
    let other = try workspacePhoto(root.appending(path: "other.dng"), bytes: Data("other".utf8))
    try catalogue.save([master, copy, duplicate, other])
    let watched = duplicate.url.deletingLastPathComponent()
    try catalogue.saveTrackedFolders([watched])
    let library = try Library(catalogue: catalogue)
    let undo = UndoManager()
    library.undo = undo
    let initialSelection = library.selected
    library.newPhotos = [moved]
    library.reviewNewPhotos()
    let grid = ImportSelection()
    grid.review(library.reviewAdditions, folderCount: 1)
    guard library.sheet == .ingest, grid.selectedFiles == [moved] else { throw Failure("Review new photos") }
    library.cancelPresentation()
    library.locateFolder(watched)
    guard library.sheet == .findOriginals, library.locatingFolder == watched, !library.reviewingMoves else {
        throw Failure("Locate Folder opened the wrong review")
    }
    library.cancelPresentation()
    guard library.locatingFolder == nil, try catalogue.trackedFolders() == [watched] else {
        throw Failure("Cancelling Locate Folder changed the watch")
    }
    library.possibleMoves = [master]
    library.reviewMoves()
    guard library.sheet == .findOriginals, library.reviewingMoves, library.reviewAdditions.isEmpty else {
        throw Failure("Review possible moves")
    }
    library.cancelPresentation()
    guard !library.reviewingMoves, library.selected == initialSelection, !undo.canUndo else {
        throw Failure("Cancelled folder review changed the workspace")
    }
    library.showOriginalIssues([missing: .offline, other.url: .changed])
    library.scope = .unavailable
    guard library.unavailableCount == 3, library.visible.map(\.id) == [master.id, copy.id, other.id],
          library.issue(for: copy) == .offline, library.issue(for: duplicate) == nil, !undo.canUndo else {
        throw Failure("Unavailable filter lost family identity")
    }
    let before = [copy, other].map(library.revision)
    library.showOriginalIssues([missing: .offline])
    guard library.revision(for: copy) == before[0], library.revision(for: other) != before[1] else {
        throw Failure("Only a returning original should redraw its previews")
    }
    library.scope = .album("Set")
    library.select(copy, modifiers: .command)
    undo.groupsByEvent = false
    func edit(_ ids: Set<Photo.ID>, _ action: @escaping (inout Photo) -> Void) {
        undo.beginUndoGrouping()
        library.change(ids, action)
        undo.endUndoGrouping()
    }
    edit([other.id]) { $0.rating = 5 }
    edit([master.id, copy.id, duplicate.id]) { $0.albums.insert("Batch") }
    edit([master.id]) { TimeCorrection.shift(seconds: 60).apply(to: &$0) }
    edit([copy.id]) { $0.edits.exposure = 1 }
    library.scope = .unavailable
    let family = try catalogue.relink(copy, to: moved)
    library.applyRelinks([missing: family])
    guard library.unavailableCount == 0, library.scope == .all, undo.canUndo, library.selected == Set(family.map(\.id)),
          library.selection.count == 2, library.selection.allSatisfy({ $0.url == moved }),
          let active = library.active, active.virtualCopy == "proof", active.edits.exposure == 1,
          library.history(active.id) == [Edits()], library.history(copy.id) == nil else {
        throw Failure("Stale workspace after relink")
    }

    // A different row with identical bytes now occupies the master's first path.
    try data.write(to: missing)
    library.applyRelinks([duplicate.url: try catalogue.relink(duplicate, to: missing)])
    library.ordering = .rating
    undo.undo()
    guard undo.canRedo, library.active?.edits.exposure == 0 else { throw Failure("Undo after first move") }
    try FileManager.default.moveItem(at: moved, to: final)
    let wrong = root.appending(path: "wrong.dng")
    try Data("mismatched bytes".utf8).write(to: wrong)
    guard (try? catalogue.relink(active, to: wrong)) == nil, undo.canUndo, undo.canRedo else {
        throw Failure("Failed move changed the catalogue or history")
    }
    library.applyRelinks([moved: try catalogue.relink(active, to: final)])

    // Check both memory and SQLite after each operation. A stale snapshot can
    // otherwise appear to work until the next launch or recreate a missing row.
    func check(_ step: Int) throws {
        let batch = step >= 2
        for rows in [library.photos, try catalogue.load()] {
            guard library.error == nil, rows.map(\.url) == [final, final, missing, other.url],
                  rows.map(\.virtualCopy) == [nil, "proof", nil, nil],
                  rows.map(\.rating) == [0, 0, 2, step >= 1 ? 5 : 0],
                  rows.map({ $0.albums.contains("Batch") }) == [batch, batch, batch, false],
                  rows.map(\.displayCapture) == [step >= 3 ? "2026:04:20 05:13:09" : capture, capture, capture, capture],
                  rows.map(\.edits.exposure) == [0, step >= 4 ? 1 : 0, 0, 0],
                  library.current == rows[1].id, library.selected == [rows[0].id, rows[1].id]
            else { throw Failure("Relinked undo state at step \(step)") }
        }
    }
    try check(3)
    guard undo.canRedo else { throw Failure("Second move discarded pending redo") }
    undo.redo()
    try check(4)
    for step in (0..<4).reversed() { undo.undo(); try check(step) }
    guard !undo.canUndo else { throw Failure("Relink registered a path undo") }
    for step in 1...4 { undo.redo(); try check(step) }
    undo.undo()
    guard undo.canUndo, undo.canRedo else { throw Failure("Expected both histories before project switch") }

    // The batch transaction is exercised in FolderRecoveryChecks. Apply two
    // committed families together here with a virtual copy active and Redo pending.
    library.select(other, modifiers: .command)
    guard let proof = library.photos.first(where: { $0.virtualCopy == "proof" }) else {
        throw Failure("Missing proof before batch update")
    }
    library.current = proof.id
    let archive = root.appending(path: "archive.dng").resolvingSymlinksInPath()
    let extra = root.appending(path: "extra.dng").resolvingSymlinksInPath()
    try FileManager.default.moveItem(at: final, to: archive)
    try Data("other".utf8).write(to: extra)
    let history = library.history(proof.id)
    library.applyRelinks([final: try catalogue.relink(proof, to: archive),
                          other.url: try catalogue.relink(other, to: extra)])
    guard let activeCopy = library.active, activeCopy.url == archive, activeCopy.virtualCopy == "proof",
          library.selected == [PathKey(archive.path), activeCopy.id, PathKey(extra.path)],
          history != nil, library.history(activeCopy.id) == history, library.history(proof.id) == nil else {
        throw Failure("Batch recovery lost selection or Develop history")
    }
    undo.redo()
    guard library.active?.edits.exposure == 1,
          try catalogue.load().map(\.url) == [archive, archive, missing, extra] else {
        throw Failure("Batch Redo restored stale paths")
    }
    undo.undo()

    let home = root.appending(path: "isolated")
    let previous = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"]
    guard setenv("FLOWSTATE_HOME", home.path, 1) == 0 else { throw Failure("Cannot isolate project") }
    defer {
        if let previous { setenv("FLOWSTATE_HOME", previous, 1) }
        else { unsetenv("FLOWSTATE_HOME") }
    }
    let projects = Projects(library: library)
    library.scope = .folder(archive.deletingLastPathComponent().path)
    library.includeSubfolders = false
    projects.open(nil)
    guard let next = projects.library, next.photos.isEmpty, !undo.canUndo, !undo.canRedo else {
        throw Failure("Relink history escaped the project")
    }
    guard next.scope == .all, next.includeSubfolders, next.folderRows.isEmpty, next.selected.isEmpty else {
        throw Failure("Folder browser state escaped the project")
    }
}
