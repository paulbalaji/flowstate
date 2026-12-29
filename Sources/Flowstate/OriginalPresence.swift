import Foundation
import Grain
import os

/// Ask once per file for all pending edits. A timeout is no proof that the file is missing.
final class OriginalPresence: Sendable {
    typealias Answer = @MainActor @Sendable (_ missing: Set<URL>) -> Void
    /// By drive. No entry once a drive has nothing left to say.
    private let waiting = OSAllocatedUnfairLock(initialState: [String: [(urls: Set<URL>, answer: Answer)]]())
    private let exists: @Sendable (URL) -> Bool

    init(exists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) { self.exists = exists }

    /// Each edit gets a single answer, even when the originals span drives.
    @MainActor func ask(_ urls: Set<URL>, answer: @escaping Answer) {
        let drives = Dictionary(grouping: urls, by: Photo.drive)
        var remaining = drives.count, missing = Set<URL>()
        let collect: Answer = { reply in
            missing.formUnion(reply)
            remaining -= 1
            if remaining == 0 { answer(missing) }
        }
        for (drive, urls) in drives {
            let idle = waiting.withLock { waiting in
                defer { waiting[drive, default: []].append((Set(urls), collect)) }
                return waiting[drive] == nil
            }
            if idle { DispatchQueue.global(qos: .userInitiated).async { self.look(drive) } }
        }
    }

    private func look(_ drive: String) {
        while let asked = next(drive) {
            let missing = Set(asked.flatMap(\.urls)).filter { url in
                (try? PhotoBudget.reading(url) { [exists] in exists(url) }) == false
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { for step in asked { step.answer(step.urls.intersection(missing)) } }
            }
        }
    }

    private func next(_ drive: String) -> [(urls: Set<URL>, answer: Answer)]? {
        waiting.withLock { waiting in
            guard let asked = waiting[drive], !asked.isEmpty else { waiting[drive] = nil; return nil }
            waiting[drive] = []
            return asked
        }
    }
}
