import CryptoKit
import Foundation
import Grain
import GrainZig

extension Checks {
    // Exercise the app's saved edits between the two translations, including
    // dormant colour and B&W controls and the catalogue's sensor coordinates.
    static func lightroomRoundTrips(_ url: URL) throws {
        var seed: UInt64 = 137
        func draw(_ range: ClosedRange<Int>) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return range.lowerBound + Int((seed >> 32) % UInt64(range.count))
        }
        let signed = """
        Contrast2012 Highlights2012 Shadows2012 Whites2012 Blacks2012 Texture Clarity2012 Dehaze Vibrance Saturation
        ParametricShadows ParametricDarks ParametricLights ParametricHighlights SplitToningBalance
        LensManualDistortionAmount VignetteAmount PerspectiveVertical PerspectiveHorizontal PerspectiveAspect
        PerspectiveX PerspectiveY PostCropVignetteAmount PostCropVignetteRoundness ShadowTint
        RedHue GreenHue BlueHue RedSaturation GreenSaturation BlueSaturation
        """
        let positive = """
        SharpenDetail SharpenEdgeMasking LuminanceSmoothing LuminanceNoiseReductionDetail LuminanceNoiseReductionContrast
        ColorNoiseReduction ColorNoiseReductionDetail ColorNoiseReductionSmoothness ColorGradeBlending
        VignetteMidpoint PostCropVignetteMidpoint PostCropVignetteFeather PostCropVignetteHighlightContrast
        GrainAmount GrainSize GrainFrequency
        """
        for i in 0..<500 {
            let orientation = [1, 3, 6, 8][i % 4]
            var fields: [String: Double] = [:]
            func put(_ key: String, _ range: ClosedRange<Int>, _ divisor: Double = 1) {
                fields[key] = Double(draw(range)) / divisor
            }
            for key in signed.split(whereSeparator: \.isWhitespace) { put(String(key), -100...100) }
            for key in positive.split(whereSeparator: \.isWhitespace) { put(String(key), 0...100) }
            for band in ColourEdits.names {
                for group in ["HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "GrayMixer"] {
                    put(group + band, -100...100)
                }
            }
            for zone in ["Shadow", "Midtone", "Highlight", "Global"] {
                let split = zone == "Shadow" || zone == "Highlight"
                let prefix = (split ? "SplitToning" : "ColorGrade") + zone
                put(prefix + "Hue", 0...360)
                put(prefix + (split ? "Saturation" : "Sat"), 0...100)
                put("ColorGrade" + zone + "Lum", -100...100)
            }
            put("Exposure2012", -500...500, 100)
            put("Temperature", 2000...10000)
            put("Tint", -150...150)
            put("Sharpness", 0...150)
            put("SharpenRadius", 5...30, 10)
            put("PerspectiveRotate", -100...100, 10)
            put("PerspectiveScale", 50...150)
            put("ParametricShadowSplit", 1...30)
            put("ParametricMidtoneSplit", 31...66)
            put("ParametricHighlightSplit", 67...99)
            put("CropAngle", -50...50, 10)
            for key in ["CropLeft", "CropTop"] { put(key, 130...250, 1000) }
            for key in ["CropRight", "CropBottom"] { put(key, 750...870, 1000) }
            let mono = draw(0...1) == 1
            let settings = fields.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            let input = "s={ProcessVersion=\"15.4\",WhiteBalance=\"Custom\",ConvertToGrayscale=\(mono),\(settings)}"
            let preset = try Preset(url: url, data: Data(input.utf8), source: SG_CATALOGUE,
                                    width: 6000, height: 4000, orientation: orientation)
            var edits = Edits()
            preset.apply(to: &edits, raw: true)
            let xml = try edits.lightroomSettings(camera: i == 0 ? "LEICA Q3" : "", width: 6000, height: 4000, orientation: orientation)
            let doc = try XMLDocument(data: xml)
            guard let node = doc.rootElement()?.children?.first as? XMLElement,
                  let values = node.children?.first as? XMLElement,
                  values.attribute(forName: "crs:CameraProfile")?.stringValue == (i == 0 ? "Adobe Standard v2" : "Adobe Standard"),
                  values.attribute(forName: "tiff:Orientation")?.stringValue == String(orientation),
                  values.attribute(forName: "crs:ConvertToGrayscale")?.stringValue == (mono ? "True" : "False"),
                  try doc.nodes(forXPath: "//*[local-name()='Look']/*/@*[local-name()='Name']").first?.stringValue ==
                    (mono ? "Adobe Monochrome" : "Adobe Color") else { throw Failure("Lost treatment or orientation \(i)") }
            for (key, expected) in fields {
                let actual = values.attribute(forName: "crs:" + key)?.stringValue.flatMap(Double.init)
                guard let actual, abs(actual - expected) < 1e-10 else {
                    throw Failure("Round trip \(i), \(key) expected \(expected), got \(String(describing: actual))")
                }
            }
        }
        print("PASS 500 Lightroom settings through saved edits to XMP")
    }

    static func checkReexport(_ preset: Preset) throws {
        var original = Edits(), again = Edits()
        preset.apply(to: &original, raw: true)
        let data = try original.lightroomSettings(width: 6000, height: 4000, orientation: 1)
        let returned = try Preset(url: preset.id, data: data, source: SG_XMP)
        returned.apply(to: &again, raw: true)
        guard data == (try again.lightroomSettings(width: 6000, height: 4000, orientation: 1)),
              (original.curves ?? CurveEdits()) == (again.curves ?? CurveEdits()) else {
            throw Failure("Lost edits when writing a Lightroom preset")
        }
    }
}

