extension Edits {
    package static let rawDefaults: Edits = {
        var edits = Edits()
        var detail = FinishingEdits()
        detail.chroma = 25
        edits.finishing = detail
        return edits
    }()

    /// For a RAW whose noise was reduced before it was written.
    static let cleanDefaults: Edits = {
        var edits = Edits()
        edits.finishing = FinishingEdits()
        return edits
    }()
}

extension Photo {
    package var initialEdits: Edits { !isRaw ? Edits() : noiseReduced == true ? .cleanDefaults : .rawDefaults }

    /// For a new photo, once its file is read.
    mutating func startWithoutNoise() {
        noiseReduced = true
        edits = initialEdits
    }

    // An import must also protect dormant controls, just as Reset must clear them.
    var hasSavedSettings: Bool { edits != initialEdits }

    var effectiveSettings: Edits {
        var value = edits.effective(raw: isRaw)
        if edits.finishing == nil { value.finishing = initialEdits.finishing }
        if value.cropped && value.cropFrame(photo: uprightSize) == CropFrame(photo: uprightSize) {
            (value.crop, value.framing, value.centerX, value.centerY) = (.original, nil, 0.5, 0.5)
        }
        return value
    }

    var effectiveEdits: EffectiveEdits { EffectiveEdits(self) }
    package var hasEdits: Bool { effectiveEdits.changed }
    package var developed: Bool { effectiveEdits.developed }
}

/// The crop and quarter turns have separate marks. They still change the
/// picture, so they count when choosing which half of a pair to export.
struct EffectiveEdits {
    let developed: Bool
    let changed: Bool

    fileprivate init(_ photo: Photo) {
        let start = photo.initialEdits
        guard photo.edits != start else {
            developed = false
            changed = false
            return
        }
        var edit = photo.effectiveSettings
        let turned = edit.turns % 4 != 0
        let cropped = edit.cropped
        (edit.crop, edit.framing, edit.centerX, edit.centerY, edit.turns) = (.original, nil, 0.5, 0.5, 0)
        developed = edit != start
        changed = developed || turned || cropped
    }

    enum Pair { case raw, jpeg, bothEdited }

    func paired(with jpeg: EffectiveEdits) -> Pair {
        guard changed else { return .jpeg }
        return jpeg.changed ? .bothEdited : .raw
    }
}

package enum GrainType: String, Codable, CaseIterable, Sendable {
    case standard = "Standard", speckled = "Speckled", coarse = "Coarse", nightColour = "Night Colour"
}

// Projects saved before the grain picker have only the three sliders.
private extension KeyedDecodingContainer {
    func decode(_ type: GrainType.Type, forKey key: Key) throws -> GrainType {
        try decodeIfPresent(type, forKey: key) ?? .standard
    }
}

package struct FinishingEdits: Codable, Hashable, Sendable {
    package var sharpen = 0.0
    package var radius = 1.0
    package var detail = 25.0
    package var masking = 0.0

    package var luminance = 0.0
    package var lumaDetail = 50.0
    package var lumaContrast = 0.0

    package var chroma = 0.0
    package var chromaDetail = 50.0
    package var smoothness = 50.0

    package var distortion = 0.0
    package var lensAmount = 0.0
    package var lensMidpoint = 50.0

    package var perspective: Perspective?
    package var vertical = 0.0
    package var horizontal = 0.0
    package var rotation = 0.0
    package var aspect = 0.0
    package var scale = 100.0
    package var offsetX = 0.0
    package var offsetY = 0.0

    package var amount = 0.0
    package var midpoint = 50.0
    package var roundness = 0.0
    package var feather = 50.0
    package var highlights = 0.0

    package var grainType = GrainType.standard
    package var grain = 0.0
    package var size = 25.0
    package var roughness = 50.0

    package init() {}

    mutating func assign(_ key: String, value: Double) -> Bool {
        switch key {
        case "Sharpness": sharpen = value
        case "SharpenRadius": radius = value
        case "SharpenDetail": detail = value
        case "SharpenEdgeMasking": masking = value
        case "LuminanceSmoothing": luminance = value
        case "LuminanceNoiseReductionDetail": lumaDetail = value
        case "LuminanceNoiseReductionContrast": lumaContrast = value
        case "ColorNoiseReduction": chroma = value
        case "ColorNoiseReductionDetail": chromaDetail = value
        case "ColorNoiseReductionSmoothness": smoothness = value
        case "LensManualDistortionAmount": distortion = value
        case "VignetteAmount": lensAmount = value
        case "VignetteMidpoint": lensMidpoint = value
        case "PerspectiveVertical": vertical = value
        case "PerspectiveHorizontal": horizontal = value
        case "PerspectiveRotate": rotation = value
        case "PerspectiveAspect": aspect = value
        case "PerspectiveScale": scale = value
        case "PerspectiveX": offsetX = value
        case "PerspectiveY": offsetY = value
        case "PostCropVignetteAmount": amount = value
        case "PostCropVignetteMidpoint": midpoint = value
        case "PostCropVignetteRoundness": roundness = value
        case "PostCropVignetteFeather": feather = value
        case "PostCropVignetteHighlightContrast": highlights = value
        case "GrainAmount": grain = value
        case "GrainSize": size = value
        case "GrainFrequency": roughness = value
        default: return false
        }
        // An imported Lightroom grain recipe always uses Standard.
        if key.hasPrefix("Grain") { grainType = .standard }
        return true
    }
}
