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

    package mutating func setXMP(_ key: String, value: Double) -> Bool {
        switch key {
        case "Sharpness" where (0...150).contains(value): sharpen = value
        case "SharpenRadius" where (0.5...3).contains(value): radius = value
        case "SharpenDetail" where (0...100).contains(value): detail = value
        case "SharpenEdgeMasking" where (0...100).contains(value): masking = value
        case "LuminanceSmoothing" where (0...100).contains(value): luminance = value
        case "LuminanceNoiseReductionDetail" where (0...100).contains(value): lumaDetail = value
        case "LuminanceNoiseReductionContrast" where (0...100).contains(value): lumaContrast = value
        case "ColorNoiseReduction" where (0...100).contains(value): chroma = value
        case "ColorNoiseReductionDetail" where (0...100).contains(value): chromaDetail = value
        case "ColorNoiseReductionSmoothness" where (0...100).contains(value): smoothness = value
        case "LensManualDistortionAmount" where (-100...100).contains(value): distortion = value
        case "VignetteAmount" where (-100...100).contains(value): lensAmount = value
        case "VignetteMidpoint" where (0...100).contains(value): lensMidpoint = value
        case "PerspectiveVertical" where (-100...100).contains(value): vertical = value
        case "PerspectiveHorizontal" where (-100...100).contains(value): horizontal = value
        case "PerspectiveRotate" where (-10...10).contains(value): rotation = value
        case "PerspectiveAspect" where (-100...100).contains(value): aspect = value
        case "PerspectiveScale" where (50...150).contains(value): scale = value
        case "PerspectiveX" where (-100...100).contains(value): offsetX = value
        case "PerspectiveY" where (-100...100).contains(value): offsetY = value
        case "PostCropVignetteAmount" where (-100...100).contains(value): amount = value
        case "PostCropVignetteMidpoint" where (0...100).contains(value): midpoint = value
        case "PostCropVignetteRoundness" where (-100...100).contains(value): roundness = value
        case "PostCropVignetteFeather" where (0...100).contains(value): feather = value
        case "PostCropVignetteHighlightContrast" where (0...100).contains(value): highlights = value
        case "GrainAmount" where (0...100).contains(value): grain = value
        case "GrainSize" where (0...100).contains(value): size = value
        case "GrainFrequency" where (0...100).contains(value): roughness = value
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
