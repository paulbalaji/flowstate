import Foundation
import Grain
import GrainZig

extension Checks {
    private static func groupChecks(_ photo: Photo) throws {
        let all = Set(EditGroup.allCases)

        let sky = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.8]}}}]}]}"#)
        let repair = try repairFixture(#"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"clone","target":[0.2,0.3],"source":[0.5,0.6],"size":0.02}]}"#)
        // Every control differs from neutral. Build expectations independently of the copy engine.
        func fixture(_ groups: Set<EditGroup>) -> Edits {
            var value = Edits(), basic = BasicEdits(), colour = ColourEdits(), finish = FinishingEdits()
            if groups.contains(.profile) { basic.profile = .mono }
            if groups.contains(.whiteBalance) { value.warmth = 0.3; value.tint = 19 }
            if groups.contains(.exposure) { value.exposure = 1.5 }
            if groups.contains(.contrast) { value.contrast = 1.3 }
            if groups.contains(.highlights) { basic.highlights = -40 }
            if groups.contains(.shadows) { basic.shadows = 10 }
            if groups.contains(.whites) { basic.whites = 12 }
            if groups.contains(.blacks) { basic.blacks = -8 }
            if groups.contains(.vibrance) { value.vibrance = 0.2 }
            if groups.contains(.saturation) { value.saturation = 1.2 }
            if groups.contains(.texture) { basic.texture = 15 }
            if groups.contains(.clarity) { basic.clarity = 4 }
            if groups.contains(.dehaze) { basic.dehaze = 25 }
            var curves = CurveEdits()
            if groups.contains(.parametricCurve) {
                curves.lights = 20; curves.darks = 10; curves.shadows = -5; curves.highlights = -12
                curves.shadowSplit = 22; curves.midtoneSplit = 48; curves.highlightSplit = 82
            }
            if groups.contains(.pointCurve) {
                curves.red.place(CurvePoint(0.3, 0.4))
                curves.green.place(CurvePoint(0.5, 0.6))
                curves.blue.place(CurvePoint(0.7, 0.8))
                curves.composite.place(CurvePoint(0.2, 0.1))
            }
            if curves != CurveEdits() { value.curves = curves }
            if groups.contains(.heal) { value.repairs = repair }
            if groups.contains(.mixer) { colour.mixer["Red", default: .init()].hue = 13 }
            if groups.contains(.grayMixer) { colour.grayMixer = ["Red": -17, "Aqua": 42] }
            if groups.contains(.grading) {
                colour.grading["Shadows", default: .init()].saturation = 60
                colour.blending = 23; colour.balance = -14
            }
            if groups.contains(.calibration) {
                colour.primaries["Blue", default: .init()].hue = -40
                colour.shadowTint = 15
            }
            if groups.contains(.sharpening) {
                finish.sharpen = 44; finish.radius = 1.2; finish.detail = 28; finish.masking = 8
            }
            if groups.contains(.luminanceNoise) {
                finish.luminance = 10; finish.lumaDetail = 43; finish.lumaContrast = 3
            }
            if groups.contains(.colorNoise) {
                finish.chroma = 15; finish.chromaDetail = 65; finish.smoothness = 70
            }
            if groups.contains(.distortion) { finish.distortion = 9 }
            if groups.contains(.lensVignette) {
                finish.lensAmount = 23; finish.lensMidpoint = 35
            }
            if groups.contains(.rotation) { finish.rotation = 2 }
            if groups.contains(.transform) {
                finish.perspective = Perspective.guided([
                    .init(x: 0.2, y: 0.1, endX: 0.1, endY: 0.9),
                    .init(x: 0.8, y: 0.1, endX: 0.9, endY: 0.9)
                ], aspect: 1.5)
                finish.vertical = 8; finish.horizontal = 5; finish.aspect = 1
                finish.scale = 105; finish.offsetX = -8; finish.offsetY = 10
            }
            if groups.contains(.vignette) {
                finish.amount = 11; finish.midpoint = 30; finish.roundness = 4; finish.feather = 40
                finish.highlights = 7
            }
            if groups.contains(.glow) {
                var list = sg_glow_list()
                _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), 2)
                value.glow = try? GlowList(list)
            }
            if groups.contains(.grain) {
                finish.grainType = .nightColour; finish.grain = 18; finish.size = 15; finish.roughness = 34
            }
            if groups.contains(.crop) {
                value.crop = .square; value.turns = 2; value.centerX = 0.3; value.centerY = 0.7
                value.framing = CropFraming(rect: [0.1, 0.2, 0.8, 0.9], angle: 3)
            }
            if groups.contains(.masks) { value.masks = sky }
            if basic != BasicEdits() { value.basic = basic }
            if colour != ColourEdits() { value.colour = colour }
            if finish != FinishingEdits() { value.finishing = finish }
            return value
        }

        let source = fixture(all)
        var edited = photo
        edited.edits = source
        try expect(edited.presetGroups == all.subtracting([.whiteBalance, .exposure, .crop, .rotation, .heal, .masks]), "preset defaults protect photo-specific settings")
        try savedPresetChecks(source)
        for groups in EditGroup.allCases.map({ Set([$0]) }) + [edited.copyGroups, [], all] {
            var target = Edits()
            target.apply(source, groups: groups)
            try expect(target == fixture(groups), "copy only checked groups \(groups)")
            try expect(target.modifiedGroups == groups, "identify modified settings \(groups)")
            target = source
            target.apply(Edits(), groups: groups)
            try expect(target == fixture(all.subtracting(groups)), "reset only checked groups \(groups)")
        }

        var explicit = Edits()
        explicit.basic = BasicEdits()
        explicit.colour = ColourEdits()
        explicit.finishing = FinishingEdits()
        explicit.curves = CurveEdits()
        explicit.tint = 0
        explicit.vibrance = 0
        explicit.colour?.mixer["Red"] = ColourControl()
        explicit.colour?.grayMixer = ["Blue": 0]
        explicit.colour?.grading["Midtones"] = ColourControl()
        explicit.colour?.primaries["Blue"] = ColourControl()
        try expect(explicit.modifiedGroups.isEmpty, "ignore explicit neutral settings")
        var target = source
        target.apply(explicit, groups: all)
        try expect(target == explicit, "copy all preserves explicit neutral records")
        target.apply(source, groups: [.parametricCurve, .pointCurve])
        explicit.curves = source.curves
        try expect(target == explicit, "partial copy preserves untouched neutral records")
    }

    private static func savedPresetChecks(_ source: Edits) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let first = PresetStore(root: root), second = PresetStore(root: root)
        let all = Set(EditGroup.allCases)
        let full = try first.save(name: "Evening", folder: "Light", edits: source, raw: false, groups: all)
        let future = root.appending(path: "Future.fspreset")
        let saved = try String(contentsOf: full.id, encoding: .utf8)
        try saved.replacingOccurrences(of: "Night Colour", with: "Future Grain").write(to: future, atomically: true, encoding: .utf8)
        let initial = second.scan()
        try expect(initial.presets.map(\.id) == [full.id] && initial.failures == ["Future.fspreset · \(PresetStore.Error.damaged.localizedDescription)"],
                   "unknown grain must not silently apply another texture")
        try files.removeItem(at: future)
        guard let reopened = initial.presets.first else { throw Failure("Saved preset missing in second catalogue") }
        var target = Edits()
        reopened.apply(to: &target)
        var shared = source
        shared.repairs = nil
        try expect(target == shared && reopened.effect(on: nil).adapted.isEmpty, "all saved settings except repairs reopen exactly across catalogues")
        let partial = try second.save(name: "Evening", folder: "Other", edits: Edits(), raw: false, groups: [.grain, .contrast])
        var expected = shared
        expected.contrast = 1
        expected.finishing?.grainType = .standard
        expected.finishing?.grain = 0
        expected.finishing?.size = 25
        expected.finishing?.roughness = 50
        partial.apply(to: &target)
        let data = try Data(contentsOf: partial.id)
        let text = String(decoding: data, as: UTF8.self)
        try expect(target == expected && !text.contains("exposure") && !text.contains("sharpen"), "checked resets leave unselected settings alone on disk and on the photo")
        do {
            _ = try second.save(name: "evening", folder: "Light", edits: Edits(), raw: false, groups: [.grain])
            throw Failure("Unconfirmed replacement")
        } catch let conflict as PresetConflict {
            try expect(conflict.existing.id == full.id, "second catalogue must confirm a matching name")
        }
        var absolute = Edits()
        absolute.white = WhiteBalance(4500, 7)
        let changed = try first.save(name: "Evening", folder: "Light", edits: absolute, raw: true, groups: [.whiteBalance], original: full)
        changed.apply(to: &target)
        try expect(target == expected, "absolute white balance skips a finished photo")
        changed.apply(to: &target, raw: true)
        try expect(target.white == absolute.white, "absolute white balance applies to RAW")
        do {
            _ = try second.save(name: "New", folder: "Other", original: reopened)
            throw Failure("Stale rename overwrote another catalogue's edits")
        } catch PresetStore.Error.changed {}
        try expect(first.scan().presets.count == 2, "stale update preserves both files")
        guard var record = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var settings = record["settings"] as? [String: Any] else { throw Failure("Missing saved settings") }
        settings["future"] = ["amount": 47]
        record["version"] = 2
        record["settings"] = settings
        try JSONSerialization.data(withJSONObject: record).write(to: partial.id)
        guard let newer = first.scan().presets.first(where: { $0.id == partial.id }) else { throw Failure("Missing newer preset") }
        let moved = try first.save(name: "Morning", folder: "Light", edits: source, raw: false, groups: [.contrast], original: newer)
        let updated = try Data(contentsOf: moved.id)
        try expect(moved.effect(on: nil).skipped == ["future"] && String(decoding: updated, as: UTF8.self).contains("47"),
                   "unknown settings remain named and intact after update")
        let renamed = try second.save(name: "First light", folder: "Studio", original: moved)
        let replacement = try first.save(name: renamed.name, folder: renamed.group, edits: source, raw: false,
                                         groups: [.grain], replacing: renamed)
        try files.moveItem(at: replacement.id, to: root.appending(path: "Removed"))
        try second.restore(replacement)
        guard let restored = first.scan().presets.first(where: { $0.id == replacement.id }) else { throw Failure("Missing restored preset") }
        // The photo a crop was made for stays with it, and only with it.
        let made = CGSize(width: 6000, height: 4000)
        let cropped = try first.save(name: "Square", folder: "Studio", edits: source, groups: [.crop], cropSize: made)
        let retitled = try second.save(name: "Quadrat", folder: "Studio", original: cropped)
        let toned = try first.save(name: "Tone", folder: "Studio", edits: source, groups: [.contrast], cropSize: made, original: retitled)
        try expect(cropped.saved?.cropSize == made && retitled.saved?.cropSize == made && toned.saved?.cropSize == nil,
                   "a preset with a crop remembers the size it was made for")
        try files.removeItem(at: toned.id)
        try expect(restored.name == "First light" && restored.group == "Studio" && restored.saved?.groups == [.grain] &&
                   restored.unsupported == ["future"], "rename, confirmed replacement and restore retain future settings")
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        do {
            _ = try second.save(name: "Lost", folder: "Light", original: changed)
            throw Failure("Read-only folder accepted a rename")
        } catch PresetStore.Error.readOnly {}
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try Data("{".utf8).write(to: root.appending(path: "Broken.fspreset"))
        let scan = second.scan()
        try expect(Set(scan.presets.map(\.id)) == [changed.id, restored.id] &&
                   scan.failures == ["Broken.fspreset · \(PresetStore.Error.damaged.localizedDescription)"],
                   "a damaged preset does not hide either saved preset")
    }

    static func syncChecks(_ photo: Photo) throws {
        try groupChecks(photo)
        var framed = Edits(), targetCrop = Edits()
        framed.framing = CropFraming(rect: [0.1, 0.2, 0.8, 0.9], angle: 0)
        targetCrop.sync(from: Edits(), to: framed)
        try expect(targetCrop.framing != nil && targetCrop.framing == framed.framing, "sync imported framing")
        var square = Edits()
        square.crop = .square
        var panned = square
        panned.centerX = 0.2
        targetCrop.sync(from: square, to: panned)
        try expect(targetCrop == framed, "panning a preset preserves a sibling's imported framing")
        targetCrop.sync(from: Edits(), to: square)
        try expect(targetCrop.framing == nil && targetCrop.crop == .square, "native crop replaces imported framing")
        var before = Edits()
        before.exposure = -1
        before.tint = 40
        before.basic = BasicEdits()
        before.basic?.highlights = 50
        before.colour = ColourEdits()
        before.colour?.mixer["Red", default: .init()].hue = 12
        before.colour?.mixer["Yellow", default: .init()].luminance = 10
        before.colour?.grayMixer = ["Red": 18, "Orange": -23]

        var after = before
        after.exposure = 1.5
        after.tint = nil
        after.basic?.shadows = 27
        after.colour?.mixer.removeAll()
        after.colour?.grayMixer = ["Orange": -23, "Yellow": 17]
        after.colour?.grading["Shadows", default: .init()].saturation = 30
        after.colour?.primaries["Blue", default: .init()].hue = -40
        after.finishing = FinishingEdits()
        after.finishing?.radius = 1.8
        after.curves = CurveEdits()
        after.curves?.red.place(CurvePoint(0.3, 0.4))

        var target = before
        target.tint = -25
        target.turns = 2
        target.basic?.highlights = -20
        target.basic?.profile = .mono
        target.finishing = FinishingEdits()
        target.finishing?.sharpen = 45
        target.finishing?.grain = 16
        target.colour?.mixer["Red"]?.saturation = 55
        target.colour?.grayMixer = ["Red": -43, "Orange": -17, "Blue": 36]
        target.colour?.grading["Shadows", default: .init()].hue = 200
        target.colour?.primaries["Blue", default: .init()].saturation = -10
        target.curves = CurveEdits()
        target.curves?.lights = 41
        target.curves?.green.place(CurvePoint(0.5, 0.6))

        let original = target
        target.sync(from: before, to: before)
        try expect(target == original, "auto sync no-op preserves all settings")
        target.sync(from: before, to: after)
        try expect(target.exposure == 1.5 && target.tint == nil && target.turns == 2, "auto sync isolates changed controls")
        try expect(target.basic?.shadows == 27 && target.basic?.highlights == -20 && target.basic?.profile == .mono,
                   "auto sync preserves unrelated basic adjustments")
        try expect(target.finishing?.radius == 1.8 && target.finishing?.sharpen == 45 && target.finishing?.grain == 16,
                   "auto sync changes radius independently of sharpening and grain")
        try expect(target.colour?.mixer["Yellow"] == nil && target.colour?.mixer["Red"]?.hue == 0 &&
                   target.colour?.mixer["Red"]?.saturation == 55, "auto sync handles sparse mixer resets")
        try expect(target.colour?.grayMixer == ["Orange": -17, "Blue": 36, "Yellow": 17],
                   "auto sync replaces only changed B&W bands, including resets")
        try expect(target.colour?.grading["Shadows"]?.hue == 200 && target.colour?.grading["Shadows"]?.saturation == 30 &&
                   target.colour?.primaries["Blue"]?.hue == -40 && target.colour?.primaries["Blue"]?.saturation == -10,
                   "auto sync merges grading and calibration by component")
        try expect(target.curves?.red == after.curves?.red && target.curves?.green == original.curves?.green &&
                   target.curves?.lights == 41, "auto sync copies one curve independently")
        target.sync(from: after, to: before)
        try expect(target.finishing?.radius == 1 && target.finishing?.grain == 16 &&
                   target.curves?.red == PointCurve() && target.curves?.green == original.curves?.green,
                   "auto sync resets nested controls to defaults without deleting other edits")
        var single = before
        single.sync(from: before, to: Edits())
        try expect(single == Edits(), "auto sync removes empty edit groups")
    }
}
