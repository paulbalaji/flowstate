import Foundation
@testable import Grain
import os

extension Checks {
    // Run alone. Another photo arriving or leaving would also wake the queue.
    @MainActor static func photoBudgetWakeCheck() async throws {
        let finish = await PhotoBudget.start(.export, bytes: 1, memory: 8 << 30)
        PhotoBudget.drew(ObjectIdentifier(Self.self), interactive: true, since: .now() - .milliseconds(26))
        finish()
        var started = false
        let next = Task {
            let release = await PhotoBudget.start(.export, bytes: 1, memory: 8 << 30)
            started = !Task.isCancelled
            release()
        }
        for _ in 0..<400 where !started { try await Task.sleep(for: .milliseconds(5)) }
        next.cancel()
        await next.value
        try expect(started, "the end of the draw pause wakes an export without another queue change")
    }

    @MainActor static func photoBudgetChecks(_ viewer: Imaging, photo: Photo) async throws {
        let large = 16_296 * 10_856
        try PhotoBudget.checkSensor(large, memory: 48 << 30)
        try PhotoBudget.checkSensor(large, memory: 16 << 30)
        let accepted: Void? = try? PhotoBudget.checkSensor(large, memory: 8 << 30)
        try expect(accepted == nil, "reject a large mosaic before allocating the sensor planes")
        let sites = 20_000 * 15_500
        for gib: UInt64 in [24, 32] {
            let memory = gib << 30
            let before: Void? = try? PhotoBudget.checkSensor(sites, memory: memory)
            let after: Void? = try? Imaging.checkMemory(20_000, 15_500, memory: memory)
            try expect((before == nil) == (after == nil) && (before == nil) == (gib == 24),
                       "Import must agree with Develop on a 310 MP DNG at \(gib) GiB")
        }
        try await largeImportCheck()
        // Pressure leaves exactly one slot. Hold it until the visible
        // request has started, then hold the visible request alone.
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        let finish = await viewer.startPhoto(photo, .export)
        var screen: PhotoBudget.Turn?
        let visible = Task { screen = await viewer.startPhoto(photo, .screen) }
        let deadline = ContinuousClock.now + .seconds(2)
        while screen == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let immediate = screen != nil
        finish()
        await visible.value
        defer { screen?() }
        try expect(immediate, "the on-screen photo starts even when export owns the last slot")
        var started = false, returned = false
        let batch = Task {
            let release = await viewer.startPhoto(photo, .export)
            defer { release() }
            started = !Task.isCancelled
            returned = true
        }
        try await Task.sleep(for: .milliseconds(30))
        batch.cancel()
        let end = ContinuousClock.now + .seconds(2)
        while !returned, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try expect(!started && returned, "a queued export waits for the screen and leaves promptly on cancellation")
        screen?()
        screen = nil
        PhotoBudget.memoryPressure(false)
        try orderChecks(viewer)
    }

    /// One place even after the draw pause. Every photo occupies it for 250 ms.
    private static func orderChecks(_ viewer: Imaging) throws {
        let limit = PhotoBudget.limit(8 << 30)
        // First request, draw duration, redraw interval (nil returns to Grid after one tile), time between starts (ms), tiles before each other start.
        let cases: [(Int, Int, Int?, Int, [Int])] = [
            (0, 25, 100, 250, [1, 1, 1, 1, 1]),
            (0, 30, 100, 700, [1, 1, 1, 1, 1]), // Slow draws cost one place, even when that takes 700 ms.
            (0, 25, 250, 250, [1, 1, 1, 1, 1]), // The pause expires while the tile runs.
            (220, 25, 250, 250, [1, 1, 1, 1, 1]), // A new queue between draws.
            (0, 25, 0, 250, [1, 1, 16, 16, 16]), // Still scrolling a second after the edit.
            (749, 25, 0, 250, [1, 16, 16, 16, 16]), // The first export starts at 999 ms.
            (1000, 25, 0, 250, [16, 16, 16, 16, 16]),
            (0, 25, nil, 250, [17, 16, 16, 16, 16]),
            (220, 25, nil, 250, [17, 16, 16, 16, 16]),
        ]
        for (age, frame, redraw, interval, tiles) in cases {
            var queue = PhotoBudget()
            func at(_ ms: Int) -> DispatchTime { DispatchTime(uptimeNanoseconds: 5_000_000_000) + .milliseconds(ms) }
            func draw(_ ms: Int) {
                _ = queue.drew(ObjectIdentifier(viewer), interactive: true, since: at(ms - frame), at: at(ms))
            }
            func ask(_ work: PhotoBudget.Work) {
                let id = UUID()
                queue.waiting.append(.init(id: id, ticket: id, work: work, bytes: limit, memory: 8 << 30, turn: { _ in }))
            }
            draw(0)
            if age >= 200 { _ = queue.admit(at: at(200)) }
            let others: [PhotoBudget.Work] = [.export, .export, .export, .preview, .importing]
            for work in others { ask(work) }
            ask(.grid)
            var now = age
            for (other, count) in zip(others, tiles) {
                for expected in Array(repeating: PhotoBudget.Work.grid, count: count) + [other] {
                    let start = queue.admit(at: at(now))
                    guard start.ready.map(\.work) == [expected] else {
                        throw Failure("FAIL queue at \(age) ms, redraw \(String(describing: redraw)), expected \(expected) at \(now) ms, got \(start.ready.map(\.work))")
                    }
                    if interval == 700, start.wake != at(now + 700) { throw Failure("FAIL slow draw wake") }
                    if expected == .grid { ask(.grid) }
                    if redraw == nil, now == age { queue.returnToGrid(viewer) }
                    for elapsed in 1...interval {
                        let time = now + elapsed
                        if elapsed == 250 { queue.release(start.ready[0].id, finishing: true) }
                        if elapsed == 200 || elapsed == interval - 1 {
                            guard queue.admit(at: at(time)).ready.isEmpty else { throw Failure("FAIL early start at \(time) ms") }
                        }
                        if let redraw, redraw > 0, (time - age).isMultiple(of: redraw) { draw(time) }
                    }
                    now += interval
                }
            }
        }
        print("PASS Grid leaves room for exports during and after edits")
    }

