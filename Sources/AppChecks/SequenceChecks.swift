import AppKit
import CryptoKit
@testable import Flowstate
@testable import Grain
import SQLite3

// Imports and Finder moves survive Undo. Compare the editable state by original
// content and copy ID, then compare the whole ordered catalogue at each checkpoint.
private struct Version: Equatable {
    let digest: String
    let copy: String?
    let edits: Edits
    let rating: Int
    let flag: Flag
    let albums: Set<String>
    let snapshots: Data
    let stack: Photo.Stack?

    init(_ photo: Photo) throws {
        digest = photo.digest
        copy = photo.virtualCopy
        edits = photo.edits
        rating = photo.rating
        flag = photo.flag
        albums = photo.albums
        stack = photo.stack
        if let list = photo.snapshots {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            snapshots = try encoder.encode(list)
        } else { snapshots = Data() }
    }
}

private enum Action: CaseIterable {
    case rate, flag, edit, preset, sync, paste, version, snapshot, collection, undo, redo
    case add, copy, cancel, skip, number, replace, again, move, reopen, offline, stack
}

@MainActor func checkSequence(_ directory: URL, seed: UInt64, jpeg: Data) throws {
    print("Sequence seed \(seed)")
    var random = seed
    func pick(_ count: Int) -> Int {
        random = random &* 6364136223846793005 &+ 1442695040888963407
        return Int(random >> 32) % count
    }
    let fm = FileManager.default, root = directory.appending(path: "Sequence \(seed)")
    let drive = root.appending(path: "Drive"), card = root.appending(path: "Card")
    let copies = root.appending(path: "Copies"), output = root.appending(path: "Export")
    let trash = root.appending(path: "Trash"), project = root.appending(path: "Project")
    // A preview that is still being written can keep the last sequence's folder from being removed. Never start in one.
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    for folder in [drive, card, copies, output, trash] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: root) }
    let xmp = root.appending(path: "Bright.xmp")
    try Data("""
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="2"/>
        </r:RDF>
        """.utf8).write(to: xmp)
    guard let preset = Preset.discover(in: [xmp]).presets.first else { throw Failure("Missing preset") }
    var files = [URL: String](), photos = [Photo](), inputs = [URL]()
    for i in 0..<48 {
        let url = (i < 32 ? drive : card).appending(path: "\(i).jpg")
        let bytes = jpeg + [UInt8(i)]
        try bytes.write(to: url)
        var photo = try workspacePhoto(url, bytes: bytes, width: 24, height: 16)
        photo.albums = []
        files[url] = photo.digest
        if i < 32 { photos.append(photo) } else { inputs.append(url) }
    }
    photos.append(photos[0].copyVersion())
    do {
        let db = try Catalogue.fixture(at: project)
        try db.save(photos)
        try db.saveTrackedFolders([drive])
    }
    var lib = try Library(catalogue: Catalogue.fixture(at: project))
    lib.previousExport = nil
    defer { lib.previousExport = nil }
    let undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    var past = [[Version]](), future = [[Version]](), delivered = Set<String>()
    var existingCount = 0, written = [String?: Int]()
    func state() throws -> [Version] { try lib.photos.map(Version.init) }
    func travel(_ redo: Bool) throws {
        // Verification can replay the whole history without a single window event.
        if lib.catalogue.saves.paused { _ = try lib.catalogue.afterSaves() }
        let current = try state()
        if redo { undo.redo() } else { undo.undo() }
        let expected = redo ? future.popLast() : past.popLast()
        guard lib.error == nil, try state() == expected else { throw Failure(lib.error ?? (redo ? "Redo" : "Undo")) }
        if redo { past.append(current) } else { future.append(current) }
    }
    func hash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
    func contents(_ folder: URL) throws -> [URL] {
        // Enumeration can expand /var to /private/var. Keep the catalogue spelling.
        try fm.contentsOfDirectory(atPath: folder.path).map { folder.appending(path: $0) }
    }
    func verify() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let expected = try encoder.encode(lib.photos)
        guard try encoder.encode(lib.catalogue.savedPhotos()) == expected else { throw Failure("Unsaved changes") }
        let count = past.count
        while undo.canUndo { try travel(false) }
        guard past.isEmpty else { throw Failure("Missing Undo") }
        for _ in 0..<count { try travel(true) }
        guard undo.canRedo == !future.isEmpty else { throw Failure("Missing Redo") }
        _ = try lib.catalogue.afterSaves()
        let db = try Catalogue.fixture(at: project)
        guard try encoder.encode(db.savedPhotos()) == expected, try db.trackedFolders() == [drive],
              Set(lib.photos.map(\.id)).count == lib.photos.count,
              lib.photos.allSatisfy({ files[$0.url] == $0.digest }) else { throw Failure("Catalogue mismatch") }
        for (url, digest) in files where try hash(url) != digest { throw Failure("Original changed \(url.lastPathComponent)") }
        let found = try Set(contents(drive) + contents(card) + contents(copies)), beside = try contents(root), inside = try contents(project)
        guard found == Set(files.keys), beside.count == 7, inside.count == 2 else {
            let photos = found.symmetricDifference(files.keys)
            throw Failure("Missing or unexpected files: \((photos + beside + inside).map(\.lastPathComponent).sorted())")
        }
        var connection: OpaquePointer?, rows: OpaquePointer?
        defer { sqlite3_finalize(rows); sqlite3_close(connection) }
        let query = "SELECT json_extract(p.value,'$.filename') || hex(x.fingerprint) FROM exports x JOIN export_values p ON x.photo=p.id"
        guard sqlite3_open_v2(project.appending(path: "Shoot.flowstate").path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(connection, query, -1, &rows, nil) == SQLITE_OK else { throw Failure("Cannot read receipts") }
        var code = sqlite3_step(rows), countRows = 0
        while code == SQLITE_ROW {
            guard let text = sqlite3_column_text(rows, 0), delivered.contains(String(cString: text)) else { throw Failure("False receipt") }
            countRows += 1
            code = sqlite3_step(rows)
        }
        // Undoing creation removes the copy's receipts but keeps its exported files.
        let present = Set(lib.photos.map(\.virtualCopy))
        let expectedCount = written.filter { present.contains($0.key) }.values.reduce(0, +)
        guard code == SQLITE_DONE, countRows == expectedCount else {
            throw Failure("Incomplete receipts")
        }
    }
    // The seed alone does not repeat a failure that depends on timing, so say what ran before it.
    var history = [String]()
    do {
        for step in 1...40 {
            if lib.catalogue.saves.paused { _ = try lib.catalogue.afterSaves() }
            let before = try state()
            // Nobody can choose a photo that a closed stack hides.
            let all = Array(lib.visible)
            let images = all.filter { !$0.isRaw }
            var action = Action.allCases[pick(Action.allCases.count)]
            let candidates = [Action.rate, .flag, .version, .snapshot, .collection, .move].contains(action) ? all : images
            let photo = candidates[pick(candidates.count)]
            lib.select(photo)
            if !lib.develop { lib.send(.develop) }
            lib.autoSync = false
            let others = images.filter { $0.id != photo.id }
            let other = others[pick(others.count)]
            if action == .undo && past.isEmpty || action == .redo && future.isEmpty { action = Action.allCases[pick(7)] }
            if action == .again && lib.previousExport == nil { action = .skip }
            // A manually opened empty group adds an Undo step that normal event grouping never creates.
            if (action == .paste && photo.edits.exposure == other.edits.exposure) || (action == .preset && photo.edits.exposure == 2) { action = .edit }
            if inputs.isEmpty && [Action.add, .copy, .cancel].contains(action) { action = .rate }
            history.append("\(action)")
            let context = "Step \(step), \(action)"
            func finish() throws {
                try waitFor("\(context) did not finish") { lib.job == nil }
                lib.stopMonitoring()
                if let error = lib.error { throw Failure(error) }
            }
            switch action {
            case .rate, .flag, .edit, .preset, .sync, .paste, .version, .snapshot, .collection:
                undo.beginUndoGrouping()
                var targets: Set<Photo.ID> = [photo.id]
                switch action {
                case .rate: lib.mark { $0.rating = ($0.rating + 1) % 6 }
                case .flag: lib.mark { $0.flag = $0.flag == .pick ? .reject : .pick }
                case .edit, .sync:
                    if action == .sync {
                        targets.insert(other.id)
                        lib.selected = targets
                        lib.autoSync = true
                    }
                    var edits = photo.edits
                    edits.exposure = edits.exposure > 1 ? -1 : edits.exposure + 0.5
                    lib.commit(photo, edits)
                case .preset: lib.apply(preset)
                case .paste:
                    lib.beginSettings(.copySettings)
                    lib.confirmSettings([.exposure])
                    lib.select(other)
                    targets = [other.id]
                    lib.paste()
                case .version: lib.createCopy()
                case .snapshot: lib.beginSnapshot(); lib.saveSnapshot("Step \(step)")
                default: lib.change { $0.albums = $0.albums.isEmpty ? ["Batch"] : [] }
                }
                undo.endUndoGrouping()
                let after = try state()
                for i in before.indices where !targets.contains(lib.photos[i].id) && after[i] != before[i] {
                    throw Failure("Wrong target")
                }
                if action == .version {
                    guard let copy = lib.active, copy.virtualCopy != nil, copy.digest == photo.digest,
                          copy.edits == photo.edits, after.count == before.count + 1 else { throw Failure("Copy lost edits") }
                } else if action == .snapshot {
                    guard let saved = lib.active?.snapshots?.last, saved.edits == photo.edits,
                          saved.name == "Step \(step)" else { throw Failure("Snapshot lost edits") }
                } else if action == .sync || action == .paste {
                    let expected = action == .sync ? lib.active?.edits.exposure : photo.edits.exposure
                    guard lib.photos.first(where: { $0.id == other.id })?.edits.exposure == expected else { throw Failure("Missed target") }
                }
                guard before != after else { throw Failure("No change after \(action)") }
                past.append(before)
                future.removeAll()
            case .undo, .redo:
                try travel(action == .redo)
            case .stack:
                undo.beginUndoGrouping()
                if let stack = lib.activeStack {
                    if stack.number > 1 && pick(3) > 0 { lib.send(.promote) } else { lib.send(.unstack) }
                } else if photo.virtualCopy == nil {
                    let loose = all.filter { $0.virtualCopy == nil && $0.id != photo.id && lib.stack($0.id) == nil }
                    lib.selected = Set([photo.id] + (0..<3).map { _ in loose[pick(loose.count)].id })
                    lib.send(.stack)
                } else { lib.mark { $0.rating = ($0.rating + 1) % 6 } }
                undo.endUndoGrouping()
                guard try state() != before else { throw Failure("No change") }
                past.append(before)
                future.removeAll()
                if lib.activeStack != nil, pick(2) > 0 { lib.send(.toggleStack) }
            case .add, .copy, .cancel:
                let source = inputs.removeLast()
                let destination = action == .add ? nil : copies
                let url = destination?.appending(path: source.lastPathComponent) ?? source
                lib.ingest([source], destination: destination, photographer: "")
                if action == .cancel {
                    // Before, during or after the copy.
                    if pick(4) > 0 { try waitFor("\(context) did not start") { lib.job == nil || lib.status.hasPrefix("Copying") } }
                    for _ in 0..<pick(4) { try nextTurn("\(context) did not go on") }
                    lib.job?.cancel()
                    try waitFor("\(context) did not stop") { lib.job == nil }
                    lib.error = nil
                }
                try finish()
                if action == .cancel, lib.photos.count == before.count {
                    // A finished copy stays and is used the next time.
                    if fm.fileExists(atPath: url.path) { files[url] = files[source] }
                    inputs.append(source)
                } else {
                    files[url] = files[source]
                    guard let added = lib.photos.last, added.url == url else { throw Failure("Import") }
                    for i in past.indices { past[i].append(try Version(added)) }
                    for i in future.indices { future[i].append(try Version(added)) }
                }
            case .skip, .number, .replace, .again:
                if action == .again {
                    lib.exportAgain()
                    try finish()
                    // Repeat must ask afresh. Decline it so only the injected Trash can ever run.
                    if lib.replacement != nil { lib.cancelPresentation() }
                } else {
                    var options = ExportOptions()
                    options.conflict = action == .replace ? .replace : action == .number ? .number : .skip
                    var selection = [photo]
                    if photo.virtualCopy == nil, let raw = all.first(where: {
                        $0.isRaw && $0.virtualCopy == nil && $0.url.deletingPathExtension() == photo.url.deletingPathExtension()
                    }) {
                        selection.append(raw)
                        options.format = .both
                    }
                    guard let name = try options.plan(selection).first?.filenames.first else { throw Failure("Missing export name") }
                    let existing = output.appending(path: name)
                    if pick(3) != 0 && !fm.fileExists(atPath: existing.path) {
                        try jpeg.write(to: existing)
                        existingCount += 1
                    }
                    var result: Result<DeliveryBatch, Error>?
                    let library = lib
                    Task { [selection, options] in
                        do {
                            result = .success(try await library.worker.prepareExport(selection, catalogue: library.photos,
                                folder: output, options: options) { file in
                                    try FileManager.default.moveItem(at: file, to: trash.appending(path: UUID().uuidString))
                                })
                        } catch { result = .failure(error) }
                    }
                    try waitFor("\(context) did not prepare the export") { result != nil }
                    guard let result else { throw Failure("Export preparation") }
                    lib.export(try result.get())
                    let previous = try lib.replacement?.replacements.map { try hash(output.appending(path: $0)) } ?? []
                    if lib.replacement != nil { lib.confirmReplacement() }
                    try finish()
                    if !previous.isEmpty {
                        let saved = try contents(trash).map(hash)
                        guard previous.allSatisfy(saved.contains) else { throw Failure("Lost previous export") }
                    }
                }
                guard lib.exportSummary?.groups.isEmpty != false else { throw Failure("Export failed") }
                if lib.exportSummary != nil { lib.cancelPresentation() }
                let exported = try contents(output)
                let total = try exported.count + contents(trash).count
                written[photo.virtualCopy, default: 0] += total - existingCount
                existingCount = total
                for file in exported {
                    guard ["jpg", "dng"].contains(file.pathExtension) else { throw Failure("Leftover export") }
                    delivered.insert(file.lastPathComponent + (try hash(file)).uppercased())
                }
            case .move:
                let next = photo.url.deletingLastPathComponent().appending(path: "Moved-\(step).\(photo.url.pathExtension)")
                try fm.moveItem(at: photo.url, to: next)
                files[next] = files.removeValue(forKey: photo.url)
                lib.applyRelinks([photo.url: try lib.catalogue.relinkForCheck(photo, to: next)])
            case .offline:
                let offline = root.appending(path: "Offline")
                try fm.moveItem(at: drive, to: offline)
                let missing = lib.photos.filter { $0.url.deletingLastPathComponent().path == drive.path }
                func scan() throws {
                    lib.startMonitoring()
                    try waitFor("\(context) did not check the originals") { !lib.checkingOriginals }
                    lib.stopMonitoring()
                }
                try scan()
                guard lib.unavailableCount == missing.count else { throw Failure("Offline copies") }
                try fm.moveItem(at: offline, to: drive)
                try scan()
                guard lib.unavailableCount == 0 else { throw Failure("Drive did not return") }
            case .reopen:
                try verify()
                undo.removeAllActions()
                past.removeAll()
                future.removeAll()
                lib = try Library(catalogue: Catalogue.fixture(at: project))
                lib.undo = undo
                guard try state() == before else { throw Failure("Reopen") }
            }
            if let message = lib.error { throw Failure(message) }
            // What nobody sees must not be selected, or the next action would reach it.
            guard lib.selected.union([lib.current].compactMap { $0 }).allSatisfy({ lib.visibleIndex($0) != nil }) else { throw Failure("A hidden photo is selected") }
            if step % 10 == 0 { try verify() }
        }
    } catch {
        throw Failure("Sequence seed \(seed) after \(history.count) steps (\(history.joined(separator: ", "))): \(error.localizedDescription)")
    }
}
