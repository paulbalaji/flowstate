import Foundation
import Grain
import os

extension Checks {
    @MainActor static func photoBudgetChecks(_ viewer: Imaging, photo: Photo) async throws {
        // Pressure leaves exactly one slot. Hold it until the visible
        // request has started, then hold the visible request alone.
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        let finish = await viewer.startPhoto(photo, .batch)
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
            let release = await viewer.startPhoto(photo, .batch)
            defer { release() }
            started = !Task.isCancelled
            returned = true
        }
        try await Task.sleep(for: .milliseconds(30))
        batch.cancel()
        let end = ContinuousClock.now + .seconds(2)
        while !returned, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try expect(!started && returned, "a queued export waits for the screen and leaves promptly on cancellation")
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
        let source = try viewer(), photo = try await source.ingest(jpg), raw = try await source.ingest(dng)
        let dates = try await ImportBatch(engine: source, destination: nil, photographer: "", library: [])
        let pending = try await dates.list([jpg])[0]
        let moved = drive.appending(path: "found.jpg")
        try fm.copyItem(at: jpg, to: moved)
        let db = try Catalogue.fixture(at: folder.appending(path: "Locate"))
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
            guard done else { task.cancel(); throw Failure("A silent drive holds up \(name)") }
            try await task.value
        }
        func export(_ engine: Imaging, _ item: Photo) async throws -> Bool {
            let output = folder.appending(path: UUID().uuidString)
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
            let batch = try await engine.prepareExport([item], catalogue: [item], folder: output, options: ExportOptions())
            return try await engine.export(batch).first?.written.count == 1
        }
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        // A read that nobody cancels has to time out too.
        let silent = DispatchSemaphore(value: 0)
        PhotoBudget.asking = { if $0 == jpg { silent.wait() } }
        defer { silent.signal(); PhotoBudget.asking = { _ in } }
        try await finishes("timeout") {
            do { _ = try await EngineQueue.stamp(photo); throw Failure("Read a silent drive") }
            catch let error as Failure where error.errorDescription == "The original is unavailable." {}
            guard PhotoBudget.outstanding(jpg) == 1 else { throw Failure("Uncounted timeout") }
        }
        silent.signal()
        try await finishes("late reply") {
            while PhotoBudget.outstanding(jpg) != 0 { try await Task.sleep(for: .milliseconds(1)) }
        }
        for kind in ["JPEG", "RAW", "Develop", "100%", "Export", "Dates", "Import", "Try", "Locate"] {
            let old = try viewer(), next = try viewer(), gate = DispatchSemaphore(value: 0)
            defer {
                PhotoBudget.asking = { _ in }
                for _ in 0..<11 { gate.signal() }
            }
            for count in 1...10 {
                let hits = OSAllocatedUnfairLock(initialState: 0)
                let stop = ["JPEG", "RAW", "Develop", "100%", "Export"].contains(kind) ? 2 : 1
                PhotoBudget.asking = { url in
                    guard Photo.drive(url) == Photo.drive(jpg) else { return }
                    if hits.withLock({ $0 += 1; return $0 == stop }) { gate.wait() }
                }
                let blocked = Task {
                    switch kind {
                    case "JPEG": _ = try await old.thumbnail(photo)
                    case "RAW": _ = try await old.thumbnail(raw)
                    case "Develop": _ = try await old.canvas(photo, revision: 0)
                    case "100%": _ = try await old.nativeImage(photo, rect: CGRect(x: 0, y: 0, width: 80, height: 80))
                    case "Export": _ = try await export(old, photo)
                    case "Dates": _ = await dates.captureTime(for: pending)
                    case "Import": _ = await previews.thumbnail(jpg)
                    case "Try": _ = try await EngineQueue.stamp(photo)
                    default: _ = try await db.relinkInWorkspace(photo, to: moved)
                    }
                }
                try await finishes("\(kind) starting") {
                    while hits.withLock({ $0 < stop }) { try await Task.sleep(for: .milliseconds(1)) }
                }
                blocked.cancel()
                try await finishes("\(kind) cancellation") { _ = await blocked.result }
                guard PhotoBudget.outstanding(jpg) == count else { throw Failure("Lost a \(kind) reader") }
                guard let index = [1, 3, 10].firstIndex(of: count) else { continue }
                if count == 10 {
                    let calls = hits.withLock { $0 }
                    guard (try? await EngineQueue.stamp(photo)) == nil, hits.withLock({ $0 }) == calls else {
                        throw Failure("Read beyond the limit on \(kind)")
                    }
                }
                let item = healthy[index]
                try await finishes("\(kind) × \(count)") {
                    _ = try await old.thumbnail(item)
                    _ = try await old.canvas(item, revision: count)
                    guard try await export(next, item) else { throw Failure("Nothing was exported") }
                }
                print("PASS silent \(kind) × \(count), Grid Develop Export")
            }
            for _ in 0..<10 { gate.signal() }
            try await finishes("returned \(kind)") {
                while PhotoBudget.outstanding(jpg) != 0 || PhotoBudget.counts != (0, 0, 0, 0) {
                    try await Task.sleep(for: .milliseconds(1))
                }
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
        // Reads of originals wait in the order they were asked for.
        let line = OriginalLine()
        var order = [Int]()
        try await line.enter(photo.url)
        let readers = (0..<8).map { i in
            Task {
                try await line.enter(photo.url)
                order.append(i)
                line.leave(photo.url)
            }
        }
        await Task.yield()
        line.leave(photo.url)
        for reader in readers { try await reader.value }
        try expect(order == Array(0..<8), "originals are read in the order they were asked for")
        for _ in 0..<600 {
            // The same two locks where reads of one drive wait for each other.
            try await line.enter(photo.url)
            let reads = (0..<16).map { _ in Task.detached { if (try? await line.enter(photo.url)) != nil { line.leave(photo.url) } } }
            let finish = await viewer.startPhoto(photo, .screen)
            // Leaving a photo during its read wakes the queue as well, from inside the cancellation.
            let read = Task.detached {
                try? await viewer.withPhoto(photo, .screen) {
                    try PhotoBudget.reading(photo.url) { _ = usleep(300) }
                }
            }
            let queued = (0..<16).map { _ in Task.detached { await viewer.startPhoto(photo, .grid)() } }
            try await Task.sleep(for: .microseconds(150))
            let cancellation = Task.detached { for task in queued + reads { task.cancel() } }
            let leaving = Task.detached { read.cancel() }
            finish()
            line.leave(photo.url)
            await cancellation.value
            await leaving.value
            await read.value
            for task in queued + reads { await task.value }
            silent.withLock { $0 = 0 }
        }
        try await line.enter(photo.url)
        line.leave(photo.url)
        print("PASS queued thumbnails can be cancelled while a photo slot is released")
    }
}
