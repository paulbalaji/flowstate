import Foundation
import GrainZig

package enum ProfileAction: String, Encodable { case change, toggle, tile }

package enum EditGroup: String, CaseIterable, Codable, Sendable {
    // Raw values are persisted in named subsets, independent of display labels.
    case profile, whiteBalance, exposure, contrast, highlights, shadows, whites, blacks
    case texture, clarity, dehaze, vibrance, saturation, parametricCurve, pointCurve
    case mixer, grayMixer, grading, calibration, sharpening, luminanceNoise, colorNoise
    case distortion, lensVignette, transform, rotation, vignette, glow, grain, crop, heal, masks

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
        case .glow: "Glow"
        case .grain: "Grain"
        case .crop: "Crop & Rotation"
        case .heal: "Heal"
        case .masks: "Masks"
        }
    }
}

extension Photo {
    package var copyGroups: Set<EditGroup> { modifiedGroups.subtracting([.crop, .heal, .masks]) }

    package var modifiedGroups: Set<EditGroup> {
        var defaults = Edits.neutralGroups
        if isRaw { defaults.finishing = initialEdits.finishing }
        return effectiveSettings.modifiedGroups(from: defaults)
    }

    // Photo-specific groups such as gradients belong here only by explicit
    // selection. Heal belongs to the original, so no preset can hold it.
    package var presetGroups: Set<EditGroup> {
        modifiedGroups.subtracting([.whiteBalance, .exposure, .crop, .rotation, .heal, .masks])
    }
}

extension Edits {
    // Returning a slider to its start or importing a preset can leave explicit
    // zeros and empty groups. Compare those as absent without changing the saved edit.
    private var withoutExplicitZeros: Edits {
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
        return source
    }

    /// Compare what the renderer can draw. Leave the saved controls alone for
    /// Reset, Sync and the next time an effect is turned on.
    func effective(raw: Bool) -> Edits {
        var value = withoutExplicitZeros
        let neutral = Edits.neutralGroups
        value.lens = true // See undrawn.
        if !raw { value.white = nil }
        if value.basic == neutral.basic { value.basic = nil }
        if !profile.isMonochrome { value.colour?.grayMixer = nil }
        if value.colour?.hasGrading == false {
            let defaults = ColourEdits()
            value.colour?.grading = defaults.grading
            value.colour?.blending = defaults.blending
            value.colour?.balance = defaults.balance
        }
        if value.colour == neutral.colour { value.colour = nil }
        if let curves, !curves.hasParametricAdjustments,
           [curves.composite, curves.red, curves.green, curves.blue].allSatisfy(\.isIdentity) {
            value.curves = nil
        }
        if var f = finishing {
            let start = FinishingEdits()
            if f.sharpen == 0 { (f.radius, f.detail, f.masking) = (start.radius, start.detail, start.masking) }
            if f.luminance == 0 { (f.lumaDetail, f.lumaContrast) = (start.lumaDetail, start.lumaContrast) }
            if f.chroma == 0 { (f.chromaDetail, f.smoothness) = (start.chromaDetail, start.smoothness) }
            if f.lensAmount == 0 { f.lensMidpoint = start.lensMidpoint }
            if f.amount == 0 {
                (f.midpoint, f.roundness, f.feather, f.highlights) = (start.midpoint, start.roundness, start.feather, start.highlights)
            }
            if f.grain == 0 { (f.grainType, f.size, f.roughness) = (start.grainType, start.size, start.roughness) }
            if f.perspective?.matrix == [1, 0, 0, 0, 1, 0, 0, 0, 1] { f.perspective = nil }
            value.finishing = !raw && f == start ? nil : f
        } else if raw {
            value.finishing = Edits.rawDefaults.finishing
        }
        if glow?.active == false { value.glow = nil }
        if repairs?.active == false { value.repairs = nil }
        if masks?.active == false { value.masks = nil }
        return value
    }

