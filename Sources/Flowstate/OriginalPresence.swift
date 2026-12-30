import Foundation
import Grain
import Observation
import os

/// Keep a job’s progress intact while one or more of its originals wait.
@MainActor @Observable final class DriveWait {
    private var drives = [UUID: String]()
    var message: String? {
        guard let drive = drives.values.first else { return nil }
        let path = drive.split(separator: "/")
        guard path.first == "Volumes", path.count > 1 else { return "Waiting for this Mac" }
        return "Waiting for drive \(path[1])"
    }

    func update(_ id: UUID, _ drive: String?) { drives[id] = drive }
}

/// Ask once per file for all pending edits.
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
            if idle { Task { await self.look(drive) } }
        }
    }

    private func look(_ drive: String) async {
        while let asked = next(drive) {
            var missing = Set<URL>()
            for url in Set(asked.flatMap(\.urls)) {
                if (try? await PhotoBudget.reading(url) { [exists] in exists(url) }) == false { missing.insert(url) }
            }
            for step in asked { await step.answer(step.urls.intersection(missing)) }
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
