import CryptoKit
import Foundation
import Grain

extension Checks {
    static func exportFailureChecks(engine: Imaging, root: URL) async throws {
        let files = FileManager.default
        let folder = root.appending(path: "failures")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let input = folder.appending(path: "sample.jpg")
        try fixture(at: input, stripes: true)
        let jpeg = try await engine.ingest(input)
        var options = ExportOptions()
        options.prefix = "cancelled"
        let cancelled = Task { [options] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await engine.deliver(options.plan([jpeg])[0], folder: folder, options: options)
        }
        do {
            _ = try await cancelled.value
            throw Failure("Accepted a cancelled export")
        } catch is CancellationError {
            try expect(!files.fileExists(atPath: folder.appending(path: "cancelled-0001.jpg").path), "a cancelled export leaves no JPEG")
        }

        // The RAW header is valid, but the strip is empty.
        let accepted = folder.appending(path: "accepted.dng"), layout = try acceptedDNG
        try layout.write(to: accepted)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(jpeg)) as? [String: Any] ?? [:]
        fields["url"] = accepted.absoluteString
        fields["digest"] = SHA256.hash(data: layout).map { String(format: "%02x", $0) }.joined()
        let broken = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        // ImageIO can produce a thumbnail and a full frame from half a JPEG.
        let truncated = folder.appending(path: "truncated.jpg")
        let bytes = try Data(contentsOf: input)
        let fragment = bytes.prefix(bytes.count / 2)
        try fragment.write(to: truncated)
        do {
            _ = try await engine.ingest(truncated)
            throw Failure("Imported half a JPEG")
        } catch let failure as Failure {
            try expect(failure.errorDescription == "The JPEG is damaged or incomplete.", "refuse a truncated JPEG on import")
        }
        // Earlier catalogues can already contain a matching digest for the partial file.
        fields["url"] = truncated.absoluteString
        fields["digest"] = SHA256.hash(data: fragment).map { String(format: "%02x", $0) }.joined()
        let partial = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        // This file has other bytes than at import.
        let replaced = folder.appending(path: "replaced.jpg")
        try files.copyItem(at: input, to: replaced)
        let changed = try await engine.ingest(replaced)
        try (Data(contentsOf: replaced) + [0]).write(to: replaced)

        options.prefix = "batch"
        let photos = [(broken, "damaged"), (changed, "changed since import"),
                      (partial, "The JPEG is damaged or incomplete."), (jpeg, nil)]
        for (index, (photo, reason)) in photos.enumerated() {
            options.startNumber = index + 1
            let report = try await engine.deliver(options.plan([photo])[0], folder: folder, options: options)
            if let reason {
                try expect(report.failed.count == 1 && report.failed[0].contains(reason) && report.written.isEmpty,
                           "photo \(index + 1) fails with its reason and leaves no JPEG")
            } else {
                try expect(report.failed.isEmpty && report.written.count == 1, "the export of photo \(index + 1) continues after a failure")
            }
        }
    }

    // The GR III layout from Zig/gr3_dng.zig at ISO 500, with an empty image strip.
    static var acceptedDNG: Data {
        get throws {
            guard let packed = Data(base64Encoded: """
                bZE7TgMxEIbH3uWhCAhEWVZBASxRJIqAA9CQKEiLI5KgiIJHQ4foKKlQlAaaIAoOQEVNnQJR+QQU0OUQ1Fl+r80+gFn948+z47HH\
                lrJGs0Q0TxNyiYG08ozTGsYxJovgIngCLjAnzmkxlzhGAXd5a9Y+gguKoRJywEXFURkxcEVNkQOugquW6+CaykVrj8GnytRfgs4s\
                e5Q2Lz5nZMzw2Af+cJ6I23MuQI7lGWja8kYfe9j8B+zrpfpaTtXxLet+yqmc4cCJeuf47gemXxyA+yrJKakkZ0W5Uc45AqvK1Bzt\
                Eq0rc4dXcMLyNdyWSnoc2rV9Tv8Yy7zbX+vJZndfyHYjkJ1ANLvtw0bnZFMcHO1tC2H/Bj0hpRTGMjGiF9R4YxTv8FvaPfNscARd\
                3IShntT1K6eUg+Z0x3ixJ9xwGbwDvYNfEQs/wk9GlTtzj1+2qW8=
                """) else { throw Failure("Invalid GR III fixture") }
            return try (packed as NSData).decompressed(using: .zlib) as Data
        }
    }

    // A small uncompressed Bayer gradient. Core Image can decode it, but the
    // camera readers reject its layout.
    static func syntheticDNG(model: String, at url: URL) throws {
        let width = 768, height = 512
        func le<T: FixedWidthInteger>(_ values: [T]) -> Data { values.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        } }
        let text = Data(model.utf8) + [0]
        let matrix: [Int32] = [32405, -15371, -4985, -9693, 18760, 415, 556, -2040, 10572].flatMap { [$0, 10000] }
        var fields: [(tag: UInt16, type: UInt16, count: Int, data: Data)] = [
            (254, 4, 1, le([UInt32(0)])), (256, 4, 1, le([UInt32(width)])), (257, 4, 1, le([UInt32(height)])),
            (258, 3, 1, le([UInt16(16)])), (259, 3, 1, le([UInt16(1)])), (262, 3, 1, le([UInt16(32803)])),
            (271, 2, text.count, text), (272, 2, text.count, text), (273, 4, 1, Data(count: 4)), (274, 3, 1, le([UInt16(1)])),
            (277, 3, 1, le([UInt16(1)])), (278, 4, 1, le([UInt32(height)])), (279, 4, 1, le([UInt32(width * height * 2)])),
            (33421, 3, 2, le([UInt16(2), 2])), (33422, 1, 4, Data([0, 1, 1, 2])), (50706, 1, 4, Data([1, 4, 0, 0])),
            (50707, 1, 4, Data([1, 1, 0, 0])), (50708, 2, text.count, text), (50714, 3, 1, le([UInt16(512)])),
            (50717, 4, 1, le([UInt32(16383)])), (50721, 10, 9, le(matrix)), (50728, 5, 3, le([UInt32](repeating: 1, count: 6))),
            (50778, 3, 1, le([UInt16(21)]))
        ]
        let start = 8 + 2 + 12 * fields.count + 4
        let pixels = start + fields.reduce(0) { $0 + ($1.data.count > 4 ? ($1.data.count + 1) & ~1 : 0) }
        fields[8].data = le([UInt32(pixels)])
        var file = Data("II".utf8) + le([UInt16(42)]) + le([UInt32(8)]) + le([UInt16(fields.count)])
        var extra = Data()
        for field in fields {
            file += le([field.tag, field.type]) + le([UInt32(field.count)])
            if field.data.count > 4 {
                file += le([UInt32(start + extra.count)])
                extra += field.data + Data(count: field.data.count & 1)
            } else {
                file += field.data + Data(count: 4 - field.data.count)
            }
        }
        file += Data(count: 4) + extra
        file += le((0..<width * height).map { UInt16(512 + ($0 % width) * 12) })
        try file.write(to: url)
    }
}