    package var modifiedGroups: Set<EditGroup> {
        withoutExplicitZeros.modifiedGroups(from: .neutralGroups)
    }

    fileprivate func modifiedGroups(from defaults: Edits) -> Set<EditGroup> {
        let request = Request(defaults: defaults, targets: [], source: self, previous: nil, selected: [], modified: true)
        let names: [String] = (try? request.run()) ?? []
        return Set(names.compactMap(EditGroup.init(rawValue:)))
    }

    private struct Request: Encodable {
        var defaults = Edits.neutralGroups
        let channel = ColourControl()
        let targets: [Edits]
        let source: Edits
        let previous: Edits?
        let selected: [String]
        let modified: Bool
        var profileAction = ProfileAction.change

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
                          profileAction: ProfileAction = .change, preservingBalance: Set<Photo.ID> = [], cropOf origin: CGSize? = nil, preset: Bool = false,
                          removingLastSample: Bool = false,
                          asShot: (Photo) -> WhiteBalance? = { _ in nil }) throws -> (changes: [Transfer], skipped: PhotoCount, skippedLimits: [Photo]) {
        var targets = photos.map(\.edits), protected = preservingBalance
        // As Shot has no stored axes. A single slider needs the recipient's
        // other value. Never open a RAW on the main thread to find it.
        if fromRaw, let old = previous?.white, let white,
           (old.temperature == white.temperature) != (old.tint == white.tint) {
            for i in photos.indices where photos[i].isRaw && targets[i].white == nil {
                if !photos[i].pendingBalance, let own = asShot(photos[i]) { targets[i].white = own }
                else { protected.insert(photos[i].id) }
            }
        }
        let result = try applying(to: targets, groups: groups, previous: previous, profileAction: profileAction, removingLastSample: removingLastSample)
        var values = result.edits
        // Only transfers between photos combine local work. Internal group
        // restoration (including Undo and panel comparisons) still replaces it.
        if previous == nil {
            for i in photos.indices {
                let own = photos[i].edits
                if preset && groups.contains(.profile) {
                    values[i].profile = own.profile.applyingPreset(profile)
                }
                if groups.contains(.heal) {
                    values[i].repairs = try repairs.map { try $0.adding(to: own.repairs) } ?? own.repairs
                }
                if groups.contains(.masks), preset || masks?.hasSubject != true {
                    values[i].masks = masks.flatMap { MaskSet.add($0, to: own.masks) } ?? own.masks
                }
            }
        }
        let balance = previous.map { $0.white != white || $0.warmth != warmth || $0.tint != tint } ?? groups.contains(.whiteBalance)
        var skipped = [Photo]()
        if balance {
            // A relative RAW adjustment belongs to the offline original.
            // Copy it only once its own As Shot value has been resolved.
            let pending = fromRaw && relativeBalance
            for i in photos.indices where pending || photos[i].isRaw != fromRaw || protected.contains(photos[i].id) {
                let target = photos[i].edits
                values[i].white = target.white
                values[i].warmth = target.warmth
                values[i].tint = target.tint
                skipped.append(photos[i])
            }
        }
        // Turning can shrink a frame to fit, or expand it back to the whole photo.
        // Compare with the turn alone before treating that as a new frame.
        let angle = framing?.angle ?? 0
        func angleOnly() -> Bool {
            guard var prior = previous, prior.turns == turns, (prior.framing?.angle ?? 0) != angle else { return false }
            if prior.framing?.rect == framing?.rect { return true }
            guard let origin else { return false }
            let size = turns % 2 == 0 ? origin : CGSize(width: origin.height, height: origin.width)
            prior.setCrop(prior.cropFrame(photo: size).turned(to: angle))
            return prior.framing == framing && prior.crop == crop
        }
        let levelled = angleOnly()
        if levelled {
            for i in photos.indices {
                guard let size = photos[i].cropSize else { continue }
                let shown = values[i].turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
                let own = photos[i].edits.cropFrame(photo: shown)
                values[i].setCrop(own.turned(to: angle))
            }
        }
        let copiedCrop = previous.map { $0.framing != framing } ?? groups.contains(.crop)
        let transfers = photos.indices.map { i in
            let target = photos[i]
            // Sync collapses a group of zeros. On a RAW those zeros switch
            // Colour Noise off, including when copied from a JPEG.
            if values[i].finishing == nil, target.isRaw, target.edits.finishing != nil || groups.contains(.colorNoise) {
                values[i].finishing = FinishingEdits()
            }
            return target.edits.receiving(values[i], upright: target.uprightSize,
                                          cropFrom: copiedCrop && !levelled && target.cropSize != nil ? origin : nil)
        }
        return (transfers, PhotoCount(skipped), result.skippedLimits.map { photos[$0] })
    }

