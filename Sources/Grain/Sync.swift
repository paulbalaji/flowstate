import Foundation
import GrainZig

package enum EditGroup: String, CaseIterable, Sendable {
    // Raw values are persisted in named subsets, independent of display labels.
    case profile, whiteBalance, exposure, contrast, highlights, shadows, whites, blacks
    case texture, clarity, dehaze, vibrance, saturation, parametricCurve, pointCurve
    case mixer, grayMixer, grading, calibration, sharpening, luminanceNoise, colorNoise
    case lensProfile, distortion, lensVignette, transform, vignette, grain, crop

    package var title: String {
        switch self {
        case .profile: "Profile"
        case .whiteBalance: "White Balance"
        case .exposure: "Exposure"
        case .contrast: "Contrast"
        case .highlights: "Highlights"
        case .shadows: "Shadows"
        case .whites: "Whites"
        case .blacks: "Blacks"
        case .texture: "Texture"
        case .clarity: "Clarity"
        case .dehaze: "Dehaze"
        case .vibrance: "Vibrance"
        case .saturation: "Saturation"
        case .parametricCurve: "Parametric Curve"
        case .pointCurve: "Point Curve"
        case .mixer: "Colour Mixer"
        case .grayMixer: "B&W Mix"
        case .grading: "Colour Grading"
        case .calibration: "Calibration"
        case .sharpening: "Sharpening"
        case .luminanceNoise: "Luminance Noise"
        case .colorNoise: "Colour Noise"
        case .lensProfile: "Lens Profile"
        case .distortion: "Distortion"
        case .lensVignette: "Lens Vignetting"
        case .transform: "Transform"
        case .vignette: "Post-Crop Vignette"
        case .grain: "Grain"
        case .crop: "Crop & Rotation"
        }
    }

    package static let standard: Set<EditGroup> = {
        let groups = sg_standard_edit_groups()
        return Set(allCases.filter {
            switch $0 {
            case .profile: groups.profile
            case .whiteBalance: groups.white_balance
            case .exposure, .contrast, .highlights, .shadows, .whites, .blacks: groups.tone
            case .texture, .clarity, .dehaze, .vibrance, .saturation: groups.presence
            case .parametricCurve, .pointCurve: groups.curves
            case .mixer, .grayMixer: groups.mixer
            case .grading: groups.grading
            case .calibration: groups.calibration
            case .sharpening, .luminanceNoise, .colorNoise: groups.detail
            case .lensProfile, .distortion, .lensVignette: groups.lens
            case .transform: groups.transform
            case .vignette, .grain: groups.effects
            case .crop: groups.crop
            }
        })
    }()
}

extension Edits {
    package var modifiedGroups: Set<EditGroup> {
        // Imported presets can store explicit zeros in otherwise neutral settings.
        var source = self
        if tint == 0 { source.tint = nil }
        if vibrance == 0 { source.vibrance = nil }
        if var channels = colour {
            channels.mixer = channels.mixer.filter { $0.value != ColourControl() }
            if channels.grayMixer?.values.allSatisfy({ $0 == 0 }) == true { channels.grayMixer = nil }
            channels.grading = channels.grading.filter { $0.value != ColourControl() }
            channels.primaries = channels.primaries.filter { $0.value != ColourControl() }
            source.colour = channels
        }
        let request = Request(targets: [], source: source, previous: nil, selected: [],
                              engine: source.profile.usesEngine, modified: true)
        let names: [String] = (try? request.run()) ?? []
        return Set(names.compactMap(EditGroup.init(rawValue:)))
    }

    private struct Request: Encodable {
        let defaults = Edits.neutralGroups
        let channel = ColourControl()
        let targets: [Edits]
        let source: Edits
        let previous: Edits?
        let selected: [String]
        let engine: Bool
        let modified: Bool

        func run<T: Decodable>() throws -> T {
            let bytes = Array(try JSONEncoder().encode(self))
            var size = 0
            guard let result = sg_edits(bytes, bytes.count, &size) else { throw Failure("Could not apply the settings.") }
            defer { sg_bytes_free(result, size) }
            let data = Data(bytesNoCopy: result, count: size, deallocator: .none)
            return try JSONDecoder().decode(T.self, from: data)
        }
    }

    package func applying(to targets: [Edits], groups: Set<EditGroup> = [], previous: Edits? = nil) throws -> [Edits] {
        // Bound the transient JSON arena even for Select All on a large shoot.
        let selected = groups.map(\.rawValue)
        var results = [Edits]()
        results.reserveCapacity(targets.count)
        for start in stride(from: 0, to: targets.count, by: 256) {
            let batch = Array(targets[start..<min(start + 256, targets.count)])
            let values: [Edits] = try Request(targets: batch, source: self, previous: previous, selected: selected,
                                              engine: profile.usesEngine, modified: false).run()
            results.append(contentsOf: values)
        }
        return results
    }

    package mutating func apply(_ source: Edits, groups: Set<EditGroup>) {
        if let updated = try? source.applying(to: [self], groups: groups).first { self = updated }
    }

    package mutating func sync(from previous: Edits, to current: Edits) {
        if let updated = try? current.applying(to: [self], previous: previous).first { self = updated }
    }
}
