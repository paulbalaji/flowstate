import AppKit
@testable import Flowstate
import Grain
import GrainZig

// Add, Copy, Export, previews and a change of project in every order, while someone goes on editing.
// The place on screen can be taken for any time, so everything that waits for the photo budget waits there.
// AppChecks orders COUNT SEED

enum OrderStep: CaseIterable {
    case add, add2, copy, export, export2, exportAgain, stop, abandon
    case hold, release, release2, pressure, calm, sleep, wake, wake2
    case edit, edit2, edit3, rate, flag, collection, undo, undo2, redo, choose, choose2, all, version, remove, trial, thumbnails
    case wait, wait2, wait3, wait4, close
}

private struct Broken: Error { let rule, detail: String }

@MainActor private final class OrderRun {
    struct Look: Equatable { let rating: Int, flag: Flag, albums: Set<String>, exposure: Double, contrast: Double }
    let root: URL, project: URL, other: URL, output: URL, copies: URL, preset: Preset
    var lib: Library
    let projects: Projects
    let undo = UndoManager()
    var incoming: [URL]
    var held: (@Sendable () -> Void)?
    var drawing = [Task<Void, Never>]()
    var asleep: URL?, stopped = false
    var log = [String]()
    static var added = 0, exported = 0

    init(_ root: URL, jpeg: Data, preset: Preset) throws {
        self.root = root
        self.preset = preset
        project = root.appending(path: "Project")
        other = root.appending(path: "Other")
        output = root.appending(path: "Export")
        copies = root.appending(path: "Copies")
        for folder in [output, copies, root.appending(path: "Card")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var photos = [Photo]()
        incoming = []
        for i in 0..<16 {
            let url = root.appending(path: i < 3 ? "\(i).jpg" : "Card/\(i).jpg"), bytes = jpeg + [UInt8(i)]
            try bytes.write(to: url)
            if i < 3 { photos.append(try workspacePhoto(url, bytes: bytes, width: 480, height: 320)) } else { incoming.append(url) }
        }
        do { try Catalogue.fixture(at: project).save(photos) }
        do { try Catalogue.fixture(at: other).save([photos[2]]) }
        lib = try Library(catalogue: Catalogue.fixture(at: project))
        projects = Projects(library: lib)
        lib.previousExport = nil
        lib.undo = undo
        lib.select(lib.photos[0])
        lib.send(.develop)
        turn()
    }

    /// As a key does it.
    private func press(_ key: WorkspaceShortcut) { if !lib.send(key) { _ = lib.cull(key) } }

    func turn(_ seconds: Double = 0.003) {
        let end = Date(timeIntervalSinceNow: seconds)
        repeat { RunLoop.main.run(mode: .default, before: min(end, Date(timeIntervalSinceNow: 0.002))) } while Date() < end
        Watchdog.shared.moved()
    }

    func looks() -> [String: Look] {
        Dictionary(lib.photos.map { ($0.id.value, Look(rating: $0.rating, flag: $0.flag, albums: $0.albums, exposure: $0.edits.exposure, contrast: $0.edits.contrast)) }) { first, _ in first }
    }

    /// Time passes, and nothing that goes on by itself may change what someone did.
    func pass(_ seconds: Double) throws {
        let before = looks()
        turn(seconds)
        let after = looks()
        for (id, look) in before {
            guard let now = after[id] else {
                // A stopped Add takes back the photos that nobody touched.
                guard look == Look(rating: 0, flag: .none, albums: [], exposure: 0, contrast: 1) else { throw Broken(rule: "an edited photo went away by itself", detail: name(id)) }
                continue
            }
            guard now == look else { throw Broken(rule: "work in the background changed a photo", detail: "\(name(id)) \(look) became \(now)") }
        }
    }

    private func name(_ id: String) -> String { String(id.suffix(24)) }

    /// Waits as long as anything moves. Only turns of this loop count, because the whole process can be paused.
    func until(_ what: String, _ ready: () -> Bool) throws {
        var idle = 0, last = ""
        while !ready() {
            try pass(0.005)
            let now = "\(lib.status) \(lib.photos.count) \(lib.photos.count { $0.needsDetails }) \(String(describing: lib.unfinished))"
            idle = now == last ? idle + 1 : 0
            last = now
            guard idle < 2000 else {
                if let file = ProcessInfo.processInfo.environment["SAMPLE"] {
                    let sample = Process()
                    sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                    sample.arguments = ["\(getpid())", "1", "-file", file]
                    try sample.run()
                    sample.waitUntilExit()
                }
                throw Broken(rule: "\(what) stands still for 10 s", detail: lib.status)
            }
        }
    }

    /// The next photo to be added sits on a drive that does not answer.
    func sleepDrive() throws {
        guard asleep == nil, let file = incoming.last else { return }
        let aside = file.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: file, to: aside)
        guard mkfifo(file.path, 0o600) == 0 else { throw Failure("No silent drive") }
        (asleep, stopped) = (file, true)
    }

