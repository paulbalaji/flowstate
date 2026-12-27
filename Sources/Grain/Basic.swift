import CoreImage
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
    case standard = "Standard", vivid = "Vivid", soft = "Soft", mono = "Monochrome"
    // These render in the Zig engine instead of Apple RAW.
    case adobeColor = "Adobe Color", adobeMonochrome = "Adobe Monochrome"

    // Raw values are saved in catalogues and select the renderer, so never
    // reuse one. "Monochrome" always means the Apple RAW treatment above.
    // Rename or add display names here only.
    package var title: String { rawValue }

    package var usesEngine: Bool { self == .adobeColor || self == .adobeMonochrome }
    package var isMonochrome: Bool { self == .mono || self == .adobeMonochrome }

    // Switch between colour and black and white without changing the renderer.
    package func treatment(monochrome: Bool) -> Profile {
        guard monochrome != isMonochrome else { return self }
        if usesEngine { return monochrome ? .adobeMonochrome : .adobeColor }
        return monochrome ? .mono : .standard
    }
}

package struct BasicEdits: Hashable, Codable, Sendable {
    package var highlights = 0.0, shadows = 0.0, whites = 0.0, blacks = 0.0
    package var texture = 0.0, clarity = 0.0, dehaze = 0.0
    package var profile = Profile.standard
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

    func apply(_ input: CIImage, grayMixer: [String: Double]? = nil) throws -> CIImage {
        var image = input
        if highlights != 0 || shadows != 0 || blacks != 0 || whites != 0 {
            // Keep each interior anchor in its own region to preserve tonal order.
            var curve = CurveEdits()
            curve.composite.place(CurvePoint(0, max(0, blacks * 0.00045)), at: 0)
            curve.composite.place(CurvePoint(1, 1 + min(0, whites * 0.00045)), at: 1)
            curve.composite.place(CurvePoint(0.1, 0.1 + blacks * 0.0008))
            curve.composite.place(CurvePoint(0.3, 0.3 + shadows * 0.0011))
            curve.composite.place(CurvePoint(0.5, 0.5))
            curve.composite.place(CurvePoint(0.7, 0.7 + highlights * 0.0011))
            curve.composite.place(CurvePoint(0.9, 0.9 + whites * 0.0008))
            image = try curve.apply(image)
        }
        let scale = max(input.extent.width, input.extent.height) / 2048
        for (amount, radius) in [(texture, 1.4), (clarity, 14.0)] where amount != 0 {
            let pixels = max(0.6, radius * scale)
            if amount > 0 {
                image = image.clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: pixels, kCIInputIntensityKey: amount / 120
                ]).cropped(to: input.extent)
            } else {
                let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: pixels)
                image = image.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: blurred, kCIInputTimeKey: -amount / 170
                ]).cropped(to: input.extent)
            }
        }
        if profile == .mono, let grayMixer {
            image = try ColourEdits.mixGray(image, bands: grayMixer)
        }
        if dehaze != 0 || profile != .standard {
            let contrast = profile == .soft ? 0.91 : profile == .vivid ? 1.08 : 1.0
            let saturation = profile == .vivid ? 1.16 : profile == .mono ? 0.0 : 1.0
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: contrast + dehaze * 0.002,
                kCIInputSaturationKey: saturation * (1 + dehaze * 0.0015)
            ])
        }
        return image
    }
}