extension Checks {
    static func lightroomDelivery(_ input: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        let out = folder.appending(path: "Lightroom")
        try files.createDirectory(at: out, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: out) }
        var photo = input
        photo.rating = 4
        photo.flag = .reject
        photo.colourLabel = "Red"
        photo.photographer = "R&D <Press>"
        photo.copyright = "© 2026"
        photo.editKeywords("Hill & dale, Snow", replacing: [])
        TimeCorrection.shift(seconds: 90).apply(to: &photo)
        photo.edits.turns = 1
        photo.edits.crop = .square
        photo.edits.centerY = 0
        var detail = FinishingEdits()
        detail.grainType = .coarse
        detail.grain = 20
        photo.edits.finishing = detail
        var options = ExportOptions()
        options.format = .raw
        let sidecar = out.appending(path: "sample.xmp")
        let copy = out.appending(path: photo.name)
        func deliver(_ source: Photo) async throws -> DeliveryReport {
            let batch = try await engine.prepareExport([source], catalogue: [source], folder: out, options: options)
            return try await engine.export(batch)[0]
        }
        let plain = try await deliver(photo)
        try expect(plain.written == [copy] && !files.fileExists(atPath: sidecar.path), "normal RAW export has no sidecar")
        try files.removeItem(at: copy)
        options.includeLightroomEdits = true
        options.conflict = .replace
        let batch = try await engine.prepareExport([photo], catalogue: [photo], folder: out, options: options)
        let existing = Data("another edit".utf8)
        try existing.write(to: sidecar)
        let late = try await engine.export(batch)[0]
        let conflict = try await deliver(photo)
        try expect(try late.failed.count == 1 && conflict.skipped.count == 1 && !files.fileExists(atPath: copy.path) &&
                   Data(contentsOf: sidecar) == existing, "an existing or late Lightroom sidecar protects the whole pair")
        options.conflict = .number
        let result = try await deliver(photo)
        let numbered = out.appending(path: "sample-2.xmp")
        let doc = try XMLDocument(contentsOf: numbered)
        func value(_ name: String) throws -> String? {
            try doc.nodes(forXPath: "//*[local-name()='\(name)']|//@*[local-name()='\(name)']").first?.stringValue
        }
        try expect(try result.written.map(\.lastPathComponent) == ["sample-2.CR3"] && result.lightroomNotes.count == 1 &&
                   Data(contentsOf: result.written[0]) == Data(contentsOf: input.url) && Data(contentsOf: sidecar) == existing &&
                   value("Orientation") == "6" && value("CropLeft") == "0" && value("HasCrop") == "True" && value("Rating") == "4" && value("pick") == "-1" &&
                   value("Label") == "Red" && value("Credit") == photo.photographer && value("rights") == photo.copyright &&
                   value("DateTimeOriginal") == "2026-04-20T05:13:39" && value("subject") == photo.keywords.joined(),
                   "numbered Lightroom copy preserves bytes, rotation, crop, rating, flag, credit, keywords and corrected capture")
        options.prefix = "renamed"
        let same = try await engine.deliver(options.plan([photo])[0], folder: photo.url.deletingLastPathComponent(), options: options)
        options.prefix = ""
        try expect(same.failed == ["renamed-0001.CR3 · Choose a different folder for Lightroom copies."] && same.written.isEmpty,
                   "no sidecar on an original")
        let dng = folder.appending(path: "test.dng")
        try syntheticDNG(model: "RICOH GR III", at: dng)
        defer { try? files.removeItem(at: dng) }
        let original = try Data(contentsOf: dng)
        // The synthetic strip is intentionally outside the supported camera layouts.
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any] ?? [:]
        fields["url"] = dng.absoluteString
        fields["digest"] = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        var sample = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        sample.edits.exposure = 1.25
        let embedded = try await deliver(sample)
        guard let url = embedded.written.first else { throw Failure("DNG export failed \(embedded.failed)") }
        let saved = try Data(contentsOf: url)
        let packet = saved.withUnsafeBytes { bytes -> Data? in
            var size = 0
            guard let ptr = sg_dng_packet(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size) else { return nil }
            return Data(bytes: ptr, count: size)
        }
        guard let packet else { throw Failure("Missing DNG metadata") }
        let xml = try XMLDocument(data: packet)
        try expect(try original == Data(contentsOf: dng) && original[8...] == saved[8..<original.count] &&
                   !files.fileExists(atPath: out.appending(path: "test.xmp").path) &&
                   xml.nodes(forXPath: "//@*[local-name()='Exposure2012']").first?.stringValue == "1.25" &&
                   xml.nodes(forXPath: "//*[local-name()='DateTimeOriginal']").isEmpty,
                   "DNG has embedded settings, unchanged strips, no added capture time and no external sidecar")
    }
}
