import CoreImage
import Grain

extension Checks {
    static func curveChecks(engine: isolated Imaging) throws {
        let bytes = (0...255).flatMap { i -> [UInt8] in [UInt8(i), UInt8(i), UInt8(i), 255] }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let image = CIImage(bitmapData: Data(bytes), bytesPerRow: bytes.count, size: CGSize(width: 256, height: 1),
                            format: .RGBA8, colorSpace: space)
        let context = CIContext()
        func rendered(_ edits: CurveEdits) throws -> [UInt8] {
            var pixels = Array(repeating: UInt8(0), count: bytes.count)
var settings = Edits()
            settings.curves = edits
            let outputImage = try engine.develop(image, edits: settings, edge: 0, nativeEdge: 0)
            context.render(CIImage(cgImage: outputImage), toBitmap: &pixels, rowBytes: bytes.count,
                           bounds: image.extent, format: .RGBA8, colorSpace: space)
            return pixels
        }
        var curves = CurveEdits()
        try expect(rendered(curves) == bytes, "neutral tone curve leaves sRGB ramp intact")
        try expect(setXMP(&curves, \.curves, "ParametricShadowSplit", value: 30) &&
                   !setXMP(&curves, \.curves, "ParametricLights", value: 105) &&
                   !setXMP(&curves, \.curves, "ParametricTypo", value: 1) &&
                   rendered(curves) == bytes, "curve splits alone are neutral and invalid controls are rejected")
        try expect(setXMP(&curves, \.curves, "ParametricShadows", value: 80), "recognises XMP parametric shadows")
        let raised = try rendered(curves)
        try expect(raised[4 * 38] > 55 && abs(Int(raised[4 * 200]) - 200) <= 1 && raised[0] == 0,
                   "parametric shadows lift dark pixels and preserve highlights and black")
        curves.shadowSplit = 10
        try expect(raised != rendered(curves), "crossover changes pixel weighting")
        curves = CurveEdits()
        curves.composite.place(CurvePoint(0.5, 0.65))
        let rgb = try rendered(curves)
        try expect((164...168).contains(rgb[512]) && rgb[512] == rgb[513] && rgb[513] == rgb[514],
                   "composite point curve maps all sRGB channels through a knot")
        let knot = curves.red.place(CurvePoint(0.65, 0.25))
        let red = try rendered(curves)
        // Channel curves act in ProPhoto. Converting this cyan to sRGB clips
        // red and raises green slightly while blue stays close to neutral.
        try expect(red[512] == 0 && red[513] > rgb[513] && abs(Int(red[514]) - Int(rgb[514])) <= 2,
                   "the red point curve follows the composite curve in the working colour space")
        curves.red.remove(knot)
        try expect(rendered(curves) == rgb, "removing a knot restores channel response")
        curves.green.place(CurvePoint(0, 0.18), at: 0)
        curves.blue.place(CurvePoint(1, 0.8), at: 1)
        let colour = try rendered(curves)
        try expect(colour[1] >= 44 && colour[4 * 255 + 2] <= 206, "green floor and blue ceiling are independent")
        var drag = PointCurve()
        let first = drag.place(CurvePoint(0.2, 0.1))
        drag.place(CurvePoint(0.6, 0.7))
        drag.place(CurvePoint(1.5, 0.5), at: first)
        try expect(drag.points[first].x < drag.points[first+1].x && drag.points.last?.x == 1,
                   "point drag cannot cross adjacent knots")
        let samples = (0...255).map { drag.sample(Double($0) / 255) }
        try expect(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 }, "ordered curve never reverses tones")
        let restored = try JSONDecoder().decode(CurveEdits.self, from: JSONEncoder().encode(curves))
        try expect(curves == restored && rendered(restored) == colour, "tone curve catalogue round trip")
    }
}
