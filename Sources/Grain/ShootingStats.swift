import Foundation

package struct ShootingStats: Sendable {
    package struct Count: Sendable {
        package let size: PhotoCount
        package let picks: Int
        package var total: Int { size.photos }
        package var keeperRate: Double? { total > 0 ? Double(picks) / Double(total) : nil }

        init(_ photos: [Photo]) {
            size = PhotoCount(photos)
            picks = PhotoCount(photos.filter { $0.flag == .pick }).photos
        }
    }

    package let field: MetadataField
    package let overall: Count
    package let rejected, unflagged: Int
    package let counts: [MetadataValue: Count]

    package init(_ photos: [Photo], by field: MetadataField) {
        self.field = field
        overall = Count(photos)
        // Files of one pair can carry different flags. Count each group as Library does.
        rejected = PhotoCount(photos.filter { $0.flag == .reject }).photos
        unflagged = PhotoCount(photos.filter { $0.flag == .none }).photos
        counts = Dictionary(grouping: photos, by: field.value).mapValues(Count.init)
    }
}
