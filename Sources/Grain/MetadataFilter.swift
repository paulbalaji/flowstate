import Foundation

package struct CameraSettings: Equatable, Codable, Sendable {
    package var serial: String?
    var artist: String?
    var make: String?
    package var subsecond: String?
    package var focalLength, aperture, iso, shutter: Double?

    init(serial: String?, focalLength: Double?, aperture: Double?, iso: Double?, shutter: Double?) {
        self.serial = serial
        self.focalLength = focalLength
        self.aperture = aperture
        self.iso = iso
        self.shutter = shutter
    }

    package var display: String {
        var settings = [String]()
        if let mm = focalLength { settings.append(MetadataField.focalLength.label(.number(mm))) }
        if let f = aperture { settings.append(MetadataField.aperture.label(.number(f))) }
        if let s = shutter { settings.append(MetadataField.shutter.label(.number(s))) }
        if let iso { settings.append("ISO " + MetadataField.iso.label(.number(iso))) }
        return settings.joined(separator: "  ·  ")
    }

    // Old records only retained the rounded values shown in the inspector.
    // Reading those also works when the original is offline.
    init(legacy: String) {
        for part in legacy.split(separator: "·") {
            let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasSuffix(" mm") { focalLength = Double(text.dropLast(3)) }
            if text.hasPrefix("ƒ/") { aperture = Double(text.dropFirst(2)) }
            if text.hasPrefix("ISO ") { iso = Double(text.dropFirst(4)) }
            if text.hasSuffix(" s") {
                let seconds = text.dropLast(2)
                if seconds.hasPrefix("1/"), let denominator = Double(seconds.dropFirst(2)), denominator > 0 {
                    shutter = 1 / denominator
                } else { shutter = Double(seconds) }
            }
        }
    }
}

package enum MetadataValue: Comparable, Hashable, Codable, Sendable {
    case missing
    case text(String)
    case number(Double)

    static func label(_ text: String) -> Self {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? .missing : .text(clean)
    }

    static func positive(_ number: Double?) -> Self {
        guard let number, number.isFinite, number > 0 else { return .missing }
        return .number(number)
    }
}

package enum MetadataField: String, CaseIterable, Codable, Sendable {
    case flag = "Flag", camera = "Camera", body = "Body serial", lens = "Lens"
    case focalLength = "Focal length", aperture = "Aperture", iso = "ISO", shutter = "Shutter", capture = "Capture time"

    package var supportsRange: Bool {
        switch self {
        case .focalLength, .aperture, .iso, .shutter, .capture: true
        default: false
        }
    }

    package func value(of photo: Photo) -> MetadataValue {
        switch self {
        case .flag: return .text(photo.flag == .pick ? "Picked" : photo.flag == .reject ? "Rejected" : "Unflagged")
        case .camera: return .label(photo.camera)
        case .body:
            guard let serial = photo.exif?.serial, !serial.isEmpty else { return .missing }
            return .text(photo.camera.isEmpty ? serial : "\(photo.camera) · \(serial)")
        case .lens: return .label(photo.lens)
        case .focalLength: return .positive(photo.cameraSettings.focalLength)
        case .aperture: return .positive(photo.cameraSettings.aperture)
        case .iso: return .positive(photo.cameraSettings.iso)
        case .shutter: return .positive(photo.cameraSettings.shutter)
        case .capture: return .label(photo.displayCapture)
        }
    }

    package func label(_ value: MetadataValue) -> String {
        switch value {
        case .missing: return "Not recorded"
        case .text(let text): return text
        case .number(let number):
            switch self {
            case .focalLength: return String(format: "%g mm", number)
            case .aperture:
                let places = number < 1 ? 2 : 1
                let format = FloatingPointFormatStyle<Double>.number.locale(Locale(identifier: "en_US_POSIX"))
                return "ƒ/" + number.formatted(format.grouping(.never).precision(.fractionLength(0...places)))
            case .shutter:
                let reciprocal = 1 / number
                if number < 1, abs(reciprocal.rounded() - reciprocal) < 0.001 {
                    return String(format: "1/%.0f s", reciprocal)
                }
                return String(format: "%g s", number)
            default: return String(format: "%g", number)
            }
        }
    }
}

package struct MetadataFilter: Codable, Sendable, Equatable {
    package var ranges = [MetadataField: ClosedRange<MetadataValue>]()
    package init() {}

    package func matches(_ photo: Photo, excluding field: MetadataField? = nil) -> Bool {
        var filter = self
        if let field { filter.ranges[field] = nil }
        return PhotoModel.matches(photo, filter: SavedFilter(name: "", metadata: filter))
    }

    package func counts(for field: MetadataField, in photos: [Photo]) -> [MetadataValue: Int] {
        let model = PhotoModel()
        model.update(photos, at: Array(photos.indices))
        let pairs = PhotoCount.listing(photos).jpeg.map { (PathKey($0.key.path), PathKey($0.value.path)) }
        let result = model.query(SavedFilter(name: "", metadata: self), facet: field, pairs: pairs)
        return Dictionary(uniqueKeysWithValues: zip(result.slots, result.counts).map { (field.value(of: photos[$0]), $1) })
    }

    package mutating func select(_ field: MetadataField, value: MetadataValue, through end: MetadataValue? = nil) {
        if let end, field.supportsRange, value != .missing, end != .missing {
            ranges[field] = min(value, end)...max(value, end)
        } else {
            ranges[field] = value...value
        }
    }
}
