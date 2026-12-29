import Foundation
import Grain
import SQLite3

extension Checks {
    @MainActor static func receiptChecks(_ original: Photo, raw: Photo, engine: Imaging, folder: URL) async throws {
        let root = folder.appending(path: "Receipts")
        let catalogue = try Catalogue.fixture(at: root)
        let journal = Catalogue.Journal(catalogue)
        func receipts(_ url: URL, in library: Catalogue) async throws -> [ExportRecord] {
            let result = try await Catalogue.Journal(library).findOriginal(url, in: library.load(), engine: engine)
            return result.matches.compactMap { $0.exact ? $0.record : nil }
        }
        var copy = original.copyVersion()
        copy.edits.exposure = 1.234567890123456
        copy.edits.crop = .square
        let delivered = copy.edits
        try catalogue.save([original, copy])
        var options = ExportOptions()
        options.longEdge = 200
        for format in [ExportFormat.jpeg, .tiff] {
            options.format = format
            options.prefix = "Print"
            let batch = try await engine.prepareExport([copy], catalogue: [original, copy], folder: root, options: options)
            var changed = copy
            changed.edits = Edits()
            try catalogue.save([changed])
            let start = Int64(Date().timeIntervalSince1970)
            let report = try await engine.export(batch, journal: journal)[0]
            guard let url = report.written.first else { throw Failure("Missing delivery. \(report.failed)") }
            let renamed = root.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: renamed)
            let records = try await receipts(renamed, in: Catalogue.fixture(at: root))
            guard let record = records.first else { throw Failure("Missing export record") }
            try expect(records.count == 1 && record.photo.url == copy.url && record.photo.virtualCopy == copy.virtualCopy &&
                       record.photo.digest == copy.digest && record.edits == delivered && record.settings == options &&
                       record.rendering == Rendering.current && record.finished >= start,
                       "\(format) fingerprint recovers exact copy and frozen edits after rename and reopen")
            try fixture(at: renamed, stripes: false)
            try expect(try await receipts(renamed, in: catalogue).isEmpty, "changed pixels cannot match an exact receipt by name")
        }

        // An external change before the final check must roll back the receipt.
        options.format = .jpeg
        options.conflict = .replace
        let success = try await engine.deliver(options.plan([copy])[0], folder: root, options: options, journal: journal)
        guard let file = success.written.first else { throw Failure("Missing replacement fixture") }
        let prior = try await receipts(file, in: catalogue).count
        let saved = root.appending(path: "Old.jpg")
        let batch = try await engine.prepareExport([copy], catalogue: [original], folder: root, options: options) { url in
            try FileManager.default.moveItem(at: url, to: saved)
            try Data([5]).write(to: file, options: .atomic)
        }
        let failed = try await engine.export(batch, journal: journal)[0]
        let after = try await receipts(saved, in: catalogue)
        try expect(try failed.failed.count == 1 && failed.written.isEmpty && after.count == prior &&
                   Data(contentsOf: file) == Data([5]), "failed publication leaves no export record")
        let stale = try await engine.prepareExport([copy], catalogue: [original], folder: root, options: options) { _ in
            throw POSIXError(.ENOTSUP)
        }
        let other = Catalogue.Journal(try Catalogue.fixture(at: root))
        try catalogue.save([original.copyVersion()])
        let refused = try await engine.export(stale, journal: other)[0]
        try expect(try refused.failed == ["\(file.lastPathComponent) · The project changed elsewhere. Reopen it before saving."] &&
                   refused.replaced.isEmpty && Data(contentsOf: file) == Data([5]), "a stale catalogue leaves the previous export in place")
        // A missing original added since planning still owns its recovery name.
        let reserved = root.appending(path: file.deletingPathExtension().lastPathComponent + "-2.jpg")
        try fixture(at: reserved, stripes: true)
        try catalogue.save([try await engine.ingest(reserved)])
        try FileManager.default.removeItem(at: reserved)
        // A reader allows BEGIN IMMEDIATE but prevents COMMIT after the rename.
        do {
            var reader: OpaquePointer?
            defer { sqlite3_close(reader) }
            guard sqlite3_open(root.appending(path: "Shoot.flowstate").path, &reader) == SQLITE_OK,
                  sqlite3_exec(reader, "BEGIN; SELECT * FROM photos", nil, nil, nil) == SQLITE_OK else { throw Failure("Missing reader") }
            let reports = try await engine.export(stale, journal: journal)
            let report = reports[0]
            try expect(try report.written == [file] && report.replaced[file] != nil && stale.retry(reports) == nil &&
                       report.recordFailures.count == 1 && Data(contentsOf: file) != Data([5]) &&
                       !FileManager.default.fileExists(atPath: reserved.path),
                       "a failed receipt keeps the finished replacement and recovery location out of retry")
        }

        // The failed receipt owns the head of the save queue. Retry it
        // after the reader lets go, without replacing the delivered file.
        try expect(catalogue.saves.failure != nil, "a failed receipt waits for retry")
        let published = try FileStamp(file)
        catalogue.saves.retry()
        try await catalogue.saves.drain()
        let retried = try await receipts(file, in: catalogue)
        try expect(try FileStamp(file) == published && retried.first?.edits == delivered,
                   "retry records the receipt without republishing the file")

        // A previously removed original returns after replacement was confirmed.
        try fixture(at: file, stripes: true)
        let protected = try await engine.ingest(file)
        let previous = try Data(contentsOf: file)
        let confirmed = try await engine.prepareExport([copy], catalogue: [original], folder: root, options: options) { _ in
            throw POSIXError(.ENOTSUP)
        }
        try catalogue.save([protected])
        let result = try await engine.export(confirmed, journal: journal)[0]
        try expect(try result.failed == ["\(file.lastPathComponent) · Original photo protected."] &&
                   result.written.isEmpty && Data(contentsOf: file) == previous, "a restored original survives confirmed replacement")
        var alternate = raw.copyVersion()
        alternate.edits.exposure = -1
        try catalogue.save([raw, alternate])
        options.format = .raw
        let copies = try await engine.prepareExport([raw, alternate], catalogue: [raw, alternate], folder: root, options: options)
        let results = try await engine.export(copies, journal: journal)
        let matches = try await receipts(raw.url, in: catalogue)
        // The two workers can publish in either order. Undo must restore that order below.
        try expect(results.flatMap(\.written).count == 2 && matches.count == 2 &&
                   matches.contains { $0.photo.virtualCopy == alternate.virtualCopy && $0.edits == alternate.edits } &&
                   matches.contains { $0.photo.virtualCopy == nil && $0.edits == raw.edits },
                   "identical exported bytes retain both source versions")
        let removed = try catalogue.remove([alternate])
        let remaining = try await receipts(raw.url, in: catalogue)
        try catalogue.restore(removed, as: [alternate])
        let restored = try await receipts(raw.url, in: catalogue)
        try expect(remaining.map(\.photo.virtualCopy) == [nil] && restored.map(\.edits) == matches.map(\.edits) &&
                   restored.map(\.finished) == matches.map(\.finished), "removing a copy preserves shared exports and Undo restores delivery order")
        let backup = root.appending(path: "Proofs.flowstate")
        try await catalogue.backup(to: backup)
        try expect(try await receipts(saved, in: Catalogue.project(backup, cache: root)).first?.edits == delivered,
                   "catalogue backup includes the delivered state")
    }
}
