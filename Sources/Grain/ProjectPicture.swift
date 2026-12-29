import CoreGraphics
import CryptoKit
import Foundation
import GrainZig
import ImageIO

/// One picture of up to nine photos that stands for a whole project.
package struct ProjectPicture: Sendable {
    /// What it shows. The same photos with the same edits give the same key.
    package let key: String
    package static func outdated(_ key: String) -> Bool { key.hasPrefix("old-") }

    /// Nil if the picture from before shows the same.
    package let jpeg: Data?
    /// Other photos for the same frames.
    package let extras: ProjectExtras.Choice

    /// In points. Saved at twice that.
    static let size = CGSize(width: 338, height: 334)
    private static let gap = 2.0

    fileprivate static func arrange(_ ratios: [Double]) -> (cost: Double, frames: [sg_mosaic_frame]) {
        var frames = [sg_mosaic_frame](repeating: sg_mosaic_frame(), count: ratios.count)
        let cost = sg_mosaic_arrange(ratios, ratios.count, size.width, size.height, gap, &frames)
        return (cost, frames)
    }

    private static let scale = 2.0

    static func context() throws -> CGContext {
        guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: Imaging.rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw Failure("Cannot draw the project’s picture.")
        }
        context.interpolationQuality = .high
        return context
    }

    static func fill(_ context: CGContext, _ frame: sg_mosaic_frame, with image: CGImage) {
        // Whole pixels, so that the gaps stay sharp. Quartz counts from the bottom.
        let left = (frame.x * scale).rounded(), right = ((frame.x + frame.width) * scale).rounded()
        let top = (frame.y * scale).rounded(), bottom = ((frame.y + frame.height) * scale).rounded()
        let area = CGRect(x: left, y: Double(context.height) - bottom, width: right - left, height: bottom - top)
        let width = Double(image.width), height = Double(image.height)
        let fill = max(area.width / width, area.height / height)
        context.saveGState()
        context.clip(to: area)
        context.draw(image, in: CGRect(x: area.midX - width * fill / 2, y: area.midY - height * fill / 2,
                                       width: width * fill, height: height * fill))
        context.restoreGState()
    }

    fileprivate static func draw(_ thumbnails: [Thumbnail], _ frames: [sg_mosaic_frame]) throws -> CGImage {
        let context = try context()
        let grey = 30.0 / 255
        context.setFillColor(CGColor(colorSpace: Imaging.rgb, components: [grey, grey, grey, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        for (thumbnail, frame) in zip(thumbnails, frames) {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let source = CGImageSourceCreateWithData(thumbnail.data as CFData, nil), let image = Imaging.thumbnail(source, edge: 640) else {
                    throw Failure("Cannot read a saved preview.")
                }
                fill(context, frame, with: image)
            }
        }
        guard let image = context.makeImage() else { throw Failure("Cannot draw the project’s picture.") }
        return image
    }
}

private extension sg_mosaic_photo {
    init(_ photo: Photo, family: Int) {
        self.init()
        self.family = family
        rating = Int64(photo.rating)
        flag = photo.flag == .pick ? 1 : photo.flag == .reject ? 2 : 0
        edited = photo.edits != photo.initialEdits
        hidden = photo.needsDetails
        // 2026:06:14 09:30:00. Anything else counts as unknown.
        var parts = [UInt32](), digits = 0
        for byte in photo.displayCapture.utf8.prefix(19) {
            if byte >= 48, byte <= 57 {
                if digits == 0 { parts.append(0) }
                parts[parts.count - 1] = parts[parts.count - 1] * 10 + UInt32(byte - 48)
                digits += 1
                if digits > 4 { return }
            } else { digits = 0 }
        }
        guard parts.count >= 3, parts[0] > 0 else { return }
        day = parts[0] * 10000 + parts[1] * 100 + parts[2]
        if parts.count >= 6 { second = parts[3] * 3600 + parts[4] * 60 + parts[5] }
    }
}

/// Read once and kept, because the grid can replace the file at any moment.
private struct Thumbnail {
    let name: String
    let data: Data
    let ratio: Double
    var look = sg_mosaic_look()

    init(_ file: URL) throws {
        name = file.lastPathComponent
        data = try Data(contentsOf: file)
        let side = 16
        // Reading a JPEG at an eighth of its size is several times faster.
        guard let source = Imaging.previewSource(data), let image = Imaging.thumbnail(source, edge: 80),
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Double, let height = values[kCGImagePropertyPixelHeight] as? Double,
              width > 0, height > 0,
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: Imaging.rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let drawn = context.data else {
            throw Failure("Cannot read a saved preview.")
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        ratio = width / height
        withUnsafeMutableBytes(of: &look.pixels) { pixels in
            for i in 0..<side * side { for k in 0..<3 { pixels[i * 3 + k] = drawn.load(fromByteOffset: i * 4 + k, as: UInt8.self) } }
        }
    }
}

extension Imaging {
    /// Draws the project's picture from saved thumbnails alone. It never opens an original, so it
    /// also works while the originals are away. Nil if there is no photo to show.
    package nonisolated func projectPicture(_ photos: [Photo], unless known: String? = nil) throws -> ProjectPicture? {
        var copied: [PathKey: Int] = [:]
        for photo in photos where photo.virtualCopy != nil { copied[PathKey(photo.url.path)] = -1 }
        var all = photos.enumerated().map { index, photo in
            guard !copied.isEmpty, let family = copied[PathKey(photo.url.path)] else { return sg_mosaic_photo(photo, family: index) }
            if family < 0 { copied[PathKey(photo.url.path)] = index }
            return sg_mosaic_photo(photo, family: family < 0 ? index : family)
        }
        var found: [Int: Thumbnail] = [:]
        func files(_ slot: Int) -> (edited: [URL], unedited: [URL]) {
            let photo = photos[slot]
            // Not `savedFile`, which asks the original's drive. The first one again, in case
            // the grid wrote it just now and removed the others.
            func files(_ keys: [PreviewKey]) -> [URL] {
                let versions = [photo.renderingVersion] + (photo.rendering?.previous ?? []).map(\.version)
                let every = versions.flatMap { version in
                    keys.map { PreviewKey(digest: $0.digest, version: version, decoder: $0.decoder, picture: $0.picture) }
                }
                return every.flatMap { [file($0), previousRAWFile($0, forDisplay: true)] }.compactMap(\.self) + keys.prefix(1).compactMap(file)
            }
            // Until the grid has shown an edit, the photo before it stands in.
            let unedited = files([Self.key(photo, "grid"), Self.key(photo, "embedded")])
            var edited = photo.edits == photo.initialEdits ? [] : (try? gridKey(photo)).map { files([$0]) } ?? []
            if photo.edits.earlierCamera == true {
                let tune = photo.cameraTuning
                var prior = photo
                prior.edits.earlierCamera = nil
                for old in photo.rendering?.previous ?? [] where old.version < tune {
                    prior.rendering?.version = old.version
                    if let key = try? gridKey(prior), let url = file(key) { edited.append(url) }
                }
            }
            if let prior = photo.beforeProRAWColour, let key = try? gridKey(prior), let url = file(key) {
                edited.append(url)
            }
            return (edited, unedited)
        }
        func thumbnail(_ slot: Int) -> Bool {
            if found[slot] != nil { return true }
            let (edited, unedited) = files(slot)
            for (index, file) in (edited + unedited).enumerated() {
                guard let thumbnail = try? Thumbnail(file) else { continue }
                found[slot] = thumbnail
                guard all[slot].edited, index >= edited.count else { return true }
                // Choose again, because an equally good photo that shows its edits goes first.
                all[slot].edited = false
                return false
            }
            all[slot].hidden = true
            return false
        }
        func choose(_ count: Int, moments: Bool) throws -> [Int] {
            try Task.checkCancellation()
            var slots = [Int](repeating: 0, count: count)
            let length = sg_mosaic_choose(all, all.count, count, moments, &slots)
            guard length >= 0 else { throw Failure("Not enough memory.") }
            return Array(slots.prefix(length))
        }
        var misses = 0
        // Another photo stands in for one without a thumbnail or one that looks like a neighbour.
        // After `limit` thumbnails, only those already found count.
        func different(moments: Bool, limit: Int) throws -> [Int] {
            while true {
                if found.count >= limit || misses > 12 { for slot in all.indices where found[slot] == nil { all[slot].hidden = true } }
                let slots = try choose(Int(SG_MOSAIC_PHOTOS), moments: moments)
                // Not `allSatisfy`, which would look for one missing thumbnail at a time.
                guard slots.filter({ !thumbnail($0) }).isEmpty else { misses += 1; continue }
                let repeated = sg_mosaic_repeat(all, slots, slots.map { found[$0]!.look }, slots.count)
                if repeated < 0 { return slots }
                all[slots[repeated]].repeated = true
            }
        }
        var chosen = try different(moments: true, limit: 40)
        // A few bursts can still hold more than a few pictures.
        if chosen.count < 5 { chosen = try different(moments: false, limit: 60) }
        guard !chosen.isEmpty else { return nil }

        var rest = all
        for slot in all.indices { all[slot].hidden = true }
        for slot in chosen { all[slot].hidden = false }
        let days = Set(chosen.map { all[$0].day }).count
        let least = min(chosen.count, max(5, min(8, days)))
        var arranged = [([Int], (cost: Double, frames: [sg_mosaic_frame]))]()
        // Fewer than `least` only if no more of them fill the picture.
        for count in (1...chosen.count).reversed() where count >= least || arranged.allSatisfy({ $0.1.cost >= Double(SG_MOSAIC_UNFILLED) }) {
            let slots = count == chosen.count ? chosen : try choose(count, moments: false)
            arranged.append((slots, ProjectPicture.arrange(slots.map { found[$0]!.ratio })))
        }
        guard let best = arranged.min(by: { $0.1.cost < $1.1.cost }), best.1.cost.isFinite else { return nil }
        let thumbnails = best.0.map { found[$0]! }
        let names = thumbnails.map(\.name).joined(separator: "\n")
        // The files can be identical before and after an edit. The wall must still update the warning.
        let outdated = best.0.contains { !all[$0].edited && photos[$0].edits != photos[$0].initialEdits }
        let key = (outdated ? "old-" : "") + PreviewKey.hex(SHA256.hash(data: Data(names.utf8))).prefix(32)
        // Asks only whether their thumbnails are there. The first few without one make way for others.
        func extras() throws -> [(photo: Photo, file: URL)] {
            var slots = [Int](repeating: 0, count: Int(SG_MOSAIC_EXTRAS))
            for _ in 0..<12 {
                try Task.checkCancellation()
                let count = sg_mosaic_extras(rest, rest.count, best.0, best.0.count, &slots)
                guard count >= 0 else { throw Failure("Not enough memory.") }
                let extras = slots.prefix(count).compactMap { slot in
                    let (edited, unedited) = files(slot)
                    let file = (photos[slot].edits == photos[slot].initialEdits ? unedited : edited).first(where: Self.exists)
                    if file == nil { rest[slot].hidden = true }
                    return file.map { (photos[slot], $0) }
                }
                if extras.count == count { return extras }
            }
            return []
        }
        let others = try extras()
        return try ProjectPicture(key: key, jpeg: key == known ? nil : jpeg(ProjectPicture.draw(thumbnails, best.1.frames), quality: 0.88),
                                  extras: .init(picture: key, frames: best.1.frames, files: others.map(\.file), photos: others.map(\.photo.id)))
    }
}
