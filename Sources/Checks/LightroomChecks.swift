import Foundation
import Grain

extension Checks {
    /// The files as they are exported, through Add: where they are and with Copy.
    static func lightroomThroughAdd(_ jpeg: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default, base = folder.appending(path: "Lightroom Add")
        defer { try? files.removeItem(at: base) }
        func make(_ name: String) throws -> URL {
            let url = base.appending(path: name)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            return url.resolvingSymlinksInPath()
        }
        func add(_ url: URL, copy: URL? = nil) async throws -> Photo {
            let batch = try await ImportBatch(engine: engine, destination: copy, photographer: "", library: [])
            defer { Task { await engine.finishAdding() } }
            guard copy != nil else { return try await engine.reference(try await batch.list([url])[0]) }
            var ready: ImportBatch.Original?
            for file in try await batch.plan([url]).items {
                let result = try await batch.copy(file, second: nil)
                guard result.failures.isEmpty else { throw Failure("\(result.failures)") }
                if !file.sidecar { ready = result.item }
            }
            // The stand-in has a picture to list but no sensor data, so it's added where it now is.
            if let ready, url.pathExtension == "NEF" { return try await add(ready.url) }
            guard let ready, let photo = try await batch.open(ready, publish: { _ in true }) else { throw Failure("Copy added nothing") }
            return photo
        }
        for ext in ["NEF", "dng"] {
            let first = try ext == "dng" ? noisyDNG : Data(contentsOf: jpeg.url), second = first + [0, 0]
            let a = try make("A \(ext)").appending(path: "IMG_0001.\(ext)"), b = try make("B \(ext)").appending(path: "IMG_0001.\(ext)")
            try first.write(to: a)
            try second.write(to: b)
            var photo = try await add(a)
            if ext == "dng" {
                // A project saved before flowstate recorded a separate digest for the picture.
                var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] ?? [:]
                fields.removeValue(forKey: "dngDigest")
                photo = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
            }
            let other = try await add(b)
            guard photo.displayCapture == photo.capture, !photo.capture.isEmpty else { throw Failure("The original \(ext) has the time “\(photo.capture)” and shows “\(photo.displayCapture)”") }
            TimeCorrection.shift(seconds: 90).apply(to: &photo)
            photo.edits.exposure = 2
            photo.rating = 5
            let out = try make("Out \(ext)")
            func export(_ photo: Photo, edits: Bool, _ conflict: ExportConflict, format: ExportFormat = .raw) async throws -> DeliveryReport {
                var options = ExportOptions()
                (options.format, options.includeLightroomEdits, options.conflict) = (format, edits, conflict)
                return try await engine.export(engine.prepareExport([photo], catalogue: [photo], folder: out, options: options))[0]
            }
            guard let copy = try await export(photo, edits: true, .skip).written.first else { throw Failure("First export of \(ext) wrote no copy") }
            for back in [try await add(copy), try await add(copy, copy: make("Copied \(ext)"))] {
                guard back.capture == photo.capture, back.displayCapture == photo.displayCapture, back.edits == back.initialEdits, back.rating == 0
                else { throw Failure("Add of a \(ext) took \(back.capture) and \(back.displayCapture), not \(photo.displayCapture)") }
            }
            if ext == "dng" {
                var options = ExportOptions()
                (options.format, options.conflict) = (.raw, .replace)
                let batch = try await engine.prepareExport([photo], catalogue: [photo], folder: out, options: options)
                guard batch.replacements == [copy.lastPathComponent], batch.replacedEdits == 0 else {
                    throw Failure("A clock correction alone counted as Lightroom edits")
                }
                continue
            }
            // A RAW never lands beside the settings of another photo, whatever the tick says.
            let xmp = out.appending(path: "IMG_0001.xmp"), pair = try [copy, xmp].map { try Data(contentsOf: $0) }
            func untouched() throws -> Bool { try [copy, xmp].map { try Data(contentsOf: $0) } == pair }
            let reason = "IMG_0001.NEF · An XMP file with another photo’s edits already has this name."
            guard try await export(other, edits: false, .replace).skipped == [reason], try untouched() else { throw Failure("A RAW took the place of another beside its XMP file") }
            guard try await export(other, edits: false, .number).written.map(\.lastPathComponent) == ["IMG_0001-2.NEF"], try untouched() else { throw Failure("Number") }
            let both = try await export(other, edits: false, .replace, format: .both)
            guard both.skipped == [reason], try untouched() else { throw Failure("JPEG + RAW: \(both.skipped) \(both.failed)") }
            guard try await export(photo, edits: false, .replace).written == [copy], try untouched() else { throw Failure("A photo can't replace its own copy") }
            // The XMP file can come after the plan, or belong to another app.
            try files.removeItem(at: xmp)
            let batch = try await engine.prepareExport([other], catalogue: [other], folder: out, options: { var o = ExportOptions(); (o.format, o.conflict) = (.raw, .replace); return o }())
            try pair[1].write(to: xmp)
            let late = try await engine.export(batch)[0]
            guard late.written.isEmpty, late.failed == [reason], try untouched() else { throw Failure("A late XMP file: \(late.failed)") }
            try files.removeItem(at: copy)
            guard try await export(other, edits: false, .skip).skipped == [reason], try Data(contentsOf: xmp) == pair[1] else { throw Failure("A stray XMP file") }
            let foreign = Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"Other\"/>".utf8)
            try foreign.write(to: xmp)
            for conflict in [ExportConflict.skip, .replace] {
                guard try await export(photo, edits: false, conflict).skipped == ["IMG_0001.NEF · An XMP file from another app already has this name."],
                      try Data(contentsOf: xmp) == foreign, !files.fileExists(atPath: copy.path) else { throw Failure("Another app's XMP file") }
            }
            // Even if someone puts another RAW there by hand, it doesn't get the time.
            try pair[1].write(to: xmp)
            try second.write(to: copy)
            let stray = try await add(copy)
            guard stray.displayCapture == stray.capture, stray.capture == photo.capture else { throw Failure("Another photo took the corrected time") }
        }
        print("PASS exported copies go through Add with their corrected time, and no RAW or time ends up with another photo's XMP file")
    }
}