    /// Whatever still waits for the drive gets an error, and the photo is back.
    func wakeDrive() throws {
        guard let file = asleep else { return }
        asleep = nil
        let end = Darwin.open(file.path, O_RDWR | O_NONBLOCK)
        guard end >= 0, rename(file.appendingPathExtension("aside").path, file.path) == 0 else { throw Failure("The drive does not wake") }
        usleep(20_000)
        close(end)
    }

    func dismiss() {
        if lib.error != nil { lib.cancelPresentation() }
        if lib.replacement != nil { lib.cancelPresentation() }
        if lib.exportSummary != nil, lib.sheet == nil { lib.cancelPresentation() }
        if lib.sheet != nil { lib.sheet = nil }
    }

    func prepare(_ photos: [Photo]) {
        let library = lib, output = output
        drawing.append(Task {
            guard let batch = try? await library.worker.prepareExport(photos, catalogue: library.photos, folder: output, options: ExportOptions(), trash: { try FileManager.default.removeItem(at: $0) }) else { return }
            library.export(batch)
        })
    }

    func step(_ kind: OrderStep, _ n: [UInt32]) throws {
        log.append("\(kind)")
        switch kind {
        case .add, .add2, .copy:
            guard lib.job == nil, !incoming.isEmpty else { break }
            let files = Array(incoming.suffix(1 + Int(n[0] % 5)))
            incoming.removeLast(files.count)
            lib.ingest(files, destination: kind == .copy ? copies : nil, photographer: n[1] % 2 == 0 ? "" : "A")
        case .export, .export2:
            let photos = lib.selection.filter { !$0.needsDetails }
            if lib.job == nil, !photos.isEmpty { prepare(photos) }
        case .exportAgain: lib.exportAgain()
        case .stop: if lib.job != nil { stopped = true; lib.stopJob() }
        case .abandon: if lib.job != nil { stopped = true; lib.abandonJob() }
        case .hold:
            guard held == nil, let photo = lib.photos.first else { break }
            var got: (@Sendable () -> Void)?
            let viewer = lib.viewer
            Task { got = await viewer.startPhoto(photo, .screen) }
            try until("the photo on screen") { got != nil }
            held = got
        case .release, .release2: held?(); held = nil
        case .pressure: PhotoBudget.memoryPressure(true)
        case .calm: PhotoBudget.memoryPressure(false)
        case .sleep: try sleepDrive()
        case .wake, .wake2: try wakeDrive()
        case .edit, .edit2, .edit3:
            guard lib.develop, let photo = lib.active else { break }
            var edits = photo.edits
            if n[0] % 2 == 0 { edits.exposure = Double(n[1] % 9) / 2 - 2 } else { edits.contrast = 1 + Double(n[1] % 9) / 20 }
            lib.commit(photo, edits)
            if lib.error == nil, lib.status.hasPrefix("Skipped") == false, let now = lib.active, now.id == photo.id, now.edits.exposure != edits.exposure || now.edits.contrast != edits.contrast {
                throw Broken(rule: "an edit vanished without a message", detail: lib.status)
            }
        case .rate: press(.rate(Int(n[0] % 6), advance: n[1] % 3 == 0))
        case .flag: press(.flag(n[0] % 2 == 0 ? .pick : .reject, advance: n[1] % 3 == 0))
        case .collection: lib.change { $0.albums.formSymmetricDifference(["Set"]) }
        case .undo, .undo2: if undo.canUndo { undo.undo() }
        case .redo: if undo.canRedo { undo.redo() }
        case .choose, .choose2: if !lib.visible.isEmpty { lib.select(lib.visible[Int(n[0]) % lib.visible.count]) }
        case .all: lib.selectAll()
        case .version: lib.createCopy()
        case .remove:
            guard lib.photos.count > 2, lib.job == nil else { break }
            lib.askToRemove()
            if lib.sheet == .removePhoto { lib.confirmRemoval() }
        case .trial:
            lib.tryPreset(preset)
            guard let session = lib.presetTrial else { break }
            let limit = Date(timeIntervalSinceNow: 0.05)
            while !session.summary.can_apply, Date() < limit { turn() }
            lib.applyTrial()
            if lib.presetTrial != nil { lib.cancelPresentation() }
        case .thumbnails:
            let viewer = lib.viewer
            for photo in lib.photos.prefix(6) {
                let task = Task { _ = try? await viewer.thumbnail(photo) }
                drawing.append(task)
                if n[0] % 3 == 0 { task.cancel() }
            }
        case .wait, .wait2, .wait3, .wait4: try pass(Double(n[0] % 40) / 1000)
        case .close:
            // This project again, or another one in between. Whatever the old one still draws goes on meanwhile.
            let before = looks()
            for place in n[1] % 2 == 0 ? [project] : [other, project] {
                projects.open(place.appending(path: "Shoot.flowstate"))
                try until("a change of project") { !projects.opening }
                guard let next = projects.library, next !== lib else {
                    if place == project, n[1] % 2 == 1, lib.catalogue.file.path.contains("Other") { throw Broken(rule: "the way back to a project is closed", detail: projects.message ?? lib.error ?? "") }
                    break
                }
                lib = next
                lib.undo = undo
                undo.removeAllActions()
                if place == other { turn(Double(n[0] % 20) / 1000) }
                lib.select(lib.photos[0])
                lib.send(.develop)
            }
            if looks() != before { throw Broken(rule: "a restart shows something else", detail: "\(before.count) and \(looks().count) photos") }
        }
        turn()
        dismiss()
        try compare("\(kind)")
    }

