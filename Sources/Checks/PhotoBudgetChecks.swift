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

    /// A drive that no longer answers keeps the read of a photo that was left, in this project or a closed one. Nothing
    /// else may wait for it. `asking` stands still where that drive would, until the check lets it go. This counts places, so nothing else may run beside it.
    @MainActor static func silentReadChecks() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appending(path: "Out"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The start of its path makes this one another drive.
        let drive = URL(filePath: "/tmp/" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: drive) }
        let files = [drive.appending(path: "slow.jpg"), folder.appending(path: "other.jpg")]
        guard Photo.drive(files[0]) != Photo.drive(files[1]) else { throw Failure("The silent drive is the only one") }
        for (file, stripes) in zip(files, [true, false]) { try fixture(at: file, stripes: stripes) }
        let photo = try await viewer().ingest(files[0]), other = try await viewer().ingest(files[1])
        func viewer() throws -> Imaging {
            let previews = folder.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: false)
            return Imaging(previews: previews)
        }
        /// Fails instead of waiting for ever. Counts turns and not the time, because the whole process can be stopped meanwhile.
        func finishes(_ name: String, _ work: @escaping @MainActor () async throws -> Void) async throws {
            var done = false
            let task = Task { defer { done = true }; try await work() }
            for _ in 0..<2000 where !done { try await Task.sleep(for: .milliseconds(5)) }
            guard done else { task.cancel(); throw Failure("A silent drive holds up \(name)") }
            try await task.value
        }
        let dng = drive.appending(path: "slow.dng")
        try noisyDNG.write(to: dng)
        let raw = try await viewer().ingest(dng)
        for (slow, prepare) in [(raw, true), (raw, false), (photo, false)] {
            let url = slow.url, silent = DispatchSemaphore(value: 0), gone = OSAllocatedUnfairLock(initialState: false)
            let entered = OSAllocatedUnfairLock(initialState: false)
            PhotoBudget.asking = { asked in
                guard asked == url, !gone.withLock({ $0 }) else { return }
                entered.withLock { $0 = true }
                silent.wait()
            }
            func answer() {
                gone.withLock { $0 = true }
                for _ in 0..<64 { silent.signal() }
            }
            defer { answer(); PhotoBudget.asking = { _ in } }
            let old = try viewer(), before = PhotoBudget.counts
            let left = Task {
                if prepare { _ = try await old.prepareEngine(slow) }
                else { _ = try await old.canvas(slow, revision: 0) }
            }
            try await finishes("the start of this check") { while !entered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) } }
            guard PhotoBudget.counts.screens == before.screens + 1 else { throw Failure("The open photo has no place") }
            left.cancel()
            // Cancelling has already given its place up. The file it may still read counts until the drive answers.
            let after = PhotoBudget.counts
            try expect(after.screens == before.screens && after.running == before.running, "a photo left on a silent drive gives up its place at once")
            try expect(after.reserved > before.reserved && after.reserved <= before.reserved + 256 << 20, "a photo left on a silent drive still counts the file it reads")
            // More tiles from the silent drive than there are readers.
            let tiles = (0..<8).map { _ in Task { _ = try await old.thumbnail(slow) } }
            // Another photo, in the same project and the next one.
            for project in try [old, viewer()] {
                try await finishes("Grid") { _ = try await project.thumbnail(other) }
                try await finishes("the RAW queue") { _ = await project.engine.hasOriginal }
            }
            try await finishes("export") {
                let batch = try await viewer().prepareExport([other], catalogue: [other], folder: folder.appending(path: "Out"), options: ExportOptions())
                guard try await viewer().export(batch).first?.written.count == 1 else { throw Failure("Nothing was exported") }
            }
            answer()
            try await finishes("its own end") {
                _ = await left.result
                for tile in tiles { _ = await tile.result }
            }
            // The canvas keeps its place for one more frame.
            try await finishes("its place") { while PhotoBudget.counts != before { try await Task.sleep(for: .milliseconds(1)) } }
            try expect(PhotoBudget.counts == before, "a silent drive that answers gives everything back")
            try FileManager.default.removeItem(at: folder.appending(path: "Out"))
            try FileManager.default.createDirectory(at: folder.appending(path: "Out"), withIntermediateDirectories: true)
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
                    try PhotoBudget.reading(photo.url) { while !Task.isCancelled { usleep(20) } }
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
