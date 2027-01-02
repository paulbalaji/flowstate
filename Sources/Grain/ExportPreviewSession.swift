import CoreGraphics
import Foundation

/// A headless preview keeps at most one verified original and its export
/// decode. The app's export cache accounts for the retained planes.
package actor ExportPreviewSession {
    package let imaging: Imaging

    private struct Source {
        let stamp: FileStamp
        let photo: Photo
    }

    private struct DecodeKey: Equatable {
        let url: URL
        let digest: String
        let noise: CameraNoise?

        init(_ photo: Photo) { (url, digest, noise) = (photo.url, photo.digest, photo.isRaw ? photo.edits.cameraNoise : nil) }
    }

    private var source: Source?
    private var decoded: (key: DecodeKey, original: ExportOriginal)?

    package init(imaging: Imaging) { self.imaging = imaging }

    package func inspect(_ url: URL) async throws -> Photo {
        let scoped = ScopedOriginal.current
        let stamp: FileStamp
        if let scoped {
            try scoped.require(url)
            stamp = scoped.stamp
        } else { stamp = try await FileStamp.requireOriginal(url) }
        if let source, source.photo.url == url, source.stamp == stamp, !stamp.coarseTimes { return source.photo }
        source = nil
        decoded = nil
        let photo = try await imaging.inspect(url)
        if let scoped { try scoped.require(url) }
        else if try await FileStamp.requireOriginal(url) != stamp { throw Failure.changedOriginal }
        source = Source(stamp: stamp, photo: photo)
        return photo
    }

    package func asShot(_ photo: Photo) async throws -> WhiteBalance? {
        guard photo.isRaw else { return nil }
        let key = DecodeKey(photo)
        if decoded?.key != key { decoded = (key, ExportOriginal()) }
        guard let original = decoded?.original else { return nil }
        return try await imaging.withPhoto(photo, .preview) {
            try await original.open(photo, imaging: imaging).1.asShotWhite
        }
    }

    package func preview(_ photo: Photo, options: ExportOptions) async throws -> (image: CGImage, whiteBalance: WhiteBalance?) {
        let original: ExportOriginal?
        if photo.edits.masks?.needsPlane != true {
            let key = DecodeKey(photo)
            if decoded?.key != key { decoded = (key, ExportOriginal()) }
            original = decoded?.original
        } else {
            decoded = nil
            original = nil
        }
        return try await imaging.withPhoto(photo, .preview) {
            try await imaging.exportPreviewFrame(photo, options: options, original: original)
        }
    }
}
