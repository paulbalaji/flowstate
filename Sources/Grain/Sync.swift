import Foundation
import GrainZig

package enum EditGroup: String, CaseIterable, Codable, Sendable {
    // Raw values are persisted in named subsets, independent of display labels.
    case profile, whiteBalance, exposure, contrast, highlights, shadows, whites, blacks
    case texture, clarity, dehaze, vibrance, saturation, parametricCurve, pointCurve
    case mixer, grayMixer, grading, calibration, sharpening, luminanceNoise, colorNoise
    case distortion, lensVignette, transform, rotation, vignette, grain, crop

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
        case .distortion: "Distortion"
        case .lensVignette: "Lens Vignetting"
        case .transform: "Transform"
        case .rotation: "Rotate (Transform)"
        case .vignette: "Post-Crop Vignette"
        case .grain: "Grain"
        case .crop: "Crop & 90° Turns"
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
            case .distortion, .lensVignette: groups.lens
            case .transform, .rotation: groups.transform
            case .vignette, .grain: groups.effects
            case .crop: groups.crop
            }
        })
    }()
}

extension Photo {
    package var modifiedGroups: Set<EditGroup> {
        var groups = edits.modifiedGroups
        if isRaw {
            if edits.rawColour == Edits.rawDefaults.rawColour { groups.remove(.colorNoise) }
            else { groups.insert(.colorNoise) }
        }
        return groups
    }

    // Photo-specific groups such as gradients belong here only by explicit
    // selection. Heal belongs to the original and stays out of the picker.
    package var presetGroups: Set<EditGroup> {
        modifiedGroups.subtracting([.whiteBalance, .exposure, .crop, .rotation])
    }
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
        let request = Request(targets: [], source: source, previous: nil, selected: [], modified: true)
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

    // RAW temperature and tint are absolute. A finished picture has only
    // shifts from its own white balance. Neither pair transfers to the other.
    package func applying(to photos: [Photo], fromRaw: Bool, groups: Set<EditGroup>, previous: Edits?,
                          preservingBalance: Set<Photo.ID> = []) throws -> (edits: [Edits], skipped: Int) {
        var values = try applying(to: photos.map(\.edits), groups: groups, previous: previous)
        let balance = previous.map { $0.white != white || $0.warmth != warmth || $0.tint != tint } ?? groups.contains(.whiteBalance)
        var skipped = 0
        if balance {
            // A relative RAW adjustment belongs to the offline original.
            // Copy it only once its own As Shot value has been resolved.
            let pending = fromRaw && relativeBalance
            for i in photos.indices where pending || photos[i].isRaw != fromRaw || preservingBalance.contains(photos[i].id) {
                let target = photos[i].edits
                values[i].white = photos[i].isRaw ? target.white : nil
                values[i].warmth = photos[i].isRaw ? 0 : target.warmth
                values[i].tint = photos[i].isRaw ? nil : target.tint
                skipped += 1
            }
        }
        return (values, skipped)
    }

    private func applying(to targets: [Edits], groups: Set<EditGroup> = [], previous: Edits? = nil) throws -> [Edits] {
        // Bound the transient JSON arena even for Select All on a large shoot.
        let selected = groups.map(\.rawValue)
        // Apply once to a selection with identical settings. White balance
        // eligibility is still checked per original by the caller.
        if targets.count > 1, let first = targets.first, targets.dropFirst().allSatisfy({ $0 == first }) {
            let values: [Edits] = try Request(targets: [first], source: self, previous: previous, selected: selected, modified: false).run()
            return Array(repeating: values[0], count: targets.count)
        }
        var results = [Edits]()
        results.reserveCapacity(targets.count)
        for start in stride(from: 0, to: targets.count, by: 256) {
            let batch = Array(targets[start..<min(start + 256, targets.count)])
            let values: [Edits] = try Request(targets: batch, source: self, previous: previous, selected: selected, modified: false).run()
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
