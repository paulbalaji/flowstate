import CoreGraphics
import Foundation
import GrainZig
import ImageIO

/// Overlapping RAW photos joined into one. Holds small copies of them, so the
/// originals can go offline until the full-size merge reads them again.
package final class Panorama: @unchecked Sendable {
    package let photos: [Photo]
    let handle: OpaquePointer
    package private(set) var size = CGSize.zero

    fileprivate init(_ photos: [Photo]) throws {
        guard let handle = sg_panorama_create(photos.count) else { throw Failure("Choose 2 to 32 photos.") }
        (self.photos, self.handle) = (photos, handle)
    }

    deinit { sg_panorama_release(handle) }

    /// One photo per shot, the earliest first. A virtual copy shares its
    /// original, and a RAW stands for the JPEG taken with it.
    package static func shots(_ selection: [Photo]) -> [Photo] {
        func shot(_ photo: Photo) -> PathKey { PathKey(photo.url.deletingPathExtension().path) }
        func order(_ photo: Photo) -> String { photo.displayCapture + " " + (photo.exif?.subsecond ?? "") + " " + photo.name }
        var files = Set<PathKey>()
        let originals = selection.filter { files.insert(PathKey($0.url.path)).inserted }
        let raws = Set(originals.filter { $0.isRaw }.map(shot))
        return originals.filter { $0.isRaw || !raws.contains(shot($0)) }.sorted { order($0) < order($1) }
    }

    /// Why these photos can't be joined, before anything is read.
    package static func refusal(_ shots: [Photo]) -> String? {
        if shots.count < 2 { return "Choose at least two different photos." }
        if shots.count > 32 { return "Choose up to 32 photos." }
        if let other = shots.first(where: { !$0.isRaw }) { return "\(other.name) isn’t a RAW photo. A panorama needs RAW photos." }
        if let other = shots.first(where: { $0.camera != shots[0].camera }) {
            return "\(other.name) is from another camera. Choose photos from one camera."
        }
        return nil
    }

    fileprivate func add(_ frame: EngineFrame, at index: Int, focal: Double) throws {
        let settings = photos[index].cameraSettings
        var exposure = 0.0
        if let time = settings.shutter, let iso = settings.iso, time > 0, iso > 0 {
            exposure = time * iso
            // A manual lens has no aperture to tell.
            if photos.allSatisfy({ ($0.cameraSettings.aperture ?? 0) > 0 }) { exposure /= pow(settings.aperture ?? 1, 2) }
        }
        let size = frame.originalSize
        let status = sg_panorama_add(handle, index, frame.handle, Int(size.width), Int(size.height), exposure, focal)
        guard status == 0 else { throw Failure("Could not read \(photos[index].name).") }
    }

    fileprivate func solve() throws {
        var photo = 0
        let status = sg_panorama_solve(handle, { Task.isCancelled }, &photo)
        try Task.checkCancellation()
        switch Int(status) {
        case 0: break
        case Int(SG_PANORAMA_ALONE): throw Failure("\(photos[photo].name) doesn’t overlap enough with the other photos.")
        case Int(SG_PANORAMA_ROUND): throw Failure("These photos go too far around. Choose fewer photos.")
        case Int(SG_PANORAMA_LIGHT): throw Failure("The exposures of these photos are too far apart.")
        default: throw Failure("Could not join these photos.")
        }
        var pixels = [0, 0]
        sg_panorama_size(handle, &pixels)
        size = CGSize(width: pixels[0], height: pixels[1])
    }

    @concurrent package func picture(edge: Int) async throws -> CGImage {
        var pixels = [0, 0]
        guard let frame = sg_panorama_preview(handle, edge, &pixels) else { throw Failure("Could not draw this panorama.") }
        return try EngineFrame(joined: frame, width: pixels[0], height: pixels[1], original: size)
            .image(.rawDefaults, edge: 0, geometryOnly: false)
    }
}

extension Imaging {
    /// Finds how the photos fit together. Throws a sentence for the photographer when they don't.
    @concurrent package nonisolated func panorama(_ shots: [Photo]) async throws -> Panorama {
        if let reason = Panorama.refusal(shots) { throw Failure(reason) }
        let panorama = try Panorama(shots)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, photo) in shots.enumerated() {
                group.addTask { [self] in
                    let frame = try await smallFrame(photo)
                    let focal = try await PhotoBudget.reading(photo.url, .header) {
                        let exif = Photo.properties(at: photo.url)?[kCGImagePropertyExifDictionary] as? [CFString: Any]
                        return exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double ?? 0
                    }
                    try Task.checkCancellation()
                    try panorama.add(frame, at: index, focal: focal)
                }
            }
            try await group.waitForAll()
        }
        try panorama.solve()
        return panorama
    }

    // The reduction that Develop saved, or the original.
    private nonisolated func smallFrame(_ photo: Photo) async throws -> EngineFrame {
        if let stamp = try await EngineQueue.stamp(photo), let saved = engine.reductions.read(photo, stamp: stamp) { return saved }
        return try await withPhoto(photo, .importing) {
            try Task.checkCancellation()
            return try EngineFrame(await Self.verifiedOriginal(photo)).reduced(edge: 1024)
        }
    }
}
