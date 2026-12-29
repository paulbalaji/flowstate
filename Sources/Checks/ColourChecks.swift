import CoreImage
import Foundation
@testable import Grain

extension Checks {
    static func grayMixerPixelChecks(engine: isolated Imaging) throws {
        // One row of saturated red, saturated blue and neutral grey in sRGB.
        let patches = Data([216, 24, 24, 255, 24, 24, 216, 255, 128, 128, 128, 255])
        let source = CIImage(bitmapData: patches, bytesPerRow: patches.count, size: CGSize(width: 3, height: 1),
                             format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        func pixels(_ edits: Edits, on engine: isolated Imaging) throws -> [Int] {
            let frame = try engine.develop(source, edits: edits, edge: 0, nativeEdge: 0)
            guard let bytes = frame.dataProvider?.data, CFDataGetLength(bytes) >= patches.count else {
                throw Failure("Missing B&W patch pixels")
            }
            return (bytes as Data).prefix(patches.count).map(Int.init)
        }

        let colour = try pixels(Edits(), on: engine)
        var mono = Edits()
        mono.basic = BasicEdits()
        mono.basic?.profile = .mono
        let baseline = try pixels(mono, on: engine)
        var mixed = mono
        mixed.colour = ColourEdits()
        mixed.colour?.setGrayMixer("Red", value: 50)
        let up = try pixels(mixed, on: engine)
        mixed.colour?.setGrayMixer("Red", value: -50)
        let down = try pixels(mixed, on: engine)
        try expect(up[0] - baseline[0] > abs(up[4] - baseline[4]) && down[0] < baseline[0],
                   "B&W Red brightens red more than blue and reverses direction for a negative amount")
        try expect(abs(up[0] - up[2]) <= 1 && abs(down[0] - down[2]) <= 1 &&
                   abs(up[8] - baseline[8]) <= 1 && abs(down[8] - baseline[8]) <= 1,
                   "B&W Mix stays monochrome and preserves the neutral patch")
        mixed.apply(Edits(), groups: [.grayMixer])
        try expect(try pixels(mixed, on: engine) == baseline, "B&W Mix reset restores the exact Monochrome pixels")

        mixed.colour = ColourEdits()
        mixed.colour?.setGrayMixer("Red", value: 50)
        mixed.basic = nil
        try expect(try pixels(mixed, on: engine) == colour, "B&W Mix is dormant in colour")
        mixed.colour?.mixer["Red", default: .init()].luminance = -60
        let hsl = try pixels(mixed, on: engine)
        mixed.basic = mono.basic
        try expect(try pixels(mixed, on: engine) == up, "Colour Mixer is dormant in Monochrome")
        mixed.basic = nil
        mixed.apply(Edits(), groups: [.grayMixer])
        try expect(try pixels(mixed, on: engine) == hsl && hsl != colour, "colour restores independent HSL edits")
    }

    private static func grayMixerChecks() throws {
        let old = #"{"mixer":{},"grading":{},"primaries":{},"blending":50,"balance":0,"shadowTint":0}"#
        var edits = try JSONDecoder().decode(ColourEdits.self, from: Data(old.utf8))
        try expect(edits == ColourEdits() && edits.grayMixer == nil, "older colour edits have no B&W mix")
        for (index, name) in ColourEdits.names.enumerated() {
            let value = index.isMultiple(of: 2) ? 100.0 : -100.0
            try expect(setXMP(&edits, \.colour, "GrayMixer" + name, value: value) && edits.grayMixer?[name] == value,
                       "B&W mix accepts signed endpoints for \(name)")
        }
        let saved = try JSONEncoder().encode(edits)
        try expect(try JSONDecoder().decode(ColourEdits.self, from: saved) == edits, "B&W mix survives reopen")
        try expect(!setXMP(&edits, \.colour, "GrayMixerRed", value: .nan) && !setXMP(&edits, \.colour, "GrayMixerRed", value: 101) &&
                   !setXMP(&edits, \.colour, "GrayMixerRed", value: -101) && !setXMP(&edits, \.colour, "GrayMixerInfrared", value: 30) &&
                   edits.grayMixer?["Red"] == 100, "invalid B&W values leave existing bands untouched")
    }

    static func colourChecks(engine: isolated Imaging) throws {
        try grayMixerChecks()
        let context = CIContext()
        let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func render(_ edits: ColourEdits, _ r: UInt8, _ g: UInt8, _ b: UInt8) throws -> [UInt8] {
            let image = CIImage(bitmapData: Data([r, g, b, 255]), bytesPerRow: 4,
                                size: CGSize(width: 1, height: 1), format: .RGBA8, colorSpace: rgb)
            var output = [UInt8](repeating: 0, count: 4)
            var settings = Edits()
            settings.colour = edits
            let outputImage = try engine.develop(image, edits: settings, edge: 0, nativeEdge: 0)
            context.render(CIImage(cgImage: outputImage), toBitmap: &output, rowBytes: 4,
                           bounds: image.extent, format: .RGBA8, colorSpace: rgb)
            return output
        }

        var mixer = ColourEdits()
        let original = try render(mixer, 110, 140, 235)
        try expect(original == [110, 140, 235, 255], "neutral colour controls preserve sRGB pixels")
        try expect(!setXMP(&mixer, \.colour, "HueAdjustmentRed", value: .nan) &&
                   !setXMP(&mixer, \.colour, "ColorGradeBlending", value: 101) &&
                   !setXMP(&mixer, \.colour, "HueAdjustmentInfrared", value: 1), "unsupported or invalid colour settings rejected")
        try expect(setXMP(&mixer, \.colour, "HueAdjustmentRed", value: 100) &&
                   setXMP(&mixer, \.colour, "SaturationAdjustmentBlue", value: -100), "XMP HSL controls recognised")
        let red = try render(mixer, 255, 0, 0)
        let blue = try render(mixer, 0, 0, 255)
        let green = try render(mixer, 0, 255, 0)
        try expect(red[1] > 100 && red[2] == 0 && blue[0] > 100 && abs(Int(blue[2]) - Int(blue[0])) < 100 && green == [0, 255, 0, 255],
                   "selective hue and saturation leave unrelated colours intact")
        try expect(setXMP(&mixer, \.colour, "LuminanceAdjustmentRed", value: 50) &&
                   render(mixer, 255, 0, 0)[1] > red[1], "mixer luminance brightens the adjusted red")
        var grade = ColourEdits()
        try expect(setXMP(&grade, \.colour, "SplitToningShadowHue", value: 240) &&
                   setXMP(&grade, \.colour, "SplitToningShadowSaturation", value: 60) &&
                   setXMP(&grade, \.colour, "ColorGradeMidtoneLum", value: 20) &&
                   setXMP(&grade, \.colour, "ColorGradeBlending", value: 0), "XMP grading controls recognised")
        let shadow = try render(grade, 40, 40, 40)
        let mid = try render(grade, 128, 128, 128)
        let bright = try render(grade, 230, 230, 230)
        try expect(shadow[2] > shadow[0] && mid[1] > 128 && bright[0] == bright[2] && Int(shadow[2]) - Int(shadow[0]) > abs(Int(mid[2]) - Int(mid[0])),
                   "shadow tint and midtone luminance remain confined to tonal regions")
        try expect(setXMP(&grade, \.colour, "ColorGradeBlending", value: 100) &&
                   setXMP(&grade, \.colour, "ColorGradeHighlightLum", value: 35), "grade blending and highlight controls recognised")
        let blended = try render(grade, 128, 128, 128)
        try expect(blended[2] > blended[0], "higher blending extends shadow hue into midtones")
        try expect(setXMP(&grade, \.colour, "SplitToningBalance", value: 100) &&
                   render(grade, 128, 128, 128)[0] > blended[0], "positive balance favours highlights")
        var calibration = ColourEdits()
        try expect(setXMP(&calibration, \.colour, "RedHue", value: 80) && setXMP(&calibration, \.colour, "BlueSaturation", value: -90) &&
                   setXMP(&calibration, \.colour, "ShadowTint", value: 100), "XMP primary calibration controls recognised")
        let dark = try render(calibration, 32, 32, 32)
        try expect(dark[0] > dark[1] && render(calibration, 255, 0, 0)[1] > 70,
                   "calibration changes shadow tint and primary hue")
        let data = try JSONEncoder().encode(grade)
        try expect(try JSONDecoder().decode(ColourEdits.self, from: data) == grade, "colour edits round trip")
    }
}