    /// Photos that Add has not finished stay out of the project unless someone edited them.
    private func compare(_ step: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func rows(_ photos: [Photo]) throws -> [String: Data] {
            Dictionary(try photos.filter { !$0.needsDetails }.map {
                var plain = $0
                plain.albums = []
                return ($0.id.value, try encoder.encode(plain) + Data($0.albums.sorted().joined().utf8))
            }) { first, _ in first }
        }
        let shown = try rows(lib.photos), saved = try rows(Catalogue.fixture(at: project).load())
        guard shown == saved else {
            let odd = Set(shown.keys).union(saved.keys).filter { shown[$0] != saved[$0] }
            throw Broken(rule: "what is saved is not what is shown", detail: "\(step) \(odd.map { "\(name($0)) shown \(shown[$0] != nil) saved \(saved[$0] != nil)" }.sorted())")
        }
    }

    func finish() throws {
        try wakeDrive()
        held?(); held = nil
        PhotoBudget.memoryPressure(false)
        try until("the work") { lib.job == nil }
        dismiss()
        var drawn = false
        let tasks = drawing
        Task { for task in tasks { await task.value }; drawn = true }
        try until("a picture or an export") { drawn }
        try until("the export") { lib.job == nil }
        dismiss()
        // Every place is free again, also after whatever was cancelled.
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        var free = false
        let viewer = lib.viewer, photo = lib.photos[0]
        Task { (await viewer.startPhoto(photo, .batch))(); free = true }
        try until("the photo budget") { free }
        try compare("the end")
        if !stopped, lib.photos.contains(where: \.needsDetails) { throw Broken(rule: "a photo stays unfinished", detail: lib.status) }
        while undo.canRedo, lib.error == nil { undo.redo(); turn() }
        if let error = lib.error { throw Broken(rule: "Redo fails", detail: error) }
        Self.added += lib.photos.count { !$0.needsDetails && Int($0.url.deletingPathExtension().lastPathComponent) ?? 0 > 2 }
        Self.exported += try FileManager.default.contentsOfDirectory(atPath: output.path).count
        let end = looks()
        var count = 0
        while undo.canUndo, count < 300 { undo.undo(); turn(); count += 1; if let error = lib.error { throw Broken(rule: "Undo fails", detail: error) } }
        let neutral = Look(rating: 0, flag: .none, albums: [], exposure: 0, contrast: 1)
        if undone { for (id, look) in looks() where look.exposure != neutral.exposure || look.contrast != 1 || look.rating != 0 || look.flag != .none {
            throw Broken(rule: "Undo to the start leaves an edit", detail: "\(name(id)) \(look)")
        } }
        try compare("Undo")
        while undo.canRedo, count > -300 { undo.redo(); turn(); count -= 1; if let error = lib.error { throw Broken(rule: "Redo fails", detail: error) } }
        guard looks() == end else { throw Broken(rule: "Redo to the end is not the end", detail: "\(end.count) and \(looks().count) photos") }
        try compare("Redo")
    }
    var undone: Bool { !log.contains("close") && !log.contains("trial") }
}

