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

package struct Film: Hashable, Codable, Sendable {
    package enum Key: String, CaseIterable, Codable, Sendable {
        case n1, n6, n8, n9, c3, s1, s2, s4, b1, b3, b2, b4

        package var title: String {
            switch self {
            case .n1: "Soft"
            case .n6: "Everyday"
            case .n8: "Deep"
            case .n9: "Cool"
            case .c3: "Cinema"
            case .s1: "Natural"
            case .s2: "Vivid"
            case .s4: "Warm"
            case .b1: "Classic"
            case .b3: "Fast"
            case .b2: "Silver"
            case .b4: "Frost"
            }
        }

        package var monochrome: Bool {
            switch self {
            case .b1, .b2, .b3, .b4: true
            default: false
            }
        }
    }

    package let key: Key
    package let version: Int
    package var strength = 100.0
    package var push = 0.0
    package var grain = 25.0
    fileprivate var suspended = false

    package init(_ key: Key) {
        self.key = key
        version = 1
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let name = try fields.decode(String.self, forKey: .key)
        guard let key = Key(rawValue: name) else { throw Failure("Unknown film profile “\(name)”.") }
        self.key = key
        version = try fields.decode(Int.self, forKey: .version)
        guard version == 1 else { throw Failure("This version of \(key.title) needs a different version of flowstate.") }
        strength = try fields.decode(Double.self, forKey: .strength)
        grain = try fields.decode(Double.self, forKey: .grain)
        push = try fields.decode(Double.self, forKey: .push)
        suspended = try fields.decode(Bool.self, forKey: .suspended)
        guard (0...100).contains(strength), (0...100).contains(grain), (0...2).contains(push),
              key != .b3 || push == 0 else { throw Failure("Invalid settings for \(key.title).") }
    }
}

package enum Profile: Hashable, Codable, Sendable {
    case colour, mono, film(Film)

    package static let allCases: [Profile] = [.colour, .mono] + Film.Key.allCases.map { .film(Film($0)) }

    package init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let name = try? value.decode(String.self) {
            // Legacy camera profile names never identify film, even Vivid or Soft.
            self = sg_map_profile(name, nil, nil, nil, false, false).selection == SG_MONOCHROME ? .mono : .colour
        } else {
            self = .film(try value.decode(Film.self))
        }
    }

    package func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .film(let film): try value.encode(film)
        case .colour, .mono: try value.encode(rawValue)
        }
    }

    package var rawValue: String {
        switch self {
        case .colour: "Colour"
        case .mono: "Monochrome"
        case .film(let film): film.key.rawValue
        }
    }

    package var film: Film? {
        guard case .film(let film) = self, !film.suspended else { return nil }
        return film
    }

    package var title: String { film?.key.title ?? (isMonochrome ? "Monochrome" : "Colour") }
    package var isMonochrome: Bool { film?.key.monochrome ?? (self != .colour) }

    package func treatment(monochrome: Bool) -> Profile {
        if film != nil, monochrome == isMonochrome { return self }
        return monochrome ? .mono : .colour
    }

    package var toggled: Profile {
        guard case .film(var film) = self else { return isMonochrome ? .colour : .mono }
        film.suspended.toggle()
        return .film(film)
    }
}

package struct BasicEdits: Hashable, Codable, Sendable {
    package var highlights = 0.0, shadows = 0.0, whites = 0.0, blacks = 0.0
    package var texture = 0.0, clarity = 0.0, dehaze = 0.0
    package var profile = Profile.colour
    package init() {}

    mutating func assign(_ key: String, value: Double) -> Bool {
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
