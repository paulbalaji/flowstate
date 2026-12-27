import Foundation
import GrainZig

// Owned by a single main-actor task. Cancelling releases all unstarted work.
package final class JobQueue {
    private let queue: OpaquePointer
    package private(set) var progress = sg_progress()

    package init(_ identities: [String]) throws {
        var data = [UInt8]()
        for key in identities {
            guard !key.utf8.contains(0) else { throw Failure("Invalid photo identity.") }
            data.append(contentsOf: key.utf8)
            data.append(0)
        }
        guard let handle = sg_queue_create(data, data.count) else { throw Failure("Could not start the batch.") }
        queue = handle
        progress.total = identities.count
    }

    deinit { sg_queue_destroy(queue) }

    package func next() -> String? {
        guard !Task.isCancelled else { return nil }
        return sg_queue_next(queue).map { String(cString: $0) }
    }

    package func finish(written: Int = 0, skipped: Int = 0, failed: Int = 0) {
        progress = sg_queue_finish(queue, written, skipped, failed)
    }
}
