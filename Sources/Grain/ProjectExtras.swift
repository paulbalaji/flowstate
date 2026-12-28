import CoreGraphics
import CryptoKit
import Foundation
import GrainZig
import ImageIO

/// More of a project's photos, which take turns in its picture while the pointer rests on it. In a file of its own
/// beside the picture. Without it, or with one that is damaged or belongs to another picture, nothing takes turns.
package struct ProjectExtras: Sendable {
    /// What to save. Choosing it reads no photo.
    package struct Choice: Sendable {
        let picture: String
        let frames: [sg_mosaic_frame]
        let files: [URL]
        package let photos: [Photo.ID]
    }

    private struct Saved: Codable {
        struct Extra: Codable {
            let name: String
            let ratio: Double
            let jpeg: Data
        }
        /// The key of the picture that the frames are from.
        let picture: String
        let frames: [[Double]]
        let extras: [Extra]
    }

    private let saved: Saved
    private let frames: [sg_mosaic_frame]

    package init?(_ file: URL, of picture: String) {
        guard let data = try? Data(contentsOf: file), data.count > SHA256.byteCount else { return nil }
        let body = data.dropFirst(SHA256.byteCount)
        guard data.prefix(SHA256.byteCount) == Data(SHA256.hash(data: body)),
              let saved = try? PropertyListDecoder().decode(Saved.self, from: Data(body)), saved.picture == picture,
              saved.frames.allSatisfy({ $0.count == 4 }) else { return nil }
        self.saved = saved
        frames = saved.frames.map { sg_mosaic_frame(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
    }

    /// Which photo comes next and where. Another order each time.
    package func turns() -> [sg_mosaic_turn] {
        var turns = [sg_mosaic_turn](repeating: sg_mosaic_turn(), count: Int(SG_MOSAIC_TURNS))
        let count = sg_mosaic_turns(frames, frames.count, saved.extras.map(\.ratio), saved.extras.count, .random(in: 0...UInt64.max), &turns)
        return Array(turns.prefix(count))
    }

    /// The picture with one other photo in it.
    package func draw(_ turn: sg_mosaic_turn, on picture: CGImage) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(saved.extras[Int(turn.extra)].jpeg as CFData, nil),
              let photo = CGImageSourceCreateImageAtIndex(source, 0, nil), let context = try? ProjectPicture.context() else { return nil }
        context.draw(picture, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        ProjectPicture.fill(context, frames[Int(turn.frame)], with: photo)
        return context.makeImage()
    }

    /// Leaves a file that has the same photos for the same picture. Without enough of them there is no file.
    package static func save(_ choice: Choice, to file: URL, _ imaging: Imaging) throws {
        let names = choice.files.map(\.lastPathComponent)
        guard !names.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        if let there = ProjectExtras(file, of: choice.picture), there.saved.extras.map(\.name) == names { return }
        let extras = try choice.files.map { file in
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let image = Imaging.thumbnail(source, edge: 640) else {
                    throw Failure("Cannot read a saved preview.")
                }
                return try Saved.Extra(name: file.lastPathComponent, ratio: Double(image.width) / Double(image.height), jpeg: imaging.jpeg(image, quality: 0.7))
            }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let body = try encoder.encode(Saved(picture: choice.picture, frames: choice.frames.map { [$0.x, $0.y, $0.width, $0.height] }, extras: extras))
        try (Data(SHA256.hash(data: body)) + body).write(to: file, options: .atomic)
    }
}
