import CryptoKit
import Foundation
import GrainZig
import ImageIO

package struct ClockSuggestion: Equatable, Sendable {
    package let targetSerial: String
    package let seconds: Int
    package let support: Int
    package let residual: Int

    // Preview and explicit confirmation must use the same unchanged records.
    package func targets(in photos: [Photo]) -> [Photo] {
        let shift = TimeCorrection.shift(seconds: seconds)
        return photos.filter { $0.exif?.serial == targetSerial && shift.preview($0) != nil }
    }
}

package enum TimeCorrection: Sendable {
    case shift(seconds: Int)
    case reset

    package static func align(from reference: String, to target: String) -> Self? {
        var from = reference, to = target
        var seconds: Int64 = 0
        let aligned = from.withUTF8 { a in
            to.withUTF8 { b in
                sg_capture_align(a.baseAddress, a.count, b.baseAddress, b.count, &seconds)
            }
        }
        return aligned ? .shift(seconds: Int(seconds)) : nil
    }

    // Each pair marks one event on the clock being corrected and its reference.
    // Translate identifiers to exact, call-local integers for the Zig boundary.
    package static func suggest(_ pairs: [(Photo, Photo)]) -> ClockSuggestion? {
        var ids = [String: Int]()
        func id(_ value: String?) -> Int {
            guard let value, !value.isEmpty else { return 0 }
            if let known = ids[value] { return known }
            let next = ids.count + 1
            ids[value] = next
            return next
        }
        var events = [sg_clock_pair]()
        var targetSerial: String?
        for (target, reference) in pairs {
            guard case let .shift(seconds)? = align(from: target.displayCapture, to: reference.displayCapture) else { continue }
            targetSerial = target.exif?.serial
            events.append(sg_clock_pair(target: id(target.digest), reference: id(reference.digest),
                                        target_body: id(target.exif?.serial), reference_body: id(reference.exif?.serial),
                                        seconds: Int64(seconds)))
        }
        var result = sg_clock_suggestion()
        guard let targetSerial,
              events.withUnsafeMutableBufferPointer({ sg_capture_suggest($0.baseAddress, $0.count, &result) })
        else { return nil }
        return ClockSuggestion(targetSerial: targetSerial, seconds: Int(result.seconds),
                               support: result.support, residual: Int(result.residual))
    }

    // The preview and catalogue commit must skip exactly the same frames.
    package func preview(_ photo: Photo) -> String? {
        let (reset, seconds): (Bool, Int64) = switch self {
        case .shift(let offset): (false, Int64(offset))
        case .reset: (true, 0)
        }
        var original = photo.capture, displayed = photo.displayCapture
        var result = original.withUTF8 { a in
            displayed.withUTF8 { b in
                sg_capture_adjust(a.baseAddress, a.count, b.baseAddress, b.count, reset, seconds)
            }
        }
        switch result.action {
        case SG_CAPTURE_RESTORE: return original
        case SG_CAPTURE_SHIFT:
            return withUnsafeBytes(of: &result.timestamp) { String(decoding: $0, as: UTF8.self) }
        default: return nil
        }
    }

    package func apply(to photo: inout Photo) {
        guard let value = preview(photo) else { return }
        photo.correctedCapture = value == photo.capture ? nil : value
    }
}

