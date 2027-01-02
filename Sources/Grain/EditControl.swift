import Foundation

/// User-facing slider definitions shared by Develop and the command-line edit guide.
package enum EditControl: CaseIterable, Equatable, Sendable {
    package struct Slider: Sendable {
        package let path, group, name, action: String
        package let range: ClosedRange<Double>
        package var start: Double?
        package let digits: Int
        package let unit: String

        init(_ path: String, _ group: String, _ name: String, _ action: String, _ range: ClosedRange<Double> = -100...100,
             _ start: Double? = 0, digits: Int = 0, unit: String = "") {
            (self.path, self.group, self.name, self.action, self.range, self.start) = (path, group, name, action, range, start)
            (self.digits, self.unit) = (digits, unit)
        }
    }

    case rawTemperature, temperature, rawTint, tint, exposure, contrast, highlights, shadows, whites, blacks, texture, clarity, dehaze, vibrance, saturation
    case filmStrength, filmPush, filmGrain
    case curveHighlights, curveLights, curveDarks, curveShadows, curvePoint, curveShadowSplit, curveMidtoneSplit, curveHighlightSplit
    case grayMix
    case mixerHue, mixerSaturation, mixerLuminance
    case gradingHue, gradingSaturation, gradingLuminance, gradingBlending, gradingBalance
    case shadowTint, primaryHue, primarySaturation
    case sharpen, radius, sharpenDetail, edgeMask
    case luminanceNoise, lumaDetail, lumaContrast, colourNoise, chromaDetail, chromaSmoothness
    case distortion
    case lensVignette, lensMidpoint
    case vertical, horizontal
    case grain, grainSize, grainRoughness
    case vignette, vignetteMidpoint, vignetteRoundness, vignetteFeather, vignetteHighlights
    case cropAngle
    case glowAmount, glowRange, glowSpread, glowWarmth, glowSoftness, glowDirection
    case healSize, healFeather, healOpacity, healThreshold
    case brushSize, brushFeather, brushFlow, maskAmount, gradientFeather, maskLow, maskHigh, maskWidth

    package var slider: Slider {
        switch self {
        case .rawTemperature:
            Slider("white.temperature", "Basic", "Temp", "Adjusts the blue to yellow balance", 2000...50000, nil, unit: "kelvin")
        case .temperature:
            Slider("warmth", "Basic", "Temp", "Adjusts the blue to yellow balance", 2000...10000, 6500, unit: "kelvin")
        case .rawTint:
            Slider("white.tint", "Basic", "Tint", "Adjusts the green to magenta balance", -150...150, nil)
        case .tint: Slider("tint", "Basic", "Tint", "Adjusts the green to magenta balance", -150...150)
        case .exposure: Slider("exposure", "Basic", "Exposure", "Brightens or darkens the whole photo", -5...5, 0, digits: 2, unit: "EV")
        case .contrast:
            Slider("contrast", "Basic", "Contrast", "Changes how far light and dark tones sit apart", -100...100, 0)
        case .highlights: Slider("basic.highlights", "Basic", "Highlights", "Changes bright detail")
        case .shadows: Slider("basic.shadows", "Basic", "Shadows", "Changes dark detail")
        case .whites: Slider("basic.whites", "Basic", "Whites", "Sets the brightest tones")
        case .blacks: Slider("basic.blacks", "Basic", "Blacks", "Sets the darkest tones")
        case .texture: Slider("basic.texture", "Basic", "Texture", "Changes contrast in fine surface detail")
        case .clarity: Slider("basic.clarity", "Basic", "Clarity", "Changes midtone contrast around edges")
        case .dehaze: Slider("basic.dehaze", "Basic", "Dehaze", "Changes the strength of haze")
        case .vibrance: Slider("vibrance", "Basic", "Vibrance", "Boosts muted colours most", -100...100, 0)
        case .saturation:
            Slider("saturation", "Basic", "Saturation", "Changes overall colour strength", -100...100, 0)
        case .filmStrength: Slider("basic.profile.strength", "Profile", "Strength", "Blends the film with the starting profile", 0...100, 100)
        case .filmPush: Slider("basic.profile.push", "Profile", "Push", "Changes the treatment as if the film were pushed", 0...2, 0, digits: 1)
        case .filmGrain: Slider("basic.profile.grain", "Profile", "Film Grain", "Changes the grain built into the film", 0...100, 25)
        case .curveHighlights: Slider("curves.highlights", "Parametric Curve", "Highlights", "Bends the curve in the brightest zone")
        case .curveLights: Slider("curves.lights", "Parametric Curve", "Lights", "Bends the curve in the light midtones")
        case .curveDarks: Slider("curves.darks", "Parametric Curve", "Darks", "Bends the curve in the dark midtones")
        case .curveShadows: Slider("curves.shadows", "Parametric Curve", "Shadows", "Bends the curve in the darkest zone")
        case .curvePoint: Slider("curves.*.points.*.y", "Point Curve", "Output", "Sets the output tone at a point", 0...255, nil)
        case .curveShadowSplit: Slider("curves.shadowSplit", "Tone Curve", "Shadows boundary", "Moves the upper edge of the shadows region", 1...99, 25)
        case .curveMidtoneSplit: Slider("curves.midtoneSplit", "Tone Curve", "Midtones boundary", "Moves the split between darks and lights", 1...99, 50)
        case .curveHighlightSplit: Slider("curves.highlightSplit", "Tone Curve", "Highlights boundary", "Moves the lower edge of the highlights region", 1...99, 75)
        case .grayMix: Slider("colour.grayMixer.*", "B&W Mix", "Luminance", "Changes how light one colour appears in monochrome")
        case .mixerHue: Slider("colour.mixer.*.hue", "Colour Mixer", "Hue", "Shifts the hue of one colour band")
        case .mixerSaturation: Slider("colour.mixer.*.saturation", "Colour Mixer", "Saturation", "Changes the colour strength of one band")
        case .mixerLuminance: Slider("colour.mixer.*.luminance", "Colour Mixer", "Luminance", "Changes the brightness of one colour band")
        case .gradingHue: Slider("colour.grading.*.hue", "Colour Grading", "Hue", "Picks the tint for a tonal zone", 0...360, 0, unit: "degrees")
        case .gradingSaturation:
            Slider("colour.grading.*.saturation", "Colour Grading", "Saturation", "Sets the strength of a zonal tint", 0...100)
        case .gradingLuminance: Slider("colour.grading.*.luminance", "Colour Grading", "Luminance", "Changes brightness in a tonal zone")
        case .gradingBlending: Slider("colour.blending", "Colour Grading", "Blending", "Sets how much adjacent tonal zones overlap", 0...100, 50)
        case .gradingBalance: Slider("colour.balance", "Colour Grading", "Balance", "Shifts the grading toward shadows or highlights")
        case .shadowTint: Slider("colour.shadowTint", "Calibration", "Tint", "Adjusts the green to magenta balance in dark tones")
        case .primaryHue: Slider("colour.primaries.*.hue", "Calibration", "Hue", "Shifts one primary colour")
        case .primarySaturation:
            Slider("colour.primaries.*.saturation", "Calibration", "Saturation", "Changes the strength of one primary colour")
        case .sharpen: Slider("finishing.sharpen", "Sharpening", "Amount", "Strengthens edges", 0...150)
        case .radius:
            Slider("finishing.radius", "Sharpening", "Radius", "Sets the width of sharpened edges", 0.5...3, 1, digits: 1, unit: "pixels")
        case .sharpenDetail: Slider("finishing.detail", "Sharpening", "Detail", "Controls sharpening of fine detail", 0...100, 25)
        case .edgeMask: Slider("finishing.masking", "Sharpening", "Edge mask", "Restricts sharpening to stronger edges", 0...100)
        case .luminanceNoise: Slider("finishing.luminance", "Noise Reduction", "Amount", "Smooths brightness noise", 0...100)
        case .lumaDetail:
            Slider("finishing.lumaDetail", "Noise Reduction", "Detail", "Keeps fine detail while smoothing brightness noise", 0...100, 50)
        case .lumaContrast:
            Slider("finishing.lumaContrast", "Noise Reduction", "Contrast", "Keeps local contrast while smoothing brightness noise", 0...100)
        case .colourNoise: Slider("finishing.chroma", "Noise Reduction", "Colour", "Smooths coloured specks", 0...100)
        case .chromaDetail:
            Slider("finishing.chromaDetail", "Noise Reduction", "Detail", "Protects small colour edges while reducing colour noise", 0...100, 50)
        case .chromaSmoothness:
            Slider("finishing.smoothness", "Noise Reduction", "Smoothness", "Controls smoothing of broad patches of colour noise", 0...100, 50)
        case .distortion: Slider("finishing.distortion", "Distortion", "Amount", "Bends the image to straighten bowed lines")
        case .lensVignette: Slider("finishing.lensAmount", "Lens Vignetting", "Amount", "Brightens or darkens the corners")
        case .lensMidpoint:
            Slider("finishing.lensMidpoint", "Lens Vignetting", "Midpoint", "Sets where the corner correction starts", 0...100, 50)
        case .vertical: Slider("finishing.vertical", "Transform", "Vertical", "Adjusts vertical perspective")
        case .horizontal: Slider("finishing.horizontal", "Transform", "Horizontal", "Adjusts horizontal perspective")
        case .grain: Slider("finishing.grain", "Grain", "Amount", "Sets the strength of added grain", 0...100)
        case .grainSize: Slider("finishing.size", "Grain", "Size", "Sets the grain size", 0...100, 25)
        case .grainRoughness: Slider("finishing.roughness", "Grain", "Roughness", "Changes how irregular the grain looks", 0...100, 50)
        case .vignette: Slider("finishing.amount", "Post-Crop Vignette", "Amount", "Brightens or darkens the edges of the crop")
        case .vignetteMidpoint:
            Slider("finishing.midpoint", "Post-Crop Vignette", "Midpoint", "Moves the vignette toward or away from the centre", 0...100, 50)
        case .vignetteRoundness: Slider("finishing.roundness", "Post-Crop Vignette", "Roundness", "Changes the shape of the vignette")
        case .vignetteFeather: Slider("finishing.feather", "Post-Crop Vignette", "Feather", "Softens the vignette edge", 0...100, 50)
        case .vignetteHighlights:
            Slider("finishing.highlights", "Post-Crop Vignette", "Highlights", "Protects bright detail from a dark vignette", 0...100)
        case .cropAngle: Slider("framing.angle", "Crop", "Angle", "Straightens the photo around its centre", -45...45, 0, digits: 2, unit: "°")
        case .glowAmount: Slider("glow.entries.*.amount", "Glow", "Amount", "Sets the strength of the glow", 0...100)
        case .glowRange: Slider("glow.entries.*.range", "Glow", "Range", "Selects which bright tones make a glow", 0...100, 50)
        case .glowSpread: Slider("glow.entries.*.spread", "Glow", "Spread", "Sets how far the glow travels", 0...100, 50)
        case .glowWarmth: Slider("glow.entries.*.warmth", "Glow", "Warmth", "Changes the glow colour")
        case .glowSoftness: Slider("glow.entries.*.softness", "Glow", "Softness", "Softens a directional glow", 0...100, 50)
        case .glowDirection: Slider("glow.entries.*.direction", "Glow", "Direction", "Turns a directional glow", -180...180)
        case .healSize: Slider("repairs.entries.*.json.size", "Heal", "Size", "Sets the repair brush size", 1...80, 25)
        case .healFeather: Slider("repairs.entries.*.json.feather", "Heal", "Feather", "Softens the edge of the repair", 0...100, 50)
        case .healOpacity:
            Slider("repairs.entries.*.json.opacity", "Heal", "Opacity", "Controls how strongly a repair covers the original", 0...100, 100)
        case .healThreshold: Slider("repairs.entries.*", "Heal", "Threshold", "Changes which spots the search finds", 0...100, 50)
        case .brushSize: Slider("masks", "Masks", "Size", "Sets the mask brush size", 1...100, 12)
        case .brushFeather: Slider("masks", "Masks", "Feather", "Softens the mask brush edge", 0...100, 50)
        case .brushFlow: Slider("masks", "Masks", "Flow", "Controls how quickly a brush builds the mask", 1...100, 100)
        case .maskAmount: Slider("masks", "Masks", "Amount", "Scales the mask’s adjustments", 0...200, 100)
        case .maskLow: Slider("masks", "Masks", "From", "Limits the mask below this sample value", 0...100)
        case .maskHigh: Slider("masks", "Masks", "To", "Limits the mask above this sample value", 0...100, 100)
        case .maskWidth: Slider("masks", "Masks", "Width", "Sets how broad a range each sampled colour admits", 0...100, 50)
        case .gradientFeather: Slider("masks", "Masks", "Feather", "Softens the radial gradient edge", 0...100, 50)
        }
    }

    package func stored(_ number: Double) -> Double {
        switch self {
        case .temperature: number - 6500
        case .contrast: 1 + number / 200
        case .vibrance: number / 100
        case .saturation: 1 + number / 100
        case .cropAngle: number == 0 ? 0 : -number
        case .curvePoint: number / 255
        default: number
        }
    }

    package func displayed(_ number: Double) -> Double {
        switch self {
        case .temperature: number + 6500
        case .contrast: (number - 1) * 200
        case .vibrance: number * 100
        case .saturation: (number - 1) * 100
        case .cropAngle: number == 0 ? 0 : -number
        case .curvePoint: number * 255
        default: number
        }
    }

    package var editKey: String {
        switch self {
        case .rawTemperature: "temp"
        case .temperature: "temperature"
        case .rawTint: "tint"
        case .filmStrength: "film.strength"
        case .filmPush: "film.push"
        case .filmGrain: "film.grain"
        case .cropAngle: "angle"
        default:
            slider.path.hasPrefix("basic.") ? String(slider.path.dropFirst("basic.".count)) : slider.path
        }
    }

    package func validate(_ number: Double, given: @autoclosure () -> String, range: ClosedRange<Double>? = nil) throws {
        let display = slider
        let range = range ?? display.range
        guard number.isFinite, range.contains(number) else {
            throw Failure("\(display.name) (\(editKey)) got \(given()). Enter a number from \(range.lowerBound.formatted(.number.locale(Locale(identifier: "en_GB")))) to \(range.upperBound.formatted(.number.locale(Locale(identifier: "en_GB")))).")
        }
    }

    package func slider(for photo: Photo?) -> Slider {
        var result = slider
        if self == .colourNoise { result.start = photo?.initialEdits.finishing?.chroma ?? result.start }
        return result
    }
}
