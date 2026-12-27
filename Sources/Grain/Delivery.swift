import Foundation
import GrainZig
import ImageIO

package enum ExportFormat: String, CaseIterable, Sendable {
    case jpeg = "JPEG", raw = "Original RAW", both = "JPEG + RAW"
}

package struct Delivery: Sendable {
    fileprivate struct Output: Sendable {
        let source: Photo
        let name: String
        let original: Bool
    }

    package let id: String
    fileprivate var outputs = [Output]()
    fileprivate var pairedRaw: Photo?
    fileprivate var missingRaw: String?
    package var filenames: [String] { outputs.map(\.name) }
}

// Only the rendering branch can create a handoff. Recheck the output after
// the entire batch, since another app may replace an early file meanwhile.
package struct RenderedJPEG: Sendable {
    private let url: URL
    private let stamp: FileStamp?

    fileprivate init(_ output: URL) {
        url = output
        stamp = try? FileStamp(output)
    }

    package func verifiedURL() throws -> URL {
        guard let stamp, !stamp.placeholder, try FileStamp(url) == stamp,
              url.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL else {
            throw Failure("The exported file \(url.lastPathComponent) changed. Post-processing stopped.")
        }
        return url
    }
}

package struct DeliveryReport: Sendable {
    package fileprivate(set) var renderedJPEG: RenderedJPEG?
    package fileprivate(set) var written = [URL]()
    package fileprivate(set) var skipped = [String]()
    package fileprivate(set) var failed = [String]()
}

extension Photo {
    package var isRaw: Bool { Imaging.raw.contains(url.pathExtension.lowercased()) }
    // Saved settings can be dormant on this photo. Only rendering changes affect pairing.
    fileprivate var hasDeliveryEdits: Bool {
        let finish = edits.finishing ?? FinishingEdits()
        return edits.modifiedGroups.contains { group in
            switch group {
            case .parametricCurve: edits.curves?.hasParametricAdjustments == true
            case .grading: edits.colour?.hasGrading == true
            case .sharpening: finish.sharpen > 0 || (isRaw && finish.disableRawSharpening == true)
            case .luminanceNoise: finish.luminance > 0 || (isRaw && finish.disableRawLuminanceNoiseReduction == true)
            case .colorNoise: finish.chroma > 0 || (isRaw && finish.disableRawColorNoiseReduction == true)
            case .lensVignette: finish.lensAmount != 0
            case .vignette: finish.amount != 0
            case .grain: finish.grain > 0
            case .crop: hasDeliveryCrop
            case .lensProfile: correctable
            case .grayMixer: edits.profile.isMonochrome
            default: true
            }
        }
    }

    private var hasDeliveryCrop: Bool {
        if edits.turns % 4 != 0 { return true }
        if let framing = edits.framing {
            return framing.angle != 0 || framing.rect != [0, 0, 1, 1]
        }
        guard let ratio = edits.crop.ratio else { return false }
        // RAW decoder extents can differ from the catalogue's pixel dimensions.
        guard isJPEG else { return true }
        func trims(_ w: Int, _ h: Int) -> Bool {
            var extent = sg_render_rect(x: 0, y: 0, width: Double(w), height: Double(h))
            var crop = sg_render_rect()
            return sg_render_crop(&extent, ratio, edits.centerX, edits.centerY, &crop) != 0 ||
                crop.width != extent.width || crop.height != extent.height
        }
        // Ingest stores sensor dimensions. Only consult EXIF if orientation matters.
        let upright = trims(width, height), sideways = trims(height, width)
        guard upright != sideways else { return upright }
        guard let orientation = originalOrientation else { return true }
        return (5...8).contains(orientation) ? sideways : upright
    }

    var originalOrientation: Int? {
        guard let stamp = try? FileStamp(url), !stamp.placeholder,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return properties[kCGImagePropertyOrientation] as? Int ?? 1
    }

    fileprivate var isJPEG: Bool { ["JPG", "JPEG"].contains(format) }
}

extension ExportOptions {
    private struct Input: Encodable {
        let id, family, camera, capture, stem, folded: String
        let raw, jpeg: Bool
    }
    private struct Batch: Encodable {
        let photos: [Input]
        let prefix: String
        let first: Int
        let padded, jpeg: Bool
    }
    private struct Output: Decodable {
        let id: String
        let jpeg, raw: String?
        let name: String
    }

    package func plan(_ selection: [Photo]) throws -> [Delivery] {
        let prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.contains("/"), !prefix.contains(":"), !prefix.utf8.contains(0) else {
            throw Failure("Choose a prefix without path separators.")
        }
        var records = [String: Photo]()
        let inputs = selection.map { photo in
            let root = photo.url.deletingPathExtension()
            let stem = root.lastPathComponent
            let key = photo.id.precomposedStringWithCanonicalMapping
            records[key] = photo
            return Input(id: key, family: root.path.precomposedStringWithCanonicalMapping,
                         camera: photo.camera.precomposedStringWithCanonicalMapping,
                         capture: photo.capture, stem: stem, folded: stem.lowercased().precomposedStringWithCanonicalMapping,
                         raw: photo.isRaw, jpeg: photo.isJPEG)
        }
        let batch = Batch(photos: inputs, prefix: prefix, first: startNumber, padded: padSequence, jpeg: format != .raw)
        let data = Array(try JSONEncoder().encode(batch))
        var size = 0
        guard let result = sg_delivery_plan(data, data.count, &size) else {
            if size == 1 { throw Failure("Choose a positive start number that fits the whole sequence.") }
            throw Failure("Could not prepare the export.")
        }
        defer { sg_bytes_free(result, size) }
        let bytes = Data(bytesNoCopy: result, count: size, deallocator: .none)
        return try JSONDecoder().decode([Output].self, from: bytes).map { plan in
            guard let source = records[plan.id] else { throw Failure("Missing export source.") }
            var item = Delivery(id: plan.id)
            let raw = plan.raw.flatMap { records[$0] }
            if let id = plan.jpeg, let jpeg = records[id] {
                if jpeg.id != raw?.id { item.pairedRaw = raw }
                item.outputs.append(.init(source: jpeg, name: plan.name + ".jpg", original: false))
            }
            if format != .jpeg {
                if let raw {
                    item.outputs.append(.init(source: raw, name: plan.name + "." + raw.url.pathExtension, original: true))
                } else { item.missingRaw = source.name }
            }
            return item
        }
    }
}

extension Imaging {
    package func deliver(_ item: Delivery, folder: URL, options: ExportOptions) throws -> DeliveryReport {
        try Task.checkCancellation()
        var report = DeliveryReport()
        if let name = item.missingRaw { report.skipped.append("\(name) · No RAW selected.") }
        for output in item.outputs {
            try Task.checkCancellation()
            let destination = folder.appending(path: output.name)
            if FileManager.default.fileExists(atPath: destination.path) {
                report.skipped.append("\(output.name) · Already exists.")
                continue
            }
            do {
                if output.original {
                    try Self.copyVerified(output.source.url, to: destination, expected: output.source.digest)
                } else {
                    // Resolving an exact-fit crop may read EXIF. Keep it off the export panel.
                    var source = output.source
                    if let raw = item.pairedRaw, raw.hasDeliveryEdits, !source.hasDeliveryEdits {
                        source = raw
                    }
                    try writeJPEG(source, to: destination, options: options)
                    report.renderedJPEG = RenderedJPEG(destination)
                }
                report.written.append(destination)
            } catch is CancellationError { throw CancellationError() }
            catch { report.failed.append("\(output.name) · \(error.localizedDescription)") }
        }
        return report
    }
}
