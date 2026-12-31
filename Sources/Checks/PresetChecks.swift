import Foundation
@testable import Grain
import GrainZig
import ImageIO

extension Checks {
    // Exercise the same validation and application as a preset, including
    // the effect of a rejected value on edits already present.
    static func setXMP<T>(_ part: inout T, _ path: WritableKeyPath<Edits, T?>, _ key: String, value: Double) -> Bool {
        let xml = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:\(key)="\(value)"/>
        </r:RDF>
        """
        guard let preset = try? Preset(url: URL(fileURLWithPath: "/test.xmp"), data: Data(xml.utf8), source: SG_XMP) else { return false }
        var edits = Edits()
        edits[keyPath: path] = part
        preset.apply(to: &edits)
        if let updated = edits[keyPath: path] { part = updated }
        return preset.supported.contains(key)
    }

    private static func classicAxes(_ url: URL) throws {
        // On EXIF 7 the image shifts up, so an inset samples further down.
        let inset = """
        s = { ProcessVersion = "15.4", PerspectiveX = 3, CropLeft = 0.12,
              CropTop = 0.19, CropRight = 0.8, CropBottom = 0.76, CropAngle = 0 }
        """
        let cropped = try Preset(url: url, data: Data(inset.utf8), source: SG_CATALOGUE,
                                 width: 4000, height: 3000, orientation: 7)
        var result = Edits()
        cropped.apply(to: &result, raw: true)
        guard let box = result.framing, (result.finishing?.offsetY ?? 0) == 0,
              zip(box.rect, [0.24, 0.2225, 0.81, 0.9025]).allSatisfy({ abs($0 - $1) < 1e-6 }) else {
            throw Failure("A covered inset lost the mirrored crop or applied the offset twice")
        }

        let settings = """
        s = { ProcessVersion = "15.4", PerspectiveRotate = 2, PerspectiveScale = 135,
              PerspectiveX = 3, PerspectiveY = 5 }
        """
        // Sensor X goes right, Y goes up. Reflections change the sense of Rotate.
        let expected: [(Double, Double, Double)] = [
            (3, -5, 2), (-3, -5, -2), (-3, 5, 2), (3, 5, -2),
            (-5, 3, -2), (5, 3, 2), (5, -3, -2), (-5, -3, 2)
        ]
        for (index, axes) in expected.enumerated() {
            let tag = index + 1
            let preset = try Preset(url: url, data: Data(settings.utf8), source: SG_CATALOGUE,
                                    width: 4000, height: 3000, orientation: tag)
            var edits = Edits()
            preset.apply(to: &edits, raw: true)
            guard let f = edits.finishing, f.rotation == axes.2, f.scale == 135,
                  abs(f.offsetX - axes.0 * 0.75) < 1e-6, abs(f.offsetY - axes.1 * 0.75) < 1e-6 else {
                throw Failure("Wrong Transform axes for EXIF \(tag)")
            }
            let size = Photo.uprightSize(width: 4000, height: 3000, orientation: tag)
            let fits = try edits.withEngineSettings(edge: 0, geometryOnly: true) {
                sg_manual_fits(size.width, size.height, $0)
            }
            try expect(fits, "Extra zoom for EXIF \(tag)")
        }
    }

    private static func pairedSettings(_ url: URL) throws {
        try classicAxes(url)
        let notice = Preset.transformNotice([
            ("a.jpg", ["PerspectiveScale", "PerspectiveX"]), ("b.jpg", ["Crop", "PerspectiveX"]),
            ("c.jpg", ["PerspectiveX"]), ("d.jpg", ["PerspectiveX"]), ("e.jpg", ["PerspectiveX"])
        ]) ?? ""
        try expect(notice.contains("Scale left out on 1 of 5 files · a.jpg") &&
                   notice.contains("Crop left out on 1 of 5 files · b.jpg") &&
                   notice.contains("X left out on 5 of 5 files · a.jpg, b.jpg, c.jpg and 2 more") && !notice.contains("d.jpg"),
                   "settings skipped equally often name their own recipients and stop at three names")
        let xmp = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
            c:Exposure2012="0.123456789" c:WhiteBalance="Custom" c:Temperature="7200" c:Tint="-7"
            c:PerspectiveRotate="3.2" c:PerspectiveScale="130" c:PerspectiveX="4" c:PerspectiveY="-5"
            c:ColorGradeShadowSat="49" c:SplitToningShadowSaturation="10" c:GrainAmount="7" c:GrayMixerBlue="15">
            <c:Look><r:Description c:Name="B&amp;W 03"/></c:Look>
            <c:ToneCurvePV2012><r:Seq><r:li>5,8</r:li><r:li>210,230</r:li></r:Seq></c:ToneCurvePV2012>
            <c:Masks><r:Description c:Exposure2012="3"/></c:Masks>
          </r:Description>
        </r:RDF>
        """
        let settings = """
        s = { ProcessVersion = "15.4", Exposure2012 = 0.123456789, WhiteBalance = "Custom", Temperature = 7200, Tint = -7,
              PerspectiveRotate = 3.2, PerspectiveScale = 130, PerspectiveX = 4, PerspectiveY = -5,
              ColorGradeShadowSat = 49, SplitToningShadowSaturation = 10, GrainAmount = 7, GrayMixerBlue = 15,
              Look = { Name = "B&W 03", Group = { ["en-US"] = "Fixtures" } }, ToneCurvePV2012 = {5,8,210,230},
              Masks = { { Exposure2012 = 3 } } }
        """
        let preset = try Preset(url: url, data: Data(xmp.utf8), source: SG_XMP)
        let photo = try Preset(url: url, data: Data(settings.utf8), source: SG_CATALOGUE)
        var a = Edits(), b = Edits()
        let size = CGSize(width: 6000, height: 4000)
        preset.apply(to: &a, raw: true, size: size)
        photo.apply(to: &b, raw: true, size: size)
        guard let manual = a.finishing, manual.rotation == 3.2, manual.scale == 130,
              manual.offsetX > 3, manual.offsetX < 4, manual.offsetY > 4, manual.offsetY < 5 else {
            throw Failure("The preset moved the photo in the wrong direction")
        }
        var thin = Edits()
        preset.apply(to: &thin, raw: true, size: CGSize(width: 6000, height: 500))
        guard thin.finishing?.scale == 100, thin.finishing?.rotation == 0 else {
            throw Failure("A narrow panorama silently zoomed to remove empty corners")
        }
        try expect(a == b && b.exposure == 0.123456789 && b.white == WhiteBalance(7200, -7) &&
                   b.profile == .mono && b.contrast == 1.2 && b.colour?.grading["Shadows"]?.saturation == 49 &&
                   b.curves?.composite.points.count == 2 && preset.supported == photo.supported &&
                   preset.unsupported == photo.unsupported && preset.adaptedProfile == photo.adaptedProfile,
                   "XMP and catalogue settings yield identical global edits and omissions")
    }

