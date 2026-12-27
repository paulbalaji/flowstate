import Foundation
import Grain

extension Checks {
    @MainActor static func receiptChecks(_ original: Photo, raw: Photo, engine: Imaging, folder: URL) async throws {
        let root = folder.appending(path: "Receipts")
        let catalogue = try Catalogue(at: root)
        let journal = Catalogue.Journal(catalogue)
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
            let records = try Catalogue(at: root).exports(of: renamed)
            guard let record = records.first else { throw Failure("Missing export record") }
            try expect(records.count == 1 && record.photo.url == copy.url && record.photo.virtualCopy == copy.virtualCopy &&
                       record.photo.digest == copy.digest && record.edits == delivered && record.settings == options &&
                       record.rendering == Rendering.current && record.finished >= start,
                       "\(format) fingerprint recovers exact copy and frozen edits after rename and reopen")
            try Data([0, 1]).write(to: renamed)
            do {
                _ = try catalogue.exports(of: renamed)
                throw Failure("Changed file matched by name")
            } catch let failure as Failure where failure.errorDescription == "This file is not from this catalogue." {}
        }

        // An arrival between moving the previous file and publication must
        // roll back the new receipt, even when the bytes have been seen before.
        options.format = .jpeg
        options.conflict = .replace
        let success = try await engine.deliver(options.plan([copy])[0], folder: root, options: options, journal: journal)
        guard let file = success.written.first else { throw Failure("Missing replacement fixture") }
        let prior = try catalogue.exports(of: file).count
        let saved = root.appending(path: "Old.jpg")
        let batch = try await engine.prepareExport([copy], catalogue: [original], folder: root, options: options) { url in
            try FileManager.default.moveItem(at: url, to: saved)
            try Data([5]).write(to: url, options: .withoutOverwriting)
        }
        let failed = try await engine.export(batch, journal: journal)[0]
        try expect(try failed.failed.count == 1 && failed.written.isEmpty && catalogue.exports(of: saved).count == prior &&
                   Data(contentsOf: file) == Data([5]), "failed publication leaves no export record")
        var alternate = raw.copyVersion()
        alternate.edits.exposure = -1
        try catalogue.save([raw, alternate])
        options.format = .raw
        let copies = try await engine.prepareExport([raw, alternate], catalogue: [raw, alternate], folder: root, options: options)
        let results = try await engine.export(copies, journal: journal)
        let matches = try catalogue.exports(of: raw.url)
        try expect(results.flatMap(\.written).count == 2 && matches.map(\.photo.virtualCopy) == [alternate.virtualCopy, nil] &&
                   matches.map(\.edits) == [alternate.edits, raw.edits], "identical exported bytes retain both source versions")
        let backup = root.appending(path: "Proofs.flowstate")
        try await catalogue.backup(to: backup)
        try expect(try Catalogue.project(backup, cache: root).exports(of: saved).first?.edits == delivered,
                   "catalogue backup includes the delivered state")
    }
}
