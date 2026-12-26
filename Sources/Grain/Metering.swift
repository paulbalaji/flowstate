import CoreGraphics
import Foundation
import GrainZig

package enum MeterReading: Equatable, Sendable {
    case exposure(Double)
    // Absolute, for a photo with an Adobe profile.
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

        // RGB from 0 to 1 between pixel centres, for 16-bit pictures. A
        // textured area changes colour within a pixel.
        func colour(_ x: Double, _ y: Double) -> [Double] {
            let u = min(max(x * Double(width) - 0.5, 0), Double(width - 1)), v = min(max(y * Double(height) - 0.5, 0), Double(height - 1))
            let left = min(Int(u), max(width - 2, 0)), top = min(Int(v), max(height - 2, 0))
            return data.withUnsafeBytes { bytes in
                func code(_ column: Int, _ row: Int, _ channel: Int) -> Double {
                    let start = min(row, height - 1) * rowBytes + 8 * min(column, width - 1) + 2 * channel
                    return Double(bytes.loadUnaligned(fromByteOffset: start, as: UInt16.self)) / 65535
                }
                return (0..<3).map { channel in
                    let across = u - Double(left), down = v - Double(top)
                    let upper = code(left, top, channel) * (1 - across) + code(left + 1, top, channel) * across
                    let lower = code(left, top + 1, channel) * (1 - across) + code(left + 1, top + 1, channel) * across
                    return upper * (1 - down) + lower * down
                }
            }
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

    // What the eyedropper reads: seven pixels of a 512 pixel picture.
    private static func square(_ point: CGPoint, width: Int, height: Int) -> CGRect {
        let reach = max(1.5, Double(max(width, height)) * 3.5 / 512), w = Double(width), h = Double(height)
        return CGRect(x: point.x - reach / w, y: point.y - reach / h, width: 2 * reach / w, height: 2 * reach / h)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    // Where that square lies in the photo before crop, rotation, Transform and
    // lens corrections. A picture that stores its own coordinates goes through
    // the same steps as the photo.
    private func area(_ point: CGPoint, of photo: Photo, in frame: EngineFrame?) throws -> CGRect {
        guard let frame, let space = CGColorSpace(name: CGColorSpace.linearSRGB) else { throw Failure("Cannot measure this photo.") }
        // Crops round to whole pixels, so this must be as large as the photo.
        let w = frame.width, h = frame.height
        var places = [SIMD4<UInt16>](repeating: .init(repeating: 65535), count: w * h)
        places.withUnsafeMutableBufferPointer { places in
            for x in 0..<w { places[x].x = UInt16((Double(x) + 0.5) / Double(w) * 65535) }
            for y in (0..<h).reversed() {
                let row = UInt16((Double(y) + 0.5) / Double(h) * 65535)
                for x in 0..<w { places[y * w + x] = .init(places[x].x, row, 65535, 65535) }
            }
        }
        let info = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let provider = CGDataProvider(data: places.withUnsafeBytes { Data($0) } as CFData),
              let map = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8, space: space,
                                bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false,
                                intent: .defaultIntent) else { throw Failure("Cannot measure this photo.") }
        let shown = try Drawn(develop(frame, picture: map, edits: photo.edits, edge: 0, geometryOnly: true,
                                      format: .RGBA16, outputSpace: space), wide: true)
        let square = Self.square(CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1)), width: shown.width, height: shown.height)
        var found = CGRect.null
        for (x, y) in [(square.minX, square.minY), (square.maxX, square.minY), (square.minX, square.maxY), (square.maxX, square.maxY)] {
            let place = shown.colour(x, y)
            // Transform can leave empty corners, which have no blue.
            guard place[2] > 0.99 else { throw Failure("That area is outside the photo. Choose another one.") }
            found = found.union(CGRect(x: place[0], y: place[1], width: 0, height: 0))
        }
        return found
    }

    // Auto Tone, Auto white balance, or the eyedropper at a point from the top
    // left. Reads the photo as shot in its displayed crop, then draws each value
    // before accepting it.
    package func meter(_ photo: Photo, point: CGPoint? = nil, whiteBalance: Bool = true) throws -> MeterReading {
        let engineFrame = engine.frame(photo.digest)
        let adobe = photo.edits.profile.usesEngine
        guard !adobe || engineFrame != nil else {
            throw Failure(engine.failure(photo.digest) ?? "Wait until \(photo.edits.profile.title) has loaded, then try again.")
        }
        var plain = photo
        plain.edits = Edits()
        plain.edits.apply(photo.edits, groups: [.lensProfile, .distortion, .transform, .crop])
        // Monochrome has no colour to measure, and the same lightness.
        plain.edits.profile = adobe ? .adobeColor : .standard

        // Auto can read a small picture. The eyedropper draws only its own area,
        // at the size Develop shows. Keep Develop's cached picture.
        let frame = try point.map { try engineFrame?.window(area($0, of: plain, in: engineFrame)) } ?? engineFrame?.reduced(edge: 256)
        let kept = lastProfiled
        defer { lastProfiled = kept }
        guard let space = Self.proPhotoSpace() else { throw Failure("ProPhoto RGB is unavailable on this Mac.") }
        func draw(_ change: (inout Edits) -> Void) throws -> Drawn {
            var next = plain
            change(&next.edits)
            guard adobe, let frame else { return try Drawn(preview(next, edge: 480), wide: false) }
            if point != nil { return try Drawn(frame.image(next.edits), wide: true) }
            return try Drawn(develop(frame, edits: next.edits, edge: 512, format: .RGBA16, outputSpace: space), wide: true)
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
        let start = adobe ? engineFrame?.asShotWhite : nil
        var state = sg_meter_white_search()
        // Without an Adobe profile, 6500 K and no tint stand for the photo as shot.
        (state.temperature, state.tint, state.highest) = (min(max(start?.temperature ?? 6500, 2000), adobe ? 50_000 : 10_000),
                                                          min(max(start?.tint ?? 0, -150), 150), adobe ? 50_000 : 10_000)
        try search({ first, now in
            let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
            let area = point.map { adobe ? whole : Self.square($0, width: first.width, height: first.height) }
            let sides = area.map { [Double($0.minX), Double($0.minY), Double($0.maxX), Double($0.maxY)] }
            return now.measure(first) { sg_meter_white(&state, $0, $1, sides) }
        }) { edits in
            if adobe { edits.white = WhiteBalance(state.temperature, state.tint) } else {
                edits.warmth = state.temperature - 6500
                edits.tint = state.tint
            }
        }
        return adobe ? .white(WhiteBalance(state.temperature.rounded(), state.tint.rounded()))
                     : .shift(warmth: (state.temperature - 6500).rounded(), tint: state.tint.rounded())
    }
}
