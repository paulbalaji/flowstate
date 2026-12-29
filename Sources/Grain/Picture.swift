import Foundation
import GrainZig
import ImageIO

struct Picture: Sendable {
    let cells: [UInt8]
    var signature: Data { Data(cells.prefix(400)) }

    init?(_ image: CGImage) {
        guard let grey = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
              let context = CGContext(data: nil, width: 180, height: 180, bitsPerComponent: 8, bytesPerRow: 180,
                                      space: grey, bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 180, height: 180))
        var values = [UInt8](repeating: 0, count: 724)
        sg_picture(pixels.assumingMemoryBound(to: UInt8.self), &values)
        cells = values
    }

    func matches(_ signature: Data) -> Bool {
        guard signature.count == 400 else { return false }
        return signature.withUnsafeBytes { sg_picture_matches(cells, $0.bindMemory(to: UInt8.self).baseAddress) }
    }
}

package struct OriginalMatch: Sendable {
    package let photo: Photo
    package let record: ExportRecord?
    package let exact: Bool
    package var changed: Bool { record.map { $0.edits != photo.edits } ?? false }
}

package struct OriginalSearch {
    package let filename: String
    package let image: CGImage?
    package let matches: [OriginalMatch]

    // Preserve the exported edit and ordering while Undo changes today's edit.
    package func current(in photos: [Photo], model: PhotoModel) -> OriginalSearch? {
        var updated = [OriginalMatch]()
        for match in matches {
            guard let slot = model.find(match.photo.id), photos[slot].digest == match.photo.digest else { return nil }
            updated.append(OriginalMatch(photo: photos[slot], record: match.record, exact: match.exact))
        }
        return OriginalSearch(filename: filename, image: image, matches: updated)
    }
}

extension Catalogue.Journal {
    package func findOriginal(_ url: URL, in photos: [Photo], engine: Imaging) async throws -> OriginalSearch {
        let (stamp, digest) = try await engine.identify(url)
        var records = try await catalogue.saves.perform { try $0.records(digest: digest) }
        let exact = !records.isEmpty
        var candidates = [Photo]()
        var image: CGImage?
        if !exact {
            let thumbnail = try await engine.queryImage(url, stamp: stamp, digest: digest, edge: 512)
            guard let picture = Picture(thumbnail) else { throw Failure("Could not compare this picture.") }
            image = thumbnail
            candidates = try await engine.similarPhotos(picture, in: photos)
            records = try await catalogue.saves.perform { try $0.records(picture: picture) }
        }
        try Task.checkCancellation()
        let owners = Set(records.map { PathKey($0.owner) })
        var found = [OriginalMatch]()
        if !owners.isEmpty {
            let items = Dictionary(uniqueKeysWithValues: photos.lazy.filter { owners.contains($0.id) }.map { ($0.id, $0) })
            for record in records {
                guard let photo = items[PathKey(record.owner)], photo.digest == (record.ownerDigest ?? record.photo.digest),
                      photo.virtualCopy == record.photo.virtualCopy else {
                    throw Failure("The original changed. Reopen the project and try again.")
                }
                found.append(OriginalMatch(photo: photo, record: record, exact: exact))
            }
        }
        for photo in candidates where !owners.contains(photo.id) {
            found.append(OriginalMatch(photo: photo, record: nil, exact: false))
        }
        // A single unchanged export opens directly, without decoding it again.
        if exact, found.count > 1 || found.first?.changed == true {
            image = try await engine.queryImage(url, stamp: stamp, digest: digest, edge: 1024)
        }
        return OriginalSearch(filename: url.lastPathComponent, image: image, matches: found)
    }
}

extension Imaging {
    fileprivate func identify(_ url: URL) throws -> (FileStamp, String) {
        guard url.isFileURL, let stamp = try FileStamp(url) else { throw Failure("Cannot find this file.") }
        return (stamp, try stamp.verifiedDigest(url))
    }

    fileprivate func queryImage(_ url: URL, stamp: FileStamp, digest: String, edge: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = Self.thumbnail(source, edge: edge),
              try stamp.refreshed(url, digest: digest) != nil else { throw Failure("Could not read the selected picture.") }
        return image
    }

    fileprivate func similarPhotos(_ query: Picture, in photos: [Photo]) async throws -> [Photo] {
        var found = [Photo]()
        for photo in photos where photo.virtualCopy == nil {
            try Task.checkCancellation()
            let signature = photo.picture == nil ? await savedPicture(photo) : photo.picture
            if let signature, query.matches(signature) {
                found.append(photo)
            }
        }
        return found
    }
}
