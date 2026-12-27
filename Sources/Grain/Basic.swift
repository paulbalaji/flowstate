import Foundation
import GrainZig

package enum ExposureMatch: Equatable, Sendable {
    case matched(Double)
    case missingMetadata
    case outOfRange
}

extension Photo {
    private var captureExposure: sg_capture_exposure {
        let camera = cameraSettings
        return sg_capture_exposure(aperture: camera.aperture ?? 0, iso: camera.iso ?? 0, shutter: camera.shutter ?? 0)
    }

    package func matchedExposure(to reference: Photo) -> ExposureMatch {
        var result = 0.0
        switch sg_match_exposure(reference.captureExposure, reference.edits.exposure, captureExposure, &result) {
        case 0: return .matched(result)
        case 2: return .outOfRange
        default: return .missingMetadata
        }
    }
}

package enum BasicGroup: Sendable {
    case tone, presence
}

extension Edits {
    package mutating func reset(_ group: BasicGroup) {
        let fields = sg_basic_reset_fields(group == .presence, profile.isMonochrome)
        let defaults = Edits(), neutral = BasicEdits()
        // Imported presets can explicitly store neutral values. Leave those
        // records intact when there is nothing to reset.
        let wasNeutral = basic == neutral
        if fields.exposure { exposure = defaults.exposure }
        if fields.contrast { contrast = defaults.contrast }
        if fields.highlights { basic?.highlights = neutral.highlights }
        if fields.shadows { basic?.shadows = neutral.shadows }
        if fields.whites { basic?.whites = neutral.whites }
        if fields.blacks { basic?.blacks = neutral.blacks }
        if fields.texture { basic?.texture = neutral.texture }
        if fields.clarity { basic?.clarity = neutral.clarity }
        if fields.dehaze { basic?.dehaze = neutral.dehaze }
        if fields.vibrance, vibrance != 0 { vibrance = defaults.vibrance }
        if fields.saturation { saturation = defaults.saturation }
        if !wasNeutral, basic == neutral { basic = nil }
    }
}

package enum Profile: String, CaseIterable, Codable, Sendable {
    case colour = "Colour", mono = "Monochrome"

    package init(from decoder: Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        self = sg_map_profile(name, nil, nil, nil, false, false).selection == SG_MONOCHROME ? .mono : .colour
    }

    package var title: String { rawValue }
    package var isMonochrome: Bool { self == .mono }

    package func treatment(monochrome: Bool) -> Profile {
        monochrome ? .mono : .colour
    }
}

package struct BasicEdits: Hashable, Codable, Sendable {
    package var highlights = 0.0, shadows = 0.0, whites = 0.0, blacks = 0.0
    package var texture = 0.0, clarity = 0.0, dehaze = 0.0
    package var profile = Profile.colour
    package init() {}

    mutating func setXMP(_ key: String, value: Double) -> Bool {
        guard (-100...100).contains(value) else { return false }
        switch key {
        case "Highlights2012": highlights = value
        case "Shadows2012": shadows = value
        case "Whites2012": whites = value
        case "Blacks2012": blacks = value
        case "Texture": texture = value
        case "Clarity2012": clarity = value
        case "Dehaze": dehaze = value
        default: return false
        }
        return true
    }
}
