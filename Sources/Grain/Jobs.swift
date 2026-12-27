import GrainZig

package struct JobQueue {
    package private(set) var progress = sg_progress()

    package init(count: Int, workers: Int = 1) {
        progress.total = count
        progress.workers = workers
    }

    package mutating func next() -> Int? {
        guard !Task.isCancelled else { return nil }
        let slot = sg_queue_next(&progress)
        return slot < 0 ? nil : slot
    }

    package mutating func finish(written: Int = 0, skipped: Int = 0, failed: Int = 0) {
        sg_queue_finish(&progress, written, skipped, failed)
    }
}
