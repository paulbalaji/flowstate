import CoreGraphics
import Foundation
import GrainZig

package enum MeterReading: Equatable, Sendable {
    case exposure(Double)
    // Absolute, for a RAW photo.
    case white(WhiteBalance)
    // A shift from As Shot, for every other photo.
    case shift(warmth: Double, tint: Double)
}

extension Imaging {
    // Keeps the pixels of one drawn picture for Zig.
    private struct Drawn {
        let data: Data
        let width, height, rowBytes: Int
        let wide: Bool

        init(_ image: CGImage, wide: Bool) throws {
            let order = image.bitmapInfo.intersection(.byteOrderMask)
            guard let data = image.dataProvider?.data as Data?, image.bitsPerComponent == (wide ? 16 : 8),
                  image.bitsPerPixel == (wide ? 64 : 32), !wide || order == .byteOrder16Little || order.isEmpty,
                  data.count >= image.bytesPerRow * image.height else { throw Failure("Cannot read the preview.") }
            (self.data, width, height, rowBytes, self.wide) = (data, image.width, image.height, image.bytesPerRow, wide)
        }

        func measure(_ reference: Drawn, _ body: (UnsafePointer<sg_meter_picture>, UnsafePointer<sg_meter_picture>) -> Int32) -> Int32 {
            reference.data.withUnsafeBytes { first in
                data.withUnsafeBytes { second in
                    var a = sg_meter_picture(pixels: first.baseAddress, width: reference.width, height: reference.height,
                                             row_bytes: reference.rowBytes, wide: reference.wide)
                    var b = sg_meter_picture(pixels: second.baseAddress, width: width, height: height, row_bytes: rowBytes, wide: wide)
                    return body(&a, &b)
                }
            }
        }
    }

    // What the eyedropper reads: seven pixels of a 512 pixel picture, as the
    // left, top, right and bottom in fractions.
    static func square(_ point: CGPoint, width: Int, height: Int) -> [Double] {
        let reach = max(1.5, Double(max(width, height)) * 3.5 / 512), w = Double(width), h = Double(height)
        let x = min(max(point.x, 0), 1), y = min(max(point.y, 0), 1)
        return [max(x - reach / w, 0), max(y - reach / h, 0), min(x + reach / w, 1), min(y + reach / h, 1)]
    }

    // Auto Tone, Auto white balance, or the eyedropper at a point from the top
    // left. Reads the photo as shot in its displayed crop, then draws each value
    // before accepting it.
    package func meter(_ photo: Photo, point: CGPoint? = nil, whiteBalance: Bool = true) throws -> MeterReading {
        let engineFrame = engine.frame(photo)
        let raw = photo.isRaw
        guard !raw || engineFrame != nil else {
            throw Failure(engine.failure(photo.digest) ?? "Wait until \(photo.edits.profile.title) has loaded, then try again.")
        }
        var plain = photo
        plain.edits = Edits()
        plain.edits.earlierCamera = photo.edits.earlierCamera
        plain.edits.apply(photo.edits, groups: [.distortion, .transform, .rotation, .crop])
        // Monochrome has no colour to measure, and the same lightness.
        plain.edits.profile = .colour

        // Auto can read a small picture. The eyedropper draws only its own area,
        // at the size Develop shows. That area has no crop or rotation of its own.
        let frame = try point.map { try engineFrame?.area(under: $0, edits: plain.edits) } ?? engineFrame?.reduced(edge: 256)
        func draw(_ change: (inout Edits) -> Void) throws -> Drawn {
            var next = plain
            change(&next.edits)
            guard raw, let frame else { return try Drawn(preview(next, edge: 480), wide: false) }
            var drawn = next.edits
            if point != nil {
                drawn = Edits()
                drawn.earlierCamera = next.edits.earlierCamera
                drawn.apply(next.edits, groups: [.profile, .exposure, .whiteBalance])
            }
            return try Drawn(frame.image(drawn, edge: 0, geometryOnly: false), wide: true)
        }
        // Zig stops the search itself. Any other status is a reason.
        func search(_ next: (Drawn, Drawn) -> Int32, _ change: (inout Edits) -> Void) throws {
            let reference = try draw { _ in }
            var picture = reference
            while true {
                switch next(reference, picture) {
                case 0: return
                case 1: picture = try draw(change)
                case 2: throw Failure("That area is outside the range of Temp and Tint. Choose a more neutral one.")
                case 3: throw Failure(point == nil ? "The photo is too bright for Auto." : "That area is too bright. Choose a darker neutral area.")
                case 4: throw Failure(point == nil ? "The photo is too dark for Auto." : "That area is too dark. Choose a lighter neutral area.")
                default: throw Failure("Cannot measure this photo.")
                }
            }
        }

        guard whiteBalance else {
            var state = sg_meter_exposure_search()
            try search({ first, now in now.measure(first) { sg_meter_exposure(&state, $0, $1) } }) { $0.exposure = state.exposure }
            return .exposure(state.exposure)
        }
        let start = raw ? engineFrame?.asShotWhite(photo.edits) : nil
        var state = sg_meter_white_search()
        // On a finished photo, 6500 K and no tint stand for the photo as shot.
        (state.temperature, state.tint, state.highest) = (min(max(start?.temperature ?? 6500, 2000), raw ? 50_000 : 10_000),
                                                          min(max(start?.tint ?? 0, -150), 150), raw ? 50_000 : 10_000)
        try search({ first, now in
            let sides = point.map { raw ? [0, 0, 1, 1] : Self.square($0, width: first.width, height: first.height) }
            return now.measure(first) { sg_meter_white(&state, $0, $1, sides) }
        }) { edits in
            if raw { edits.white = WhiteBalance(state.temperature, state.tint) } else {
                edits.warmth = state.temperature - 6500
                edits.tint = state.tint
            }
        }
        return raw ? .white(WhiteBalance(state.temperature.rounded(), state.tint.rounded()))
                     : .shift(warmth: (state.temperature - 6500).rounded(), tint: state.tint.rounded())
    }
}
