import CoreImage
import GrainZig
import Vision

extension Imaging {
    // Use the unedited, upright source. No crop, turns, proxy JPEG or local adjustments.
    package func subject(_ photo: Photo, addingTo mask: Int? = nil, combine: MaskCombine = .add) async throws
        -> (record: MaskRecord, mask: Int, part: Int) {
        try Task.checkCancellation()
        if let reason = photo.edits.masks?.brushFailure { throw Failure(reason) }
        let start = photo.edits.withoutAdjustments
        let image: CGImage
        if photo.isRaw {
            let frame: EngineFrame
            if let held = engine.frame(photo) { frame = held }
            else { frame = try EngineFrame(await Self.verifiedOriginal(photo)).reduced(edge: 2048) }
            image = try develop(frame, edits: start, edge: 0)
        } else {
            guard let source = try await picturePreview(photo) else { throw Failure("Reconnect the original to select a subject.") }
            image = try develop(source, edits: start, edge: 0, nativeEdge: max(photo.width, photo.height))
        }
        let request = ForegroundRequest()
        return try await withTaskCancellationHandler {
            let result = try await Detector.shared.run(request, image, photo.edits.masks, mask, combine)
            try Task.checkCancellation()
            return result
        } onCancel: { request.value.cancel() }
    }
}

// Only cancel() crosses isolation. All image work and results belong to the serial actor.
private final class ForegroundRequest: @unchecked Sendable {
    let value = VNGenerateForegroundInstanceMaskRequest()
}

private actor Detector {
    static let shared = Detector()

    func run(_ request: ForegroundRequest, _ image: CGImage, _ record: MaskRecord?, _ mask: Int?, _ combine: MaskCombine) throws
        -> (record: MaskRecord, mask: Int, part: Int) {
        try autoreleasepool {
            try Task.checkCancellation()
            let handler = VNImageRequestHandler(cgImage: image)
            try handler.perform([request.value])
            try Task.checkCancellation()
            guard let result = request.value.results?.first, !result.allInstances.isEmpty else {
                throw Failure("No subject found.")
            }
            let plane = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
            try Task.checkCancellation()
            guard CVPixelBufferGetPixelFormatType(plane) == kCVPixelFormatType_OneComponent32Float,
                  CVPixelBufferGetWidth(plane) == image.width, CVPixelBufferGetHeight(plane) == image.height,
                  CVPixelBufferLockBaseAddress(plane, .readOnly) == kCVReturnSuccess else {
                throw Failure("Could not read the Subject mask.")
            }
            defer { CVPixelBufferUnlockBaseAddress(plane, .readOnly) }
            let stride = CVPixelBufferGetBytesPerRow(plane) / MemoryLayout<Float>.stride
            guard let pixels = CVPixelBufferGetBaseAddress(plane)?.assumingMemoryBound(to: Float.self) else {
                throw Failure("Could not read the Subject mask.")
            }
            return try MaskSet.subject(record, mask: mask, combine: combine, width: image.width, height: image.height,
                                       pixels: UnsafeBufferPointer(start: pixels, count: stride * image.height), stride: stride)
        }
    }
}

extension MaskSet {
    package static func subject(_ record: MaskRecord?, mask: Int?, combine: MaskCombine, width: Int, height: Int,
                                pixels: UnsafeBufferPointer<Float>, stride: Int) throws -> (record: MaskRecord, mask: Int, part: Int) {
        guard stride > 0, height <= pixels.count / stride, let base = pixels.baseAddress,
              let node = sg_subject_create(width, height, base, stride) else { throw Failure("Could not save the Subject mask.") }
        defer { sg_brush_node_release(node) }
        let set = try record.map(MaskSet.init)
        defer { withExtendedLifetime(set) {} }
        var next: OpaquePointer?, selected = 0, part = 0
        guard sg_masks_node(set?.handle, mask == nil ? SG_MASK_NEW : SG_MASK_APPEND, mask ?? 0, 0, combine.rawValue,
                            node, &next, &selected, &part) == 0, let next,
              let result = try MaskSet(next, newer: false).saved(record, lift: node) else {
            throw Failure("Could not add Subject to this mask.")
        }
        return (result, selected, part)
    }
}
