import Foundation
import Observation

extension Project {
    /// Only a worker job touches the live connection between submission and acknowledgement.
    /// The workspace owns the order, the visible edits and the Undo stack.
    @MainActor @Observable package final class Saves {
        private struct Connection: @unchecked Sendable { let project: Project }
        private unowned let project: Project
        private let writer = DispatchQueue(label: "flowstate.project", qos: .userInitiated)
        struct Change: Sendable {
            // Time asleep doesn't count towards pausing edits.
            let submitted = SuspendingClock.now
            let name: String
            let write: @Sendable (Project) throws -> Void
        }
        private let limit = 8
        private var changes = [Change]()
        package var hasPendingChanges: Bool { !changes.isEmpty }
        // Retry exactly the failed batch. The drive may have saved it before
        // disappearing, and new edits may already be waiting behind it.
        @ObservationIgnored private var failedBatch: (count: Int, token: String)?
        @ObservationIgnored private var warning: Task<Void, Never>?
        package private(set) var notice: String?
        package private(set) var paused = false

        // Date both deadlines from the oldest change, even when it arrived
        // during a read. Further edits must not restart the clock.
        private func updateProgress() {
            guard let first = changes.first, failure == nil else {
                notice = nil
                paused = false
                return
            }
            let showAfter = Duration.milliseconds(500)
            let age = first.submitted.duration(to: .now)
            paused = changes.count >= limit || age >= .seconds(3)
            if paused || age >= showAfter {
                let count = changes.count == 1 ? "1 change" : "\(changes.count) changes"
                notice = "Saving… " + count + (paused ? " · Editing, Undo and Redo paused" : "")
            } else { notice = nil }
            guard !paused, warning == nil else { return }
            let deadline = first.submitted + (notice == nil ? showAfter : .seconds(3))
            warning = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .suspending) }
                catch { return }
                self?.warning = nil
                self?.updateProgress()
            }
        }

        private var waiting = [CheckedContinuation<Void, Never>]()
        package private(set) var running = false
        package private(set) var revision = 0
        package private(set) var failure: String?
        package var refused: (() -> Void)?
        package var beforeRelink: ((Set<Photo.ID>) throws -> Void)?
        package var sealed = false

        init(_ project: Project) { self.project = project }

        package func submit(_ name: String, finishingGesture: Bool = false, _ write: @escaping @Sendable (Project) throws -> Void) throws {
            guard !sealed else { throw Failure("The project is closing.") }
            if let failure, !finishingGesture { throw Failure(failure) }
            if let first = changes.first, first.submitted.duration(to: .now) >= .seconds(3) { updateProgress() }
            // A pause stops new edits. Leave room for the release of a gesture
            // already on screen, even if the batch ahead of it just failed.
            guard !paused || finishingGesture && changes.count <= limit else {
                throw Failure("Wait for the project to finish saving.")
            }
            revision &+= 1
            changes.append(Change(name: name, write: write))
            if failure != nil { return } // Only Try Again restarts the failed batch.
            if running { updateProgress() } else { advance() }
        }

        package func retry() {
            guard failure != nil else { return }
            failure = nil
            advance()
        }

        // Releasing the provisional row numbers writes nothing. Do it once
        // the writer has finished using them, even if Stop met a full queue.
        @ObservationIgnored private var releaseOrder = false
        package func finishAdding() {
            if running || !changes.isEmpty { releaseOrder = true }
            else { project.finishAdding() }
        }

        private func advance() {
            running = false
            warning?.cancel()
            warning = nil
            updateProgress()
            if releaseOrder, changes.isEmpty {
                releaseOrder = false
                project.finishAdding()
            }
            guard !changes.isEmpty, failure == nil else {
                for waiter in waiting { waiter.resume() }
                waiting.removeAll()
                return
            }
            running = true
            let batch = failedBatch ?? (count: changes.count, token: UUID().uuidString)
            let retry = failedBatch != nil
            writer.async { [self, changes, connection = Connection(project: project)] in
                let result = Result {
                    try connection.project.saveBatch(changes.prefix(batch.count), token: batch.token, retry: retry)
                }
                DispatchQueue.main.async { [self, connection] in
                    defer { withExtendedLifetime(connection) {} }
                    switch result {
                    case .success:
                        failedBatch = nil
                        self.changes.removeFirst(batch.count)
                    case .failure(let error):
                        failedBatch = batch
                        failure = error.localizedDescription
                        refused?()
                    }
                    advance()
                }
            }
        }

        package func drain() async throws {
            while running { await withCheckedContinuation { waiting.append($0) } }
            if let failure { throw Failure(failure) }
        }

        func beginExclusive() async throws {
            try await drain()
            try Task.checkCancellation()
            guard !sealed else { throw CancellationError() }
            running = true
        }

        func endExclusive() { advance() }

        /// A read or an operation which publishes only on success. Edits accepted
        /// while it runs follow it on this connection.
        package func perform<T: Sendable>(_ work: @escaping @Sendable (Project) throws -> T) async throws -> T {
            try await beginExclusive()
            defer { endExclusive() }
            return try await withCheckedThrowingContinuation { answer in
                writer.async { [connection = Connection(project: project)] in
                    answer.resume(with: Result { try work(connection.project) })
                }
            }
        }
    }
}

extension Project.Saves {
    // Native Undo can be invoked before remove() even enters SQLite.
    // Only the serial writer reads or fills the returned pages.
    package final class Removed: @unchecked Sendable {
        fileprivate var pages: Project.Removal?
    }

    package func remove(_ photos: [Photo], undoClassic: Bool = false, restoringEdits: [Photo] = [],
                        forgetting: Bool = false) throws -> Removed {
        let removed = Removed()
        try submit(photos.first?.name ?? "the import") {
            removed.pages = try $0.remove(photos, undoClassic: undoClassic, restoringEdits: restoringEdits, forgetting: forgetting)
        }
        return removed
    }

    package func restore(_ removed: Removed, as records: [Photo], reapplyingEdits: [Photo] = [], saving resolved: Set<Photo.ID> = []) throws {
        try submit(records.first?.name ?? "the import") {
            guard let pages = removed.pages else { throw Failure("The removal didn’t finish.") }
            try $0.restore(pages, as: records, reapplyingEdits: reapplyingEdits)
            // Update may have written its file again in the meantime, and what that says goes with it.
            let changed = records.filter { $0.recipe != nil || resolved.contains($0.id) }
            if !changed.isEmpty { try $0.save(changed) }
        }
    }
}
