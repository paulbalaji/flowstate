import Foundation
import GrainZig

/// Each entry owns one pin and shares its immutable strokes with previous edits.
/// Only the render or source search needs the whole ordered set.
package struct RepairRecord: Codable, Hashable, Sendable {
    private struct Entry: Codable, Hashable, Sendable {
        var json: String
        let strokes: [Data]

        init(_ set: OpaquePointer, _ index: Int, sharing prior: Entry? = nil) throws {
            var length = 0
            guard let bytes = sg_spots_entry(set, index, &length) else { throw Failure("Could not save this repair.") }
            json = String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
            if let prior {
                strokes = prior.strokes
            } else {
                var paths = [Data]()
                while let data = sg_spots_blob(set, index, paths.count, &length) {
                    paths.append(Data(bytes: data, count: length))
                }
                strokes = paths
            }
        }
    }

    private var entries: [Entry]
    private var width = 0
    private var height = 0
    package var count: Int { entries.count }
    package static let empty = RepairRecord(entries: [])

    private init(entries: [Entry]) { self.entries = entries }

    package init(copying set: OpaquePointer) throws {
        entries = try (0..<sg_spots_count(set)).map { try Entry(set, $0) }
    }

    func singleChange(from other: Self) -> Int? {
        guard entries.count > 1, entries.count == other.entries.count else { return nil }
        var change: Int?
        for i in entries.indices where entries[i] != other.entries[i] {
            if change != nil { return nil }
            change = i
        }
        return change
    }

    // Pin identifiers are local to a photo. Two users can edit the same
    // copied pin independently. Compare the settings and stroke hashes.
    func adding(to target: Self?) throws -> Self {
        guard let target else { return self }
        var result = target
        var ids = Set<String>(), seen = Set<NSDictionary>()
        for (index, entry) in try (target.written() + written()).enumerated() {
            guard var pin = try JSONSerialization.jsonObject(with: Data(entry.json.utf8)) as? [String: Any],
                  let id = pin.removeValue(forKey: "id") as? String else { throw Failure("Could not read this repair.") }
            let unique = seen.insert(pin as NSDictionary).inserted
            let used = !ids.insert(id).inserted
            guard index >= target.count, unique else { continue }
            var copy = entry
            if used {
                pin["id"] = UUID().uuidString
                copy.json = String(decoding: try JSONSerialization.data(withJSONObject: pin, options: [.sortedKeys]), as: UTF8.self)
            }
            result.entries.append(copy)
        }
        result.entries = try target.entries + result.written().dropFirst(target.count)
        return result
    }

    /// Zig writes each number one way only. JSONSerialization writes some of them with
    /// more digits, and then reads those as another number.
    private func written() throws -> [Entry] {
        try withSpots { set in try entries.indices.map { try Entry(set, $0, sharing: entries[$0]) } }
    }

    func read(_ handle: inout OpaquePointer?) -> Int32 {
        let original = width == 0 ? "null" : "[\(width),\(height)]"
        let spots = entries.map(\.json).joined(separator: ",")
        let json = #"{"version":1,"orientation":1,"original":\#(original),"spots":[\#(spots)]}"#
        // NSData owns a stable address, including for small inline Data values.
        let data = entries.flatMap(\.strokes).map { $0 as NSData }
        return withExtendedLifetime(data) {
            let blobs = data.map { sg_spot_blob(data: $0.bytes.assumingMemoryBound(to: UInt8.self), len: $0.length) }
            return Array(json.utf8).withUnsafeBufferPointer {
                sg_spots_read($0.baseAddress, $0.count, blobs, blobs.count, &handle)
            }
        }
    }

    package func withSpots<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var set: OpaquePointer?
        defer { sg_spots_release(set) }
        guard read(&set) == 0, let set else { throw Failure("Could not open the saved repairs.") }
        return try body(set)
    }

    package func item(_ index: Int) throws -> sg_repair {
        guard entries.indices.contains(index) else { throw Failure("Could not select the repair.") }
        return try Self(entries: [entries[index]]).withSpots { set in
            var item = sg_repair()
            guard sg_spots_item(set, 0, &item) else { throw Failure("Could not select the repair.") }
            return item
        }
    }

    package func editing(_ view: inout sg_spot_view, command: Int, index: Int, item: sg_repair,
                         path: [sg_spot_point], choose: (OpaquePointer) throws -> Void) throws -> Self? {
        var next = try fitted(width: view.width, height: view.height)
        if command == SG_REPAIR_ADD, index == count {
            // The full set supplies unique ids and enforces the total stroke limit.
            let entry = try next.withSpots { set in
                try Self.check(sg_spots_edit(set, &view, UInt32(command), index, item, path, path.count))
                try choose(set)
                return try Entry(set, index)
            }
            next.entries.append(entry)
        } else if entries.indices.contains(index), command == SG_REPAIR_UPDATE {
            let prior = entries[index]
            next.entries[index] = try Self(entries: [prior]).withSpots { set in
                try Self.check(sg_spots_edit(set, &view, UInt32(command), 0, item, nil, 0))
                return try Entry(set, 0, sharing: prior)
            }
        } else if entries.indices.contains(index), command == SG_REPAIR_DELETE {
            next.entries.remove(at: index)
        } else { throw Failure("Could not select the repair.") }
        return next.entries.isEmpty ? nil : next
    }

    package static func check(_ code: Int32) throws {
        switch code {
        case 0: return
        case 5: throw Failure("Move the source inside the photo.")
        case Int32(SG_SPOT_TOO_LARGE): throw Failure("Use a shorter stroke or a smaller brush. Each repair can cover up to 1% of the photo.")
        case 9: throw Failure("The stroke is too large for this photo. Paint shorter strokes.")
        default: throw Failure("Could not apply this repair.")
        }
    }

    package func fitted(width: Int, height: Int) throws -> Self {
        if self.width == width && self.height == height { return self }
        try withSpots { set in
            var view = sg_spot_view(width: width, height: height, settings: nil, orientation: 1)
            try Self.check(sg_spots_edit(set, &view, UInt32(SG_REPAIR_FIT), 0, sg_repair(), nil, 0))
        }
        var next = self
        next.width = width
        next.height = height
        return next
    }

    // Into the finished picture itself, before any control reads it.
    func apply(to samples: inout [UInt16], width: Int, height: Int, nativeEdge: Int) throws {
        try samples.withUnsafeMutableBufferPointer {
            guard let pixels = $0.baseAddress else { return }
            try apply(to: pixels, width: width, height: height, nativeEdge: nativeEdge)
        }
    }

    func apply(to pixels: UnsafeMutablePointer<UInt16>, width: Int, height: Int, nativeEdge: Int) throws {
        let edge = max(nativeEdge, width, height)
        try withSpots { try Self.check(sg_rgb_repair(pixels, width, height, edge, $0)) }
    }
}

/// A decoded picture at full size. A repaired copy shares every page that no repair touches.
final class PictureSamples: @unchecked Sendable {
    let pixels: UnsafeMutablePointer<UInt16>
    private let bytes: Int

    init(width: Int, height: Int) throws {
        bytes = width * height * 8
        pixels = try Imaging.allocatePages(bytes).bindMemory(to: UInt16.self, capacity: bytes / 2)
    }

    private init(_ copy: UnsafeMutableRawPointer?, bytes: Int) throws {
        guard let copy else { throw Failure("Not enough memory for this view.") }
        pixels = copy.assumingMemoryBound(to: UInt16.self)
        self.bytes = bytes
    }

    deinit { sg_pages_release(pixels, bytes) }

    func repairing(_ record: RepairRecord, width: Int, height: Int) throws -> PictureSamples {
        let next = try PictureSamples(sg_pages_copy(pixels, bytes), bytes: bytes)
        try record.apply(to: next.pixels, width: width, height: height, nativeEdge: 0)
        return next
    }
}