    private func applying(to targets: [Edits], groups: Set<EditGroup> = [], previous: Edits? = nil,
                          profileAction: ProfileAction = .change, removingLastSample: Bool = false) throws -> (edits: [Edits], skippedLimits: [Int]) {
        // Bound the transient JSON arena even for Select All on a large shoot.
        let selected = groups.map(\.rawValue)
        // Apply once to a selection with identical settings. White balance
        // eligibility is still checked per original by the caller.
        if targets.count > 1, let first = targets.first, targets.dropFirst().allSatisfy({ $0 == first }) {
            let result = try applying(to: [first], groups: groups, previous: previous, profileAction: profileAction, removingLastSample: removingLastSample)
            return (Array(repeating: result.edits[0], count: targets.count), result.skippedLimits.isEmpty ? [] : Array(targets.indices))
        }
        var results = [Edits](), skippedLimits = [Int]()
        results.reserveCapacity(targets.count)
        for start in stride(from: 0, to: targets.count, by: 256) {
            let batch = Array(targets[start..<min(start + 256, targets.count)])
            var values: [Edits] = try Request(targets: batch, source: self, previous: previous, selected: selected, modified: false, profileAction: profileAction).run()
            // The mask engine decides, so Auto Sync carries only what changed and
            // masks from a newer version stay on their photo.
            for i in values.indices {
                let own = batch[i].masks
                if let previous {
                    var skipped = false
                    values[i].masks = previous.masks == masks ? own : MaskSet.sync(
                        own, from: previous.masks, to: masks, removingLastSample: removingLastSample, skipped: &skipped)
                    if skipped { skippedLimits.append(start + i) }
                } else {
                    values[i].masks = groups.contains(.masks) ? MaskSet.replace(own, with: masks) : own
                }
            }
            results.append(contentsOf: values)
        }
        return (results, skippedLimits)
    }

    package mutating func reset(_ groups: Set<EditGroup>) {
        apply(Edits(), groups: groups)
    }

    package mutating func restoreCrop(_ source: Edits) {
        apply(source, groups: [.crop])
    }

    package mutating func restoreColourNoise(_ source: Edits) {
        apply(source, groups: [.colorNoise])
    }

    package func sameRepairGeometry(as other: Edits) -> Bool {
        var geometry = self
        geometry.apply(other, groups: [.crop, .transform, .rotation, .distortion, .profile, .heal])
        return geometry == self
    }

    mutating func apply(_ source: Edits, groups: Set<EditGroup>) {
        guard var updated = try? source.applying(to: [self], groups: groups).edits.first else { return }
        // A panel reset can leave just Colour Noise at zero. Preserve the
        // explicit setting when the last other adjustment goes away.
        if !groups.contains(.colorNoise), finishing?.chroma == 0, updated.finishing == nil {
            updated.finishing = FinishingEdits()
        }
        self = updated
    }

    mutating func sync(from previous: Edits, to current: Edits) {
        if let updated = try? current.applying(to: [self], previous: previous).edits.first { self = updated }
    }
}
