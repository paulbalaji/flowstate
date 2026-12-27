extension Edits {
    package static let rawDefaults: Edits = {
        var edits = Edits()
        var detail = FinishingEdits()
        detail.chroma = 25
        edits.finishing = detail
        return edits
    }()
}

extension Photo {
    package var initialEdits: Edits { isRaw ? .rawDefaults : Edits() }
}

package enum GrainType: String, Codable, CaseIterable, Sendable {
    case standard = "Standard", speckled = "Speckled", coarse = "Coarse", nightColour = "Night Colour"
}

// Catalogues saved before the grain picker have only the three sliders.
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

extension Edits {
    /// Up to 0.3.1, Transform moved the photo inside the crop.
    var cropsAfterTransform: Bool {
        guard framing != nil || crop.ratio != nil, let finishing else { return false }
        let neutral = FinishingEdits()
        let moves: [KeyPath<FinishingEdits, Double>] = [\.vertical, \.horizontal, \.rotation, \.aspect, \.scale, \.offsetX, \.offsetY]
        return moves.contains { finishing[keyPath: $0] != neutral[keyPath: $0] }
    }
}
