import Foundation
import Grain
import os

/// Catalogues from before 0.4.0 don't say which way up their photos are. Asks the originals in the background,
/// one after the other on each drive, so a drive that no longer answers holds back only its own photos.
final class OrientationReader: Sendable {
    /// By drive, the next one last. No entry once a drive has nothing left to do.
    private let waiting = OSAllocatedUnfairLock(initialState: [String: [Photo]]())
    // Dispatch treats zero as now when adding the delay. The first answer can go straight out.
    private let answers = OSAllocatedUnfairLock(initialState: (ready: [Photo](), sent: DispatchTime(uptimeNanoseconds: 1)))
    private let found: @MainActor @Sendable ([Photo]) -> Void

    init(found: @escaping @MainActor @Sendable ([Photo]) -> Void) { self.found = found }

    func ask(_ photos: [Photo], first: Bool) {
        let drives = Dictionary(grouping: photos) { Photo.drive($0.url) }
        for (drive, photos) in drives {
            let idle = waiting.withLock { waiting in
                let old = waiting[drive] ?? [], known = Set((first ? photos : old).map(\.id))
                let kept = (first ? old : photos).filter { !known.contains($0.id) }
                defer { waiting[drive] = first ? kept + photos : kept + old }
                return waiting[drive] == nil
            }
            if idle { Task(priority: .utility) { await self.read(drive) } }
        }
    }

    func stop() {
        waiting.withLock { waiting in waiting = waiting.mapValues { _ in [] } }
        answers.withLock { $0.ready = [] }
    }

    private func read(_ drive: String) async {
        while let photo = next(drive) {
            if let answer = try? await PhotoBudget.reading(photo.url, .separate(UUID()), { photo.oriented() }) { send(answer) }
        }
    }

    /// The first answer goes out at once, the rest at most four times a second. None waits for the next read.
    private func send(_ photo: Photo) {
        let due: DispatchTime? = answers.withLock { answers in
            defer { answers.ready.append(photo) }
            return answers.ready.isEmpty ? max(.now(), answers.sent + .milliseconds(250)) : nil
        }
        guard let due else { return }
        DispatchQueue.main.asyncAfter(deadline: due) { [self] in
            let ready = answers.withLock { answers in
                defer { answers = ([], .now()) }
                return answers.ready
            }
            if !ready.isEmpty { MainActor.assumeIsolated { found(ready) } }
        }
    }

    private func next(_ drive: String) -> Photo? {
        waiting.withLock { waiting in
            let photo = waiting[drive]?.popLast()
            if photo == nil { waiting[drive] = nil }
            return photo
        }
    }
}

extension Library {
    /// All photos that need it, without holding up the first pictures.
    func readOrientations() {
        Task.detached(priority: .utility) { [photos, orientations] in
            let unknown = photos.filter(\.needsOrientation)
            if !unknown.isEmpty { orientations.ask(unknown, first: false) }
        }
    }

    /// These before all others.
    func readOrientation(of items: [Photo]) {
        let unknown = items.filter(\.needsOrientation)
        if !unknown.isEmpty { orientations.ask(unknown, first: true) }
    }
}