    @MainActor static func savedTileOrder(_ photo: Photo, quick: Imaging.Preview, in folder: URL, writer: Imaging) async throws {
        let app = Imaging(previews: folder, alone: { true })
        var previous = photo
        previous.edits.exposure += 0.25
        guard let file = try app.file(app.gridKey(photo)), let old = try app.file(app.gridKey(previous)) else {
            throw Failure("Missing tile names")
        }
        // Grid missed the file. The filmstrip finishes its save before Grid gets a turn.
        let bytes = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        let screen = await app.startPhoto(photo, .screen)
        defer { screen() }
        let late = Task { try await app.thumbnail(photo) }
        for _ in 0..<500 where PhotoBudget.counts.waiting == 0 { try await Task.sleep(for: .milliseconds(2)) }
        let waiting = PhotoBudget.counts.waiting == 1
        try bytes.write(to: file)
        screen()
        let shown = try await late.value
        try expect(waiting && shown.settled, "Grid finds the filmstrip's finished picture after admission")
        await app.tilesSaved()
        try expect(try Data(contentsOf: file) == bytes, "a late Grid read never recompresses the filmstrip's JPEG")

        // A new edit hits memory while the old Fit is still queued.
        let hold = await app.startPhoto(photo, .screen)
        defer { hold() }
        let slow = Task { try await app.settledThumbnail(previous, after: quick) }
        for _ in 0..<500 where PhotoBudget.counts.waiting == 0 { try await Task.sleep(for: .milliseconds(2)) }
        let blocked = PhotoBudget.counts.waiting == 1
        let current = try await app.thumbnail(photo)
        hold()
        let finished = try await slow.value
        await app.tilesSaved()
        let kept = try Data(contentsOf: file)
        try expect(blocked && current.settled && finished?.settled == true && kept == bytes && !FileManager.default.fileExists(atPath: old.path),
                   "an older edit finishing last cannot replace the current tile")

        // After a trim and another edit, only memory can restore the first JPEG offline.
        await writer.trimCaches(keeping: nil)
        try expect(try await writer.thumbnail(photo).finish == .saved, "Grid reads the saved picture after a trim")
        let tile = try await writer.thumbnail(previous)
        if !tile.settled { _ = try await writer.settledThumbnail(previous, after: tile) }
        await writer.tilesSaved()
        try expect(Imaging.exists(old) && !Imaging.exists(file), "Grid saved the replacement edit")
        let away = photo.url.appendingPathExtension("away")
        try FileManager.default.moveItem(at: photo.url, to: away)
        let undo = try await writer.thumbnail(photo)
        await writer.tilesSaved()
        try FileManager.default.moveItem(at: away, to: photo.url)
        try expect(undo.settled && (try? Data(contentsOf: file)) == bytes && !Imaging.exists(old),
                   "Offline Undo restores the exact JPEG and removes the replaced edit")
    }

