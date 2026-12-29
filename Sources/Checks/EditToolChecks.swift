import CoreImage
import Foundation
@testable import Grain
import GrainZig
import ImageIO
import UniformTypeIdentifiers

/// Crop, Transform, Heal and Glow on one photo. A grey card with one dark speck
/// and one lamp shows where the repair and the glow really end up.
enum EditToolChecks {
    private static let speck = CGPoint(x: 0.42, y: 0.56), lamp = CGPoint(x: 0.60, y: 0.42)

    /// Upright. `tag` stores it as a camera held on its side would.
    private static func card(_ size: CGSize, tag: Int, at url: URL) throws {
        let grey = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: grey, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.42, green: 0.42, blue: 0.42, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        for (point, radius, light) in [(speck, 9.0, 0.02), (lamp, 26, 1)] {
            context.setFillColor(red: light, green: light, blue: light, alpha: 1)
            context.fillEllipse(in: CGRect(x: point.x * size.width - radius, y: (1 - point.y) * size.height - radius, width: 2 * radius, height: 2 * radius))
        }
        let upright = CIImage(cgImage: context.makeImage()!)
        let stored = upright.oriented(tag == 6 ? .left : .up)
        guard let image = CIContext().createCGImage(stored, from: stored.extent, format: .RGBA8, colorSpace: grey),
              let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure("No card.") }
        CGImageDestinationAddImage(file, image, [kCGImagePropertyOrientation: tag, kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw Failure("No card.") }
    }

    private struct Picture {
        let width, height: Int
        let light: [Double]
        var scale: Double { 1000 / Double(max(width, height)) }

        init(_ image: CGImage) {
            (width, height) = (image.width, image.height)
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                    .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            light = (0..<width * height).map { Double(bytes[4 * $0 + 1]) }
        }

        /// The middle of everything that `weight` picks out, in thousandths of the long edge.
        func middle(_ weight: (Int) -> Double) throws -> CGPoint {
            var sum = 0.0, x = 0.0, y = 0.0
            for i in light.indices {
                let w = weight(i)
                if w > 0 { sum += w; x += w * (Double(i % width) + 0.5); y += w * (Double(i / width) + 0.5) }
            }
            guard sum > 0 else { throw Failure("FAIL nothing to find on the card") }
            return CGPoint(x: x / sum * scale, y: y / sum * scale)
        }
        var speck: CGPoint { get throws { try middle { light[$0] < 60 ? 60 - light[$0] : 0 } } }
        var lamp: CGPoint { get throws { try middle { max(0, light[$0] - 200) } } }
        func change(from other: Picture) throws -> CGPoint {
            guard width == other.width, height == other.height else { throw Failure("FAIL the edits changed the size") }
            return try middle { max(0, abs(light[$0] - other.light[$0]) - 3) }
        }
    }

