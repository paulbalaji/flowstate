import CoreGraphics
import Foundation
import GrainZig

package struct Perspective: Codable, Hashable, Sendable {
    package enum Source: String, Codable, Sendable { case auto, guides, lightroom }

    package struct Guide: Codable, Hashable, Sendable {
        package let x, y, endX, endY: Double

        package init(x: Double, y: Double, endX: Double, endY: Double) {
            (self.x, self.y, self.endX, self.endY) = (x, y, endX, endY)
        }
    }

    package let source: Source
    package let guides: [Guide]
    let matrix: [Double]

    init(_ source: Source, _ matrix: [Double], guides: [Guide] = []) {
        self.source = source
        self.matrix = matrix
        self.guides = guides
    }

    package static func guided(_ lines: [Guide], aspect: Double) -> Perspective? {
        let segments = lines.map { sg_guide(x: $0.x, y: $0.y, end_x: $0.endX, end_y: $0.endY) }
        var result = Array(repeating: 0.0, count: 9)
        guard (2...4).contains(segments.count), sg_perspective_guides(segments, segments.count, aspect, &result) else { return nil }
        return Perspective(.guides, result, guides: lines)
    }
}

extension Imaging {
    // Draw guides on the whole lens-corrected picture. A saved crop or quarter
    // turn can subsequently change without moving a guide to another edge.
    package func perspectiveImage(_ photo: Photo, edge: Int) async throws -> CGImage {
        var original = photo
        original.edits.apply(Edits(), groups: [.crop, .transform, .rotation])
        return try await preview(original, edge: edge)
    }

    package func autoPerspective(_ photo: Photo) async throws -> Perspective? {
        let image = try await perspectiveImage(photo, edge: 512)
        let w = image.width, h = image.height
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let buffer = context.data else { throw Failure("Cannot read the preview.") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var result = Array(repeating: 0.0, count: 9)
        guard sg_perspective_auto(buffer.assumingMemoryBound(to: UInt8.self), w, h, &result) else { return nil }
        return Perspective(.auto, result)
    }
}