    @MainActor static func concurrentTiles(_ photo: Photo, in folder: URL) async throws {
        // Both views miss before either has a turn. A second Fit used to
        // open the original again even if the first finished in the queue.
        let app = Imaging(previews: folder, alone: { true })
        let quick = try await app.thumbnail(photo)
        func pair(_ next: Photo, cancel: Bool) async throws -> (Imaging.Preview?, Imaging.Preview) {
            let screen = await app.startPhoto(photo, .screen)
            let first = Task { try await app.settledThumbnail(photo, after: quick) }
            let second = Task { try await app.settledThumbnail(next, after: quick) }
            for _ in 0..<500 where PhotoBudget.counts.waiting < 2 { try await Task.sleep(for: .milliseconds(2)) }
            let blocked = PhotoBudget.counts.waiting == 2 && PhotoBudget.counts.running == 0
            if cancel { first.cancel() }
            screen()
            try expect(blocked, "both tiles give the screen priority")
            let a: Imaging.Preview?
            do { a = try await first.value }
            catch is CancellationError where cancel { a = nil }
            guard let b = try await second.value, b.settled else { throw Failure("The second view lost its tile") }
            return (a,b)
        }
        let (a,b) = try await pair(photo, cancel: false)
        try expect(a?.image === b.image, "the Grid and filmstrip receive one finished RAW picture")
        await app.tilesSaved()
        try await savedTileOrder(photo, quick: quick, in: folder, writer: app)
        var changed = photo
        changed.edits.exposure += 1
        let (_, later) = try await pair(changed, cancel: false)
        try expect(later.image !== b.image, "a later edit cannot receive the previous picture")
        let (cancelled,remaining) = try await pair(photo, cancel: true)
        try expect(cancelled == nil && remaining.settled, "cancelling a queued tile keeps its other view")
        await app.tilesSaved()

        // Pause the first real read, then cancel its owner while another
        // view still needs the same edit. No waiting task owns a buffer.
        let fresh = Imaging(previews: folder)
        let gate = DispatchSemaphore(value: 0)
        PhotoBudget.asking = { url in if url == photo.url { gate.wait() } }
        defer { PhotoBudget.asking = { _ in }; gate.signal() }
        let producer = Task { try await fresh.settledThumbnail(photo, after: quick) }
        for _ in 0..<500 {
            if await PhotoBudget.subscribers(photo.url) == 1 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let active = await PhotoBudget.subscribers(photo.url) == 1
        let budget = PhotoBudget.counts
        // Lend the reader's slot so a waiter can join even on a one-slot Mac.
        await PhotoBudget.simulateSilence(.seconds(2))
        func join() async throws -> Task<Imaging.Preview?, Error> {
            let waiter = Task { try await fresh.settledThumbnail(photo, after: quick) }
            for _ in 0..<500 {
                if await fresh.tileWaiters == 1 { return waiter }
                try await Task.sleep(for: .milliseconds(2))
            }
            waiter.cancel()
            throw Failure("The second view never joined the draw")
        }
        let leaving = try await join()
        leaving.cancel()
        do { _ = try await leaving.value; throw Failure("Cancelled waiter was delivered") }
        catch is CancellationError {}
        let second = try await join()
        let parked = PhotoBudget.counts
        let front = await fresh.startPhoto(photo, .screen)
        let priority = PhotoBudget.counts.screens == 1
        front()
        producer.cancel()
        PhotoBudget.asking = { _ in }
        gate.signal()
        do { _ = try await producer.value; throw Failure("Cancelled tile was delivered") }
        catch is CancellationError {}
        let saved = try await second.value
        await fresh.tilesSaved()
        try expect(active && saved?.settled == true, "the remaining view finishes after its reader is cancelled")
        try expect(priority && budget.running == 1 && budget.reserved > 0 &&
                   parked.running == 0 && parked.reserved == 0 && PhotoBudget.counts == (0, 0, 0, 0),
                   "a waiting view costs no second slot and gives the screen priority")
    }

    // A compressed DNG with its directory after the initial header read.
    // No sensor data is needed to decide whether to copy the file.
    @MainActor private static func largeImportCheck() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        let target = root.appending(path: "Copy")
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let input = root.appending(path: "large.dng")
        var bytes = Data([73, 73, 42, 0, 0, 0, 1, 0])
        bytes.append(Data(count: 65536 - bytes.count))
        let fields: [UInt16] = [
            4, 256, 4, 1, 0, 20000, 0, 257, 4, 1, 0, 15500, 0,
            259, 3, 1, 0, 7, 0, 50706, 1, 4, 0, 1, 0, 0, 0
        ]
        fields.withUnsafeBytes { bytes.append(contentsOf: $0) }
        try bytes.write(to: input)
        let small = Imaging(previews: root, memory: 24 << 30)
        do {
            _ = try await small.ingest(input, copyTo: target)
            throw Failure("A 310 MP DNG was copied on a 24 GiB Mac")
        } catch {
            try expect(error.localizedDescription.contains("too large to edit") && !files.fileExists(atPath: target.appending(path: input.lastPathComponent).path),
                       "refuse a large RAW before copying, even with a late directory")
        }
        try await Imaging(previews: root, memory: 32 << 30).checkImportSize(input)
    }

