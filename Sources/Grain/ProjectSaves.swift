import Foundation
import GrainZig

extension Catalogue {
    /// Only a worker job touches the live connection between submission and acknowledgement.
    /// The workspace owns the order, the visible edits and the Undo stack.
    @MainActor package final class Saves {
        private struct Connection: @unchecked Sendable { let catalogue: Catalogue }
        private unowned let catalogue: Catalogue
        private let writer = DispatchQueue(label: "flowstate.project", qos: .userInitiated)
        private struct Change {
            let name: String
            let token = UUID().uuidString
            let write: @Sendable (Catalogue) throws -> Void
        }
        private var changes = [Change]()
        private var waiting = [CheckedContinuation<Void, Never>]()
        package private(set) var running = false
        package private(set) var revision = 0
        package private(set) var failure: String?
        package var refused: ((String) -> Void)?
        package var sealed = false

        init(_ catalogue: Catalogue) { self.catalogue = catalogue }

        package func submit(_ name: String, _ write: @escaping @Sendable (Catalogue) throws -> Void) throws {
            guard !sealed else { throw Failure("The project is closing.") }
            revision &+= 1
            changes.append(Change(name: name, write: write))
            if !running { advance() }
        }

        package func retry() {
            guard failure != nil else { return }
            failure = nil
            advance()
        }

        private func advance() {
            running = false
            guard let change = changes.first, failure == nil else {
                for waiter in waiting { waiter.resume() }
                waiting.removeAll()
                return
            }
            running = true
            writer.async { [self, connection = Connection(catalogue: catalogue)] in
                let db = connection.catalogue
                let result = Result {
                    try db.attempt(change.token) { try change.write(db) }
                }
                DispatchQueue.main.async { [self, connection] in
                    defer { withExtendedLifetime(connection) {} }
                    switch result {
                    case .success: changes.removeFirst()
                    case .failure(let error):
                        let message = "Couldn’t save \(change.name). " + error.localizedDescription
                        failure = message
                        refused?(message)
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
        package func perform<T: Sendable>(_ work: @escaping @Sendable (Catalogue) throws -> T) async throws -> T {
            try await beginExclusive()
            defer { endExclusive() }
            return try await withCheckedThrowingContinuation { answer in
                writer.async { [connection = Connection(catalogue: catalogue)] in
                    answer.resume(with: Result { try work(connection.catalogue) })
                }
            }
        }
    }
}

extension Catalogue.Saves {
    // Native Undo can be invoked before remove() even enters SQLite.
    // Only the serial writer reads or fills the returned pages.
    package final class Removed: @unchecked Sendable {
        fileprivate var pages: Catalogue.Removal?
    }

    package func remove(_ photos: [Photo], undoClassic: Bool = false, restoringEdits: [Photo] = [],
                        forgetting: Bool = false) throws -> Removed {
        let removed = Removed()
        try submit(photos.first?.name ?? "the import") {
            removed.pages = try $0.remove(photos, undoClassic: undoClassic, restoringEdits: restoringEdits, forgetting: forgetting)
        }
        return removed
    }

    package func restore(_ removed: Removed, as records: [Photo], reapplyingEdits: [Photo] = []) throws {
        try submit(records.first?.name ?? "the import") {
            guard let pages = removed.pages else { throw Failure("The removal didn’t finish.") }
            try $0.restore(pages, as: records, reapplyingEdits: reapplyingEdits)
        }
    }
}
