import Foundation
import Grain
import GrainZig

extension Checks {
    // Exercise the app's saved edits between the two translations, including
    // dormant colour and B&W controls and the catalogue's sensor coordinates.
    static func lightroomRoundTrips(_ url: URL) throws {
        var seed: UInt64 = 137
        func draw(_ range: ClosedRange<Int>) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return range.lowerBound + Int((seed >> 32) % UInt64(range.count))
        }
        let signed = """
        Contrast2012 Highlights2012 Shadows2012 Whites2012 Blacks2012 Texture Clarity2012 Dehaze Vibrance Saturation
        ParametricShadows ParametricDarks ParametricLights ParametricHighlights SplitToningBalance
        LensManualDistortionAmount VignetteAmount PerspectiveVertical PerspectiveHorizontal PerspectiveAspect
        PerspectiveX PerspectiveY PostCropVignetteAmount PostCropVignetteRoundness ShadowTint
        RedHue GreenHue BlueHue RedSaturation GreenSaturation BlueSaturation
        """
        let positive = """
        SharpenDetail SharpenEdgeMasking LuminanceSmoothing LuminanceNoiseReductionDetail LuminanceNoiseReductionContrast
        ColorNoiseReduction ColorNoiseReductionDetail ColorNoiseReductionSmoothness ColorGradeBlending
        VignetteMidpoint PostCropVignetteMidpoint PostCropVignetteFeather PostCropVignetteHighlightContrast
        GrainAmount GrainSize GrainFrequency
        """
        for i in 0..<500 {
            let orientation = [1, 3, 6, 8][i % 4]
            var fields: [String: Double] = [:]
            func put(_ key: String, _ range: ClosedRange<Int>, _ divisor: Double = 1) {
                fields[key] = Double(draw(range)) / divisor
            }
            for key in signed.split(whereSeparator: \.isWhitespace) { put(String(key), -100...100) }
            for key in positive.split(whereSeparator: \.isWhitespace) { put(String(key), 0...100) }
            for band in ColourEdits.names {
                for group in ["HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "GrayMixer"] {
                    put(group + band, -100...100)
                }
            }
            for zone in ["Shadow", "Midtone", "Highlight", "Global"] {
                let split = zone == "Shadow" || zone == "Highlight"
                let prefix = (split ? "SplitToning" : "ColorGrade") + zone
                put(prefix + "Hue", 0...360)
                put(prefix + (split ? "Saturation" : "Sat"), 0...100)
                put("ColorGrade" + zone + "Lum", -100...100)
            }
            put("Exposure2012", -500...500, 100)
            put("Temperature", 2000...10000)
            put("Tint", -150...150)
            put("Sharpness", 0...150)
            put("SharpenRadius", 5...30, 10)
            put("PerspectiveRotate", -100...100, 10)
            put("PerspectiveScale", 50...150)
            put("ParametricShadowSplit", 1...30)
            put("ParametricMidtoneSplit", 31...66)
            put("ParametricHighlightSplit", 67...99)
            put("CropAngle", -50...50, 10)
            for key in ["CropLeft", "CropTop"] { put(key, 130...250, 1000) }
            for key in ["CropRight", "CropBottom"] { put(key, 750...870, 1000) }
            let mono = draw(0...1) == 1
            let settings = fields.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            let input = "s={ProcessVersion=\"15.4\",WhiteBalance=\"Custom\",ConvertToGrayscale=\(mono),\(settings)}"
            let preset = try Preset(url: url, data: Data(input.utf8), source: SG_CATALOGUE,
                                    width: 6000, height: 4000, orientation: orientation)
            var edits = Edits()
            preset.apply(to: &edits, raw: true)
            let xml = try edits.lightroomSettings(width: 6000, height: 4000, orientation: orientation)
            let doc = try XMLDocument(data: xml)
            guard let node = doc.rootElement()?.children?.first as? XMLElement,
                  let values = node.children?.first as? XMLElement,
                  values.attribute(forName: "tiff:Orientation")?.stringValue == String(orientation),
                  values.attribute(forName: "crs:ConvertToGrayscale")?.stringValue == (mono ? "True" : "False"),
                  try doc.nodes(forXPath: "//*[local-name()='Look']/*/@*[local-name()='Name']").first?.stringValue ==
                    (mono ? "Adobe Monochrome" : "Adobe Color") else { throw Failure("Lost treatment or orientation \(i)") }
            for (key, expected) in fields {
                let actual = values.attribute(forName: "crs:" + key)?.stringValue.flatMap(Double.init)
                guard let actual, abs(actual - expected) < 1e-10 else {
                    throw Failure("Round trip \(i), \(key) expected \(expected), got \(String(describing: actual))")
                }
            }
        }
        print("PASS 500 Lightroom settings through saved edits to XMP")
    }

    static func checkReexport(_ preset: Preset) throws {
        var original = Edits(), again = Edits()
        preset.apply(to: &original, raw: true)
        let data = try original.lightroomSettings(width: 6000, height: 4000, orientation: 1)
        let returned = try Preset(url: preset.id, data: data, source: SG_XMP)
        returned.apply(to: &again, raw: true)
        guard data == (try again.lightroomSettings(width: 6000, height: 4000, orientation: 1)),
              (original.curves ?? CurveEdits()) == (again.curves ?? CurveEdits()) else {
            throw Failure("Lost edits when writing a Lightroom preset")
        }
    }
}
