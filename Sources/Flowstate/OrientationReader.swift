import Foundation
import Grain
import os

/// Catalogues from before 0.4.0 don't say which way up their photos are. Asks the originals in the background,
/// one after the other on each drive, so a drive that no longer answers holds back only its own photos.
final class OrientationReader: Sendable {
    /// By drive, the next one last. No entry once a drive has nothing left to do.
    private let waiting = OSAllocatedUnfairLock(initialState: [String: [Photo]]())
    private let found: @Sendable ([Photo]) -> Void

    init(found: @escaping @Sendable ([Photo]) -> Void) { self.found = found }

    func ask(_ photos: [Photo], first: Bool) {
        let drives = Dictionary(grouping: photos) { $0.url.pathComponents.prefix(3).joined(separator: "/") }
        for (drive, photos) in drives {
            let idle = waiting.withLock { waiting in
                let old = waiting[drive] ?? [], known = Set((first ? photos : old).map(\.id))
                let kept = (first ? old : photos).filter { !known.contains($0.id) }
                defer { waiting[drive] = first ? kept + photos : kept + old }
                return waiting[drive] == nil
            }
            if idle { DispatchQueue.global(qos: .utility).async { self.read(drive) } }
        }
    }

    func stop() { waiting.withLock { waiting in waiting = waiting.mapValues { _ in [] } } }

    private func read(_ drive: String) {
        var ready = [Photo](), sent = ContinuousClock.now
        while let photo = next(drive) {
            if let answer = autoreleasepool(invoking: photo.oriented) { ready.append(answer) }
            if !ready.isEmpty, ContinuousClock.now - sent > .milliseconds(250) {
                found(ready)
                (ready, sent) = ([], .now)
            }
        }
        if !ready.isEmpty { found(ready) }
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
