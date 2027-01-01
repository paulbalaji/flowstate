import Foundation

package struct ShootingStats: Sendable {
    package struct Count: Sendable {
        package private(set) var total = 0, picks = 0
        package var keeperRate: Double? { total > 0 ? Double(picks) / Double(total) : nil }

        fileprivate mutating func add(_ flag: Flag) {
            total += 1
            if flag == .pick { picks += 1 }
        }
    }

    package let field: MetadataField
    package let size: PhotoCount
    package private(set) var overall = Count()
    package private(set) var rejected = 0, unflagged = 0
    package private(set) var counts = [MetadataValue: Count]()
    /// One file of a pair is picked and the other rejected. The sidebar filters files, so it shows such a photo in both places.
    package private(set) var divided = false

    /// A RAW and its JPEG are one photo with one row and one flag. A pick counts before a rejection, and what the RAW doesn't say comes from the JPEG.
    package init(_ photos: [Photo], by field: MetadataField) {
        self.field = field
        let pairs = photos.contains(where: \.isRaw) ? PhotoCount.listing(photos).jpeg : [:]
        size = PhotoCount(files: photos.count, pairs: pairs.count)
        let paired = Set(pairs.values)
        let jpegs = Dictionary(photos.lazy.filter { $0.virtualCopy == nil && paired.contains($0.url) }.map { ($0.url, $0) }) { first, _ in first }
        for photo in photos {
            let original = photo.virtualCopy == nil
            if original, jpegs[photo.url] != nil { continue } // Counted with its RAW.
            let jpeg = original ? pairs[photo.url].flatMap { jpegs[$0] } : nil
            let flags = [photo.flag, jpeg?.flag ?? .none], flag = flags.contains(.pick) ? Flag.pick : flags.contains(.reject) ? .reject : .none
            if flags.contains(.pick), flags.contains(.reject) { divided = true }
            overall.add(flag)
            if flag == .reject { rejected += 1 }
            if flag == .none { unflagged += 1 }
            let value = field.value(of: photo)
            counts[value == .missing ? jpeg.map(field.value) ?? value : value, default: Count()].add(flag)
        }
    }
}