@MainActor func runOrderSequences(count: Int, seed first: UInt64, length: Int = 24) throws -> Int {
    let root = FileManager.default.temporaryDirectory.appending(path: "orders-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 320, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else { throw Failure("No JPEG") }
    let xmp = root.appending(path: "Bright.xmp")
    try Data("<r:RDF xmlns:r=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><r:Description xmlns:c=\"http://ns.adobe.com/camera-raw-settings/1.0/\" c:Exposure2012=\"2\"/></r:RDF>".utf8).write(to: xmp)
    guard let preset = Preset.discover(in: [xmp]).presets.first else { throw Failure("Missing preset") }
    func run(_ steps: [(OrderStep, [UInt32])]) throws -> Broken? {
        let place = root.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: place) }
        let run = try OrderRun(place, jpeg: jpeg, preset: preset)
        defer {
            try? run.wakeDrive()
            run.held?()
            run.held = nil
            PhotoBudget.memoryPressure(false)
            run.lib.abandonJob()
            run.undo.removeAllActions()
        }
        do {
            for (kind, n) in steps { try run.step(kind, n) }
            try run.finish()
        } catch let broken as Broken { return broken }
        return nil
    }
    // Steps as a find prints them, COUNT times.
    if let file = ProcessInfo.processInfo.environment["REPLAY"] {
        let steps = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n").compactMap { line -> (OrderStep, [UInt32])? in
            let words = line.split(whereSeparator: { " [],".contains($0) })
            guard let kind = OrderStep.allCases.first(where: { "\($0)" == words[0] }) else { return nil }
            return (kind, words.dropFirst().compactMap { UInt32($0) })
        }
        var failed = 0
        for _ in 0..<max(1, count) { if let found = try run(steps) { failed += 1; print("\(found.rule) · \(found.detail)") } }
        print("\(steps.count) steps, \(failed) of \(max(1, count)) failed")
        return failed
    }
    let start = ContinuousClock.now
    var rules = [String: Int]()
    for seed in first..<first + UInt64(count) {
        if seed > first, (seed - first) % 100 == 0 { print("\(seed - first) so far, \(rules.values.reduce(0, +)) failed") }
        var random = seed &* 0x9E3779B97F4A7C15
        func pick() -> UInt32 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return UInt32(truncatingIfNeeded: random >> 32)
        }
        var steps = (0..<length).map { _ in (OrderStep.allCases[Int(pick()) % OrderStep.allCases.count], [pick(), pick()]) }
        guard var found = try run(steps) else { continue }
        rules[found.rule, default: 0] += 1
        guard rules[found.rule] == 1 else { continue }
        // Timing decides here, so a shorter one has to fail in one of three tries.
        var size = steps.count / 2
        while size > 0 {
            var i = 0
            while i + size <= steps.count {
                var fewer = steps
                fewer.removeSubrange(i..<i + size)
                var again: Broken?
                for _ in 0..<3 where again == nil { if let next = try run(fewer), next.rule == found.rule { again = next } }
                if let again { (steps, found) = (fewer, again) } else { i += size }
            }
            size /= 2
        }
        var repeats = 0
        for _ in 0..<5 { if try run(steps)?.rule == found.rule { repeats += 1 } }
        print("FOUND seed \(seed) · \(found.rule) · \(found.detail) · again \(repeats) of 5")
        for (kind, n) in steps { print("  \(kind) \(n)") }
        fflush(stdout)
    }
    print("\(count) orders of \(length) steps in \(start.duration(to: .now)), \(rules.values.reduce(0, +)) failed, rules \(rules), \(OrderRun.added) photos added, \(OrderRun.exported) exported")
    return rules.count
}
