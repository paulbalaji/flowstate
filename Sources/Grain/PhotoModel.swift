import Foundation
import GrainZig

// Swift owns the typed snapshots used by native views and image services.
// Filtering never copies their edits, and indices expire on the next refresh.
package struct VisiblePhotos: RandomAccessCollection {
    package let photos: [Photo]
    package let slots: [Int]
    package var startIndex: Int { 0 }
    package var endIndex: Int { slots.count }
    package subscript(index: Int) -> Photo { photos[slots[index]] }
    package init(_ photos: [Photo] = [], slots: [Int] = []) {
        self.photos = photos
        self.slots = slots
    }
}

// The first search uses a snapshot. Rows changed or appended while the
// snapshot is being indexed carry their own, more recent text from then on.
package struct PhotoSearch: Sendable {
    fileprivate var bytes = [UInt8]()
    fileprivate var offsets = [0]

    package init(_ photos: [Photo]) {
        var fields = Fields()
        offsets.reserveCapacity(photos.count + 1)
        for photo in photos {
            _ = fields.search(photo)
            offsets.append(fields.bytes.count)
        }
        bytes = fields.bytes
    }
}

extension String {
    // Catalogue text crosses into byte comparisons in Zig. File identities stay exact.
    var catalogueText: String {
        utf8.allSatisfy { $0 < 128 } ? self : precomposedStringWithCanonicalMapping
    }
}

private extension Flag {
    var code: UInt8 { self == .pick ? 1 : self == .reject ? 2 : 0 }
}

struct Fields {
    var bytes = [UInt8]()
    mutating func raw(_ value: String) -> sg_span {
        let start = bytes.count
        bytes.append(contentsOf: value.utf8)
        return sg_span(start: start, length: bytes.count - start)
    }

    mutating func put(_ value: String) -> sg_span {
        raw(value.catalogueText)
    }

    mutating func search(_ p: Photo) -> sg_span {
        let fields = [p.name, p.camera, p.lens, p.displayCapture, p.settings, p.photographer,
                      p.copyright ?? "", p.exif?.serial ?? ""] + p.albums + p.keywords
        return put(fields.joined(separator: "\0").folding(options: .caseInsensitive, locale: .current))
    }

    mutating func record(_ p: Photo, folder: String, searchable: Bool) -> sg_record {
        var r = sg_record()
        r.key = raw(p.catalogueKey)
        r.digest = raw(p.needsDetails ? "" : p.digest)
        r.folder = raw(folder)
        r.credit = put(p.photographer)
        r.albums = put(p.albums.joined(separator: "\0"))
        let exif = p.cameraSettings
        r.search = searchable ? search(p) : raw("")
        r.camera = put(p.camera.trimmingCharacters(in: .whitespacesAndNewlines))
        if case .text(let body) = MetadataField.body.value(of: p) { r.body = put(body) }
        else { r.body = put("") }
        r.lens = put(p.lens.trimmingCharacters(in: .whitespacesAndNewlines))
        r.capture = put(p.displayCapture.trimmingCharacters(in: .whitespacesAndNewlines))
        r.focal = exif.focalLength ?? 0
        r.aperture = exif.aperture ?? 0
        r.iso = exif.iso ?? 0
        r.shutter = exif.shutter ?? 0
        r.rating = Int64(p.rating)
        r.flag = p.flag.code
        r.master_length = p.virtualCopy == nil ? 0 : p.url.path.utf8.count
        return r
    }

    mutating func value(_ v: MetadataValue, field: MetadataField) -> sg_value {
        switch v {
        case .missing: return sg_value()
        case .number(let n): return sg_value(text: sg_span(), number: n, kind: 2)
        case .text(let s) where field == .flag:
            let n = ["Unflagged", "Picked", "Rejected"].firstIndex(of: s) ?? -1
            return sg_value(text: sg_span(), number: Double(n), kind: 2)
        case .text(let s): return sg_value(text: put(s), number: 0, kind: 1)
        }
    }
}