    private static func apart(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    static func run(_ root: URL, engine: Imaging) async throws {
        let folder = root.appending(path: "EditTools")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func fresh() throws -> URL {
            let url = folder.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        var glow = sg_develop_settings()
        sg_develop_defaults(&glow)
        glow.glow.count = 1
        glow.glow.entries.0.style = 1
        glow.glow.entries.0.amount = 90
        glow.glow.entries.0.range = 60

        let cards: [(name: String, size: CGSize, tag: Int)] = [
            ("landscape", CGSize(width: 3000, height: 2000), 1), ("portrait", CGSize(width: 2000, height: 3000), 1),
            ("portrait from a turned camera", CGSize(width: 2000, height: 3000), 6)
        ]
        for (index, card) in cards.enumerated() {
            let url = folder.appending(path: "card-\(index).jpg")
            try Self.card(card.size, tag: card.tag, at: url)
            var photo = try await engine.ingest(url)
            photo.edits.glow = GlowList(glow.glow)
            photo.edits.repairs = try Checks.repairFixture("""
            {"version":1,"orientation":1,"original":[\(Int(card.size.width)),\(Int(card.size.height))],"spots":[\
            {"id":"speck","mode":"heal","target":[\(speck.x),\(speck.y)],"source":[0.3,0.7],"size":0.016}]}
            """).fitted(width: Int(card.size.width), height: Int(card.size.height))
            var worst = (repair: 0.0, glow: 0.0, marker: 0.0, export: 0.0, light: 0.0)
            // The same repair and glow under four framings, the last with drawn guides.
            for framing in 0..<4 {
                photo.edits.turns = framing == 2 ? 1 : 0
                var finishing = FinishingEdits()
                if framing > 0 { (finishing.vertical, finishing.horizontal, finishing.rotation, finishing.scale, finishing.offsetX) = (25, -15, 3, 106, 4) }
                if framing == 3 {
                    let lines = [Perspective.Guide(x: 0.2, y: 0.1, endX: 0.23, endY: 0.9), .init(x: 0.8, y: 0.1, endX: 0.76, endY: 0.9)]
                    finishing.distortion = 12
                    finishing.perspective = Perspective.guided(lines, aspect: Double(card.size.width / card.size.height))
                    guard finishing.perspective != nil else { throw Failure("FAIL no guides") }
                }
                photo.edits.finishing = framing > 0 ? finishing : nil
                let shown = framing == 2 ? CGSize(width: card.size.height, height: card.size.width) : card.size
                let frame = CropFrame(photo: shown).turned(to: [4.0, -7, 11, 5][framing])
                photo.edits.setCrop(frame.resized([.right, .bottom], by: CGSize(width: -shown.width * 0.12, height: -shown.height * 0.08), locked: false, minimum: 20))

                var plain = photo, dusty = photo, dark = photo
                (plain.edits.glow, plain.edits.repairs, dusty.edits.repairs, dark.edits.glow) = (nil, nil, nil, nil)
                func measure(_ render: (Photo) async throws -> CGImage) async throws -> (speck: CGPoint, lamp: CGPoint, repair: CGPoint, glow: CGPoint, image: CGImage, plain: CGImage) {
                    let image = try await render(photo), without = try await render(plain), bare = Picture(without)
                    let repaired = Picture(try await render(dark)), glowing = Picture(try await render(dusty))
                    guard repaired.light.allSatisfy({ $0 > 80 }) else { throw Failure("FAIL the speck is still there on the \(card.name) card") }
                    let point = try bare.speck
                    let spot = Int(point.y / bare.scale) * bare.width + Int(point.x / bare.scale)
                    worst.light = max(worst.light, abs(repaired.light[spot] - repaired.light[spot + bare.width / 30]))
                    return (point, try bare.lamp, try repaired.change(from: bare), try glowing.change(from: bare), image, without)
                }
                let preview = try await measure { try await engine.preview($0, edge: 2048) }
                let small = try await measure { try await Checks.exportedJPEG($0, engine: engine, folder: try fresh(), edge: 2048) }
                let full = try await measure { try await Checks.exportedJPEG($0, engine: engine, folder: try fresh(), edge: 0) }
                let canvas = try await measure { try await engine.canvas($0, revision: 0).image() }
                let native = try await measure { item in
                    let size = try await engine.canvas(item, revision: 0).nativeSize ?? .zero
                    guard let image = try await engine.nativeImage(item, rect: CGRect(origin: .zero, size: size)) else { throw Failure("FAIL no 100% view") }
                    return image
                }
                for found in [preview, canvas, native, small, full] {
                    worst.repair = max(worst.repair, apart(found.repair, found.speck))
                    worst.glow = max(worst.glow, apart(found.glow, found.lamp))
                    for (a, b) in [(found.speck, preview.speck), (found.lamp, preview.lamp), (found.repair, preview.repair), (found.glow, preview.glow)] {
                        worst.export = max(worst.export, apart(a, b))
                    }
                }
                // A flat grey rounds to 106, 107, 106 in one and 107 in the other. Only what the tools add counts.
                for (name, other, bare) in [("the canvas", canvas, canvas.plain), ("export", small, small.plain), ("full size", full, full.plain)] {
                    let all = try Checks.difference(preview.image, other.image, scaled: true), none = try Checks.difference(preview.plain, bare, scaled: true)
                    try Checks.expect(all.size - none.size < 0.3 && abs(all.shift - none.shift) < 0.3,
                                      "Heal and Glow look the same in preview and \(name) after Transform and Crop, \(card.name), framing \(framing + 1) (\(all.size) levels, \(none.size) without them)")
                }
                let zoomed = try Checks.difference(native.image, full.image), codes = try Checks.difference(native.plain, full.plain)
                try Checks.expect(zoomed.size - codes.size < 0.1, "Heal and Glow look the same at 100% and in the full-size export (\(zoomed.size) levels, \(codes.size) without)")
                // The circle that Heal draws has to sit on the speck.
                let marker = try photo.edits.withEngineSettings(edge: 2048, geometryOnly: true) { settings in
                    var view = sg_spot_view(width: Int(card.size.width), height: Int(card.size.height), settings: settings, orientation: 1)
                    var pin = sg_spot_pin(target: sg_spot_point(x: speck.x, y: speck.y), source: sg_spot_point(x: 0.3, y: 0.7), size: 0.016)
                    var points = sg_spot_points()
                    guard sg_spot_handles(&view, &pin, &points) == 0 else { throw Failure("FAIL no marker") }
                    var w = 0, h = 0
                    guard sg_develop_size(view.width, view.height, settings, &w, &h) == 0 else { throw Failure("FAIL no marker") }
                    let scale = 1000 / Double(max(w, h))
                    return CGPoint(x: points.target.x * scale, y: points.target.y * scale)
                }
                worst.marker = max(worst.marker, apart(marker, preview.speck))
            }
            try Checks.expect(worst.repair < 1 && worst.marker < 1 && worst.glow < 3 && worst.export < 1.5 && worst.light < 4,
                              "repairs and glows stay in place when Crop and Transform change, \(card.name) (in thousandths of the long edge: repair \(worst.repair), marker \(worst.marker), glow \(worst.glow), export \(worst.export), and \(worst.light) levels of light)")
        }
    }
}

extension Checks {
    static func repairFixture(_ json: String) throws -> RepairRecord {
        var set: OpaquePointer?
        defer { sg_spots_release(set) }
        let status = Array(json.utf8).withUnsafeBufferPointer { sg_spots_read($0.baseAddress, $0.count, nil, 0, &set) }
        guard status == 0, let set else { throw Failure("Missing repair") }
        return try RepairRecord(copying: set)
    }

    /// Repairs and glows outlive the app, on a photo and on a copy with a snapshot, and a reset stays a reset.
    static func savedRepairChecks(_ original: Photo, _ root: URL) throws {
        var photo = original
        photo.edits = Edits()
        photo.edits.repairs = try repairFixture(
            #"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"heal","target":[0.2,0.3],"source":[0.5,0.6],"size":0.02}]}"#).fitted(width: photo.width, height: photo.height)
        var list = sg_glow_list()
        _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), 3)
        photo.edits.glow = GlowList(list)
        photo.edits.framing = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 3)
        var copy = photo
        copy.virtualCopy = "copy"
        copy.snapshots = [Photo.Snapshot(name: "Clean", edits: photo.edits)]
        let folder = root.appending(path: "Repairs")
        func reopened() throws -> [Photo] { try Catalogue.fixture(at: folder).load().sorted { ($0.virtualCopy ?? "") < ($1.virtualCopy ?? "") } }
        try Catalogue.fixture(at: folder).save([photo, copy])
        var saved = try reopened()
        try expect(saved.map(\.edits) == [photo.edits, photo.edits] && saved[1].snapshots?.map(\.edits) == [photo.edits], "repairs and glows reopen on a photo, a copy and in a snapshot")
        let exporting = saved
        for i in saved.indices { saved[i].edits = saved[i].initialEdits }
        saved[1].flag = .reject
        saved[1].snapshots?[0].name = "Before reset"
        try expect(exporting.allSatisfy { $0.edits == photo.edits && $0.flag == photo.flag }
                   && exporting[1].snapshots?.first?.name == "Clean" && saved[0].flag == photo.flag,
                   "a reset and changes to a virtual copy leave the photos held for export alone")
        try Catalogue.fixture(at: folder).save(saved)
        let reset = try reopened()
        try expect(reset.allSatisfy { $0.edits.repairs == nil && $0.edits.glow == nil && $0.edits.framing == nil } && reset[1].snapshots?.map(\.edits) == [photo.edits],
                   "a reset removes repairs, glows and the crop for good and leaves the snapshot alone")
    }
}
