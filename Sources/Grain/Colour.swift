package struct ColourControl: Codable, Sendable, Hashable {
    package var hue = 0.0
    package var saturation = 0.0
    package var luminance = 0.0
    package init() {}
}

package struct ColourEdits: Codable, Sendable, Hashable {
    package static let names = ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"]
    package static let hues: [Double] = [0, 30, 60, 120, 180, 240, 270, 300]
    package static let primaryNames = ["Red", "Green", "Blue"]
    package static let zones = ["Shadows", "Midtones", "Highlights", "Global"]
    package var mixer = [String: ColourControl]()
    package var grayMixer: [String: Double]?
    package var grading = [String: ColourControl]()
    package var primaries = [String: ColourControl]()
    package var blending = 50.0
    package var balance = 0.0
    package var shadowTint = 0.0
    package init() {}

    package mutating func setGrayMixer(_ name: String, value: Double) {
        guard Self.names.contains(name), (-100...100).contains(value) else { return }
        var bands = grayMixer ?? [:]
        bands[name] = value == 0 ? nil : value
        grayMixer = bands.isEmpty ? nil : bands
    }

    package mutating func setXMP(_ key: String, value: Double) -> Bool {
        guard value.isFinite else { return false }
        let signed = (-100...100).contains(value)
        let positive = (0...100).contains(value)
        switch key {
        case "ShadowTint" where signed: shadowTint = value
        case "ColorGradeBlending" where positive: blending = value
        case "SplitToningBalance" where signed, "ColorGradeBalance" where signed: balance = value
        default:
            if signed {
                for name in Self.names {
                    switch key {
                    case "HueAdjustment" + name: mixer[name, default: .init()].hue = value
                    case "SaturationAdjustment" + name: mixer[name, default: .init()].saturation = value
                    case "LuminanceAdjustment" + name: mixer[name, default: .init()].luminance = value
                    case "GrayMixer" + name: setGrayMixer(name, value: value)
                    case name + "Hue" where Self.primaryNames.contains(name):
                        primaries[name, default: .init()].hue = value
                    case name + "Saturation" where Self.primaryNames.contains(name):
                        primaries[name, default: .init()].saturation = value
                    default: continue
                    }
                    return true
                }
            }
            for name in Self.zones {
                let channel = name == "Global" ? name : String(name.dropLast())
                let prefix = "ColorGrade" + channel
                let split = name == "Shadows" || name == "Highlights"
                switch key {
                case prefix + "Hue" where (0...360).contains(value),
                     "SplitToning" + channel + "Hue" where split && (0...360).contains(value):
                    grading[name, default: .init()].hue = value
                case prefix + "Sat" where positive,
                     "SplitToning" + channel + "Saturation" where split && positive:
                    grading[name, default: .init()].saturation = value
                case prefix + "Lum" where signed: grading[name, default: .init()].luminance = value
                default: continue
                }
                return true
            }
            return false
        }
        return true
    }

    var hasGrading: Bool {
        grading.values.contains { $0.saturation != 0 || $0.luminance != 0 }
    }
}