package final class PhotoModel {
    private let model = sg_model_create()!
    package private(set) var count = 0
    package init() {}
    deinit { sg_model_destroy(model) }

    package func beginSearch() { sg_model_begin_search(model) }
    package var search: PhotoSearch?
    package var updated = IndexSet()
    package var rawReview = IndexSet()
    package func update(_ photos: [Photo], at slots: [Int], searchable: Bool = false,
                        restoring: [UInt64]? = nil, folder: (Int) -> String = { _ in "" }) {
        guard !slots.isEmpty else { return }
        var fields = Fields()
        let rows = slots.map {
            var row = fields.record(photos[$0], folder: folder($0), searchable: searchable)
            row.updated = updated.contains($0)
            row.raw_review = rawReview.contains($0)
            return row
        }
        precondition(restoring == nil || restoring?.count == rows.count)
        sg_model_update(model, fields.bytes, rows, slots, rows.count, restoring)
        count = restoring == nil ? max(count, slots.max()! + 1) : count + slots.count
    }

    package func mark(_ value: Photo.Mark, at slot: Int) -> UInt64 {
        sg_model_mark(model, slot, Int64(value.rating), value.flag.code)
    }

    package func remove(_ slots: [Int]) {
        for slot in slots.reversed() {
            updated.remove(slot)
            updated.shift(startingAt: slot + 1, by: -1)
            rawReview.remove(slot)
            rawReview.shift(startingAt: slot + 1, by: -1)
        }
        sg_model_remove(model, slots, slots.count)
        count -= slots.count
    }

    package func slot(_ id: UInt64) -> Int? {
        let slot = sg_model_slot(model, id)
        return slot < 0 ? nil : slot
    }

    package func offline(_ slots: [Int]) {
        sg_model_offline(model, slots, slots.count)
    }

    package func find(_ key: Photo.ID?, visible: Bool = false) -> Int? {
        guard let key else { return nil }
        let result = sg_model_find(model, key.value, visible)
        return result < 0 ? nil : result
    }

    package func positions(_ ids: Set<Photo.ID>, visible: Bool = false) -> [Int] {
        guard !ids.isEmpty else { return [] }
        var fields = Fields()
        let keys = ids.map { fields.raw($0.value) }
        return [Int](unsafeUninitializedCapacity: ids.count) { buffer, n in
            n = sg_model_positions(model, fields.bytes, keys, keys.count, visible, buffer.baseAddress)
        }
    }

    package func duplicate(_ digest: String) -> Bool { sg_model_duplicate(model, digest) }

    package func identities(_ keys: [Photo.ID]) throws -> [UInt64] {
        var fields = Fields()
        let references = keys.map { fields.raw($0.value) }
        var ids = [UInt64](repeating: 0, count: keys.count)
        guard sg_model_identities(model, fields.bytes, references, keys.count, &ids) else {
            throw Failure("The photos changed. Try again.")
        }
        return ids
    }

    package func query(_ filter: SavedFilter, scope: Int = SG_ALL, term: String = "",
                       recursive: Bool = false, ordering: Int = SG_ADDED,
                       facet: MetadataField? = nil) -> (slots: [Int], counts: [Int]) {
        guard count > 0 else { return ([], []) }
        var fields = Fields()
        let words = filter.search.split(whereSeparator: \.isWhitespace).joined(separator: "\0")
        let query = sg_query(term: scope == SG_FOLDER ? fields.raw(term) : fields.put(term), credit: fields.put(filter.credit),
                             words: fields.put(words.folding(options: .caseInsensitive, locale: .current)),
                             stars: Int64(filter.stars), scope: UInt8(scope), ordering: UInt8(ordering),
                             exact: filter.exact, recursive: recursive)
        func index(_ field: MetadataField) -> Int { MetadataField.allCases.firstIndex(of: field)! }
        let ranges = filter.metadata.ranges.map { field, range in
            sg_constraint(low: fields.value(range.lowerBound, field: field),
                          high: fields.value(range.upperBound, field: field), field: UInt8(index(field)))
        }
        var counts = [Int](repeating: 0, count: facet == nil ? 0 : count)
        let slots = [Int](unsafeUninitializedCapacity: count) { buffer, n in
            n = sg_model_query(model, query, fields.bytes, ranges, ranges.count, buffer.baseAddress,
                               Int32(facet.map(index) ?? -1), &counts, search?.bytes ?? [], search?.offsets ?? [0],
                               (search?.offsets.count ?? 1) - 1)
        }
        return (slots, counts)
    }

    package static func matches(_ photo: Photo, filter: SavedFilter) -> Bool {
        let model = PhotoModel()
        model.update([photo], at: [0], searchable: !filter.search.isEmpty)
        return !model.query(filter).slots.isEmpty
    }
}

extension PhotoModel {
    package final class Inverse {
        fileprivate var ids: [UInt64]
        fileprivate enum Values {
            case edits([Edits])
            case photos([(Photo, Bool)])
        }
        fileprivate let values: Values

        fileprivate init(_ ids: [UInt64], _ values: Values) {
            self.ids = ids
            self.values = values
        }
    }

    package func inverse(_ photos: [Photo], slots: [Int], replacingWith changes: [Photo], editsOnly: Bool) -> Inverse {
        let ids = slots.map { sg_model_identity(model, $0) }
        if editsOnly { return Inverse(ids, .edits(slots.map { photos[$0].edits })) }
        return Inverse(ids, .photos(zip(slots, changes).map { (photos[$0], photos[$0].edits != $1.edits) }))
    }

    package func discard(_ slots: [Int], from inverse: Inverse) -> Bool {
        let count = inverse.ids.count
        return sg_inverse_discard(model, &inverse.ids, count, slots, slots.count)
    }

    package func resolve(_ inverse: Inverse, in photos: [Photo]) throws -> ([Int], [Photo]) {
        var slots = [Int](), records = [Photo]()
        for (i, id) in inverse.ids.enumerated() where id != 0 {
            guard let slot = slot(id) else { throw Failure("A photo is no longer in this project.") }
            var photo = photos[slot]
            switch inverse.values {
            case .edits(let edits): photo.edits = edits[i]
            case .photos(let snapshots):
                let (snapshot, restoresEdits) = snapshots[i]
                var restored = photo.restoringChanges(from: snapshot)
                // Reconnecting a drive can resolve As Shot between a rating and its undo.
                if !restoresEdits { restored.edits = photo.edits }
                photo = restored
            }
            slots.append(slot)
            records.append(photo)
        }
        return (slots, records)
    }

    package func remember(_ edits: Edits, at slot: Int) {
        guard let data = try? JSONEncoder().encode(edits) else { return }
        sg_history_push(model, slot, Array(data), data.count)
    }

    package func history(_ key: Photo.ID) -> [Edits]? {
        guard let slot = find(key) else { return nil }
        var length = 0
        guard let bytes = sg_history(model, slot, &length) else { return nil }
        defer { sg_bytes_free(bytes, length) }
        return try? JSONDecoder().decode([Edits].self, from: Data(bytesNoCopy: bytes, count: length, deallocator: .none))
    }
}
