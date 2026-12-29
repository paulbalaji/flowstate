import Foundation
import GrainZig

/// The crop frame on the photo as shown, after quarter turns, in photo pixels
/// from the top left. Zig/crop_frame.zig holds the rules.
package struct CropFrame: Equatable, Sendable {
    package struct Edges: OptionSet, Sendable {
        package let rawValue: UInt32
        package init(rawValue: UInt32) { self.rawValue = rawValue }
        package static let left = Edges(rawValue: UInt32(SG_CROP_LEFT)), top = Edges(rawValue: UInt32(SG_CROP_TOP))
        package static let right = Edges(rawValue: UInt32(SG_CROP_RIGHT)), bottom = Edges(rawValue: UInt32(SG_CROP_BOTTOM))
        package static let inside = Edges(rawValue: UInt32(SG_CROP_INSIDE))
    }

    package let photo: CGSize
    fileprivate let frame: sg_crop_frame

    fileprivate init(_ frame: sg_crop_frame, _ photo: CGSize) { (self.frame, self.photo) = (frame, photo) }

    /// The whole photo.
    package init(photo: CGSize) {
        self.init(sg_crop_frame(x: photo.width / 2, y: photo.height / 2, width: photo.width, height: photo.height, degrees: 0), photo)
    }

    package static func == (a: Self, b: Self) -> Bool {
        a.photo == b.photo && a.centre == b.centre && a.size == b.size && a.degrees == b.degrees
    }

    package var centre: CGPoint { CGPoint(x: frame.x, y: frame.y) }
    package var size: CGSize { CGSize(width: frame.width, height: frame.height) }
    /// Positive turns the photo anticlockwise, as crops are saved.
    package var degrees: Double { frame.degrees }
    package var ratio: Double { frame.width / frame.height }

    package static func grip(size: CGSize, from centre: CGSize) -> Edges {
        Edges(rawValue: sg_crop_grip(size.width, size.height, centre.width, centre.height))
    }

    package func resized(_ edges: Edges, by move: CGSize, locked: Bool, minimum: Double) -> Self {
        Self(sg_crop_resize(frame, edges.rawValue, move.width, move.height, locked, minimum, photo.width, photo.height), photo)
    }
    package func panned(by move: CGSize) -> Self {
        Self(sg_crop_pan(frame, move.width, move.height, photo.width, photo.height), photo)
    }
    package func turned(to degrees: Double) -> Self { Self(sg_crop_turn(frame, degrees, photo.width, photo.height), photo) }
    package func shaped(_ ratio: Double) -> Self { Self(sg_crop_shape(frame, ratio, photo.width, photo.height), photo) }
    package func levelled(along line: CGSize) -> Self { turned(to: degrees + sg_crop_level(line.width, line.height)) }
}

/// The shapes on offer. Each lies the way the frame does.
package enum CropShape: String, CaseIterable, Sendable {
    case original = "Original", square = "1:1", portrait = "4:5", classic = "2:3", wide = "16:9", custom = "Custom"

    /// Long side over short side.
    private func ratio(_ photo: CGSize) -> Double? {
        switch self {
        case .original: max(photo.width, photo.height) / min(photo.width, photo.height)
        case .square: 1
        case .portrait: 5.0 / 4
        case .classic: 3.0 / 2
        case .wide: 16.0 / 9
        case .custom: nil
        }
    }

    package func applied(to frame: CropFrame) -> CropFrame {
        guard let ratio = ratio(frame.photo) else { return frame }
        // A square has no direction of its own, so it follows the photo.
        let side = abs(frame.ratio - 1) < 0.01 || self == .original ? frame.photo.width / frame.photo.height : frame.ratio
        return frame.shaped(side < 1 ? 1 / ratio : ratio)
    }

    package init(_ frame: CropFrame) {
        let long = max(frame.size.width, frame.size.height), short = min(frame.size.width, frame.size.height)
        // Saved crops can be a pixel off their shape.
        self = Self.allCases.first { shape in shape.ratio(frame.photo).map { abs(long - short * $0) <= 1.5 } ?? false } ?? .custom
    }
}

extension Edits {
    package var cropped: Bool { framing != nil || crop != .original }

    /// `photo` is the size as shown, after quarter turns.
    package func cropFrame(photo: CGSize) -> CropFrame {
        if let framing {
            let r = framing.rect
            let open = sg_crop_open(.init(left: r[0], top: r[1], right: r[2], bottom: r[3]), framing.angle, photo.width, photo.height, Int32(turns % 4))
            return CropFrame(open, photo)
        }
        guard let ratio = crop.ratio else { return CropFrame(photo: photo) }
        return CropFrame(sg_crop_fixed(ratio, centerX, centerY, photo.width, photo.height), photo)
    }

