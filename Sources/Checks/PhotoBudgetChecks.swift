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
        try editingChecks(viewer)
        for gb in [8, 16, 24, 48] {
            for gap in [50, 150, 199, 201, 250, 600] {
                for tile in [20, 250, 400] { try turns(viewer, gb: gb, gap: gap, tile: tile) }
            }
        }
        print("PASS thumbnails and exports take turns across the 200 ms draw deadline")
    }

    /// Drive a private queue between draws. Picture checks use the shared one at the same time.
    private static func editingChecks(_ viewer: Imaging) throws {
        var queue = PhotoBudget(), now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let limit = PhotoBudget.limit(16 << 30), bytes: UInt64 = 64_000_000
        func draw(_ milliseconds: Int) {
            _ = queue.drew(ObjectIdentifier(viewer), interactive: true, since: now - .milliseconds(milliseconds), at: now)
        }
        @discardableResult func ask(_ work: PhotoBudget.Work) -> UUID {
            let id = UUID()
            queue.waiting.append(.init(id: id, ticket: id, work: work, bytes: bytes, limit: limit, turn: { _ in }))
            return id
        }
        func start(_ expected: UUID) throws {
            guard let work = queue.waiting.first(where: { $0.id == expected })?.work else { throw Failure("FAIL lost queued photo") }
            let admission = queue.admit(at: now)
            guard admission.ready.map(\.id) == [expected] else {
                throw Failure("FAIL during drag expected \(work), started \(admission.ready.map(\.work))")
            }
            guard admission.wake == now + .milliseconds(700) else { throw Failure("FAIL drag wake is not 700 ms after start") }
        }

        // Three exports started before the drag. Even a visible tile waits until they all finish.
        let running = [UUID(), UUID(), UUID()]
        for id in running { queue.take(id, .init(work: .export, limit: limit, cost: bytes), at: now) }
        let exports = [ask(.export), ask(.export), ask(.export)]
        let tile = ask(.grid)
        for id in running {
            now = now + .milliseconds(100)
            draw(25)
            guard queue.admit(at: now).ready.isEmpty else { throw Failure("FAIL two photos admitted during drag") }
            queue.release(id, finishing: true)
        }
        try start(tile)
        print("PASS the visible tile starts ahead of three waiting exports during a drag")

        // A slow picture while the tile runs, then ordinary ones. Only the first start has to wait.
        now = now + .milliseconds(26)
        draw(26)
        queue.release(tile, finishing: true)
        guard queue.admit(at: now).ready.isEmpty else { throw Failure("FAIL ignored a slow picture") }
        for _ in 0..<6 { now = now + .milliseconds(100); draw(25) }
        now = now + .milliseconds(73)
        guard queue.admit(at: now).ready.isEmpty else { throw Failure("FAIL started before 700 ms after a slow picture") }
        now = now + .milliseconds(1)
        try start(exports[0])
        print("PASS after a slow picture the next photo starts at 700 ms")

        // Both queues stay full for a minute. Copy and previews keep their place among the exports.
        let preview = ask(.preview), copy = ask(.importing)
        var previous = exports[0], others = [exports[1], exports[2], preview, copy], grid = ask(.grid)
        for _ in 0..<300 {
            for id in [grid, others.removeFirst()] {
                now = now + .milliseconds(100)
                draw(25)
                queue.release(previous, finishing: true)
                try start(id)
                previous = id
                if id == grid { grid = ask(.grid) } else { others.append(ask(.export)) }
            }
        }
        queue.release(previous, finishing: true)
        print("PASS tiles alternate with the oldest other photo for a minute of scrolling during a drag")
    }

    // One place even between drags. Ten exports are queued before the first thumbnail.
    private static func turns(_ viewer: Imaging, gb: Int, gap: Int, tile: Int) throws {
        var queue = PhotoBudget()
        let limit = PhotoBudget.limit(UInt64(gb) << 30)
        func ask(_ work: PhotoBudget.Work) {
            let id = UUID()
            queue.waiting.append(.init(id: id, ticket: id, work: work, bytes: limit, limit: limit, turn: { _ in }))
        }
        for _ in 0..<10 { ask(.export) }
        ask(.grid)
        var now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        _ = queue.drew(ObjectIdentifier(viewer), interactive: true, since: now, at: now)
        var draw = now + .milliseconds(gap)
        for turn in 0..<20 {
            let expected: PhotoBudget.Work = turn.isMultiple(of: 2) ? .grid : .export
            let ready = queue.admit(at: now).ready
            guard ready.map(\.work) == [expected] else {
                throw Failure("FAIL \(gb) GB, draws \(gap) ms, tiles \(tile) ms, turn \(turn + 1) expected \(expected), got \(ready.map(\.work))")
            }
            if expected == .grid { ask(.grid) }
            now = now + .milliseconds(expected == .grid ? tile : 250)
            while draw <= now {
                // The timer can fire while a photo still owns the place.
                guard queue.admit(at: draw).ready.isEmpty else { throw Failure("FAIL extra start") }
                _ = queue.drew(ObjectIdentifier(viewer), interactive: true, since: draw, at: draw)
                draw = draw + .milliseconds(gap)
            }
            queue.release(ready[0].id, finishing: true)
        }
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