extension Photo {
    static func rawTime(_ data: Data) -> [CFString: String] {
        data.withUnsafeBytes { bytes in
            let fields = sg_capture_raw_time(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            var result = [CFString: String]()
            result[kCGImagePropertyExifDateTimeOriginal] = fields.original.map(String.init(cString:))
            result[kCGImagePropertyExifDateTimeDigitized] = fields.digitised.map(String.init(cString:))
            result[kCGImagePropertyExifOffsetTimeOriginal] = fields.offset.map(String.init(cString:))
            result[kCGImagePropertyExifOffsetTimeDigitized] = fields.digitised_offset.map(String.init(cString:))
            result[kCGImagePropertyExifSubsecTimeOriginal] = fields.fraction.map(String.init(cString:))
            result[kCGImagePropertyExifSubsecTimeDigitized] = fields.digitised_fraction.map(String.init(cString:))
            return result
        }
    }

    var hasRawClock: Bool {
        var time = capture
        return isRaw && time.withUTF8 { sg_capture_valid($0.baseAddress, $0.count) }
    }

    static func rawCapture(_ data: Data) -> String? {
        guard var time = rawTime(data)[kCGImagePropertyExifDateTimeOriginal],
              time.withUTF8({ sg_capture_valid($0.baseAddress, $0.count) }) else { return nil }
        return time
    }

    private static func clockFields(_ data: Data) -> ArraySlice<sg_capture_field> {
        var fields = [sg_capture_field](repeating: .init(), count: Int(SG_CAPTURE_MAX_FIELDS))
        let count = data.withUnsafeBytes { bytes in
            sg_capture_ranges(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &fields)
        }
        return fields.prefix(count)
    }

    // Feed the imported time into the checksum at each matching date in
    // this file. Neither the source nor a second full buffer needs editing.
    func matchesOriginal(_ data: Data, hash: String) -> Bool {
        if hash == digest { return true }
        guard hasRawClock, data.count <= Imaging.originalLimit else { return false }
        let fields = Self.clockFields(data)
        guard !fields.isEmpty else { return false }
        let time = Data(capture.utf8)
        var restored = SHA256()
        data.withUnsafeBytes { bytes in
            var start = 0
            for field in fields {
                restored.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[start..<field.offset]))
                restored.update(data: time)
                start = field.offset + time.count
            }
            restored.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[start...]))
        }
        return PreviewKey.hex(restored.finalize()) == digest
    }

    // Only called on the exclusive temporary file, never on a source URL.
    // Keep the verified original in memory until the copy passes readback.
    func writeCorrectedRAW(in file: FileHandle, original: Data) throws -> Data? {
        var target = displayCapture
        let fields = Self.clockFields(original)
        guard !fields.isEmpty, target.withUTF8({ sg_capture_valid($0.baseAddress, $0.count) }) else { return nil }
        try file.write(contentsOf: original)
        let correction = Data(target.utf8)
        for field in fields {
            try file.seek(toOffset: UInt64(field.offset))
            try file.write(contentsOf: correction)
        }
        try Imaging.flush(file.fileDescriptor)
        try file.seek(toOffset: 0)
        let copy = try Imaging.readFile(file, limit: original.count)
        guard copy.count == original.count else { return nil }
        let verified = original.withUnsafeBytes { source in
            copy.withUnsafeBytes { result in
                target.withUTF8 { time in
                    fields.withUnsafeBufferPointer { ranges in
                        sg_capture_verified(source.bindMemory(to: UInt8.self).baseAddress,
                                            result.bindMemory(to: UInt8.self).baseAddress, result.count,
                                            ranges.baseAddress, ranges.count, time.baseAddress, time.count)
                    }
                }
            }
        }
        return verified ? copy : nil
    }

    func deliveryTime(raw: Data?) -> [CFString: String]? {
        var time = displayCapture
        guard time.withUTF8({ sg_capture_valid($0.baseAddress, $0.count) }) else { return nil }
        var result = [kCGImagePropertyExifDateTimeOriginal: time]
        let source: [CFString: Any]
        if let raw, !isRaw {
            guard let image = CGImageSourceCreateWithData(raw as CFData, nil),
                  let tags = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] else { return result }
            source = tags[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        } else if let raw {
            source = Self.rawTime(raw)
        } else {
            source = Self.properties(at: url)?[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        }
        // Verified RAW bytes can already carry a correction. Fractions and
        // time zones still belong to that shot, even after another shift.
        guard let original = source[kCGImagePropertyExifDateTimeOriginal] as? String,
              original == capture || (isRaw && raw != nil) else { return result }
        func precision(_ offset: CFString, _ fraction: CFString) {
            if let zone = source[offset] as? String, zone.wholeMatch(of: /[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)/) != nil {
                result[offset] = zone
            }
            if let digits = source[fraction] as? String, digits.wholeMatch(of: /[0-9]+/) != nil {
                result[fraction] = digits
            }
        }
        precision(kCGImagePropertyExifOffsetTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal)
        if source[kCGImagePropertyExifDateTimeDigitized] as? String == original {
            result[kCGImagePropertyExifDateTimeDigitized] = time
            precision(kCGImagePropertyExifOffsetTimeDigitized, kCGImagePropertyExifSubsecTimeDigitized)
        }
        return result
    }
}
