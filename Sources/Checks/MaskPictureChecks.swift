import CoreGraphics
import Foundation
@testable import Grain
import ImageIO
import Metal

extension Checks {
    // Two masks on a cropped, straightened and turned photo. Each must act where
    // the panel draws it, in Develop and in the JPEG, and both must agree.
    static func maskChecks(_ source: Photo, engine: Imaging, folder: URL, label: String) async throws {
        var photo = source
        photo.edits.masks = nil
        photo.edits.framing = CropFraming(rect: [0.08, 0.12, 0.9, 0.86], angle: 5)
        photo.edits.turns = 1
        let plain = try await engine.preview(photo, edge: 2048), edge = max(plain.width, plain.height)
        let whole = try await engine.load(photo, edge: 512, original: true).image
        let sideways = photo.width != photo.height && (whole.height > whole.width) != (photo.height > photo.width)

        let plainJPEG = try await exportedJPEG(photo, engine: engine, folder: folder, edge: edge)

        // Hard edges and no other control, so every pixel is either dark or as before.
        photo.edits.masks = MaskRecord(json: #"""
        {"version":1,"orientation":1,"masks":[
          {"id":"top","edits":{"exposure":-4},"components":[{"id":"a","shape":{"linear":{"start":[0.3,0.3],"end":[0.301,0.302]}}}]},
          {"id":"oval","edits":{"exposure":-4},"components":[{"id":"a","shape":{"radial":{"centre":[0.62,0.6],"radii":[0.2,0.1],"angle":20,"feather":0}}}]}
        ]}
        """#)
        guard let record = photo.edits.masks else { return }
        let frame = MaskFrame(photo, sideways: sideways)
        let areas = try (0..<2).map { index in
            guard let area = frame.paint(record, mask: index, edge: 1024, colour: nil) else { throw Failure("FAIL \(label) coverage") }
            return try light(area, 200, 200)
        }
        for (name, unmasked, image) in [("preview", plain, try await engine.preview(photo, edge: 2048)),
                                        ("JPEG", plainJPEG, try await exportedJPEG(photo, engine: engine, folder: folder, edge: edge))] {
            let before = try light(unmasked, 200, 200), after = try light(image, 200, 200)
            var seen = [0, 0], wrong = 0
            // Leave out points beside an edge, and shadows where one step of a JPEG is a large part of the value.
            for index in 400..<(before.count - 400) where before[index] > 0.07 && before[index] < 0.9 {
                let covered = max(areas[0][index], areas[1][index]), ratio = after[index] / before[index]
                guard [-400, -200, -2, -1, 1, 2, 200, 400].allSatisfy({ abs(max(areas[0][index + $0], areas[1][index + $0]) - covered) < 0.001 }) else { continue }
                if covered > 0.999 { seen[0] += 1; wrong += ratio < 0.5 ? 0 : 1 }
                if covered < 0.001 { seen[1] += 1; wrong += abs(ratio - 1) < 0.15 ? 0 : 1 }
            }
            print("Masks \(label) \(name): \(wrong) of \(seen[0]) covered and \(seen[1]) other points in the wrong place")
            try expect(seen[0] > 500 && seen[1] > 500 && wrong * 1000 < seen[0] + seen[1], "\(label) \(name) has its masks where the panel draws them")
        }

        photo.edits.exposure = 0.3
        photo.edits.contrast = 1.1
        photo.edits.masks = MaskRecord(json: #"""
        {"version":1,"orientation":1,"masks":[
          {"id":"sky","edits":{"exposure":-1,"temperature":-20,"highlights":-40},"components":[
            {"id":"a","shape":{"linear":{"start":[0.5,0.1],"end":[0.45,0.6]}}},
            {"id":"b","combine":"subtract","shape":{"radial":{"centre":[0.4,0.35],"radii":[0.15,0.1],"angle":15,"feather":0.5}}}]},
          {"id":"face","amount":80,"edits":{"exposure":0.6,"shadows":30,"clarity":20,"saturation":15},"components":[
            {"id":"a","invert":true,"shape":{"radial":{"centre":[0.6,0.6],"radii":[0.25,0.2],"feather":0.6}}}]}
        ]}
        """#)
        let preview = try await engine.preview(photo, edge: 2048)
        let exported = try await exportedJPEG(photo, engine: engine, folder: folder, edge: edge)
        let mean = try difference(preview, exported)
        // Apple's small and full decodes of a noisy RAW already differ. Masks may add little to that.
        photo.edits.masks = nil
        let unmasked = try difference(try await engine.preview(photo, edge: 2048),
                                      try await exportedJPEG(photo, engine: engine, folder: folder, edge: edge))
        print("Export against preview \(label), two masks with crop and angle: mean \(mean.size), shift \(mean.shift) of 255. Without masks \(unmasked.size), \(unmasked.shift)")
        try expect(matches(mean, .ordinary) || mean.size < unmasked.size + 0.5, "\(label) with two masks exports its Develop preview")
    }

    // A mask belongs to a place in the photo. With Transform and Crop together, whatever their order,
    // a mask drawn round a bright spot must stay on that spot, and so must its handle.
    static func maskPlaceCheck() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "spot.png"), width = 1200, height = 800
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("Cannot draw a test photo") }
        context.setFillColor(CGColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        // 0.6 across and 0.4 down. This context counts from the bottom.
        context.fillEllipse(in: CGRect(x: 720 - 12, y: 480 - 12, width: 24, height: 24))
        guard let picture = context.makeImage(), let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw Failure("Cannot write a test photo") }
        CGImageDestinationAddImage(file, picture, nil)
        guard CGImageDestinationFinalize(file) else { throw Failure("Cannot write a test photo") }

        let engine = Imaging(previews: folder), record = MaskRecord(json: #"""
        {"version":1,"orientation":1,"masks":[{"id":"spot","edits":{"exposure":-4},"components":[
          {"id":"a","shape":{"radial":{"centre":[0.6,0.4],"radii":[0.05,0.05],"feather":0}}}]}]}
        """#)
        var photo = try await engine.ingest(url)
        var finishing = FinishingEdits()
        (finishing.vertical, finishing.horizontal) = (35, -25)
        func centre(_ pixels: [Double], _ size: (Int, Int), where inside: (Int) -> Bool) -> CGPoint? {
            var x = 0.0, y = 0.0, count = 0.0
            for index in pixels.indices where inside(index) { x += Double(index % size.0) + 0.5; y += Double(index / size.0) + 0.5; count += 1 }
            return count > 50 ? CGPoint(x: x / count, y: y / count) : nil
        }
        var spots = [CGPoint]()
        for (label, transform, crop) in [("neither", false, false), ("Transform", true, false), ("Crop", false, true), ("Transform and Crop", true, true)] {
            photo.edits = Edits()
            if transform { photo.edits.finishing = finishing }
            if crop { photo.edits.framing = CropFraming(rect: [0.25, 0.1, 0.95, 0.75], angle: 6) }
            let plain = try await engine.preview(photo, edge: 1024)
            photo.edits.masks = record
            let masked = try await engine.preview(photo, edge: 1024), size = (plain.width, plain.height)
            let before = try light(plain, size.0, size.1), after = try light(masked, size.0, size.1)
            guard let gradient = try MaskSet(record).items(width: width, height: height).first?.parts.first?.gradient,
                  let handle = MaskFrame(photo).marks(gradient, in: CGSize(width: size.0, height: size.1))?.move,
                  let spot = centre(before, size, where: { before[$0] > 0.5 }),
                  let dark = centre(before, size, where: { before[$0] > 0.02 && after[$0] < before[$0] * 0.3 }) else { throw Failure("FAIL \(label): the spot or its mask is missing") }
            let far = max(hypot(spot.x - dark.x, spot.y - dark.y), hypot(spot.x - handle.x, spot.y - handle.y))
            print("Mask on a spot with \(label): spot \(spot), darkened \(dark), handle \(handle)")
            try expect(far < 2.5, "with \(label), a mask and its handle stay on the spot they were drawn on, \(far) px apart")
            spots.append(CGPoint(x: spot.x / Double(size.0), y: spot.y / Double(size.1)))
        }
        try expect(hypot(spots[3].x - spots[1].x, spots[3].y - spots[1].y) > 0.05 && hypot(spots[3].x - spots[2].x, spots[3].y - spots[2].y) > 0.01,
                   "Transform and Crop both move the spot in this check")
    }

    // Lightroom counts a mask's position along the sides of the stored file. An XMP that says how its photo was
    // turned must keep the mask on the same subject. A preset knows no photo, so its top is the top you see.
    static func maskTurnCheck() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        func preset(_ name: String, orientation: Int?, _ shape: String) throws -> Preset {
            let url = folder.appending(path: name + ".xmp")
            try Data(#"""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" \#(orientation.map { "xmlns:tiff=\"http://ns.adobe.com/tiff/1.0/\" tiff:Orientation=\"\($0)\"" } ?? "") crs:ProcessVersion="15.4">
            <crs:MaskGroupBasedCorrections><rdf:Seq><rdf:li crs:What="Correction" crs:CorrectionName="Dark" crs:LocalExposure2012="-1"><crs:CorrectionMasks><rdf:Seq><rdf:li \#(shape)/></rdf:Seq></crs:CorrectionMasks></rdf:li></rdf:Seq></crs:MaskGroupBasedCorrections>
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """#.utf8).write(to: url)
            guard let found = Preset.discover(in: [url]).presets.first else { throw Failure("FAIL \(name) is not read") }
            return found
        }
        let width = 1200, height = 800
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure("Cannot draw a test photo") }
        context.setFillColor(CGColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        // 0.8 across and 0.3 down in the stored file. This context counts from the bottom.
        context.fillEllipse(in: CGRect(x: 960 - 12, y: 560 - 12, width: 24, height: 24))
        guard let picture = context.makeImage() else { throw Failure("Cannot draw a test photo") }
        let engine = Imaging(previews: folder)
        let top = try preset("Top", orientation: nil, #"crs:What="Mask/Gradient" crs:FullX="0.5" crs:FullY="0.2" crs:ZeroX="0.5" crs:ZeroY="0.201""#)
        // The system turns the photo here, so the expected place does not come from our own code.
        for orientation in [1, 6, 3, 8] {
            let url = folder.appending(path: "turned-\(orientation).jpg")
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { throw Failure("Cannot write a test photo") }
            CGImageDestinationAddImage(file, picture, [kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw Failure("Cannot write a test photo") }
            let photo = try await engine.ingest(url), plain = try await engine.preview(photo, edge: 900), size = (plain.width, plain.height)
            let before = try light(plain, size.0, size.1)
            func centre(where inside: (Int) -> Bool) throws -> CGPoint {
                let found = before.indices.filter(inside)
                guard found.count > 50 else { throw Failure("FAIL orientation \(orientation): the spot or its mask is missing") }
                return CGPoint(x: Double(found.reduce(0) { $0 + $1 % size.0 }) / Double(found.count * size.0), y: Double(found.reduce(0) { $0 + $1 / size.0 }) / Double(found.count * size.1))
            }
            func darkened(by preset: Preset) async throws -> CGPoint {
                var edited = photo
                preset.apply(to: &edited)
                let after = try light(try await engine.preview(edited, edge: 900), size.0, size.1)
                return try centre { after[$0] < before[$0] * 0.3 }
            }
            let spot = try centre { before[$0] > 0.5 }
            let spotShape = #"crs:What="Mask/CircularGradient" crs:Left="0.76" crs:Right="0.84" crs:Top="0.24" crs:Bottom="0.36" crs:Feather="0" crs:Version="2""#
            let saved = try preset("Saved \(orientation)", orientation: orientation, spotShape)
            // A catalogue leaves out how the file is turned, and the import reads that from the photo.
            var imported = photo
            try preset("Catalogue \(orientation)", orientation: nil, spotShape).apply(to: &imported)
            imported.edits.masks = imported.edits.masks.flatMap { MaskSet.stored($0, orientation: orientation) }
            var direct = photo
            saved.apply(to: &direct)
            try expect(imported.edits.masks != nil && imported.edits == direct.edits, "orientation \(orientation): a catalogue's mask lands where the same photo's XMP puts it")
            let own = try await darkened(by: saved), sky = try await darkened(by: top)
            print("Mask on orientation \(orientation): spot \(spot), its mask \(own), top gradient \(sky)")
            try expect((size.1 > size.0) == (orientation >= 5) && hypot(own.x - spot.x, own.y - spot.y) < 0.01, "orientation \(orientation): a saved edit's mask stays on its subject")
            try expect(abs(sky.x - 0.5) < 0.01 && abs(sky.y - 0.1) < 0.01, "orientation \(orientation): a preset's top gradient is at the top you see")
        }
    }

    // RELEASE GUARD. Masks must not ship while this fails, so do not skip or loosen it.
    // A mask that changes nothing leaves the photo exactly as it was, and any other leaves
    // everything outside its area exactly as it was. Zig/preview.zig checks the same on a synthetic RAW.
    static func maskGuard(_ source: Photo, engine: Imaging, label: String) async throws {
        let whole = try await engine.preview(source, edge: 2048)
        let sideways = (whole.width > whole.height) != (source.width > source.height)
        try await maskGuard(source, sideways: sideways, label: label) { try await codes(engine.preview($0, edge: 2048)) }
        guard MTLCreateSystemDefaultDevice() != nil else { print("SKIP no Metal device"); return }
        try await maskGuard(source, sideways: sideways, label: label + " on the canvas") { try await pixels(engine.canvas($0, revision: 0)) }
    }

    private static func maskGuard(_ source: Photo, sideways: Bool, label: String, draw: (Photo) async throws -> [UInt8]) async throws {
        var photo = source
        for (name, edited) in [("untouched", false), ("edited", true)] {
            photo.edits = Edits()
            photo.edits.profile = source.edits.profile
            if edited {
                photo.edits.exposure = 0.4
                photo.edits.contrast = 1.2
                // Highlights, Shadows, Clarity and other sliders read their surroundings, so they
                // reach across the edge of a mask. Zig checks those on the far side of a picture.
                photo.edits.vibrance = 0.2
                photo.edits.saturation = 1.1
                var basic = photo.edits.basic ?? BasicEdits()
                (basic.whites, basic.blacks) = (20, -15)
                photo.edits.basic = basic
            }
            let plain = try await draw(photo)
            photo.edits.masks = MaskRecord(json: #"""
            {"version":1,"orientation":1,"masks":[
              {"id":"a","components":[{"id":"b","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.8]}}}]},
              {"id":"c","invert":true,"edits":{"exposure":2},"components":[]}]}
            """#)
            try expect(try await draw(photo) == plain, "masks that change nothing leave \(label), \(name), exactly as it was")
            // Ends at 0.6. The area to compare comes from one a little longer, since 8 bits
            // show the faintest coverage as none.
            func record(_ end: Double) -> MaskRecord {
                MaskRecord(json: #"""
            {"version":1,"orientation":1,"masks":[{"id":"a","edits":{"exposure":1.5,"temperature":40,"contrast":30,"highlights":-60,"shadows":40,"whites":20,
              "texture":40,"clarity":40,"dehaze":30,"saturation":40,"sharpness":50},
              "components":[{"id":"b","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,\#(end)]}}}]}]}
            """#)
            }
            photo.edits.masks = record(0.6)
            let changed = try await draw(photo)
            guard let area = MaskFrame(photo, sideways: sideways).paint(record(0.63), mask: 0, edge: 2048, colour: nil),
                  area.width * area.height * 4 == changed.count else { throw Failure("FAIL \(label) coverage") }
            let covered = try codes(area)
            var outside = 0, moved = 0, inside = 0
            for pixel in stride(from: 0, to: plain.count, by: 4) {
                let same = plain[pixel..<pixel + 4] == changed[pixel..<pixel + 4]
                if covered[pixel] == 0 { outside += 1; moved += same ? 0 : 1 } else if !same { inside += 1 }
            }
            try expect(outside > 10_000 && inside > 1000 && moved == 0, "a mask leaves \(label), \(name), exactly as it was outside its area, \(moved) of \(outside) pixels changed")
        }
    }

    static func codes(_ image: CGImage) throws -> [UInt8] {
        guard image.bitsPerPixel == 32, let data = image.dataProvider?.data as Data? else { throw Failure("Unexpected picture format") }
        return (0..<image.height).flatMap { data[$0 * image.bytesPerRow..<$0 * image.bytesPerRow + image.width * 4] }
    }

    static func maskGuardOnPicture() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picture = folder.appending(path: "neutral.jpg")
        try fixture(at: picture, stripes: true)
        let engine = Imaging(previews: folder)
        try await maskGuard(engine.ingest(picture), engine: engine, label: "a JPEG")
    }

    // Any RAW files the engine reads, split by colons. Include some from a turned camera.
    // Reset and a saved snapshot can share a file but need different edges.
    private static func phoneGuide(_ photo: Photo, engine: Imaging) async throws {
        var earlier = photo
        earlier.edits.earlierProRAW = true
        let fresh = try await engine.preview(photo, edge: 640)
        let old = try await engine.preview(earlier, edge: 640)
        guard try light(fresh, 64, 48) != light(old, 64, 48) else { return } // Bayer has no embedded curve.
        earlier.edits.masks = try paintedMask(photo, follow: true)
        var reset = earlier
        reset.edits.earlierProRAW = nil
        guard let saved = try await engine.savedGuide(earlier), let current = try await engine.savedGuide(reset) else {
            throw Failure("Missing ProRAW brush guide")
        }
        try expect(saved.rgba != current.rgba, "Follow Edges keeps the saved ProRAW starting point")
        let live = try await engine.brush(reset, target: .paint(0, 0), guide: saved)
        try expect(live.edgeGuide?.rgba == current.rgba, "Reset discards the old ProRAW guide for the same file")
    }

    static func maskRAWChecks(_ files: String?, folder: URL) async throws {
        guard let files else {
            print("SKIPPED masks on real RAW files. Set MASK_RAWS.")
            return
        }
        for file in files.split(separator: ":") {
            let previews = folder.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: false)
            let engine = Imaging(previews: previews)
            var photo = try await engine.ingest(URL(fileURLWithPath: String(file)))
            let state = try await engine.prepareEngine(photo)
            try expect(state == .ready, "\(photo.name) prepares, found \(state)")
            if photo.camera == "iPhone 18 Pro" { try await phoneGuide(photo, engine: engine) }
            for profile in [Profile.colour, .mono] {
                photo.edits.profile = profile
                try await maskGuard(photo, engine: engine, label: "\(photo.name) \(profile.title)")
                try await maskChecks(photo, engine: engine, folder: folder, label: "\(photo.name) \(profile.title)")
            }
        }
    }

    // Linear light at evenly spaced points. A small blur settles noise.
    static func light(_ image: CGImage, _ width: Int, _ height: Int) throws -> [Double] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw Failure("Cannot read pixels")
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: 0, to: pixels.count, by: 4).map { i in
            (0..<3).map { pow(Double(pixels[i + $0]) / 255, 2.2) }.reduce(0, +) / 3
        }
    }
}