    private static func catalogueGeometry(_ url: URL) throws {
        let xml = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:ProcessVersion="15.4"
            c:CropLeft="0.125" c:CropTop="0.25" c:CropRight="0.625" c:CropBottom="0.75" c:Exposure2012="1.25">
            <c:MaskGroupBasedCorrections><r:Seq><r:li c:What="Correction" c:CorrectionName="Sky" c:LocalExposure2012="-0.25">
              <c:CorrectionMasks><r:Seq><r:li c:What="Mask/Gradient" c:ZeroX="0.5" c:ZeroY="0.6" c:FullX="0.5" c:FullY="0.1"/></r:Seq></c:CorrectionMasks>
            </r:li></r:Seq></c:MaskGroupBasedCorrections>
          </r:Description>
        </r:RDF>
        """
        for (orientation, centre) in [(1, 2250.0), (3, 3750), (6, 2250), (8, 3750)] {
            let sideways = orientation >= 6
            let size = sideways ? CGSize(width: 4000, height: 6000) : CGSize(width: 6000, height: 4000)
            let preset = try Preset(url: url, data: Data(xml.utf8), source: SG_CATALOGUE, width: 6000, height: 4000, orientation: orientation)
            var edits = Edits()
            preset.apply(to: &edits, raw: true)
            let frame = edits.cropFrame(photo: size)
            let masks = try edits.masks.map { try MaskSet($0).items(width: 600, height: 400) } ?? []
            try expect(edits.exposure == 1.25 && masks.map(\.name) == ["Sky"] && frame.size.width == size.width / 2 &&
                       frame.size.height == size.height / 2 && (sideways ? frame.centre.y : frame.centre.x) == centre,
                       "catalogue XMP keeps its mask and crop with orientation \(orientation)")
        }
    }

    static func presetChecks(_ photo: Photo, engine: Imaging) async throws {
        try legacyChecks()
        try maskPresetChecks()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Collection")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fixture = folder.appending(path: "Test.XMP")
        let xml = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
                c:Exposure2012="+0.70" c:Contrast2012="20" c:Saturation="-25" c:ProcessVersion="15.4"
                c:AsShotTemperature="7100" c:ContactInfo="" c:ShowInPresets="True" c:SupportsAmount2="False"
                c:RequiresRGBTables="False" c:CameraModelRestriction="" c:WhiteBalance="Custom"
                c:Temperature="2000" c:Tint="-9" c:LensProfileEnable="0" c:Clarity2012="10">
              <c:Name><rdf:Alt><rdf:li xml:lang="x-default">Test &amp; Verify</rdf:li></rdf:Alt></c:Name>
              <c:Vibrance>35</c:Vibrance>
              <c:MaskGroupBasedCorrections><rdf:Description c:Exposure2012="3"/></c:MaskGroupBasedCorrections>
              <c:ToneCurvePV2012><rdf:Seq><rdf:li>0, 0</rdf:li></rdf:Seq></c:ToneCurvePV2012>
            </rdf:Description>
          </rdf:RDF>
        </x:xmpmeta>
        """
        try pairedSettings(fixture)
        try catalogueGeometry(fixture)
        try Data(xml.utf8).write(to: fixture)
        try Data("ignored".utf8).write(to: folder.appending(path: "notes.txt"))
        let scan = Preset.discover(in: [root, fixture])
        try expect(scan.presets.count == 1 && scan.failures.isEmpty, "discover nested XMP once across overlapping inputs")
        guard let preset = scan.presets.first else { throw Failure("Expected a preset") }
        try await trialChecks(preset, on: photo, with: engine, folder: root.appending(path: "Previews"))
        try expect(preset.name == "Test & Verify" && preset.supported.count == 7 && preset.adaptedProfile == nil &&
                   preset.unsupported == ["LensProfileEnable", "MaskGroupBasedCorrections", "ProcessVersion", "ToneCurvePV2012"],
                   "XMP names, namespaces and unsupported controls")
        let effect = preset.effect(on: nil)
        try expect(effect.changes == ["Clarity", "Contrast", "Exposure", "Saturation", "White balance", "Vibrance"] &&
                   effect.adapted.isEmpty && effect.skipped == ["Lens corrections", "Masks", "Tone curve"] &&
                   preset.group == fixture.deletingLastPathComponent().lastPathComponent,
                   "a preset names what it changes and skips in plain words")
        var edits = Edits()
        edits.crop = .wide
        preset.apply(to: &edits)
        try expect(edits.exposure == 0.7 && edits.contrast == 1.1 && edits.saturation == 0.75 &&
                   edits.warmth == -4500 && edits.tint == -9 && edits.vibrance == 0.35 &&
                   edits.lens && edits.crop == .wide && edits.basic?.clarity == 10, "apply global controls only and preserve unrelated edits")
        try expect(try Data(contentsOf: fixture) == Data(xml.utf8), "preset source bytes unchanged")
        let changed = xml.replacingOccurrences(of: "+0.70", with: "nan")
            .replacingOccurrences(of: "2000", with: "1e999")
            .replacingOccurrences(of: "<c:Vibrance>35", with: "<c:Vibrance><rdf:li>10</rdf:li>")
        try Data(changed.utf8).write(to: fixture)
        let updated = Preset.discover(in: [fixture])
        guard let invalid = updated.presets.first else { throw Failure("Expected a partially supported preset") }
        var existing = Edits()
        existing.exposure = 1.5
        invalid.apply(to: &existing)
        try expect(existing.exposure == 1.5 && existing.warmth == 0 && existing.vibrance == nil &&
                   Set(invalid.unsupported).isSuperset(of: ["Exposure2012", "Temperature", "Vibrance", "WhiteBalance"]),
                   "rescan excludes nonfinite and nested values")
        try expect(invalid.effect(on: nil).adapted == ["White balance"] && Preset.labels(["PostCropVignetteAmount", "GrainAmount"]) == ["Vignette", "Grain"],
                   "a part with only some usable settings counts as adapted")
        let automatic = xml.replacingOccurrences(of: "Custom", with: "Auto")
            .replacingOccurrences(of: "2000", with: "10000")
        try Data(automatic.utf8).write(to: fixture)
        guard let auto = Preset.discover(in: [fixture]).presets.first else { throw Failure("Expected an Auto preset") }
        existing.warmth = -300
        existing.tint = 17
        var raw = Edits()
        raw.white = WhiteBalance(4300, 7)
        auto.apply(to: &existing)
        auto.apply(to: &raw, raw: true)
        let white = ["WhiteBalance", "Temperature", "Tint"]
        try expect(existing.warmth == -300 && existing.tint == 17 && raw.white == WhiteBalance(4300, 7) &&
                   existing.exposure == 0.7 && raw.exposure == 0.7 &&
                   Set(auto.unsupported).isSuperset(of: white) && Set(auto.supported).isDisjoint(with: white),
                   "Auto presets leave each photo’s white balance intact while applying exposure")
        try pointPresetChecks(fixture)
        try await profilePresetChecks(photo, engine: engine, folder: folder)
        let external = "<!DOCTYPE x [<!ENTITY sample SYSTEM 'file:///never-read'>]>" + xml
        try Data(external.utf8).write(to: fixture)
        let failed = Preset.discover(in: [fixture])
        try expect(failed.presets.isEmpty && failed.failures.count == 1, "reject XML document types before parsing")
    }

