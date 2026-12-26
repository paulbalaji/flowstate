import CoreImage
import Foundation
import Grain
import ImageIO
import UniformTypeIdentifiers

extension Checks {
    // Every saved Develop setting must change the engine's picture or be listed
    // as not drawn yet. A field that nobody has mapped fails here.
    static func editSettingsChecks(root: URL) async throws {
        let previews = root.appending(path: "settings")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: previews) }
        let engine = Imaging(previews: previews)
        let picture = try CIImage(cgImage: chart(width: 300, height: 200, space: CGColorSpace.sRGB))
        typealias Change = (inout Edits) -> Void
        func control(_ change: @escaping (inout ColourControl) -> Void) -> ColourControl {
            var value = ColourControl()
            change(&value)
            return value
        }
        let framing = CropFraming(rect: [0.1, 0.2, 0.8, 0.9], angle: 3)
        // Later steps start from the earlier ones in their row, since some settings only shape another.
        let edits: [(String, [Change])] = [
            ("contrast", [{ $0.contrast = 1.2 }]), ("saturation", [{ $0.saturation = 1.3 }]),
            ("vibrance", [{ $0.vibrance = 0.4 }]), ("framing", [{ $0.framing = framing }]),
            ("crop", [{ $0.crop = .square }]), ("centerX", [{ $0.crop = .square }, { $0.centerX = 0.1 }]),
            ("centerY", [{ $0.crop = .wide }, { $0.centerY = 0.1 }]), ("turns", [{ $0.turns = 1 }]), ("lens", [{ $0.lens = false }]),
            ("exposure", [{ $0.exposure = 0.5 }]), ("warmth", [{ $0.profile = .standard }, { $0.warmth = 900 }]),
            ("tint", [{ $0.profile = .standard }, { $0.tint = 20 }]),
            ("basic.profile", [{ $0.profile = .standard }, { $0.profile = .vivid }])
        ]
        let basic: [(String, (inout BasicEdits) -> Void)] = [
            ("highlights", { $0.highlights = -50 }), ("shadows", { $0.shadows = 50 }), ("whites", { $0.whites = 50 }),
            ("blacks", { $0.blacks = -50 }), ("texture", { $0.texture = 50 }), ("clarity", { $0.clarity = 50 }),
            ("dehaze", { $0.dehaze = 50 })
        ]
        let curves: [(String, (inout CurveEdits) -> Void)] = [
            ("shadows", { $0.shadows = 40 }), ("darks", { $0.darks = 40 }), ("lights", { $0.lights = 40 }),
            ("highlights", { $0.highlights = 40 }), ("composite", { $0.composite.place(CurvePoint(0.5, 0.6)) }),
            ("red", { $0.red.place(CurvePoint(0.5, 0.6)) }), ("green", { $0.green.place(CurvePoint(0.5, 0.6)) }),
            ("blue", { $0.blue.place(CurvePoint(0.5, 0.6)) })
        ]
        let splits: [(String, (inout CurveEdits) -> Void)] = [
            ("shadowSplit", { $0.shadowSplit = 10 }), ("midtoneSplit", { $0.midtoneSplit = 60 }),
            ("highlightSplit", { $0.highlightSplit = 90 })
        ]
        let colour: [(String, (inout ColourEdits) -> Void)] = [
            ("mixer", { $0.mixer["Red"] = control { $0.hue = 40 } }), ("grading", { $0.grading["Shadows"] = control { $0.saturation = 40 } }),
            ("primaries", { $0.primaries["Red"] = control { $0.hue = 40 } }), ("shadowTint", { $0.shadowTint = 40 })
        ]
        let finishing: [(String, [(inout FinishingEdits) -> Void])] = [
            ("sharpen", [{ $0.sharpen = 80 }]), ("radius", [{ $0.sharpen = 80 }, { $0.radius = 2 }]),
            ("detail", [{ $0.sharpen = 80 }, { $0.detail = 90 }]), ("masking", [{ $0.sharpen = 80 }, { $0.masking = 80 }]),
            ("luminance", [{ $0.luminance = 60 }]), ("lumaDetail", [{ $0.luminance = 60 }, { $0.lumaDetail = 0 }]),
            ("lumaContrast", [{ $0.luminance = 60 }, { $0.lumaContrast = 100 }]),
            ("chroma", [{ $0.chroma = 60 }]), ("chromaDetail", [{ $0.chroma = 60 }, { $0.chromaDetail = 0 }]),
            ("smoothness", [{ $0.chroma = 60 }, { $0.smoothness = 100 }]),
            ("distortion", [{ $0.distortion = 30 }]), ("lensAmount", [{ $0.lensAmount = -60 }]),
            ("lensMidpoint", [{ $0.lensAmount = -60 }, { $0.lensMidpoint = 10 }]),
            ("vertical", [{ $0.vertical = 30 }]), ("horizontal", [{ $0.horizontal = 30 }]), ("rotation", [{ $0.rotation = 4 }]),
            ("aspect", [{ $0.aspect = 30 }]), ("scale", [{ $0.scale = 120 }]), ("offsetX", [{ $0.offsetX = 10 }]),
            ("offsetY", [{ $0.offsetY = 10 }]), ("amount", [{ $0.amount = -60 }]),
            ("midpoint", [{ $0.amount = -60 }, { $0.midpoint = 10 }]), ("roundness", [{ $0.amount = -60 }, { $0.roundness = 80 }]),
            ("feather", [{ $0.amount = -60 }, { $0.feather = 10 }]), ("highlights", [{ $0.amount = -60 }, { $0.highlights = 90 }]),
            ("grain", [{ $0.grain = 60 }]), ("size", [{ $0.grain = 60 }, { $0.size = 80 }]),
            ("roughness", [{ $0.grain = 60 }, { $0.roughness = 0 }])
        ]
        func on<Group>(_ path: WritableKeyPath<Edits, Group?>, _ empty: Group, _ change: @escaping (inout Group) -> Void) -> Change {
            { edits in
                var group = edits[keyPath: path] ?? empty
                change(&group)
                edits[keyPath: path] = group
            }
        }
        var rows = edits
        rows += basic.map { ("basic." + $0.0, [on(\.basic, .init(), $0.1)]) }
        rows += curves.map { ("curves." + $0.0, [on(\.curves, .init(), $0.1)]) }
        let regions = on(\.curves, CurveEdits()) { ($0.shadows, $0.darks, $0.lights, $0.highlights) = (40, 20, -20, -40) }
        rows += splits.map { ("curves." + $0.0, [regions, on(\.curves, .init(), $0.1)]) }
        rows += colour.map { ("colour." + $0.0, [on(\.colour, .init(), $0.1)]) }
        let grading = on(\.colour, ColourEdits()) { $0.grading["Shadows"] = control { $0.saturation = 40 } }
        rows += [("colour.blending", [grading, on(\.colour, .init()) { $0.blending = 0 }]),
                 ("colour.balance", [grading, on(\.colour, .init()) { $0.balance = 60 }]),
                 ("colour.grayMixer", [{ $0.profile = .adobeMonochrome }, on(\.colour, .init()) { $0.setGrayMixer("Red", value: 60) }])]
        rows += finishing.map { row in ("finishing." + row.0, row.1.map { on(\.finishing, .init(), $0) }) }

        // Only a RAW stores absolute white balance. The engine adds no sharpening or noise reduction of its own to turn off.
        let elsewhere: Set = ["white", "basic", "curves", "colour", "finishing",
                              "finishing.disableRawSharpening", "finishing.disableRawLuminanceNoiseReduction",
                              "finishing.disableRawColorNoiseReduction"]
        func fields(_ value: Any, _ prefix: String = "") -> [String] {
            Mirror(reflecting: value).children.compactMap { $0.label.map { prefix + $0 } }
        }
        let saved = Set(fields(Edits()) + fields(BasicEdits(), "basic.") + fields(CurveEdits(), "curves.") +
                        fields(ColourEdits(), "colour.") + fields(FinishingEdits(), "finishing."))
        let tested = Set(rows.map(\.0))
        try expect(saved == tested.union(elsewhere), "every saved setting is checked \(saved.symmetricDifference(tested.union(elsewhere)).sorted())")

        var wrong = [String]()
        for (name, steps) in rows {
            var edits = Edits()
            edits.profile = .adobeColor
            for step in steps.dropLast() { step(&edits) }
            let before = try await engine.develop(picture, edits: edits, edge: 0, nativeEdge: 1500).dataProvider?.data
            steps.last?(&edits)
            let after = try await engine.develop(picture, edits: edits, edge: 0, nativeEdge: 1500).dataProvider?.data
            let missing = Edits.undrawn.contains { $0.isSet(edits) }
            if (before == after) != missing { wrong.append(name) }
        }
        try expect(wrong.isEmpty, "each saved setting changes the picture or is listed as not drawn yet \(wrong)")
        print("Not drawn yet:", Edits.undrawn.map(\.setting).joined(separator: ", "))
        try await pictureChecks(engine, folder: previews)
    }

    // JPEG, HEIC, PNG and TIFF keep their own colours without edits, and Develop
    // shows what the JPEG export will contain.
    private static func pictureChecks(_ engine: Imaging, folder: URL) async throws {
        for (type, space, depth) in [(UTType.jpeg, CGColorSpace.sRGB, 8), (.heic, CGColorSpace.displayP3, 8),
                                     (.png, CGColorSpace.adobeRGB1998, 16), (.tiff, CGColorSpace.rommrgb, 16)] {
            let name = type.preferredFilenameExtension ?? "", url = folder.appending(path: "chart." + name)
            let source = try chart(width: 2600, height: 1800, space: space, grain: 0.25, deep: depth == 16)
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw Failure(name) }
            CGImageDestinationAddImage(file, source, [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw Failure(name) }
            var photo = try await engine.ingest(url)
            let plain = try await engine.preview(photo, edge: 2048), untouched = try difference(source, plain, scaled: true)
            print("Picture \(name): unedited mean \(untouched.size) of 255")
            try expect(untouched.size < 1, "\(name) keeps its colours without edits")
            for (label, change) in [("exposure and white", { $0.exposure = 0.5; $0.warmth = 900; $0.tint = 12 }),
                                    ("several controls", { edited(&$0) }), ("every control", { edited(&$0); costly(&$0) }),
                                    ("Monochrome", { $0.profile = .mono; $0.contrast = 1.2 })] as [(String, (inout Edits) -> Void)] {
                photo.edits = Edits()
                change(&photo.edits)
                let preview = try await engine.preview(photo, edge: 2048)
                let exported = try await exportedJPEG(photo, engine: engine, folder: folder, edge: max(preview.width, preview.height))
                let mean = try difference(preview, exported)
                print("Export against preview \(name), \(label): mean \(mean.size), shift \(mean.shift) of 255")
                try expect(matches(mean, atMaximum: label == "every control"), "\(name) with \(label) exports its Develop preview")
            }
        }
    }

    // Soft ramps, hues and fine detail, so that every control has something to act on.
    private static func chart(width: Int, height: Int, space: CFString, grain: Double = 1, deep: Bool = false) throws -> CGImage {
        var pixels = [UInt16](repeating: 65535, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let light = 20 + 200 * Double(x) / Double(width), noise = grain * (Double((x * 31 + y * 17) % 23) - 11)
                for channel in 0..<3 {
                    let hue = cos(Double(y) / Double(height) * 2 * .pi - Double(channel) * 2 * .pi / 3)
                    pixels[(y * width + x) * 4 + channel] = UInt16(257 * max(0, min(255, light + hue * light / 3 + noise)))
                }
            }
        }
        let bits = deep ? 16 : 8, layout = CGImageAlphaInfo.noneSkipLast.rawValue | (deep ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
        let data = deep ? pixels.withUnsafeBytes { Data($0) } : Data(pixels.map { UInt8($0 / 257) })
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
                                  bytesPerRow: width * bits / 2, space: CGColorSpace(name: space)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: layout), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw Failure("Chart") }
        return image
    }
}
