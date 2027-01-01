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
        // Earlier projects can already contain a matching digest for the partial file.
        fields["url"] = truncated.absoluteString
        fields["digest"] = SHA256.hash(data: fragment).map { String(format: "%02x", $0) }.joined()
        let partial = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        // This file has other bytes than at import.
        let replaced = folder.appending(path: "replaced.jpg")
        try files.copyItem(at: input, to: replaced)
        let changed = try await engine.ingest(replaced)
        try (Data(contentsOf: replaced) + [0]).write(to: replaced)

        options.prefix = "batch"
        let photos = [(broken, "Could not develop this RAW."), (changed, "changed since import"),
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

    // That header at ISO 25600 with noise in the strip, in the lossless JPEG of Zig/gr3_jpeg.zig.
    static var noisyDNG: Data {
        get throws {
            var file = try [UInt8](acceptedDNG), random: UInt32 = 1
            func patch(_ field: [UInt8], _ value: [UInt8]) throws {
                guard let at = file.indices.first(where: { file[$0...].starts(with: field) }) else { throw Failure("Changed GR III fixture") }
                file.replaceSubrange(at + 8..<at + 8 + value.count, with: value)
            }
            func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
            // The first directory again at the end, with both colour matrices.
            var rows = (0..<Int(file[8])).map { Array(file[10 + $0 * 12..<22 + $0 * 12]) }
            for (tag, matrix) in [(0x21, [65, -27, -3, -38, 100, 45, -1, 4, 72]), (0x22, [60, -14, -8, -46, 127, 21, -7, 15, 58])] {
                rows.append([UInt8(tag), 0xc6, 10, 0] + le(9) + le(file.count))
                file += matrix.flatMap { le($0) + le(100) }
            }
            // The EXIF directory again too, with a capture time after the ISO.
            rows.removeAll { $0.starts(with: [0x69, 0x87]) }
            rows.append([0x69, 0x87, 4, 0] + le(1) + le(file.count))
            let iso: [UInt8] = [0x27, 0x88, 3, 0] + le(1) + le(25600)
            let time: [UInt8] = [0x03, 0x90, 2, 0] + le(20) + le(file.count + 54)
            let converted: [UInt8] = [0x04, 0x90, 2, 0] + le(20) + le(file.count + 74)
            file += [4, 0]
            file += iso
            file += time
            file += converted
            file += [0x91, 0x92, 2, 0] + le(4) + Array("071".utf8) + [0]
            file += le(0)
            file += Array("2026:05:01 10:00:00".utf8) + [0]
            file += Array("2026:05:02 13:00:00".utf8) + [0]
            // A small uncompressed thumbnail for Add to read before Develop.
            rows.append([2, 1, 3, 0] + le(3) + le(file.count))
            file += [8, 0, 8, 0, 8, 0]
            let preview = file.count, width = 180, height = 120 // 3:2 like the 6000 by 4000 crop
            let previewLength = width * height * 3
            file += [UInt8](repeating: 128, count: previewLength)
            for (tag, value) in [(256, width), (257, height), (259, 1), (262, 2), (273, preview),
                                 (277, 3), (278, height), (279, previewLength), (284, 1)] {
                let type: UInt8 = tag == 273 || tag == 279 ? 4 : 3
                rows.append([UInt8(tag - 256), 1, type, 0] + le(1) + le(value))
            }
            file.replaceSubrange(4..<8, with: le(file.count))
            file += [UInt8(rows.count), 0] + rows.sorted { ($0[1], $0[0]) < ($1[1], $1[0]) }.joined() + le(0)
            let start = file.count, counts = [0, 2, 3, 1, 1, 1, 1, 1, 1, 1, 1, 2, 0, 0, 0, 0]
            let symbols: [UInt8] = [8, 9, 7, 5, 6, 4, 3, 2, 1, 0, 10, 11, 12, 13, 14]
            var codes = [(bits: UInt64, length: UInt64)](repeating: (0, 0), count: 15), next: UInt64 = 0, used = 0
            for (length, count) in counts.enumerated() {
                for symbol in symbols[used..<used + count] {
                    codes[Int(symbol)] = (next, UInt64(length + 1))
                    next += 1
                }
                used += count
                next <<= 1
            }
            file += [0xff, 0xd8, 0xff, 0xc3, 0, 14, 14, 0x0f, 0xe0, 0x0b, 0xf0, 2, 0, 0x11, 0, 1, 0x11, 0, 0xff, 0xc4, 0, 34, 0]
            file += counts.map { UInt8($0) } + symbols + [0xff, 0xe0, 0, 4, 0, 0, 0xff, 0xda, 0, 10, 2, 0, 0, 1, 0, 1, 0, 0]
            file.reserveCapacity(60_000_000)
            var pending: UInt64 = 0, waiting: UInt64 = 0
            func write(_ value: UInt64, _ length: UInt64) {
                pending = pending << length | value
                waiting += length
                while waiting >= 8 {
                    waiting -= 8
                    let byte = UInt8(truncatingIfNeeded: pending >> waiting)
                    file.append(byte)
                    if byte == 0xff { file.append(0) }
                }
            }
            var above = [8192, 8192]
            for _ in 0..<4064 {
                var left = above
                for x in 0..<6112 {
                    random = random &* 1_664_525 &+ 1_013_904_223
                    // The masked right edge stays at black.
                    let value = x < 6078 ? 200 + x / 8 + Int(random >> 22) : 64, change = value - left[x & 1]
                    let size = Int.bitWidth - abs(change).leadingZeroBitCount
                    write(codes[size].bits, codes[size].length)
                    if size > 0 { write(UInt64(change > 0 ? change : change + (1 << size) - 1), UInt64(size)) }
                    left[x & 1] = value
                    if x < 2 { above[x] = value }
                }
            }
            if waiting > 0 { write((1 << (8 - waiting)) - 1, 8 - waiting) }
            file += [0xff, 0xd9]
            // The strip of the header alone is four bytes at 656.
            let length = file.count - start
            try patch([0x11, 1, 4, 0, 1, 0, 0, 0] + le(656), le(start))
            try patch([0x17, 1, 4, 0, 1, 0, 0, 0] + le(4), le(length))
            try patch([0x27, 0x88, 3, 0, 1, 0, 0, 0], [0, 100])
            return Data(file)
        }
    }

    // A small uncompressed Bayer gradient with one matrix.
    static func syntheticDNG(model: String, at url: URL, omitting: UInt16? = nil, orientation: UInt16 = 1,
                             pattern: [UInt8] = [0, 1, 1, 2], xmp: String? = nil, width: Int = 768, height: Int = 512,
                             crop: (Int, Int)? = nil, noise: (shot: Double, read: Double)? = nil, grain: Int = 0) throws {
        func le<T: FixedWidthInteger>(_ values: [T]) -> Data { values.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        } }
        let text = Data(model.utf8) + [0]
        let matrix: [Int32] = [32405, -15371, -4985, -9693, 18760, 415, 556, -2040, 10572].flatMap { [$0, 10000] }
        var fields: [(tag: UInt16, type: UInt16, count: Int, data: Data)] = [
            (254, 4, 1, le([UInt32(0)])), (256, 4, 1, le([UInt32(width)])), (257, 4, 1, le([UInt32(height)])),
            (258, 3, 1, le([UInt16(16)])), (259, 3, 1, le([UInt16(1)])), (262, 3, 1, le([UInt16(32803)])),
            (271, 2, text.count, text), (272, 2, text.count, text), (273, 4, 1, Data(count: 4)), (274, 3, 1, le([orientation])),
            (277, 3, 1, le([UInt16(1)])), (278, 4, 1, le([UInt32(height)])), (279, 4, 1, le([UInt32(width * height * 2)])),
            (33421, 3, 2, le([UInt16(2), 2])), (33422, 1, 4, Data(pattern)), (50706, 1, 4, Data([1, 4, 0, 0])),
            (50707, 1, 4, Data([1, 1, 0, 0])), (50708, 2, text.count, text), (50714, 3, 1, le([UInt16(512)])),
            (50717, 4, 1, le([UInt32(16383)])), (50721, 10, 9, le(matrix)), (50728, 5, 3, le([UInt32](repeating: 1, count: 6))),
            (50778, 3, 1, le([UInt16(21)]))
        ]
        if let xmp { fields.insert((700, 1, xmp.utf8.count, Data(xmp.utf8)), at: 13) }
        if let crop {
            guard let level = fields.firstIndex(where: { $0.tag == 50721 }) else { throw Failure("Changed synthetic DNG") }
            fields.insert((50720, 3, 2, le([UInt16(crop.0), UInt16(crop.1)])), at: level)
        }
        if let noise { fields.append((51041, 12, 2, le([noise.shot.bitPattern, noise.read.bitPattern]))) }
        if let omitting { fields.removeAll { $0.tag == omitting } }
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
        let samples = (0..<width * height).map { (i: Int) -> UInt16 in
            let step: Int = i % width % 768 * 12, speck: Int = i &* 7919 % 104_729 % (grain + 1)
            return UInt16(512 + step + speck)
        }
        file += le(samples)
        try file.write(to: url)
    }
}