    private static func maskPresetChecks() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".xmp")
        defer { try? FileManager.default.removeItem(at: file) }
        let linear = #"<r:li c:What="Mask/Gradient" c:ZeroX="0.5" c:ZeroY="0.6" c:FullX="0.5" c:FullY="0.1"/>"#
        let radial = #"<r:li c:What="Mask/CircularGradient" c:MaskBlendMode="1" c:MaskInverted="true" c:Left="0.25" c:Right="0.75" c:Top="0.3" c:Bottom="0.7" c:Feather="40" c:Version="2"/>"#
        func correction(_ name: String, _ sliders: String, _ parts: String) -> String {
            #"<r:li c:What="Correction" c:CorrectionName="\#(name)" \#(sliders)><c:CorrectionMasks><r:Seq>\#(parts)</r:Seq></c:CorrectionMasks></r:li>"#
        }
        func read(_ corrections: String) throws -> Preset {
            let xml = """
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/"
              c:Exposure2012="0.5"><c:MaskGroupBasedCorrections><r:Seq>\(corrections)</r:Seq></c:MaskGroupBasedCorrections></r:Description></r:RDF>
            """
            try Data(xml.utf8).write(to: file)
            guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("Missing mask preset") }
            return preset
        }
        let sky = correction("Sky", #"c:LocalExposure2012="-0.25" c:LocalHighlights2012="-0.4""#, linear + radial)
        let leaves = correction("Leaves", #"c:LocalExposure2012="0.1""#, #"<r:li c:What="Mask/RangeMask"><c:CorrectionRangeMask c:Type="1"/></r:li>"#)
        let own = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"mine","components":[{"id":"b","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.8]}}}]}]}"#)
        let newer = MaskRecord(json: #"{"version":9,"kept":true}"#)

        let whole = try read(sky)
        var edits = Edits()
        whole.apply(to: &edits)
        let items = try edits.masks.map { try MaskSet($0).items(width: 600, height: 400) } ?? []
        func value(_ name: String) -> Double? { MaskSlider.all.first { $0.name == name }.map { items[0].values[$0.id] } }
        try expect(items.map(\.name) == ["Sky"] && items[0].parts.map(\.combine) == [.add, .subtract] && items[0].parts.map(\.invert) == [false, true] &&
                   items[0].parts.map { $0.gradient?.radial } == [false, true] && abs((items[0].parts[1].gradient?.feather ?? 0) - 40) < 0.01 &&
                   value("Exposure").map { abs($0 + 1) < 1e-5 } == true && value("Highlights").map { abs($0 + 40) < 1e-4 } == true,
                   "a preset's gradients keep their sliders, inversion and how they combine")
        try expect(whole.supported.contains(Preset.maskField) && whole.unsupported.isEmpty && whole.lockedMasks.isEmpty, "a preset whose masks all apply reports nothing missing")
        func names() throws -> [String] { try edits.masks.map { try MaskSet($0).items(width: 600, height: 400).map(\.name) } ?? [] }
        edits.masks = own
        whole.apply(to: &edits)
        whole.apply(to: &edits)
        try expect(try names() == ["", "Sky"] && MaskSet(edits.masks!).items(width: 600, height: 400)[0].id == "mine",
                   "a preset's masks join the photo's own, once")
        edits.masks = MaskRecord(json: own.json.replacingOccurrences(of: #""orientation":1"#, with: #""orientation":6"#))
        whole.apply(to: &edits)
        try expect(try names() == ["", "Sky"], "a preset's masks also join those of a turned photo")
        edits.masks = newer
        whole.apply(to: &edits)
        try expect(edits.masks == newer, "a preset leaves masks from a newer version alone")

        let mixed = try read(sky + leaves)
        edits.masks = own
        mixed.apply(to: &edits)
        try expect(mixed.lockedMasks.map(\.name) == ["Leaves"] && mixed.unsupported == [Preset.maskField] && mixed.supported.contains(Preset.maskField) &&
                   edits.masks?.json.contains("CorrectionRangeMask") == true, "a mask that cannot be drawn yet is named and kept whole")
        edits.masks = nil
        mixed.apply(to: &edits)
        edits.masks = edits.masks.flatMap { MaskSet.stored($0, orientation: 6) }
        try expect(try names() == ["Sky"], "a mask that cannot be drawn yet stays out of an imported catalogue")
        try expect(try read("").unsupported.isEmpty, "an empty list of masks is not reported")
        let none = try read(leaves)
        edits.masks = own
        none.apply(to: &edits)
        try expect(edits.masks == own && edits.exposure == 0.5 && none.unsupported == [Preset.maskField] && none.lockedMasks.count == 1,
                   "a preset without a usable mask leaves the photo's own masks in place")
    }

    private static func profilePresetChecks(_ photo: Photo, engine: Imaging, folder: URL) async throws {
        func read(_ attributes: String, _ elements: String = "") throws -> Preset {
            let xml = """
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" \(attributes)>
                \(elements)
              </r:Description>
            </r:RDF>
            """
            let file = folder.appending(path: "Profile.xmp")
            try Data(xml.utf8).write(to: file)
            guard let preset = Preset.discover(in: [file]).presets.first else { throw Failure("Missing profile preset") }
            return preset
        }

        let standalone = try read(#"c:PresetType="Look" c:Name="B&amp;W 03" c:RGBTable="ea2fc7fd0fc2d459b8ba750646399f46" c:Table_ea2fc7fd0fc2d459b8ba750646399f46="71000OcImwBRLy1{X$/w/i]evL+thqoK^IkJyIpwX{N$0(|$4`I5F4S?81""#)
        var converted = Edits()
        standalone.apply(to: &converted)
        try expect(converted.profile == .mono && standalone.adaptedProfile != nil,
                   "a standalone monochrome RGB table changes the treatment")
        func jpeg(_ input: Photo, _ prefix: String) async throws -> Data {
            var options = ExportOptions()
            options.prefix = prefix
            let plan = try options.plan([input])
            let report = try await engine.deliver(plan[0], folder: folder, options: options)
            guard let url = report.written.first else { throw Failure("Missing profile render") }
            let bytes = try Data(contentsOf: url)
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  frame.width == input.width, frame.height == input.height else {
                throw Failure("Expected a full-size profile render")
            }
            return bytes
        }
        let glow = try read(#"c:Glow="45" c:GlowStyle="3" c:GlowDirection="-90""#)
        var lit = photo
        glow.apply(to: &lit)
        let trail = lit.edits.glow?.value.entries.0
        try expect(trail?.style == 3 && trail?.direction == -90 && trail?.amount == 45 &&
                   glow.unsupported.isEmpty, "A Motion preset keeps its direction and amount")
        try read(#"c:GlowStyle="1" c:Exposure2012="1""#).apply(to: &lit)
        try expect(lit.edits.glow != nil, "A preset without a Glow amount leaves the glows alone")
        try read(#"c:Glow="0" c:GlowStyle="1""#).apply(to: &lit)
        try expect(lit.edits.glow == nil && !lit.edits.modifiedGroups.contains(.glow), "A Glow amount of zero turns the glows off")
        let lens = try read(#"c:LensProfileEnable="1" c:LensProfileName="Private lens" c:LensProfileDigest="secret" c:EmbeddedLensProfileName="Private embedded" c:Exposure2012="1""#)
        var frame = photo
        frame.edits.lens = false
        lens.apply(to: &frame)
        try expect(!frame.edits.lens && frame.edits.exposure == 1 && lens.unsupported.contains("LensProfileEnable"),
                   "an external lens profile cannot override embedded corrections")
        var fixture = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] ?? [:]
        fixture["url"] = folder.appending(path: "offline.dng").absoluteString
        let offline = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fixture))
        let detail = try read(#"c:Sharpness="40" c:LuminanceSmoothing="10" c:ColorNoiseReduction="25""#)
        let zero = try read(#"c:Sharpness="0" c:LuminanceSmoothing="0" c:ColorNoiseReduction="0""#)
        var imported = offline
        imported.edits = imported.initialEdits
        try read(#"c:Sharpness="40""#).apply(to: &imported)
        try expect(imported.edits.finishing?.chroma == 25 && imported.presetGroups == [.sharpening], "sharpening alone preserves the RAW noise setting")
        zero.apply(to: &imported)
        try expect(imported.presetGroups == [.colorNoise], "a preset can explicitly turn RAW colour noise reduction off")
        for var target in [photo, offline] {
            detail.apply(to: &target)
            let manual = target.edits
            zero.apply(to: &target)
            var copied = manual
            copied.apply(target.edits, groups: [.sharpening, .luminanceNoise, .colorNoise])
            var zeroed = Edits()
            if target.isRaw { zeroed.finishing = FinishingEdits() }
            try expect(manual.modifiedGroups == [.sharpening, .luminanceNoise, .colorNoise] &&
                       target.edits == zeroed && copied == Edits(), "zero detail clears manual amounts on \(target.format)")
        }
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FinishingEdits())) as? [String: Any] ?? [:]
        for key in ["disableRawSharpening", "disableRawLuminanceNoiseReduction", "disableRawColorNoiseReduction"] {
            old[key] = true
        }
        let saved = try JSONSerialization.data(withJSONObject: old)
        try expect(try JSONDecoder().decode(FinishingEdits.self, from: saved) == FinishingEdits(),
                   "old RAW decoder switches leave the current detail settings neutral")

        var fixed = photo
        fixed.edits.warmth = -450
        fixed.edits.tint = 7
        var adobe = fixed.edits
        try read(#"c:WhiteBalance="Custom" c:Temperature="3600" c:Tint="+23""#).apply(to: &adobe, raw: true)
        try expect(adobe.white == WhiteBalance(3600, 23) && adobe.warmth == -450 && adobe.tint == 7,
                   "a preset sets absolute Temp and Tint on a RAW photo")
        try read(#"c:WhiteBalance="As Shot" c:Temperature="3600" c:Tint="+23""#).apply(to: &adobe, raw: true)
        try expect(adobe.white == nil && adobe.warmth == -450, "a preset restores As Shot on a RAW photo")
        let neutral = try await jpeg(photo, "neutral-wb")
        for (i, detail) in ["", #"c:Temperature="3600" c:Tint="+23""#].enumerated() {
            let preset = try read(#"c:WhiteBalance="As Shot" "# + detail)
            var target = fixed
            preset.apply(to: &target)
            let output = try await jpeg(target, "as-shot-\(i)")
            try expect(preset.supported == ["WhiteBalance"] && preset.unsupported.isEmpty &&
                       target.edits.warmth == 0 && target.edits.tint == nil && output == neutral,
                       "As Shot restores the frame neutral and ignores source temperature and tint")
        }
        var unchanged = fixed
        try read(#"c:Exposure2012="1""#).apply(to: &unchanged)
        try expect(unchanged.edits.warmth == -450 && unchanged.edits.tint == 7,
                   "omitting white balance preserves the target corrections")
        let baseline = try await jpeg(fixed, "baseline")
        var edited = fixed
        edited.edits.profile = .mono
        let native = try await jpeg(edited, "native")
        try expect(native != baseline, "Monochrome changes rendered JPEG")
        for (index, xml) in [#"c:CameraProfile="Unknown Fixture""#, #"c:ProfileName="Modern 08""#,
                             #"c:CameraProfile="Vivid" c:CameraProfileDigest="fixture-digest""#].enumerated() {
            let preset = try read(xml)
            var candidate = edited
            preset.apply(to: &candidate)
            let output = try await jpeg(candidate, "adapted-\(index)")
            try expect(preset.adaptedProfile != nil && preset.unsupported.isEmpty && candidate.edits == fixed.edits && output == baseline,
                       "colour profiles restore Colour without losing the current white balance")
        }
        let translated = try read(#"c:Saturation="4""#, #"<c:Look><r:Description c:Name="Modern 01" c:Amount="0.5"/></c:Look>"#)
        var adjusted = fixed
        translated.apply(to: &adjusted)
        var manualColour = fixed
        manualColour.edits.saturation = 1 + 12.0 / 100
        let translatedJPEG = try await jpeg(adjusted, "translated")
        let manualJPEG = try await jpeg(manualColour, "manual")
        try expect(adjusted.edits == manualColour.edits && translatedJPEG == manualJPEG && translatedJPEG != baseline,
                   "profile strength is fully editable with Saturation")
        let bw = try read(#"c:GrayMixerBlue="15" c:GrayMixerAqua="-16""#, #"<c:Look><r:Description c:Name="B&amp;W 03"/></c:Look>"#)
        var mixed = fixed
        mixed.edits.colour = ColourEdits()
        mixed.edits.colour?.setGrayMixer("Blue", value: 20)
        bw.apply(to: &mixed)
        try expect(mixed.edits.profile == .mono && mixed.edits.contrast == 1.2 && mixed.edits.colour?.grayMixer == ["Aqua": -66],
                   "a profile and an explicit blue mix can cancel an earlier adjustment")
        let ambiguous = try read(#"c:CameraProfile="First""#, "<c:CameraProfile>Second</c:CameraProfile>")
        ambiguous.apply(to: &edited)
        try expect(edited.edits.profile == .mono, "conflicting profile names cannot change treatment")
        let parameters = """
        <c:Look><r:Description><c:Parameters>
          <r:Description c:ConvertToGrayscale="True" c:Clarity2012="8" c:Exposure2012="3"/>
        </c:Parameters></r:Description></c:Look>
        """
        var treatment = Edits()
        let monochrome = try read(#"c:CameraProfile="Unknown Fixture""#, parameters)
        var hinted = fixed
        monochrome.apply(to: &hinted.edits)
        let report = monochrome.profileReport(after: hinted.edits)
        let rendered = try await jpeg(hinted, "hinted")
        try expect(report.requested == ["CameraProfile", "Look"] && report.applied.isEmpty &&
                   report.nativeLook == "Monochrome" && hinted.edits.warmth == fixed.edits.warmth &&
                   hinted.edits.tint == fixed.edits.tint && rendered == native,
                   "monochrome hint matches the native render without applying the requested profiles")
        monochrome.apply(to: &treatment)
        try expect(monochrome.adaptedProfile != nil && monochrome.unsupported.isEmpty && treatment.profile == .mono &&
                   treatment.basic?.clarity == 0 && treatment.exposure == 0,
                   "nested profile parameters cannot overwrite the global sliders")
        let compact = """
        <c:Parameters r:parseType="Resource">
          <c:ConvertToGrayscale>1</c:ConvertToGrayscale><c:Exposure2012>3</c:Exposure2012>
        </c:Parameters>
        """
        func resource(_ body: String) -> String {
            "<c:Look r:parseType=\"Resource\">\(body)</c:Look>"
        }
        let explicit = #"<c:Parameters><r:Description c:ConvertToGrayscale="True"/></c:Parameters>"#
        for (i, xml) in [resource(compact), resource(explicit),
                         "<c:Look><r:Description>\(compact)</r:Description></c:Look>"].enumerated() {
            let preset = try read("", xml)
            var target = fixed
            preset.apply(to: &target.edits)
            let output = try await jpeg(target, "resource-\(i)")
            try expect(preset.supported == ["ConvertToGrayscale"] && preset.unsupported.isEmpty &&
                       output == native, "compact Look supplies only a monochrome hint")
        }
        for body in [compact + compact, "<c:Mask>\(compact)</c:Mask>", "<r:Description>\(compact)</r:Description>"] {
            let preset = try read("", resource(body))
            try expect(preset.supported.isEmpty && preset.unsupported == ["Look"],
                       "ambiguous or masked compact parameters cannot change treatment")
        }

        let legacyGrade = """
        c:SplitToningShadowHue="0" c:SplitToningShadowSaturation="100" c:SplitToningBalance="-50"
        c:SplitToningHighlightHue="160" c:SplitToningHighlightSaturation="20"
        """
        let modern = """
        c:ColorGradeShadowHue="240" c:ColorGradeShadowSat="80" c:ColorGradeBalance="30"
        c:ColorGradeHighlightHue="25" c:ColorGradeHighlightSat="45"
        """
        let grade = try read(modern)
        let split = try read(legacyGrade)
        var graded = fixed
        grade.apply(to: &graded.edits)
        let reference = try await jpeg(graded, "grade")
        for (i, attributes) in [legacyGrade + " " + modern, modern + " " + legacyGrade].enumerated() {
            let preset = try read(attributes)
            var target = fixed
            preset.apply(to: &target.edits)
            let output = try await jpeg(target, "aliases-\(i)")
            try expect(grade.supported.count == 5 && split.supported.count == 5 &&
                       preset.supported == grade.supported && preset.unsupported == split.supported &&
                       target.edits == graded.edits && output == reference && output != baseline,
                       "valid Colour Grading overrides conflicting Split Toning in either order")
        }
        let invalidGrade = try read(#"c:SplitToningBalance="10" c:ColorGradeBalance="110""#)
        let equal = try read(#"c:SplitToningBalance="10" c:ColorGradeBalance="10""#)
        try expect(invalidGrade.supported == ["SplitToningBalance"] && invalidGrade.unsupported == ["ColorGradeBalance"] &&
                   equal.supported.count == 2 && equal.unsupported.isEmpty,
                   "invalid or matching Colour Grading leaves valid legacy controls intact")
        let colour = try read(#"c:ConvertToGrayscale="False""#)
        for fields in [#"c:ConvertToGrayscale="False" c:Highlights2012="0""#,
                       #"c:Highlights2012="0" c:ConvertToGrayscale="False""#] {
            var reset = Edits()
            reset.profile = .mono
            reset.basic?.highlights = 20
            try read(fields).apply(to: &reset)
            try expect(reset.basic == BasicEdits(), "explicit Basic resets survive a treatment change in either order")
        }
        var bands = Edits()
        try read(#"c:GrayMixerRed="60" c:GrayMixerOrange="-50" c:LuminanceAdjustmentRed="5""#).apply(to: &bands)
        let manual = try read(#"c:AutoGrayscaleMix="False" c:GrayMixerRed="0" c:GrayMixerAqua="-101""#,
                              "<c:GrayMixerBlue>+31.5</c:GrayMixerBlue>")
        manual.apply(to: &bands)
        try expect(manual.supported == ["GrayMixerBlue", "GrayMixerRed"] && manual.unsupported == ["GrayMixerAqua"] &&
                   bands.colour?.grayMixer == ["Orange": -50, "Blue": 31.5] &&
                   bands.colour?.mixer["Red"]?.luminance == 5 && bands.basic == nil,
                   "manual B&W presets reset explicit zeros and preserve omitted bands, colour and treatment")
        let automaticMix = try read(#"c:AutoGrayscaleMix="True""#)
        try expect(automaticMix.unsupported == ["AutoGrayscaleMix"], "automatic B&W mix remains unsupported")
        var resetMix = Edits()
        try read(#"c:GrayMixerBlue="-20""#).apply(to: &resetMix)
        try read(#"c:GrayMixerBlue="0""#).apply(to: &resetMix)
        try expect(resetMix == Edits(), "resetting the final B&W band clears the empty colour record")
        var sliders = fixed
        try read(#"c:ConvertToGrayscale="True" c:Vibrance="-100" c:Saturation="100""#).apply(to: &sliders)
        let mixedMono = try await jpeg(sliders, "mono-sliders")
        try expect(mixedMono == native && sliders.edits.vibrance == -1 && sliders.edits.saturation == 2,
                   "Monochrome stores global colour controls without changing the exported JPEG")
        colour.apply(to: &sliders)
        let restored = try await jpeg(sliders, "restored-colour")
        var direct = fixed
        try read(#"c:Vibrance="-100" c:Saturation="100""#).apply(to: &direct)
        let explicitColour = try await jpeg(direct, "explicit-colour")
        try expect(sliders.edits.vibrance == -1 && sliders.edits.saturation == 2 &&
                   restored == explicitColour && restored != baseline,
                   "returning to colour restores both XMP controls")
        colour.apply(to: &treatment)
        try expect(treatment == Edits(), "explicit colour resets Monochrome")
        for preset in [try read("", "<c:ConvertToGrayscale>1</c:ConvertToGrayscale>"),
                       try read("", #"<c:Look><r:Description c:ConvertToGrayscale="True"/></c:Look>"#)] {
            var plain = Edits()
            preset.apply(to: &plain)
            try expect(plain.basic?.profile == .mono, "outer or direct Look monochrome flag is mapped")
        }
        let mask = "<c:MaskGroupBasedCorrections>\(parameters)</c:MaskGroupBasedCorrections>"
        let masked = try read("", "<c:Look><r:Description>\(mask)</r:Description></c:Look>")
        let invalid = try read(#"c:ConvertToGrayscale="unknown""#, parameters)
        let repeated = try read("", parameters + parameters)
        try expect(masked.supported.isEmpty && invalid.supported.isEmpty && repeated.supported.isEmpty,
                   "masked, malformed and ambiguous monochrome hints are ignored")
        let file = folder.appending(path: "Profile.lrtemplate")
        let legacy = "s={type='Develop',value={settings={CameraProfile='Unknown Legacy',LensProfileEnable=true}}}"
        try Data(legacy.utf8).write(to: file)
        let preset = Preset.discover(in: [file]).presets.first
        try expect(preset?.adaptedProfile?.contains("Unknown Legacy") == true &&
                   preset?.unsupported == ["LensProfileEnable"] && preset?.supported == ["ConvertToGrayscale"],
                   "legacy camera profiles stay distinct from the lens correction toggle")
    }

    private static func pointPresetChecks(_ fixture: URL) throws {
        func read(_ content: String) throws -> Preset {
            let xml = """
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/">
                \(content)
              </r:Description>
            </r:RDF>
            """
            try Data(xml.utf8).write(to: fixture)
            guard let preset = Preset.discover(in: [fixture]).presets.first else { throw Failure("Missing curve preset") }
            return preset
        }
        func curve(_ suffix: String, _ middle: String) -> String {
            """
            <c:ToneCurvePV2012\(suffix)>
              <r:Seq><r:li>0, 8</r:li>\(middle)<r:li>255, 247</r:li></r:Seq>
            </c:ToneCurvePV2012\(suffix)>
            """
        }
        let red = curve("Red", "<r:li>127, 81</r:li><r:li>128, 84</r:li>")
        let rgb = curve("", "<r:li>128,135</r:li>")
        let original = try read(red + rgb + curve("Blue", "<r:li>128, 113</r:li>") + curve("Green", ""))
        var edits = Edits()
        original.apply(to: &edits)
        guard let curves = edits.curves else { throw Failure("No point curves applied") }
        try expect(original.unsupported.isEmpty && original.supported.count == 4 &&
                   curves.red.points.count == 4 && curves.red.points[2].y == 84.0/255 &&
                   curves.composite.points[1].y == 135.0/255 && curves.blue.points[1].y == 113.0/255 &&
                   curves.green.points.first?.y == 8.0/255, "XMP composite and RGB point curves with adjacent knots")
        let partial = try read(curve("Green", "<r:li>80, 60</r:li>") + "<c:ParametricLights>12</c:ParametricLights>" +
                               "<c:MaskGroupBasedCorrections><r:Description>\(red)</r:Description></c:MaskGroupBasedCorrections>")
        edits.curves?.highlights = 45
        partial.apply(to: &edits)
        try expect(partial.supported == ["ParametricLights", "ToneCurvePV2012Green"] &&
                   partial.unsupported == ["MaskGroupBasedCorrections"] && edits.curves?.highlights == 45 &&
                   edits.curves?.lights == 12 && edits.curves?.green.points.count == 3 &&
                   edits.curves?.red == curves.red && edits.curves?.blue == curves.blue && edits.curves?.composite == curves.composite,
                   "XMP merges only supplied curves and skips nested masks")
        let inset = curve("Red", "").replacingOccurrences(of: "0, 8", with: "51, 0")
            .replacingOccurrences(of: "255, 247", with: "204, 255")
        let clipped = try read(inset + inset.replacingOccurrences(of: "2012Red", with: "2012"))
        var imported = Edits()
        clipped.apply(to: &imported)
        let restored = try JSONDecoder().decode(CurveEdits.self, from: JSONEncoder().encode(imported.curves))
        try expect(restored.red.sample(0.1) == 0 && restored.red.sample(0.9) == 1 &&
                   abs(restored.red.sample(0.35) - 0.25) < 1e-10 && restored.composite == restored.red,
                   "clipped composite and channel curves hold their ends without bending after reopening")
        let invalid = [red + red, red.replacingOccurrences(of: "r:Seq", with: "r:Bag"),
                       red.replacingOccurrences(of: "0, 8", with: "127, 8"),
                       red.replacingOccurrences(of: "255, 247", with: "128, 247"),
                       red.replacingOccurrences(of: "127, 81", with: "<r:Description>127, 81</r:Description>"),
                       curve("Red", "<r:li>128, 12</r:li><r:li>40, 1</r:li>"),
                       curve("Red", "<r:li>128, 256</r:li>"), curve("Red", "<r:li>120,,44</r:li>")]
        let skipped = try invalid.allSatisfy { content in
            let malformed = try read(content + rgb)
            malformed.apply(to: &edits)
            return malformed.supported == ["ToneCurvePV2012"] && malformed.unsupported == ["ToneCurvePV2012Red"] &&
                  edits.curves?.red == curves.red
        }
        try expect(skipped, "XMP rejects malformed, repeated and nested point lists without discarding valid channels")
    }

    private static func trialChecks(_ preset: Preset, on photo: Photo, with engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        func saved(_ folder: URL) throws -> [String: Data] {
            var found = [String: Data]()
            for name in try files.contentsOfDirectory(atPath: folder.path) { found[name] = try Data(contentsOf: folder.appending(path: name)) }
            return found
        }
        func pixels(_ image: CGImage) throws -> Data {
            guard let data = image.dataProvider?.data else { throw Failure("Missing thumbnail pixels") }
            return data as Data
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        var candidate = photo
        preset.apply(to: &candidate)
        let cold = Imaging(previews: folder)
        let missing = try await cold.trialPreview(candidate) == nil
        let opened = try await cold.trialRender(candidate).image
        try expect(try missing && opened.width == 640 && saved(folder).isEmpty, "Try opens an original without saving a preview")
        let current = try await engine.thumbnail(photo).image
        let previews = await engine.previews
        let before = try saved(previews)
        guard let shown = try await engine.trialPreview(candidate)?.image else { throw Failure("Try needs the original of a photo with a saved preview") }
        try expect(!before.isEmpty && saved(previews) == before, "Try leaves every saved preview as it was")
        let applied = try await engine.thumbnail(candidate).image
        try expect(pixels(shown) == pixels(applied) && pixels(shown) != pixels(current), "Try shows what Grid shows after Apply")
    }
}