    /// Stop the file call itself. Keep every blocked thread until the healthy project has finished.
    @MainActor static func silentReadChecks() async throws {
        let fm = FileManager.default, folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let drive = URL(filePath: "/tmp/" + UUID().uuidString, directoryHint: .isDirectory)
        for dir in [folder, drive] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        defer { for dir in [folder, drive] { try? fm.removeItem(at: dir) } }
        func viewer() throws -> Imaging {
            let previews = folder.appending(path: UUID().uuidString)
            try fm.createDirectory(at: previews, withIntermediateDirectories: false)
            return Imaging(previews: previews, memory: 8 << 30)
        }
        let jpg = drive.appending(path: "slow.jpg"), dng = drive.appending(path: "slow.dng")
        try fixture(at: jpg, stripes: true)
        try noisyDNG.write(to: dng)
        do {
            let tiles = try viewer()
            var edit = try await tiles.ingest(dng)
            edit.edits.exposure = 0.5
            try await concurrentTiles(edit, in: tiles.previews)
        }
        let source = try viewer(), photo = try await source.ingest(jpg)
        let dates = try await ImportBatch(engine: source, destination: nil, photographer: "", library: [])
        let pending = try await dates.list([jpg])[0]
        let moved = drive.appending(path: "found.jpg")
        try fm.copyItem(at: jpg, to: moved)
        let db = try Project.fixture(at: folder.appending(path: "Locate"))
        try db.save([photo])
        let previews = ImportPreviews()
        var healthy = [Photo]()
        for index in 1...3 {
            let file = folder.appending(path: "healthy\(index).jpg")
            try fixture(at: file, stripes: false, width: 480 + index * 20)
            healthy.append(try await source.ingest(file))
        }
        guard Photo.drive(jpg) != Photo.drive(healthy[0].url) else { throw Failure("Only one drive") }

        func finishes(_ name: String, _ work: @escaping @MainActor () async throws -> Void) async throws {
            var done = false
            let task = Task { defer { done = true }; try await work() }
            // Count turns so suspending the whole test process doesn't exhaust the deadline.
            for _ in 0..<350 where !done { try await Task.sleep(for: .milliseconds(5)) }
            guard done else { task.cancel(); throw Failure("Timed out \(name)") }
            try await task.value
        }
        do {
            let output = folder.appending(path: "Proofs")
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            let target = output.appending(path: "Print-0001.jpg")
            let link = drive.appending(path: "Other.jpg")
            try fm.copyItem(at: jpg, to: target)
            // A link already in place at import is protected by the digest check
            // before Replace can reach the directory check under test.
            try fixture(at: link, stripes: false, width: 720)
            let alias = try await source.ingest(link)
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
            let selection = Array(healthy.prefix(2)), project = selection + [alias]
            let db = try Project.fixture(at: folder.appending(path: "Mixed"))
            try db.save(project)
            let blocked = DispatchSemaphore(value: 0)
            PhotoBudget.asking = { if $0.path == drive.path { blocked.wait() } }
            defer { PhotoBudget.asking = { _ in }; blocked.signal() }
            try await finishes("export from a mixed project") {
                let batch = try await source.prepareExport(selection, project: project, folder: output, options: ExportOptions())
                let reports = try await source.export(batch, journal: Project.Journal(db))
                try expect(reports.flatMap(\.written).count == 2, "Skip leaves an unrelated drive asleep")
            }
            var options = ExportOptions()
            options.prefix = "Print"
            options.conflict = .replace
            func replace() async throws -> [DeliveryReport] {
                let batch = try await source.prepareExport(selection, project: project, folder: output, options: options)
                return try await source.export(batch, journal: Project.Journal(db))
            }
            let job = Task { try await replace() }
            try await finishes("checking a possible link") {
                while await PhotoBudget.subscribers(drive) == 0 { try await Task.sleep(for: .milliseconds(5)) }
            }
            job.cancel()
            try await finishes("Stop during the link check") {
                let reports = try await job.value
                try expect(reports.flatMap(\.written).map(\.lastPathComponent) == ["Print-0002.jpg"] &&
                           fm.contentsEqual(atPath: target.path, andPath: jpg.path),
                           "only the replacement waits for the link and Stop leaves the original alone")
            }
            PhotoBudget.asking = { _ in }
            blocked.signal()
            let reports = try await replace()
            try expect(reports.first?.failed == ["Print-0001.jpg · Original photo protected."] &&
                       fm.contentsEqual(atPath: target.path, andPath: jpg.path),
                       "Replace protects the same photo under a different name on another drive")

            let mounted = drive.appending(path: "Mounted")
            try fm.createSymbolicLink(at: mounted, withDestinationURL: output)
            let missing = try await source.ingest(mounted.appending(path: target.lastPathComponent))
            try fm.removeItem(at: target)
            for policy in [ExportConflict.skip, .number, .replace] {
                options.conflict = policy
                let batch = try await source.prepareExport([selection[0]], project: [missing], folder: output, options: options)
                let report = try await source.export(batch)[0]
                try expect(!fm.fileExists(atPath: target.path) && (policy != .number || report.written.count == 1),
                           "a missing original keeps its name through a folder alias for \(policy)")
            }
        }
        func export(_ engine: Imaging, _ item: Photo) async throws -> Bool {
            let output = folder.appending(path: UUID().uuidString)
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            let batch = try await engine.prepareExport([item], project: [item], folder: output, options: ExportOptions())
            return try await engine.export(batch).first?.written.count == 1
        }
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        do {
            PhotoBudget.detail(from: 0, to: 24_000_000)
            defer { PhotoBudget.detail(from: 24_000_000, to: 0) }
            try await finishes("starting a large export with a mask plane still in memory") {
                let release = await PhotoBudget.start(.export, bytes: 3_000_000_000, memory: 8 << 30)
                release()
            }
            print("PASS a large export starts while a mask plane is kept")
        }
        // Four callers, including one who leaves. The system read stays alive.
        let silent = DispatchSemaphore(value: 0)
        let hits = OSAllocatedUnfairLock(initialState: 0)
        PhotoBudget.asking = { if $0 == jpg { hits.withLock { $0 += 1 }; silent.wait() } }
        defer { PhotoBudget.asking = { _ in }; for _ in 0..<4 { silent.signal() } }
        let joined = (0..<4).map { _ in
            Task { try await source.withPhoto(photo, .screen) { try await EngineQueue.stamp(photo) } }
        }
        try await finishes("joining") {
            while await PhotoBudget.subscribers(jpg) != 4 { try await Task.sleep(for: .milliseconds(1)) }
        }
        joined[0].cancel()
        try await finishes("leaving") {
            do { _ = try await joined[0].value; throw Failure("A cancelled read arrived") } catch is CancellationError {}
        }
        await PhotoBudget.simulateSilence(.seconds(8))
        guard PhotoBudget.counts == (0, 0, 0, 0) else { throw Failure("A waiting stamp kept the screen") }
        silent.signal()
        for task in joined.dropFirst() {
            guard try await task.value == pending.pendingStamp else { throw Failure("Lost a shared reply") }
        }
        guard hits.withLock({ $0 }) == 1 else { throw Failure("Opened one sleeping file twice") }
        PhotoBudget.asking = { _ in }

        // Stop after the first bytes arrive, when the file buffer is already reserved.
        // Try can be fetching a cloud file in the very same folder as the export.
        for work in ["Try", "Develop", "Grid"] {
            let gate = DispatchSemaphore(value: 0)
            PhotoBudget.transferred = { _ in
                PhotoBudget.transferred = nil
                gate.wait()
            }
            let canvas = try viewer()
            let draw = Task {
                if work == "Try" { _ = try await canvas.trialRender(healthy[1]) }
                else if work == "Develop" { _ = try await canvas.canvas(photo, revision: 0) }
                else { _ = try await canvas.thumbnail(photo) }
            }
            defer { PhotoBudget.transferred = nil; gate.signal(); draw.cancel() }
            try await finishes("starting a \(work) read") {
                while PhotoBudget.transferred != nil { try await Task.sleep(for: .milliseconds(1)) }
            }
            await PhotoBudget.simulateSilence(.seconds(8))
            try await finishes("exporting another file during a \(work) read") {
                guard try await export(source, healthy[0]) else { throw Failure("Missing export") }
            }
            guard PhotoBudget.counts.reserved > 0 else { throw Failure("\(work) lost its buffer reservation") }
            gate.signal()
            try await draw.value
            guard PhotoBudget.counts == (0, 0, 0, 0) else { throw Failure("\(work) kept a reservation") }
            print("PASS Export finishes during a partial \(work) read")
        }

        // Both replies share one worker. If only one returns, the other
        // must still lend that worker to an unrelated export under pressure.
        for split in [false, true] {
            let gate = DispatchSemaphore(value: 0)
            let opened = OSAllocatedUnfairLock(initialState: Set<URL>())
            let returned = OSAllocatedUnfairLock(initialState: false)
            @Sendable func read(_ url: URL) async throws {
                try await PhotoBudget.reading(url) {
                    if !split { try PhotoBudget.readingFile(bytes: 1024) }
                    if opened.withLock({ $0.insert(url).inserted }) { gate.wait() }
                    if split { try PhotoBudget.readingFile(bytes: 1024) }
                }
                returned.withLock { $0 = true }
            }
            let batch = Task {
                try await source.withPhoto(photo, .export) {
                    async let first: Void = read(jpg)
                    async let second: Void = read(dng)
                    _ = try await (first, second)
                }
            }
            defer { gate.signal(); gate.signal(); batch.cancel() }
            try await finishes("opening both files for one export") {
                while opened.withLock({ $0.count }) != 2 { try await Task.sleep(for: .milliseconds(1)) }
            }
            await PhotoBudget.simulateSilence(.seconds(8))
            gate.signal()
            if split {
                try await finishes("resuming the first read") {
                    while !returned.withLock({ $0 }) {
                        await PhotoBudget.simulateSilence(.seconds(8))
                        await Task.yield()
                    }
                }
                await PhotoBudget.simulateSilence(.seconds(8))
                try await finishes("exporting while the second read is still silent") {
                    guard try await export(source, healthy[0]) else { throw Failure("Missing export") }
                }
            }
            gate.signal()
            try await finishes("resuming two reads under one export") { try await batch.value }
            guard PhotoBudget.counts == (0, 0, 0, 0) else { throw Failure("Two replies kept an export worker") }
            print("PASS two paused reads return to one export \(split ? "apart" : "together") under pressure")
        }

        // A nested card and its destination can share a queue. Taking the
        // card out must leave a verified copy free to finish opening.
        let card = drive.appending(path: "Card"), original = card.appending(path: "1.jpg")
        let copy = drive.appending(path: "Card copies/1.jpg")
        let unplug = DispatchSemaphore(value: 0)
        defer { unplug.signal(); unplug.signal() }
        let reads = [original, copy].map { url in Task {
            try await PhotoBudget.reading(url) { unplug.wait() }
        } }
        try await finishes("starting both reads") {
            for url in [original, copy] {
                while await PhotoBudget.subscribers(url) == 0 { try await Task.sleep(for: .milliseconds(1)) }
            }
        }
        await PhotoBudget.unmounted(card)
        guard await PhotoBudget.subscribers(original) == 0, await PhotoBudget.subscribers(copy) == 1 else {
            throw Failure("Removing the card must cancel only its own reads")
        }
        unplug.signal()
        unplug.signal()
        do { try await reads[0].value; throw Failure("A disconnected card answered") }
        catch let error as POSIXError where error.code == .ENODEV {}
        try await reads[1].value

        // A waiting batch cannot barge past work that started while the drive was asleep.
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        PhotoBudget.asking = { if $0 == jpg { held.wait() } }
        let resume = Task {
            try await source.withPhoto(photo, .export) {
                _ = try await EngineQueue.stamp(photo)
                guard PhotoBudget.counts.running == 1, PhotoBudget.counts.reserved > 0 else {
                    throw Failure("A reply drew without a reservation")
                }
            }
        }
        try await finishes("reading the stamp") {
            while await PhotoBudget.subscribers(jpg) == 0 { try await Task.sleep(for: .milliseconds(1)) }
        }
        await PhotoBudget.simulateSilence(.seconds(8))
        let release = await source.startPhoto(healthy[0], .export)
        held.signal()
        try await finishes("requeueing the stamp") {
            while PhotoBudget.counts.waiting != 1 { try await Task.sleep(for: .milliseconds(1)) }
        }
        release()
        try await resume.value
        PhotoBudget.asking = { _ in }
        print("PASS four callers share one read, Stop detaches one, a late reply queues again")

        let files = (0..<20).map { drive.appending(path: "image\($0).jpg") }
        var items = [Photo](), cameras = [Photo]()
        for (index, file) in files.enumerated() {
            try fixture(at: file, stripes: false, width: 120 + index, height: 100)
            items.append(try await source.ingest(file))
            if index < 10 {
                let file = drive.appending(path: "raw\(index).dng")
                try fm.linkItem(at: dng, to: file)
                cameras.append(try await source.ingest(file))
            }
        }
        // Fill one drive and its queue. Pictures from a second drive must
        // still finish, and the first drive needs memory before filling buffers.
        do {
            let gate = DispatchSemaphore(value: 0)
            let unreserved = OSAllocatedUnfairLock(initialState: 0)
            let blocked = Set(items.map(\.url))
            PhotoBudget.asking = { if blocked.contains($0) { gate.wait() } }
            PhotoBudget.transferred = { bytes in
                if PhotoBudget.counts.reserved == 0 { unreserved.withLock { $0 += bytes } }
            }
            defer {
                PhotoBudget.asking = { _ in }
                PhotoBudget.transferred = nil
                for _ in items { gate.signal() }
            }
            @MainActor func read(_ item: Photo) async throws {
                _ = try await source.withPhoto(item, .grid) {
                    try await PhotoBudget.reading(item.url) {
                        try Imaging.readCameraFile(item.url, limit: 16 << 20).count
                    }
                }
            }
            let waiting = items.map { item in Task { try await read(item) } }
            defer { for task in waiting { task.cancel() } }
            try await finishes("20 reads on a second drive") {
                for item in items {
                    while await PhotoBudget.subscribers(item.url) == 0 {
                        await PhotoBudget.simulateSilence(.seconds(8))
                        try await Task.sleep(for: .milliseconds(1))
                    }
                }
                await PhotoBudget.simulateSilence(.seconds(8))
                for _ in items { try await read(healthy[0]) }
            }
            PhotoBudget.asking = { _ in }
            for _ in items { gate.signal() }
            for task in waiting { try await task.value }
            guard unreserved.withLock({ $0 }) == 0 else { throw Failure("The drive read bytes before regaining a reservation") }
            print("PASS 20 healthy reads finished while 20 waited, then all read with a reservation")
        }

        for kind in ["JPEG", "RAW", "Develop", "100%", "Export", "Dates", "Import", "Try", "Locate"] {
            let old = try viewer(), next = try viewer(), gate = DispatchSemaphore(value: 0)
            let asked = OSAllocatedUnfairLock(initialState: [URL: Int]())
            let stop = ["JPEG", "RAW", "Develop", "100%", "Export", "Dates"].contains(kind) ? 2 : 1
            PhotoBudget.asking = { url in
                guard Photo.drive(url) == Photo.drive(jpg) else { return }
                if asked.withLock({ $0[url, default: 0] += 1; return $0[url] == stop }) { gate.wait() }
            }
            var tasks = [Task<Void, Error>]()
            defer {
                PhotoBudget.asking = { _ in }
                tasks.forEach { $0.cancel() }
                for _ in 0..<11 { gate.signal() }
            }
            for count in 1...10 {
                let item = items[count - 1], camera = cameras[count - 1]
                tasks.append(Task {
                    switch kind {
                    case "JPEG": _ = try await old.thumbnail(item)
                    case "RAW": _ = try await old.thumbnail(camera)
                    case "Develop": _ = try await old.canvas(item, revision: 0)
                    case "100%": _ = try await old.nativeImage(item, rect: CGRect(x: 0, y: 0, width: 80, height: 80))
                    case "Export": _ = try await export(old, item)
                    case "Dates": _ = try await dates.list([item.url])
                    case "Import": _ = await previews.thumbnail(item.url)
                    case "Try": _ = try await EngineQueue.stamp(item)
                    default: _ = try await db.relinkInWorkspace(photo, to: item.url)
                    }
                })
                try await finishes("\(kind) starting \(count)") {
                    while asked.withLock({ $0.values.filter { $0 == stop }.count }) < count {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                }
                await PhotoBudget.simulateSilence(.seconds(8))
                guard let index = [1, 3, 10].firstIndex(of: count) else { continue }
                guard await PhotoBudget.outstanding(jpg) == count, PhotoBudget.counts == (0, 0, 0, 0) else {
                    throw Failure("A sleeping \(kind) still has a place")
                }
                if count == 10 {
                    let queued = Task { try await old.withPhoto(photo, .grid) { try await EngineQueue.stamp(photo) } }
                    try await finishes("queueing") {
                        while await PhotoBudget.subscribers(jpg) == 0 { try await Task.sleep(for: .milliseconds(1)) }
                    }
                    guard await PhotoBudget.outstanding(jpg) == 10 else { throw Failure("Too many system reads") }
                    guard PhotoBudget.counts.running == 1 else { throw Failure("Grid gave up its memory before the read started") }
                    queued.cancel()
                    try await finishes("leaving queue") { _ = await queued.result }
                }
                let fresh = healthy[index]
                try await finishes("\(kind) × \(count)") {
                    _ = try await old.thumbnail(fresh)
                    guard try await old.canvas(fresh, revision: count).image().width == fresh.width,
                          try await export(next, fresh) else { throw Failure("Wrong frame or missing export") }
                }
                print("PASS silent \(kind) × \(count), Grid Develop Export")
            }
            tasks.forEach { $0.cancel() }
            try await finishes("\(kind) cancellation") { [tasks] in for task in tasks { _ = await task.result } }
            for _ in 0..<10 { gate.signal() }
            try await finishes("returned \(kind)") {
                while await PhotoBudget.outstanding(jpg) != 0 || PhotoBudget.counts != (0, 0, 0, 0) {
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
        }

        // Exercise the same timer as a sleeping drive without sleeping in CI.
        // A slow answer, an eight-second wake and repeated gaps between chunks.
        for delay in [Duration.milliseconds(500), .seconds(8), .milliseconds(1500)] {
            for kind in ["Fit", "Grid", "100%", "Locate", "Copy", "Export"] {
                let v = try viewer()
                let calls = OSAllocatedUnfairLock(initialState: 0)
                @Sendable func advance(_ gap: Duration) {
                    let done = DispatchSemaphore(value: 0)
                    Task { await PhotoBudget.simulateSilence(gap); done.signal() }
                    done.wait()
                }
                let gaps = OSAllocatedUnfairLock(initialState: 0)
                PhotoBudget.asking = { _ in
                    let first = calls.withLock { $0 += 1; return $0 == 1 }
                    if delay == .seconds(8) && first || delay == .milliseconds(500) { advance(delay) }
                }
                if delay == .milliseconds(1500) {
                    // Scale 100 MB to one fixture chunk. At 20 MB/s a chunk
                    // makes progress for five seconds, then the drive stalls.
                    PhotoBudget.transferred = { _ in
                        for _ in 0..<10 { advance(.milliseconds(500)) }
                        advance(delay)
                        gaps.withLock { $0 += 1 }
                    }
                }
                defer { PhotoBudget.asking = { _ in }; PhotoBudget.transferred = nil }
                let ok: Bool
                switch kind {
                case "Fit": ok = try await v.canvas(photo, revision: 0).image().width == photo.width
                case "Grid": ok = try await v.thumbnail(photo).source == .rendered
                case "100%": ok = try await v.nativeImage(photo, rect: CGRect(x: 0, y: 0, width: 80, height: 80)) != nil
                case "Locate":
                    try fm.removeItem(at: jpg)
                    defer { try? fm.copyItem(at: moved, to: jpg) }
                    let project = try Project.fixture(at: folder.appending(path: UUID().uuidString))
                    try project.save([photo])
                    ok = try await project.relinkInWorkspace(photo, to: moved).first?.url == moved
                case "Copy":
                    let folders = (0..<2).map { _ in folder.appending(path: UUID().uuidString) }
                    for dir in folders { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
                    let first = try await ImportBatch(engine: v, destination: folders[0], photographer: "", library: [])
                    let second = try await ImportBatch(engine: v, destination: folders[1], photographer: "", library: [])
                    let plan = try await first.plan([jpg], second: second)
                    guard let file = plan.items.first else { throw Failure("No copy planned") }
                    let copy = try await first.copy(file, second: second)
                    ok = copy.item != nil && copy.failures.isEmpty && folders.allSatisfy {
                        fm.contentsEqual(atPath: jpg.path, andPath: $0.appending(path: jpg.lastPathComponent).path)
                    }
                default:
                    let out = folder.appending(path: UUID().uuidString)
                    try fm.createDirectory(at: out, withIntermediateDirectories: true)
                    let batch = try await v.prepareExport(items, project: items, folder: out, options: ExportOptions())
                    ok = try await v.export(batch).flatMap(\.written).count == 20
                }
                if delay == .milliseconds(1500), gaps.withLock({ $0 }) == 0 { throw Failure("No data read for \(kind)") }
                try expect(ok && calls.withLock({ $0 }) > 0, "\(kind) completes after \(delay)")
            }
        }
    }

    /// Cancelling a task takes its lock and then the budget's. Waking one inside the budget's lock takes them the other way
    /// round, and 0.8.0 could freeze for good. Both happen here at the same moment, 600 times.
    @MainActor static func photoBudgetCancellationChecks(_ viewer: Imaging, photo: Photo) async throws {
        let silent = OSAllocatedUnfairLock<Int?>(initialState: 0)
        defer { silent.withLock { $0 = nil } }
        // A frozen thread can't fail the check itself. This counts turns and not the time, which also passes while the
        // whole process is stopped.
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 1)
                guard let turns = silent.withLock({ $0? += 1; return $0 }) else { return }
                guard turns >= 20 else { continue }
                print("FAIL cancelling queued thumbnails while a photo slot is released froze for \(turns) s")
                fflush(stdout)
                _exit(1)
            }
        }
        for _ in 0..<600 {
            let finish = await viewer.startPhoto(photo, .screen)
            // Leaving a photo during its read wakes the queue as well, from inside the cancellation.
            let read = Task.detached {
                try? await viewer.withPhoto(photo, .screen) {
                    try await PhotoBudget.reading(photo.url) { _ = usleep(300) }
                }
            }
            let queued = (0..<16).map { _ in Task.detached { await viewer.startPhoto(photo, .grid)() } }
            try await Task.sleep(for: .microseconds(150))
            let cancellation = Task.detached { for task in queued { task.cancel() } }
            let leaving = Task.detached { read.cancel() }
            finish()
            await cancellation.value
            await leaving.value
            await read.value
            for task in queued { await task.value }
            silent.withLock { $0 = 0 }
        }
        print("PASS queued thumbnails can be cancelled while a photo slot is released")
    }
}
