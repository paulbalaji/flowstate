import Foundation
@testable import Grain
import GrainZig

extension Checks {
    // Every control differs from neutral. Build expectations independently of the copy engine.
    static func editFixture(_ groups: Set<EditGroup>) throws -> Edits {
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
        if groups.contains(.heal) {
            value.repairs = try repairFixture(#"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"clone","target":[0.2,0.3],"source":[0.5,0.6],"size":0.02}]}"#)
        }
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
            value.glow = GlowList(list)
        }
        if groups.contains(.grain) {
            finish.grainType = .nightColour; finish.grain = 18; finish.size = 15; finish.roughness = 34
        }
        if groups.contains(.crop) {
            value.crop = .square; value.turns = 2; value.centerX = 0.3; value.centerY = 0.7
            value.framing = CropFraming(rect: [0.1, 0.2, 0.8, 0.9], angle: 3)
        }
        if groups.contains(.masks) {
            value.masks = MaskRecord(json: #"{"version":1,"orientation":1,"masks":[{"id":"sky","edits":{"exposure":-1},"components":[{"id":"top","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.8]}}}]}]}"#)
        }
        if basic != BasicEdits() { value.basic = basic }
        if colour != ColourEdits() { value.colour = colour }
        if finish != FinishingEdits() { value.finishing = finish }
        return value
    }

    private static func groupChecks(_ photo: Photo) throws {
        let all = Set(EditGroup.allCases)

        let source = try editFixture(all)
        var edited = photo
        edited.edits = source
        try expect(edited.presetGroups == all.subtracting([.whiteBalance, .exposure, .crop, .rotation, .heal, .masks]), "preset defaults protect photo-specific settings")
        try savedPresetChecks(source)
        for groups in EditGroup.allCases.map({ Set([$0]) }) + [edited.copyGroups, [], all] {
            var target = Edits()
            target.apply(source, groups: groups)
            try expect(target == editFixture(groups), "copy only checked groups \(groups)")
            try expect(target.modifiedGroups == groups, "identify modified settings \(groups)")
            target = source
            target.apply(Edits(), groups: groups)
            try expect(target == editFixture(all.subtracting(groups)), "reset only checked groups \(groups)")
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
        var source = source
        // A saved Transform needs enough Scale for both offsets.
        source.finishing?.scale = 160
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
        reopened.apply(to: &target, size: CGSize(width: 900, height: 600))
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

    // Walk the encoded edits, including new sliders. Give every sibling a different
    // value on the other photo, then transfer one control in either direction.
    private static func isolatedControls() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var failures = [String](), checked = Set<String>()
        func check(_ fixture: Edits) throws {
            let tree = try JSONSerialization.jsonObject(with: encoder.encode(fixture))
            var controls = Set<String>()
            func vary(_ node: Any, _ path: String, except: String?) throws -> Any {
                if let items = node as? [Any] {
                    return try items.enumerated().map { try vary($1, "\(path)[\($0)]", except: except) }
                }
                guard var fields = node as? [String: Any] else { throw Failure("Unknown edit at \(path)") }
                for (key, value) in fields {
                    let name = path + "." + key
                    if name == except || (fixture.framing != nil && ["crop", "centerX", "centerY"].contains(key)) { continue }
                    switch key {
                    case "lens", "version", "style": continue // file setting and glow identity
                    case "perspective": fields[key] = nil // guides and their solution travel together
                    case "points": fields[key] = [["x": 0, "y": 0], ["x": 1, "y": 1]]
                    case "rect": fields[key] = [0.2, 0.1, 0.7, 0.8]
                    case "grainType": fields[key] = GrainType.standard.rawValue
                    case "profile": fields[key] = Profile.colour.rawValue
                    case "crop": fields[key] = Crop.wide.rawValue
                    case "enabled": fields[key] = false
                    case "turns": fields[key] = 1
                    default:
                        guard let number = value as? NSNumber else {
                            fields[key] = try vary(value, name, except: except)
                            continue
                        }
                        fields[key] = number.doubleValue + 0.125
                    }
                    if except == nil { controls.insert(name) }
                }
                return fields
            }
            func read(except: String? = nil) throws -> Edits {
                let data = try JSONSerialization.data(withJSONObject: vary(tree, "", except: except))
                return try JSONDecoder().decode(Edits.self, from: data)
            }
            let recipient = try read()
            checked.formUnion(controls)
            for key in controls.sorted() {
                let changed = try read(except: key)
                if recipient == changed { throw Failure("Did not vary \(key)") }
                var target = fixture
                target.sync(from: recipient, to: changed)
                var expected = fixture
                // The source turns left from 1 to 0. A level recipient turns to 3.
                if key == ".turns" { expected.turns = 3 }
                if try encoder.encode(target) != encoder.encode(expected) { failures.append(key + " overwrote siblings") }
                target = recipient
                target.sync(from: recipient, to: changed)
                if try encoder.encode(target) != encoder.encode(changed) { failures.append(key + " missed") }
            }
        }
        let all = Set(EditGroup.allCases)
        var fixture = try editFixture(all.subtracting([.heal, .masks, .crop]))
        fixture.crop = .square
        try check(fixture)
        var framed = Edits()
        framed.white = WhiteBalance(5000, 5)
        framed.framing = CropFraming(rect: [0.1, 0.2, 0.8, 0.9], angle: 3)
        try check(framed)
        var target = Edits()
        target.white = WhiteBalance(4700, -20)
        target.apply(framed, groups: [.whiteBalance])
        try expect(target.white == framed.white && target.framing == nil, "checked White Balance copies both axes")
        target.lens = false
        target.apply(fixture, groups: all)
        if target.lens { failures.append("Copy All changed an unlisted lens setting") }
        guard failures.isEmpty else { throw Failure("Auto Sync and Copy: \(failures.sorted())") }
        print("PASS Auto Sync isolates \(checked.count) controls and Copy All keeps the file’s lens setting")
    }

    private static func limitSyncChecks(_ photo: Photo) throws {
        let red: [Float] = [207, 35, 21], blue: [Float] = [25, 19, 201], green: [Float] = [12, 169, 23]
        func colour(_ picks: [[Float]], _ width: Double = 32) -> MaskLimit {
            var value = MaskLimit()
            value.picks = picks
            value.width = width
            return value
        }
        func light(_ from: Double, _ to: Double) -> MaskLimit {
            var value = MaskLimit()
            value.low = from
            value.high = to
            return value
        }
        let base = try editFixture([.masks])
        func edits(_ limit: MaskLimit?) throws -> Edits {
            var result = base
            result.masks = try MaskSet.apply(.limit(mask: 0, limit), to: base.masks).record
            return result
        }
        func limits(_ edits: Edits) throws -> [MaskLimit?] {
            guard let record = edits.masks else { throw Failure("Missing mask") }
            return try MaskSet(record).items(width: 100, height: 100).map(\.limit)
        }
        let one = colour([red]), pair = colour([red, blue]), bright = light(20, 77)
        let own = colour([green, red], 85), other = light(16, 67)
        let full = colour([red, green, red, green, red])
        // Columns are Off, Brightness, Colour with a match, without it, full, and a single matching sample.
        let recipients: [MaskLimit?] = [nil, other, own, colour([green]), full, one]
        let first: [MaskLimit?] = [colour([red], 50), colour([red], 50), colour([green, red, red], 85),
                                   colour([green, red]), full, colour([red, red])]
        let changes: [(String, MaskLimit?, MaskLimit?, [MaskLimit?])] = [
            ("add", one, pair, [nil, other, colour([green, red, blue], 85), colour([green, blue]), full, pair]),
            ("remove", pair, colour([blue]), [nil, other, colour([green], 85), colour([green]), colour([green, red, green, red]), one]),
            ("last", one, nil, [nil, other, colour([green], 85), colour([green]), colour([green, red, green, red]), one]),
            ("Width", one, colour([red], 50), [nil, other, colour([green, red], 50), colour([green], 50), colour(full.picks, 50), colour([red], 50)]),
            ("From", bright, light(30, 77), [nil, light(30, 67), own, colour([green]), full, one]),
            ("To", bright, light(20, 62), [nil, light(16, 62), own, colour([green]), full, one]),
            ("Off", bright, nil, Array(repeating: nil, count: recipients.count)),
            ("Brightness", one, bright, [bright, other, bright, bright, bright, bright]),
            ("Colour", bright, one, first),
            ("stop", one, nil, Array(repeating: nil, count: recipients.count)),
            ("start colour", nil, one, first),
            ("start", nil, bright, [bright, other, bright, bright, bright, bright]),
        ]
        let targets = try recipients.map { limit in
            var target = photo
            target.edits = try edits(limit)
            return target
        }
        for (action, before, after, expected) in changes {
            let source = try edits(after)
            let auto = try source.applying(to: targets, fromRaw: photo.isRaw, groups: [], previous: edits(before),
                                           removingLastSample: action == "last")
            let skipped = ["Colour": 1, "start colour": 1, "add": 3, "remove": 4, "last": 4, "Width": 2, "From": 5, "To": 5]
            try expect(auto.skippedLimits.count == skipped[action, default: 0], "Skipped limits for \(action)")
            for i in targets.indices {
                try expect(try limits(auto.changes[i].edits) == [expected[i]], "Auto Sync \(action), recipient \(i)")
            }
            // Sync and Paste share the same transfer. Presets also add the whole mask once.
            for preset in [false, true] {
                let sent = try source.applying(to: targets, fromRaw: photo.isRaw, groups: [.masks], previous: nil, preset: preset)
                for i in targets.indices {
                    let own = recipients[i]
                    try expect(try limits(sent.changes[i].edits) == (own == after ? [own] : [own, after]),
                               "Whole mask \(action), recipient \(i), preset \(preset)")
                }
            }
        }
    }

    private static func filmChecks(_ photo: Photo) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PresetStore(root: folder)
        var soft = Film(.n1)
        soft.strength = 47
        soft.push = 1.3
        soft.grain = 68
        var source = Edits()
        source.profile = .film(soft)
        let record = try JSONEncoder().encode(source)
        let recovered = try JSONDecoder().decode(Edits.self, from: record)
        try expect(recovered == source && recovered.profile.toggled.toggled == source.profile &&
                   recovered.profile.toggled.isMonochrome, "V and reopening keep the film and its sliders")
        let unknown = String(decoding: record, as: UTF8.self).replacingOccurrences(of: "\"n1\"", with: "\"missing\"")
        do {
            _ = try JSONDecoder().decode(Edits.self, from: Data(unknown.utf8))
            throw Failure("An unknown film opened")
        } catch let error as Failure where error.localizedDescription.contains("missing") {}

        var target = Edits()
        target.apply(source, groups: [.profile])
        try expect(target == source, "Copy Profile includes the film settings")
        var current = source
        soft.strength = 76
        current.profile = .film(soft)
        var frost = Film(.b4)
        frost.push = 0.6
        target.profile = .film(frost)
        target.sync(from: source, to: current)
        frost.strength = 76
        try expect(target.profile == .film(frost), "Auto Sync changes only the film slider that moved")
        target.sync(from: Edits(), to: source)
        try expect(target == source, "Auto Sync brings a selected film with its settings")

        // Each row names the sender, followed by the expected recipients in
        // column order. V sends a direction, even when the sender has no film.
        let warm = source.profile, cold = Profile.film(frost)
        let columns: [Profile] = [.colour, .mono, warm, warm.toggled, cold, cold.toggled]
        let off: [Profile] = [.mono, .mono, warm.toggled, warm.toggled, cold.toggled, cold.toggled]
        let back: [Profile] = [.colour, .colour, warm, warm, cold, cold]
        let rows: [(sender: Profile, toggle: [Profile], preset: [Profile])] = [
            (.colour, off, [.colour, .colour, warm, warm, .colour, .colour]),
            (.mono, back, [.mono, .mono, .mono, warm.toggled, cold, cold.toggled]),
            (warm, off, Array(repeating: warm, count: columns.count)),
            (warm.toggled, back, Array(repeating: warm.toggled, count: columns.count)),
            (cold, off, Array(repeating: cold, count: columns.count)),
            (cold.toggled, back, Array(repeating: cold.toggled, count: columns.count))
        ]
        let recipients = columns.map { profile in
            var recipient = photo
            recipient.edits = Edits()
            recipient.edits.profile = profile
            return recipient
        }
        for row in rows {
            var before = Edits()
            before.profile = row.sender
            func check(_ incoming: Profile, _ action: ProfileAction, _ expected: [Profile]) throws {
                var after = Edits()
                after.profile = incoming
                let changes = try after.applying(to: recipients, fromRaw: true, groups: [], previous: before, profileAction: action).changes
                try expect(changes.map(\.edits.profile) == expected, "Auto Sync \(action) from \(row.sender) to \(incoming)")
            }
            try check(row.sender.toggled, .toggle, row.toggle)
            for tile in [Profile.colour, .mono, .film(Film(.n1)), .film(Film(.b4))] {
                try check(tile, .tile, Array(repeating: tile, count: columns.count))
            }
            for groups in [Set([EditGroup.profile]), Set(EditGroup.allCases)] {
                let copied = try before.applying(to: recipients, fromRaw: true, groups: groups, previous: nil)
                try expect(copied.changes.allSatisfy { $0.edits.profile == row.sender }, "Paste, Sync and Previous from \(row.sender)")
            }
            let snapshot = Photo.Snapshot(name: "Film", edits: before)
            try expect(recipients.allSatisfy { $0.receiving(snapshot).edits.profile == row.sender }, "Snapshot of \(row.sender)")
            let preset = try store.save(name: "Profile \(row.sender.rawValue) \(row.sender.title)", folder: "Films", edits: before, raw: false, groups: [.profile])
            guard let saved = preset.saved else { throw Failure("Missing saved preset") }
            let applied = try saved.edits.applying(to: recipients, fromRaw: saved.raw, groups: saved.groups, previous: nil, preset: true)
            for (i, recipient) in recipients.enumerated() {
                var hover = recipient.edits
                preset.apply(to: &hover)
                try expect(applied.changes[i].edits.profile == row.preset[i] && hover.profile == row.preset[i],
                           "Preset \(row.sender) on \(columns[i]) matches hover and keeps compatible films")
            }
        }
        var contrast = Edits()
        contrast.contrast = 1.3
        let unchanged = try contrast.applying(to: recipients, fromRaw: true, groups: [.contrast], previous: nil, preset: true)
        try expect(unchanged.changes.map(\.edits.profile) == columns, "A preset without Profile leaves every film alone")
        for amount in [0.0, 30.0] {
            var panel = Edits()
            panel.finishing = FinishingEdits()
            panel.finishing?.grain = amount
            let preset = try store.save(name: "Grain \(amount)", folder: "Films", edits: panel, raw: false, groups: [.grain])
            target = source
            preset.apply(to: &target)
            try expect(target.profile == source.profile && (target.finishing?.grain ?? 0) == amount, "Grain leaves Film Grain alone")
        }

        let single = folder.appending(path: "One.flowstate")
        let db = try Project.open(single, cache: folder, create: true)
        var item = photo
        for profile in [Profile.colour, source.profile, source.profile.toggled, .mono] {
            item.edits.profile = profile
            try db.save([item])
            item = try db.loadUpdated()[0]
            try expect(db.upgrade == nil && item.renderingVersion == photo.renderingVersion,
                       "A film does not change the decoder or discard previews")
            if profile == .colour || profile == .mono {
                _ = try Project.open(single, cache: folder, rendering: Rendering.current).load()
            } else {
                try expect((try? Project.open(single, cache: folder, rendering: Rendering.current)) == nil,
                           "A film needs a film reader, even when put away")
            }
        }
        item.snapshots = [.init(name: "Saved", edits: source)]
        try db.save([item])
        try expect((try? Project.open(single, cache: folder, rendering: Rendering.current)) == nil, "A film in a snapshot needs a film reader")
        item.snapshots = nil
        try db.save([item])
        _ = try Project.open(single, cache: folder, rendering: Rendering.current).load()

        var master = photo
        master.edits = source
        master.snapshots = [.init(name: "Film", edits: source)]
        let copy = master.copyVersion()
        let file = folder.appending(path: "Film.flowstate")
        try Project.open(file, cache: folder, create: true).save([master, copy])
        do {
            _ = try Project.open(file, cache: folder, rendering: Rendering.current).loadUpdated()
            throw Failure("A build without film opened the film project")
        } catch let error as Failure where error.localizedDescription == "Made with a newer version of flowstate. Update to open it." {}
        let reopened = try Project.open(file, cache: folder).load()
        try expect(reopened.count == 2 && reopened.allSatisfy { $0.edits.profile == source.profile } &&
                   reopened.first?.snapshots?.first?.edits.profile == source.profile, "The project, snapshot and virtual copy keep film settings")
    }

    static func syncChecks(_ photo: Photo) throws {
        try filmChecks(photo)
        try limitSyncChecks(photo)
        try isolatedControls()
        try groupChecks(photo)
        let size = photo.uprightSize, whole = CropFrame(photo: size)
        var recipient = photo
        recipient.edits = Edits()
        recipient.edits.setCrop(whole.shaped(1))
        for frame in [whole, whole.shaped(1.25)] {
            var prior = Edits()
            prior.setCrop(frame)
            var changed = prior
            changed.setCrop(prior.cropFrame(photo: size).turned(to: -6))
            let synced = try changed.applying(to: [recipient], fromRaw: false, groups: [], previous: prior, cropOf: size)
            var expected = recipient.edits
            expected.setCrop(expected.cropFrame(photo: size).turned(to: -6))
            try expect(synced.changes.map(\.edits) == [expected], "straightening alone keeps the other photo’s square crop")
        }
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
