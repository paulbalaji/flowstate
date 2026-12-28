import Foundation
import Grain

extension Checks {
    @MainActor static func photoBudgetChecks(_ viewer: Imaging, photo: Photo) async throws {
        // Pressure leaves exactly one slot. Hold it until the visible
        // request has started, then hold the visible request alone.
        PhotoBudget.memoryPressure(true)
        defer { PhotoBudget.memoryPressure(false) }
        let finish = await viewer.startPhoto(photo, .batch)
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
}