    package mutating func setCrop(_ frame: CropFrame) {
        (crop, centerX, centerY, framing) = (.original, 0.5, 0.5, nil)
        guard let box = frame.stored(turns: turns) else { return }
        framing = box
    }
}

extension Edits {
    /// For the Crop tool, which draws the frame itself. The vignette would sit
    /// on the photo's edges instead of the frame's.
    package mutating func showWholePhoto() {
        (crop, centerX, centerY, framing) = (.original, 0.5, 0.5, nil)
        finishing?.amount = 0
    }
}

extension CropFrame {
    /// Nil for the whole photo.
    fileprivate func stored(turns: Int) -> CropFraming? {
        let whole = degrees == 0 && abs(size.width - photo.width) < 0.5 && abs(size.height - photo.height) < 0.5
        guard !whole else { return nil }
        let box = sg_crop_store(frame, photo.width, photo.height, Int32(turns % 4))
        // A level crop keeps whole photo pixels, so nothing is resampled.
        return CropFraming(rect: [box.left, box.top, box.right, box.bottom], angle: degrees, sensorOrientation: degrees == 0 ? 1 : nil)
    }

    /// The same crop on another photo. Its shape stays, also between upright and level photos.
    fileprivate func moved(to other: CGSize) -> CropFrame {
        let scale = (other.width * other.height / (photo.width * photo.height)).squareRoot()
        var next = frame
        (next.x, next.y) = (frame.x / photo.width * other.width, frame.y / photo.height * other.height)
        (next.width, next.height) = (frame.width * scale, frame.height * scale)
        // Shaping also brings it inside.
        return CropFrame(next, other).shaped(ratio)
    }
}

/// The whole photo on the axes used by Transform, before cropping.
struct TurnedSize {
    let size: CGSize

    let orientation: Int

    init(upright: CGSize, turns: Int, orientation: Int = 1) {
        self.orientation = orientation
        size = turns % 2 == 0 ? upright : CGSize(width: upright.height, height: upright.width)
    }
}

extension Photo {
    static func uprightSize(width: Int, height: Int, orientation: Int) -> CGSize {
        (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// Width and height the right way up, before the edits. The catalogue only has them as the sensor lies.
    package var uprightSize: CGSize {
        Self.uprightSize(width: width, height: height, orientation: exifOrientation ?? orientationRead ?? 1)
    }

    /// The same with its quarter turns and its crop. Only the shape counts here.
    package var shownSize: CGSize {
        edits.cropFrame(photo: TurnedSize(upright: uprightSize, turns: edits.turns).size).size
    }

    /// What a copied crop was made for. Sizes arrive only once Add has read the photo.
    package var cropSize: CGSize? { needsDetails ? nil : uprightSize }

    /// Catalogues from before 0.4.0 leave the orientation to the original.
    package var needsVerifiedOrientation: Bool { exifOrientation == nil && !needsDetails }
    package var needsOrientation: Bool { needsVerifiedOrientation && orientationRead == nil }

    /// Reads it. This waits for the drive, so never on the main thread. Nil if the original can't be read now.
    package func oriented() -> Photo? {
        guard let orientation = originalOrientation else { return nil }
        var photo = self
        photo.orientationRead = orientation
        return photo
    }

    package mutating func takeOrientation(from other: Photo) {
        if exifOrientation == nil { orientationRead = other.exifOrientation ?? other.orientationRead }
    }
    package mutating func forgetOrientation() { orientationRead = nil }

    package mutating func take(_ groups: Set<EditGroup>, from source: Photo) {
        edits.apply(source.edits, groups: groups)
        if groups.contains(.crop), let size = source.cropSize { adoptCrop(from: size) }
    }

    /// A crop from another photo or a preset is saved relative to the sides of the photo it was made for.
    /// Keep its shape here instead of stretching it to this one's.
    package mutating func adoptCrop(from source: CGSize) {
        guard edits.framing != nil, let cropSize else { return }
        func shown(_ size: CGSize) -> CGSize { TurnedSize(upright: size, turns: edits.turns).size }
        let old = shown(source), new = shown(cropSize)
        guard abs(old.width / old.height - new.width / new.height) > 0.005 else { return }
        edits.setCrop(edits.cropFrame(photo: old).moved(to: new))
    }
}
