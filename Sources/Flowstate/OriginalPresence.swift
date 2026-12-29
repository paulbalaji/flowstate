import Foundation
import Grain
import os

/// Asks drives whether originals are still there, never on the main thread. A drive that says nothing keeps one
/// thread and holds up only its own answers. What is asked meanwhile is answered with one look at each file.
final class OriginalPresence: Sendable {
    typealias Answer = @MainActor @Sendable (_ asked: Set<URL>, _ missing: Set<URL>) -> Void
    /// By drive. No entry once a drive has nothing left to say.
    private let waiting = OSAllocatedUnfairLock(initialState: [String: [(urls: Set<URL>, answer: Answer)]]())
    private let exists: @Sendable (URL) -> Bool

    init(exists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) { self.exists = exists }

    /// Answers once for each drive.
    func ask(_ urls: Set<URL>, answer: @escaping Answer) {
        for (drive, urls) in Dictionary(grouping: urls, by: Photo.drive) {
            let idle = waiting.withLock { waiting in
                defer { waiting[drive, default: []].append((Set(urls), answer)) }
                return waiting[drive] == nil
            }
            if idle { DispatchQueue.global(qos: .userInitiated).async { self.look(drive) } }
        }
    }

    private func look(_ drive: String) {
        while let asked = next(drive) {
            let missing = Set(asked.flatMap(\.urls)).filter { !exists($0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { for step in asked { step.answer(step.urls, step.urls.intersection(missing)) } }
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
