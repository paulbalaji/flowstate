import Foundation
import Grain
import os

extension Checks {
    @MainActor static func photoBudgetChecks(_ viewer: Imaging, photo: Photo) async throws {
        // Pressure leaves exactly one slot. Hold it until the visible
        // request has started, then hold the visible request alone.
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        let finish = await viewer.startPhoto(photo, .export)
        var screen: (@Sendable () -> Void)?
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
            let queued = (0..<16).map { _ in Task.detached { await viewer.startPhoto(photo, .grid)() } }
            try await Task.sleep(for: .microseconds(150))
            let cancellation = Task.detached { for task in queued { task.cancel() } }
            finish()
            await cancellation.value
            for task in queued { await task.value }
            silent.withLock { $0 = 0 }
        }
        print("PASS queued thumbnails can be cancelled while a photo slot is released")
    }
}
