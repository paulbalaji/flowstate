import Foundation
import Grain
import ImageIO

extension Checks {
    static func comparisonTIFFChecks(_ jpeg: Photo, engine: Imaging, root: URL) async throws {
        let output = root.appending(path: "comparison.tif")
        try await engine.writeComparisonTIFF(jpeg, to: output)
        let data = try Data(contentsOf: output)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw Failure("Missing comparison TIFF")
        }
        try expect(image.width == 900 && image.height == 600 && image.bitsPerComponent == 16 &&
                   image.colorSpace?.name == CGColorSpace.sRGB, "comparison TIFF retains full-size RGB16 sRGB pixels")
        try expect(data.range(of: Data("Test Camera".utf8)) == nil &&
                   data.range(of: Data("Exposure2012".utf8)) == nil, "comparison TIFF omits source camera and Develop settings")
        try FileManager.default.removeItem(at: output)
    }
}
