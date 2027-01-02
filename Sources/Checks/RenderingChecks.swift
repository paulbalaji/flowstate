import CoreGraphics
import Foundation
@testable import Grain
import ImageIO
import SQLite3

extension Checks {
    // Stands in for the build that replaces this one.
    private static let nextVersion = Rendering.current + 1

    @MainActor static func renderingChecks(root: URL) async throws {
        let folder = root.appending(path: "Rendering")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await recordChecks(folder)
        try await existingProjectChecks(folder)
        try await switchChecks(folder)
        try nameChecks()
        try await secondVersionChecks(folder)
        try await treatmentChecks(folder)
        try await upgradeChecks(folder)
        try await thirdVersionChecks(folder)
        try await laterVersionChecks(folder)
        try await updateListChecks(folder)
        try await eighthVersionChecks(folder)
        try await phoneUpdateChecks(folder)
    }

    private static func eighthVersionChecks(_ root: URL) async throws {
        let manager = FileManager.default
        for version in [6, 7] {
            let folder = root.appending(path: "From \(version)")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "Project.flowstate"), source = folder.appending(path: "Print.jpg")
            try fixture(at: source, stripes: true)
            let original = try await Imaging(previews: folder).ingest(source)
            var photos = [original, original.copyVersion()]
            photos[1].edits.exposure = -1
            var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any] ?? [:]
            fields["url"] = folder.appending(path: "Camera.dng").absoluteString
            for (iso, amount) in [(6400, 25), (6399, 25), (6400, 0), (12800, 1)] {
                fields["exif"] = ["iso": iso]
                var copy = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields)).copyVersion()
                copy.edits = .rawDefaults
                copy.edits.finishing?.chroma = Double(amount)
                photos.append(copy)
            }
            fields["exif"] = nil
            var unknown = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
            unknown.edits = .rawDefaults
            photos.append(unknown)
            for (model, ext) in [("ILCE-7M4", "arw"), ("ILCE-7M4", "dng"), ("ILCE-7M4", "jpg"), ("ILCE-7", "arw")] {
                fields["camera"] = model
                fields["url"] = folder.appending(path: "\(model).\(ext)").absoluteString
                var copy = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields)).copyVersion()
                copy.edits = Edits()
                photos.append(copy)
            }
            try Project.open(file, cache: folder, create: true).save(photos)
            try run(file, "UPDATE photos SET rendering='{\"version\":\(version)}'")
            let db = try Project.open(file, cache: folder, rendering: 8)
            let old = try db.load()
            let viewer = Imaging(previews: db.previews)
            try await viewer.keepPreview(old[1])
            let away = folder.appending(path: "Away.jpg")
            try manager.moveItem(at: source, to: away)
            let updated = try db.loadUpdated()
            try expect(db.upgrade?.slots == [1, 2, 5, 7, 8],
                       "v\(version) to 8 lists darkened photos, high ISO copies with Colour Noise and all Sony α7 IV RAWs while offline, got \(db.upgrade?.slots.sorted() ?? [])")
            try expect(zip(old, updated).allSatisfy { Imaging.key($0, "grid") != Imaging.key($1, "grid") },
                       "use fresh preview keys even when ISO is unknown")
            let grid = Imaging(previews: db.previews)
            let disconnected = try await grid.thumbnail(updated[1])
            try expect(disconnected.outdated, "keep the earlier darkened picture while its drive is away")
            try manager.moveItem(at: away, to: source)
            let connected = try await grid.thumbnail(updated[1])
            try expect(!connected.outdated, "redraw the darkened picture when its drive returns")
            await grid.tilesSaved()
            var edited = updated[2]
            edited.edits.finishing?.chroma = 0
            try db.save([edited, updated[5].copyVersion()])
            let reopened = try db.loadUpdated()
            try expect(reopened.count == photos.count + 1 && db.upgrade?.slots == [1, 2, 5, 7, 8],
                       "reopening keeps the review fixed at upgrade, excluding later copies")
            let backups = try manager.contentsOfDirectory(atPath: folder.path).filter { $0.contains("before v") }
            try expect(backups.count == 1 && reopened.allSatisfy { $0.renderingVersion == 8 && $0.rendering?.earlier?.version == version },
                       "one backup and one step from v\(version) to 8")
            let bytes = try Data(contentsOf: file)
            do {
                _ = try Project.open(file, cache: folder, rendering: version)
                throw Failure("An older build opened the project")
            } catch {
                try expect(error.localizedDescription == "Made with a newer version of flowstate. Update to open it." &&
                           (try Data(contentsOf: file)) == bytes, "v\(version) refuses v8 without changing it")
            }
        }
    }

    private static func phoneUpdateChecks(_ root: URL) async throws {
        let folder = root.appending(path: "Phone")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appending(path: "Seed.jpg")
        try fixture(at: source, stripes: true)
        let seed = try await Imaging(previews: folder).ingest(source)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(seed)) as? [String: Any] ?? [:]
        fields["url"] = folder.appending(path: "Offline.dng").absoluteString
        fields["camera"] = "iPhone 18 Pro"
        var phone = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        try expect(phone.format == "DNG", "iPhone ProRAW uses the DNG format offline")
        phone.edits = .rawDefaults
        phone.edits.exposure = 0.7
        var crop = phone.copyVersion()
        crop.edits = .rawDefaults
        crop.edits.crop = .square
        var saved = phone.copyVersion()
        saved.edits = .rawDefaults
        saved.snapshots = [.init(name: "Print", edits: phone.edits)]
        let photos = [phone, crop, saved, phone.copyVersion(), crop.copyVersion()]
        for version in [6, 7] {
            let file = folder.appending(path: "Phone \(version).flowstate")
            try Project.open(file, cache: folder, create: true).save(photos)
            try run(file, "UPDATE photos SET rendering='{\"version\":\(version)}'")
            if version == 7 {
                try run(file, """
                    UPDATE photos SET record=json_set(record,'$.proRAWColour',json('true'));
                    UPDATE photos SET record=json_set(record,'$.edits.earlierProRAW',json('true')) WHERE rowid IN (1,2);
                    UPDATE photos SET record=json_set(record,'$.snapshots[0].edits.earlierProRAW',json('true')) WHERE rowid=3;
                    """)
            }
            let db = try Project.open(file, cache: folder, rendering: 8)
            let updated = try db.loadUpdated()
            let expected = version == 6 ? Set(photos.indices) : [0, 1, 2]
            try expect(db.upgrade?.slots == expected, "v\(version) lists offline ProRAW edits, crops and snapshots using the old Colour")
            try expect(updated.map(\.edits) == photos.map(\.edits) && updated.map(\.snapshots) == photos.map(\.snapshots),
                       "ProRAW keeps every edit and snapshot")
            try expect(try text(file, "SELECT count(*) FROM photos WHERE record LIKE '%earlierProRAW%' OR record LIKE '%proRAWColour%'") == "0",
                       "the ProRAW marker is gone from the saved project")
        }
    }

    // What each update changes, compared with earlier exports. docs/zig.md has the method.
    // Every version needs a RAW and a JPEG here, so raising it means deciding which photos change.
    private static func updateListChecks(_ root: URL) async throws {
        struct Example {
            let version: Int, raw: Bool, name: String, listed: Bool
            var profile: String?, snapshot = false, iso: Double?, format: String?, change: (inout Edits) -> Void = { _ in }
        }
        func finish(_ settings: [WritableKeyPath<FinishingEdits, Double>: Double], _ crop: CropFraming? = nil) -> (inout Edits) -> Void {
            { edits in
                edits.finishing = edits.finishing ?? FinishingEdits()
                for (key, value) in settings { edits.finishing?[keyPath: key] = value }
                edits.framing = crop
            }
        }
        func basic(_ key: WritableKeyPath<BasicEdits, Double>, _ value: Double) -> (inout Edits) -> Void {
            { $0.basic = BasicEdits(); $0.basic?[keyPath: key] = value }
        }
        func mask(_ setting: String, options: String = "") -> (inout Edits) -> Void {
            { $0.masks = MaskRecord(json: #"{"version":1,"masks":[{"id":"sky",\#(options)"edits":{\#(setting)},"components":[{"id":"a","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.6]}}}]}]}"#) }
        }
        func mix(mono: Bool) -> (inout Edits) -> Void {
            { edits in
                var control = ColourControl()
                (control.saturation, control.luminance) = (mono ? 0 : -40, mono ? 0 : -20)
                edits.basic = BasicEdits()
                edits.basic?.profile = mono ? .mono : .colour
                edits.colour = ColourEdits()
                if mono { edits.colour?.grayMixer = ["Blue": -40] } else { edits.colour?.mixer = ["Blue": control] }
            }
        }
        let inset = CropFraming(rect: [0.1, 0.1, 0.9, 0.9], angle: 0), right = CropFraming(rect: [0.5, 0.3, 0.95, 0.8], angle: 0)
        var examples = [Example]()
        func add(_ version: Int, _ kinds: [Bool], _ name: String, _ listed: Bool, profile: String? = nil, snapshot: Bool = false, iso: Double? = 100, format: String? = nil, _ change: @escaping (inout Edits) -> Void = { _ in }) {
            examples += kinds.map { Example(version: version, raw: $0, name: name, listed: listed, profile: profile, snapshot: snapshot, iso: iso, format: format, change: change) }
        }
        let raw = [true], jpeg = [false], both = [true, false]
        // 0.1.0 drew finished pictures with Core Image.
        add(1, raw, "no edits", true)
        add(1, jpeg, "no edits", false)
        add(1, jpeg, "a turn", false) { $0.turns = 1 }
        add(1, jpeg, "a square crop", false) { $0.crop = .square }
        add(1, jpeg, "a crop", false) { $0.framing = inset }
        add(1, jpeg, "a lower Exposure", true) { $0.exposure = -0.7 }
        add(1, jpeg, "Contrast", true) { $0.contrast = 1.3 }
        add(1, jpeg, "Tint", true) { $0.tint = 20 }
        add(1, jpeg, "a straightened crop", true) { $0.framing = CropFraming(rect: [0.15, 0.15, 0.8, 0.8], angle: 5) }
        add(1, jpeg, "Vertical", true, finish([\.vertical: 30]))
        // A damaged entry counts as the oldest version. It must not stop the project from opening.
        for version in [0, -1] { add(version, jpeg, "Vertical and a damaged version", true, finish([\.vertical: 30])) }
        // 0.2.0
        add(2, raw, "no edits", true)
        add(2, jpeg, "no edits", false)
        for (name, listed) in [("Standard", false), ("Monochrome", false), ("Vivid", true), ("Soft", true)] { add(2, jpeg, name, listed, profile: name) { $0.basic = BasicEdits() } }
        add(2, jpeg, "a lower Exposure", true) { $0.exposure = -0.7 }
        add(2, jpeg, "a higher Exposure", true) { $0.exposure = 0.7 }
        add(2, jpeg, "Contrast", false) { $0.contrast = 1.3 }
        add(2, jpeg, "Vibrance", true) { $0.vibrance = -0.4 }
        add(2, jpeg, "a square crop", false) { $0.crop = .square }
        for (name, key, value, listed) in [("Highlights", \BasicEdits.highlights, -40.0, false), ("Shadows at 40", \.shadows, 40, false), ("Shadows at 100", \.shadows, 100, true),
                                           ("Whites", \.whites, 40, true), ("Blacks", \.blacks, -40, false), ("Texture", \.texture, 40, true),
                                           ("Clarity", \.clarity, -40, true), ("Dehaze", \.dehaze, 40, true)] { add(2, jpeg, name, listed, basic(key, value)) }
        add(2, jpeg, "the Colour Mixer", true, mix(mono: false))
        add(2, jpeg, "the B&W Mix", true, mix(mono: true))
        add(2, jpeg, "colour noise reduction", true, finish([\.chroma: 60]))
        add(2, jpeg, "sharpening", false, finish([\.sharpen: 60]))
        // 0.3.0 and 0.3.1
        add(3, both, "no edits", false)
        add(3, both, "Exposure", false) { $0.exposure = 0.7 }
        for (name, key) in [("Highlights", \BasicEdits.highlights), ("Shadows", \.shadows), ("Whites", \.whites), ("Blacks", \.blacks)] {
            add(3, raw, name, true, basic(key, -20))
            add(3, jpeg, name, false, basic(key, -20))
        }
        add(3, raw, "colour noise reduction", true, finish([\.chroma: 25]))
        add(3, jpeg, "colour noise reduction", false, finish([\.chroma: 25]))
        add(3, both, "grain", true, finish([\.grain: 30]))
        add(3, both, "a crop", false) { $0.framing = inset }
        add(3, both, "Vertical", false, finish([\.vertical: 40]))
        add(3, both, "a crop with Vertical", true, finish([\.vertical: 40], inset))
        add(3, both, "an uneven crop with Scale", true, finish([\.scale: 115], right))
        add(3, both, "a square crop with Vertical", false) { finish([\.vertical: 40])(&$0); $0.crop = .square }
        add(3, both, "Rotate", true, finish([\.rotation: 2]))
        add(3, both, "Scale below 100 inside a crop", true, finish([\.scale: 95], inset))
        // 0.4.0
        add(4, both, "no edits", false)
        add(4, both, "grain", false, finish([\.grain: 30]))
        add(4, both, "Distortion above 0", true, finish([\.distortion: 5]))
        add(4, both, "Distortion below 0", false, finish([\.distortion: -30]))
        add(4, both, "Rotate", true, finish([\.rotation: 1]))
        add(4, both, "Rotate with enough Scale", false, finish([\.rotation: 1, \.scale: 110]))
        add(4, both, "Rotate with too little Scale", true, finish([\.rotation: 5, \.scale: 110]))
        add(4, both, "an offset", true, finish([\.offsetX: 10]))
        add(4, both, "Scale below 100", true, finish([\.scale: 95]))
        add(4, both, "Scale below 100 inside a crop", false, finish([\.scale: 95], inset))
        add(4, both, "Rotate inside a crop", true, finish([\.rotation: 3], inset))
        add(4, both, "a crop with Vertical", false, finish([\.vertical: 40], inset))
        // 0.5.0 to 0.6.0
        add(5, both, "no edits", false)
        add(5, both, "Distortion above 0", false, finish([\.distortion: 30]))
        add(5, both, "Exposure and a crop", false) { $0.exposure = 1; $0.framing = inset }
        for exposure in [-2, 2] {
            add(5, raw, "mask Exposure \(exposure)", true, mask(#""exposure":\#(exposure)"#))
            add(5, jpeg, "mask Exposure \(exposure)", exposure < 0, mask(#""exposure":\#(exposure)"#))
        }
        add(5, both, "mask Contrast", false, mask(#""contrast":60"#))
        // 0.7.0 to 0.9.0
        add(6, both, "other camera", false)
        add(7, jpeg, "lower Exposure", true) { $0.exposure = -0.7 }
        add(7, raw, "lower Exposure", false) { $0.exposure = -0.7 }
        add(7, jpeg, "lower mask Exposure", true, mask(#""exposure":-0.7"#))
        add(7, raw, "lower mask Exposure", false, mask(#""exposure":-0.7"#))
        add(7, both, "higher mask Exposure", false, mask(#""exposure":0.7"#))
        add(7, both, "higher Exposure", false) { $0.exposure = 0.7 }
        // The same gradient at +2 EV and half Amount cancels −1 EV.
        // At 49% the remaining −0.02 EV still changes the picture.
        for amount in [50, 49] {
            func opposing(_ setting: String, _ value: Int) -> (inout Edits) -> Void {
                { edits in
                    let shape = #"{"linear":{"start":[0.125,0.25],"end":[0.75,0.875]}}"#
                    edits.masks = MaskRecord(json: #"""
                    {"version":1,"masks":[
                        {"id":"sky","edits":{"\#(setting)":-\#(value)},"components":[{"id":"a","shape":\#(shape)}]},
                        {"id":"copy","amount":\#(amount),"edits":{"\#(setting)":\#(2 * value)},"components":[{"id":"b","shape":\#(shape)}]}
                    ]}
                    """#)
                }
            }
            add(7, jpeg, "matching masks at \(amount)%", amount == 49, opposing("exposure", 1))
            add(10, both, "matching Saturation masks at \(amount)%", amount == 49, opposing("saturation", 20))
        }
        let folder = root.appending(path: "Update list"), source = folder.appending(path: "listed.jpg")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try fixture(at: source, stripes: false)
        let finished = try await Imaging(previews: folder).ingest(source)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(finished)) as? [String: Any] ?? [:]
        // Unlike DNG and ARW, an untouched CR3 at low ISO should stay off the v11 list.
        fields["url"] = folder.appending(path: "listed.cr3").absoluteString
        let camera = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        fields["url"] = folder.appending(path: "listed.raf").absoluteString
        let fuji = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        fields["url"] = folder.appending(path: "listed.orf").absoluteString
        let olympus = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        fields["url"] = folder.appending(path: "listed.rw2").absoluteString
        let panasonic = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        let rawFormats = ["RAF": fuji, "ORF": olympus, "RW2": panasonic]
        // Saved by 0.12.0 after moving Colour Noise from 25 to zero by hand.
        let saved = #"{"centerY":0.5,"crop":"Original","lens":true,"centerX":0.5,"contrast":1,"turns":0,"exposure":0,"warmth":0,"saturation":1}"#
        var off = camera
        off.edits = try JSONDecoder().decode(Edits.self, from: Data(saved.utf8))
        off.rendering = Rendering(version: 8)
        off.snapshots = [.init(name: "Off", edits: off.edits)]
        var old = off.copyVersion()
        old.rendering = Rendering(version: 3)
        old.updateRendering(to: 5)
        old.updateRendering(to: 8)
        var untouched = off.copyVersion()
        untouched.edits = untouched.initialEdits
        let project = folder.appending(path: "Zero.flowstate")
        try Project.open(project, cache: folder, create: true, rendering: 8).save([off, old, untouched])
        _ = try Project.open(project, cache: folder).loadUpdated()
        let reopened = try Project.open(project, cache: folder).load()
        let pair = try ExportOptions().plan([reopened[0], finished])
        try expect(reopened[0].edits.finishing?.chroma == 0 && reopened[0].developed &&
                   reopened[0].snapshots?.first?.edits.finishing?.chroma == 0 &&
                   reopened[0].copyGroups == [.colorNoise] && pair.first?.photoIDs == [off.id] &&
                   reopened[1].edits.finishing == nil && !reopened[1].developed &&
                   reopened[2].edits == untouched.edits && !reopened[2].developed,
                   "version 9 restores a saved zero without marking RAWs added before Colour Noise or left at 25")

        // 0.7.0 to 0.9.0. Replay sampled the filtered, repaired RAW.
        let guided = try paintedMask(finished, follow: true)
        let unguided = try paintedMask(finished, follow: false)
        let disabled = try MaskSet.apply(.enable(mask: 0), to: guided).record
        let repair = try repairFixture(#"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"clone","target":[0.2,0.3],"source":[0.5,0.6],"size":0.02}]}"#)
        let invisible = try repairFixture(#"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"clone","target":[0.2,0.3],"source":[0.5,0.6],"size":0.02,"opacity":0}]}"#)
        // paintedMask lowers Exposure, so version 8 also lists active JPEG brushes.
        add(6, both, "disabled Follow Edges with Heal", false) { $0.repairs = repair; $0.masks = disabled }
        for kind in both {
            add(6, [kind], "Follow Edges with Heal at zero opacity", !kind) { $0.masks = guided; $0.repairs = invisible }
            add(6, [kind], "Follow Edges alone", !kind) { $0.masks = guided }
            add(6, [kind], "plain brush with noise reduction", !kind) { finish([\.chroma: 70])(&$0); $0.masks = unguided }
        }
        add(6, both, "Follow Edges with noise reduction", true) { finish([\.chroma: 70])(&$0); $0.masks = guided }
        add(6, both, "Follow Edges with Heal", true) { $0.repairs = repair; $0.masks = guided }
        add(8, raw, "Bayer detail with Colour Noise off", true, finish([\.chroma: 0]))
        add(8, jpeg, "no edits", false)
        // 0.13.0 to 0.15.0
        add(9, raw, "no edits", true)
        add(9, raw, "clipped highlight and Saturation updates", true) { $0.saturation = 1.4 }
        add(9, raw, "lower Exposure", true) { $0.exposure = -1 }
        add(9, jpeg, "no edits", false)
        add(9, jpeg, "lower Exposure", false) { $0.exposure = -1 }
        // 0.16.0
        add(10, both, "no edits at ISO 100", false, iso: 100)
        add(10, both, "Saturation", true) { $0.saturation = 1.4 }
        add(10, both, "lower Saturation", true) { $0.saturation = 0.7 }
        add(10, both, "mask Saturation", true, mask(#""saturation":40"#))
        add(10, both, "mask Exposure", false, mask(#""exposure":1"#))
        add(10, both, "Monochrome with stored Saturation", false) {
            $0.basic = BasicEdits()
            $0.basic?.profile = .mono
            $0.saturation = 1.4
        }
        add(10, both, "mask at zero Amount", false, mask(#""saturation":-30"#, options: #""amount":0,"#))
        add(10, both, "disabled mask", false, mask(#""saturation":-30"#, options: #""enabled":false,"#))
        add(10, both, "Saturation in a snapshot", true, snapshot: true) { $0.saturation = 1.2 }
        add(10, both, "mask Saturation in a snapshot", true, snapshot: true, mask(#""saturation":40"#))
        add(10, both, "Edge mask alone", false, finish([\.masking: 50]))
        add(10, both, "positive sharpening", true, finish([\.sharpen: 1]))
        add(10, raw, "Noise and sharpening", true, finish([\.luminance: 30, \.sharpen: 50]))
        add(10, both, "local sharpening", true, mask(#""sharpness":25"#))
        add(10, both, "disabled sharpening", false, mask(#""sharpness":25"#, options: #""enabled":false,"#))
        add(10, both, "sharpening only in a snapshot", true, snapshot: true, finish([\.sharpen: 25]))
        add(10, raw, "Noise", true, finish([\.luminance: 10]))
        add(10, raw, "Noise in a mask", true, mask(#""noise":30"#))
        add(10, raw, "a mask that could only take Noise away", false, mask(#""noise":-30"#))
        add(10, raw, "Colour Noise", false, finish([\.chroma: 100]))
        add(10, raw, "Exposure in a mask", false, mask(#""exposure":1"#))
        add(10, raw, "Noise off at ISO 400", false, iso: 400)
        add(10, raw, "Noise off at ISO 401", true, iso: 401)
        add(10, raw, "Noise off without ISO", true, iso: nil)
        add(10, raw, "RAF without ISO", false, iso: nil, format: "RAF")
        add(10, jpeg, "without ISO", false, iso: nil)
        add(10, raw, "Noise at ISO 6,400", true, iso: 6_400, finish([\.luminance: 10]))
        add(10, raw, "RAF at ISO 6,400", false, iso: 6_400, format: "RAF")
        add(10, jpeg, "ISO 6,400", false, iso: 6_400)
        add(10, jpeg, "Noise", false, finish([\.luminance: 10]))
        add(10, raw, "Noise only in a snapshot", true, snapshot: true, finish([\.luminance: 10]))
        add(10, raw, "Saturation and Noise", true) {
            $0.saturation = 1.4
            $0.finishing = FinishingEdits()
            $0.finishing?.luminance = 50
        }
        // 0.17.0. Only the current picture counts. Mask coverage can be unknown offline.
        add(11, both, "no edits", false)
        add(11, both, "raised Shadows", true, basic(\.shadows, 1))
        add(11, both, "lowered Shadows", false, basic(\.shadows, -20))
        add(11, both, "Shadows only in a snapshot", false, snapshot: true, basic(\.shadows, 40))
        add(11, both, "mask Shadows", true, mask(#""shadows":20"#))
        add(11, both, "disabled Shadows", false, mask(#""shadows":20"#, options: #""enabled":false,"#))
        add(11, both, "Shadows at zero Amount", false, mask(#""shadows":20"#, options: #""amount":0,"#))
        for amount in [50, 51] {
            add(11, both, "mask Shadows across zero at \(amount)%", amount > 50) {
                basic(\.shadows, -10)(&$0)
                mask(#""shadows":20"#, options: #""amount":\#(amount),"#)(&$0)
            }
        }
        add(11, both, "outside a darkened mask", true) {
            basic(\.shadows, 10)(&$0)
            mask(#""shadows":-40"#)(&$0)
        }
        add(11, both, "two masks together", true) {
            basic(\.shadows, -30)(&$0)
            let part = #"{"id":"a","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.6]}}}"#
            $0.masks = MaskRecord(json: #"""
            {"version":1,"masks":[
                {"id":"one","edits":{"shadows":20},"components":[\#(part)]},
                {"id":"two","edits":{"shadows":20},"components":[\#(part)]}
            ]}
            """#)
        }
        var lifted = Edits()
        basic(\.shadows, 40)(&lifted)
        let preset = try PresetStore(root: folder).save(name: "Lift", folder: "Light", edits: lifted, groups: [.shadows])
        add(11, both, "Shadows from a preset", true) { preset.apply(to: &$0) }
        // After 0.18.0. ORF colour and green phases, and RW2 missing sites.
        add(12, both, "no edits", false)
        add(12, both, "raised Shadows", false, basic(\.shadows, 20))
        add(12, raw, "no edits in an ORF", true, format: "ORF")
        add(12, raw, "an ORF in Monochrome", true, format: "ORF") { $0.basic = BasicEdits(); $0.basic?.profile = .mono }
        add(12, raw, "no edits in an RW2", true, format: "RW2")
        add(8, raw, "several updates at once", true, basic(\.shadows, 20))
        add(10, jpeg, "Shadows without Saturation", true, basic(\.shadows, 20))
        fields["url"] = folder.appending(path: "offline.DNG").absoluteString
        fields["exif"] = ["iso": 75]
        var dng = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        dng.rendering = Rendering(version: 10)
        fields["url"] = folder.appending(path: "offline.arw").absoluteString
        fields["camera"] = "ILCE-7"
        fields["exif"] = ["iso": 100] // Test the ARW rule on its own, without the missing ISO rule.
        var sony = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        sony.rendering = Rendering(version: 10)
        var sharpened = sony.copyVersion()
        finish([\.luminance: 30, \.sharpen: 25])(&sharpened.edits)
        let offline = folder.appending(path: "Offline.flowstate")
        try Project.open(offline, cache: folder, create: true, rendering: 10).save([sony, sharpened, dng])
        let db = try Project.open(offline, cache: folder)
        _ = try db.loadUpdated()
        try expect(db.upgrade?.slots == [0, 1, 2] && db.upgrade?.count == 3,
                   "After update lists each offline ARW and the untouched ISO 75 DNG once")
        for version in 1..<Rendering.current {
            for kind in both where !examples.contains(where: { $0.version == version && $0.raw == kind }) {
                throw Failure("Decide which \(kind ? "RAW photos" : "JPEGs") version \(version + 1) changes. Add them to Rendering.updates and an example here.")
            }
        }

        // Keep checking which RAW edits changed before v9 listed every Bayer photo.
        for target in [8, Rendering.current] {
            let examples = examples.filter { ($0.version < 8) == (target == 8) }
            let photos = examples.enumerated().map { index, example in
                var photo = example.format.flatMap { rawFormats[$0] } ?? (example.raw ? camera : finished)
                if let iso = example.iso { photo.exif = CameraSettings(serial: nil, focalLength: nil, aperture: nil, iso: iso, shutter: nil) }
                photo.virtualCopy = "\(index)"
                photo.edits = Edits()
                example.change(&photo.edits)
                if example.snapshot {
                    photo.snapshots = [.init(name: example.name, edits: photo.edits)]
                    photo.edits = Edits()
                }
                return photo
            }
            let file = folder.appending(path: "Listed-\(target).flowstate")
            try Project.open(file, cache: folder, create: true).save(photos)
            for (index, example) in examples.enumerated() {
                let profile = example.profile.map { ", record=json_set(record,'$.edits.basic.profile','\($0)')" } ?? ""
                try run(file, "UPDATE photos SET rendering='{\"version\":\(example.version)}'\(profile) WHERE json_extract(record,'$.virtualCopy')='\(index)'")
            }
            let db = try Project.open(file, cache: folder, rendering: target), updated = try db.loadUpdated()
            guard updated.map(\.virtualCopy) == photos.map(\.virtualCopy), let slots = db.upgrade?.slots else { throw Failure("Not updated") }
            let wrong = examples.enumerated().filter { slots.contains($0) != $1.listed }.map {
                "\n  \($1.raw ? "RAW" : "JPEG") from version \($1.version) with \($1.name) is \($1.listed ? "missing" : "listed")"
            }
            try expect(slots.count == examples.count(where: \.listed), "After update counts each affected photo once")
            try expect(wrong.isEmpty, "After update lists the photos whose picture changes, from every version\(wrong.joined())")
        }
    }

    // Stands in for the next two updates. Every picture is saved by the app itself, and then the drive is lost.
    private static func laterVersionChecks(_ root: URL) async throws {
        // These took 103 of the 111 s of all rendering checks, on one core. Each photo has a folder and engines of its own, so two
        // halves run at once.
        async let second = laterVersionProblems(root, half: 1)
        let problems = try await laterVersionProblems(root, half: 0) + second
        try expect(problems.isEmpty, "after an update, every photo whose drive is away keeps its picture\(problems.map { "\n  " + $0 }.joined())")
    }

    private static func laterVersionProblems(_ root: URL, half: Int) async throws -> [String] {
        enum Saved { case added, grid, loupe }
        let files = FileManager.default
        func drawn(_ image: CGImage) throws -> [UInt8] {
            let context = CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 192,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            guard let context, let data = context.data else { throw Failure("No canvas") }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 48, height: 48))
            return [UInt8](UnsafeRawBufferPointer(start: data, count: 48 * 192))
        }
        func apart(_ a: [UInt8], _ b: [UInt8]) -> Double { zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(48 * 48 * 3) }
        var toned = Edits(), cropped = Edits(), turned = Edits()
        toned.exposure = 0.5
        toned.contrast = 1.3
        turned.turns = 1
        cropped.framing = CropFraming(rect: [0.1, 0.05, 0.5, 0.9], angle: 7)
        cropped.finishing = FinishingEdits()
        cropped.finishing?.vertical = 20
        let kinds: [(name: String, saved: Saved, changes: [Edits], late: Bool)] = [
            ("a camera thumbnail", .added, [Edits()], false), ("an unedited photo in Grid", .grid, [Edits()], false),
            ("an unedited photo", .loupe, [Edits()], false), ("an edited photo in Grid", .grid, [toned], false),
            ("an edited photo", .loupe, [toned], false), ("a turned photo in Grid", .grid, [turned], false),
            ("a turned photo", .loupe, [turned], false), ("a cropped photo in Grid", .grid, [cropped], false),
            ("a cropped photo", .loupe, [cropped], false), ("a virtual copy", .loupe, [toned, turned], false),
            ("a photo edited while away", .loupe, [toned, turned], true),
            ("a brushed photo", .loupe, [toned], false)
        ]
        var problems = [String](), count = 0
        for name in ["later.dng", "later.jpg"] {
            // The only brushed photos with a saved picture are the ones that aren't RAW.
            for kind in kinds where name.hasSuffix("jpg") || kind.name != "a brushed photo" {
                // In pairs, since every other one is saved in Loupe, which takes longer.
                count += 1
                guard count / 2 % 2 == half else { continue }
                let folder = root.appending(path: UUID().uuidString), drive = folder.appending(path: "Drive")
                try files.createDirectory(at: drive, withIntermediateDirectories: true)
                defer { try? files.removeItem(at: folder) }
                let source = drive.appending(path: name), file = folder.appending(path: "Later.flowstate")
                if name.hasSuffix("dng") { try noisyDNG.write(to: source) } else { try fixture(at: source, stripes: true) }
                let library = try Project.open(file, cache: folder, create: true), previews = library.previews
                let app = Imaging(previews: previews, alone: { true })
                let batch = try await ImportBatch(engine: app, destination: nil, photographer: "", library: [])
                guard let listed = try await batch.list([source]).first else { throw Failure("Add lists no photo") }
                let added = try await app.reference(listed)
                await app.finishAdding()
                var photos = kind.changes.enumerated().map { index, change in
                    var photo = index == 0 ? added : added.copyVersion()
                    let noise = photo.initialEdits.finishing
                    photo.edits = change
                    if let noise {
                        photo.edits.finishing = change.finishing ?? FinishingEdits()
                        photo.edits.finishing?.chroma = noise.chroma
                    }
                    return photo
                }
                if kind.name == "a brushed photo" {
                    try library.save(photos)
                    let brush = try await app.brush(photos[0], target: .new)
                    try brush.down(BrushTip(radius: 0.2, feather: 0.5, flow: 1))
                    try brush.input(CGPoint(x: 30, y: 30), in: CGSize(width: 90, height: 60))
                    photos[0] = try brush.lift(in: library)
                    let exposure = MaskSlider.all.first { $0.name == "Exposure" }!
                    photos[0].edits.masks = try MaskSet.apply(.slide(mask: 0, slider: exposure.id, 2), to: photos[0].edits.masks).record
                }
                if kind.saved != .added {
                    for photo in photos {
                        var photo = photo
                        if kind.late { photo.edits = photo.initialEdits }
                        _ = try await app.prepareEngine(photo)
                        _ = try await app.thumbnail(photo)
                        if kind.saved == .loupe {
                            _ = try await app.load(photo, edge: 2048)
                            try await app.saveLoupe(photo)
                            try await app.renewThumbnail(photo)
                        }
                    }
                }
                try library.save(photos)
                // Compare the same finished Grid files on both sides of the update.
                await app.tilesSaved()
                try files.moveItem(at: drive, to: folder.appending(path: "Unplugged"))
                func shown() async -> [Imaging.Preview?] {
                    let viewer = Imaging(previews: previews, alone: { true })
                    var pictures = [Imaging.Preview?]()
                    for photo in photos {
                        pictures.append(try? await viewer.thumbnail(photo))
                        pictures.append(try? await viewer.load(photo, edge: 2048))
                    }
                    return pictures
                }
                let before = await shown()
                for version in [nextVersion, nextVersion + 1] {
                    photos = try Project.open(file, cache: folder, rendering: version).loadUpdated()
                    guard photos.allSatisfy({ $0.renderingVersion == version }) else { throw Failure("Not updated") }
                    for (index, pair) in zip(before, await shown()).enumerated() {
                        let photo = photos[index / 2], place = "\(kind.name)\(index > 1 ? " (copy)" : "") of \(name) \(index % 2 == 0 ? "in Grid" : "in Loupe") after update \(version - Rendering.current)"
                        guard let old = pair.0?.image else { problems.append(place + " was missing before"); continue }
                        guard let new = pair.1?.image else { problems.append(place + " is missing"); continue }
                        let size = photo.shownSize, ratio = Double(new.width) / Double(new.height) * size.height / size.width
                        if abs(ratio - 1) > 0.02 { problems.append(place + " has another shape") }
                        else if try apart(drawn(old), drawn(new)) > 1 { problems.append(place + " looks different") }
                    }
                }
            }
        }
        return problems
    }

    private static func thirdVersionChecks(_ folder: URL) async throws {
        let file = folder.appending(path: "Third.flowstate")
        let source = folder.appending(path: "third.jpg")
        try fixture(at: source, stripes: true)
        let db = try Project.open(file, cache: folder, create: true, rendering: 8)
        let viewer = Imaging(previews: db.previews)
        let photo = try await viewer.ingest(source)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] ?? [:]
        fields["url"] = folder.appending(path: "third.dng").absoluteString
        fields["rendering"] = ["version": 3]
        let raw = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        var copies = [raw]
        for field in [\BasicEdits.highlights, \.shadows, \.whites, \.blacks] {
            var copy = raw.copyVersion()
            copy.edits.basic = BasicEdits()
            copy.edits.basic?[keyPath: field] = -20
            copies.append(copy)
        }
        var grain = raw.copyVersion(), other = raw.copyVersion()
        grain.edits.finishing = FinishingEdits()
        grain.edits.finishing?.grain = 30
        other.edits.exposure = 1
        other.edits.finishing = FinishingEdits()
        other.edits.finishing?.size = 50
        other.edits.finishing?.chroma = 25
        // A framed crop now follows Transform. Either one alone looks the same, and so does a crop to a ratio.
        var square = raw.copyVersion(), turned = raw.copyVersion(), leaning = raw.copyVersion()
        square.edits.crop = .square
        square.edits.finishing = FinishingEdits()
        square.edits.finishing?.vertical = 40
        turned.edits.framing = CropFraming(rect: [0.2, 0.1, 0.7, 0.8], angle: 7)
        leaning.edits.finishing = square.edits.finishing
        var both = turned.copyVersion()
        both.edits.finishing = FinishingEdits()
        both.edits.finishing?.scale = 110
        // A project last opened in 0.6.0 can have either sign of mask Exposure.
        fields["rendering"] = ["version": 5]
        let fifth = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        let masks = [(-1, true), (1, true), (0, true), (-1, false)].map { exposure, enabled in
            var copy = fifth.copyVersion()
            copy.edits.masks = MaskRecord(json: #"""
            {"version":1,"masks":[{"id":"sky","enabled":\#(enabled),"edits":{"exposure":\#(exposure)},
            "components":[{"id":"a","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.6]}}}]}]}
            """#)
            return copy
        }
        try db.save(copies + [grain, other, square, turned, leaning, both] + masks)
        let moved = try db.loadUpdated()
        try expect(db.upgrade?.slots == Set(Array(1...6) + [10, 11, 12]) && db.upgrade?.changedRAW[raw.displayCamera] == 9,
                   "review changed RAW tones, grain, colour noise, crops with Transform and active masks raising or lowering Exposure")
        let manager = FileManager.default
        guard let saved = viewer.engineProxy(raw) else { throw Failure("Missing RAW preview name") }
        try manager.copyItem(at: source, to: saved)
        for item in [moved[0], moved[6]] {
            let original = try await viewer.load(item, edge: 640)
            try expect(original.outdated && original.image.width == 640 && viewer.cachedPreview(item, edge: 640) == nil,
                       "a disconnected version 3 RAW keeps its import thumbnail without caching it as current")
        }
        try manager.removeItem(at: saved)
        // Paste may change a copy before the first audit finds its original offline.
        for (old, updated) in [(raw, moved[0]), (other, moved[6])] {
            let picture = PreviewKey.picture(edits: try PreviewKey.json(old.edits), defaults: try PreviewKey.json(PreviewKey.defaults))
            let finished = db.previews.appending(path: previewFile(old, picture))
            try manager.copyItem(at: source, to: finished)
            let offline = Imaging(previews: db.previews)
            for exposure in [0.0, 2.0] {
                var target = updated
                target.edits = Edits()
                target.edits.exposure = exposure
                let last = try await offline.load(target, edge: 2048)
                try expect(last.outdated && last.image.width > 0, "offline preview after Paste from \(old.edits.exposure) to \(exposure)")
            }
            try manager.removeItem(at: finished)
        }
    }

    private static func upgradeChecks(_ folder: URL) async throws {
        let manager = FileManager.default
        let source = folder.appending(path: "versions.jpg")
        try fixture(at: source, stripes: false)
        var photos = edited(try await Imaging(previews: folder).ingest(source))
        var finish = FinishingEdits()
        finish.grain = 40
        photos[1].edits.finishing = finish
        try manager.removeItem(at: source)
        for version in [2, 3] {
            let name = "Offline-\(version)"
            let file = folder.appending(path: name + ".flowstate")
            try Project.open(file, cache: folder, create: true).save(photos)
            try run(file, """
                DROP TABLE exports;
                DROP TABLE export_values;
                DROP TABLE brush_nodes;
                VACUUM; -- remove sqlite_sequence, absent in the old catalogue
                UPDATE photos SET rendering='{"version":\(version)}', record=json_remove(record,'$.picture','$.edits.finishing.grainType');
                """)
            // The process exits after publishing the backup, before loadUpdated.
            _ = try Project.open(file, cache: folder)
            // An edit made in the older app before retrying needs a fresh backup.
            if version == 3 { try run(file, "UPDATE photos SET record=json_set(record,'$.rating',5)") }
            let original = try storedPhotos(file)
            let opened = try Project.open(file, cache: folder)
            let updated = try opened.loadUpdated()
            let reopened = try Project.open(file, cache: folder).loadUpdated()
            let backups = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(name + " before ") }
            guard backups.count == (version == 3 ? 2 : 1), let backup = opened.upgrade?.backup else {
                throw Failure("Missing or redundant backup for \(name)")
            }
            try expect(try storedPhotos(backup) == original,
                       "the backup used for v\(version) still matches the photos at the start of the update")
            let prior = try text(backup, "SELECT count(*) FROM photos WHERE json_extract(rendering,'$.version')=\(version)")
            try expect(prior == "2" && updated.map(\.id) == photos.map(\.id) && reopened.map(\.edits) == photos.map(\.edits) &&
                       reopened.allSatisfy { $0.renderingVersion == Rendering.current && $0.rendering?.earlier?.version == version },
                       "v\(version) preserves the offline original and its virtual copy through backup, upgrade and reopen")
            try run(file, "UPDATE catalogue_metadata SET record='{' WHERE key='update_notice'")
            let damaged = try Project.open(file, cache: folder)
            try expect(try damaged.loadUpdated().map(\.edits) == updated.map(\.edits) && damaged.upgrade == nil,
                       "A damaged update notice leaves the edited photos available")
        }
    }

    private static func treatmentChecks(_ folder: URL) async throws {
        let file = folder.appending(path: "Treatments.flowstate")
        let source = folder.appending(path: "chart.jpg")
        try fixture(at: source, stripes: false)
        let photo = try await Imaging(previews: folder).ingest(source)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any] ?? [:]
        fields["url"] = folder.appending(path: "offline.dng").absoluteString
        var raw = try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
        raw.edits.basic = BasicEdits()
        raw.edits.warmth = -1200
        raw.edits.tint = 27
        raw.edits.white = WhiteBalance(9100, -10)
        let names = ["Standard", "Vivid", "Soft", "Monochrome", "Adobe Color", "Adobe Monochrome"]
        let copies = names.map { name in
            var copy = raw
            copy.virtualCopy = name
            return copy
        }
        try Project.open(file, cache: folder, create: true).save(copies)
        try run(file, #"UPDATE photos SET rendering='{"version":2}', record=json_set(record,'$.edits.basic.profile',json_extract(record,'$.virtualCopy'))"#)
        let project = try Project.open(file, cache: folder, rendering: 3)
        let moved = try project.loadUpdated()
        try expect(project.upgrade?.slots == Set(moved.indices), "the update identifies the affected copies")
        try project.dismissUpgrade()
        let reopened = try project.loadUpdated()
        try expect(project.upgrade == nil && reopened.count == moved.count, "reopening does not upgrade twice")
        try expect(moved.count == names.count && moved.allSatisfy {
            let adobe = $0.virtualCopy?.hasPrefix("Adobe") == true
            var connected = $0
            connected.resolveBalance(WhiteBalance(4200, -6))
            return $0.pendingBalance == !adobe &&
                connected.edits.white == (adobe ? raw.edits.white : WhiteBalance(3000, 21)) &&
                connected.edits.warmth == 0 && connected.edits.tint == nil &&
                $0.rendering?.earlier?.profile == $0.virtualCopy && $0.rendering?.earlier?.edits.white == raw.edits.white
        }, "the original RAW treatment decides which white balance survives the update")
        var tintOnly = reopened[0]
        tintOnly.edits.warmth = 0
        tintOnly.resolveBalance(WhiteBalance(3200, 4))
        try expect(tintOnly.edits.white == WhiteBalance(3200, 31), "tint alone keeps the capture temperature")
        let preview = project.previews.appending(path: "\(raw.digest)-v2.old.none.edge-1.jpg")
        try FileManager.default.copyItem(at: source, to: preview)
        _ = try Project.open(file, cache: folder).loadUpdated()
        let current = try Project.open(file, cache: folder).load()
        try expect(zip(reopened, current).allSatisfy { before, after in
            after.rendering?.history?.last == before.rendering?.earlier &&
            after.rendering?.earlier?.edits == before.edits && after.rendering?.earlier?.profile == nil
        }, "the second update keeps both treatments without reusing the first profile")
        let offline = try await Imaging(previews: project.previews).load(current[0], edge: 640)
        try expect(offline.outdated && offline.image.width > 0, "an offline RAW can still show its earlier import")
        let key = PreviewKey(digest: raw.digest, version: 3, decoder: "raw", picture: "asshot")
        let colour = "\(raw.digest)-v2.zig.adobecolor_abc.asshot.jpg"
        let mono = "\(raw.digest)-v2.zig.adobemonochrome_xyz.asshot.jpg"
        try expect(key.version(ofOlder: colour, profile: names[4]) == 2 && key.version(ofOlder: mono, profile: names[4]) == nil &&
                   key.version(ofOlder: mono, profile: names[5]) == 2 && key.version(ofOlder: colour, profile: names[5]) == nil,
                   "offline copies with the same white balance keep their own profile")
        let copiesOnDisk = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard let backup = copiesOnDisk.first(where: { $0.lastPathComponent.hasPrefix("Treatments before v3 ") }) else {
            throw Failure("Missing backup before the treatment update")
        }
        let saved = try Project.open(backup, cache: folder, rendering: 2).load()
        try expect(saved.count == names.count && saved.allSatisfy { $0.renderingVersion == 2 && $0.edits.warmth == -1200 },
                   "the backup keeps the earlier catalogue readable")
        do {
            _ = try Project.open(file, cache: folder, rendering: 2)
            throw Failure("Version 2 opened the updated catalogue")
        } catch let error as Failure where error.localizedDescription == "Made with a newer version of flowstate. Update to open it." {}
    }

    private static func recordChecks(_ folder: URL) async throws {
        let file = folder.appending(path: "Records.flowstate")
        let source = folder.appending(path: "records.jpg")
        try fixture(at: source, stripes: false)
        let engine = Imaging(previews: folder)
        var photo = try await engine.ingest(source)
        photo.edits.basic = BasicEdits()
        photo.edits.basic?.shadows = 18
        photo.edits.tint = 7
        photo.edits.masks = MaskRecord(json: #"{"version":1,"masks":[]}"#)
        try Project.open(file, cache: folder, create: true).save([photo])
        try run(file, "UPDATE photos SET record=json_set(record,'$.future',42,'$.edits.basic.future',17)")
        photo.edits = Edits()
        try Project.open(file, cache: folder).save([photo])
        let values = try text(file, """
            SELECT json_array(json_extract(record,'$.future'),json_extract(record,'$.edits.basic.future'),
                              json_extract(record,'$.edits.basic.shadows'),json_extract(record,'$.edits.tint'),
                              json_extract(record,'$.edits.masks')) FROM photos
            """)
        try expect(values == "[42,17,0,null,null]", "reset clears known fields and retains unknown controls")

        let saved = SavedFilter(name: "Saved")
        try Project.open(file, cache: folder).saveFilters([saved])
        try run(file, "UPDATE saved_filters SET record=json_set(record,'$[0].metadata.future',19)")
        try Project.open(file, cache: folder).saveFilters([SavedFilter(name: "Another"), saved])
        try expect(try text(file, "SELECT json_extract(record,'$[1].metadata.future') FROM saved_filters") == "19",
                   "adding another smart collection preserves unknown filter options")

        try run(file, "DROP TABLE saved_filters; UPDATE photos SET path='wrong'")
        let before = try Data(contentsOf: file)
        do {
            _ = try Project.open(file, cache: folder).loadUpdated()
            throw Failure("Opened a photo under another key")
        } catch let error as Failure where error.errorDescription == "A photo does not match its project entry." {}
        try expect(try Data(contentsOf: file) == before, "failed open rolls back schema changes")
    }

    // Version 1 projects hold edited JPEG and RAW photos, some with the original away.
    @MainActor private static func secondVersionChecks(_ folder: URL) async throws {
        let manager = FileManager.default, cache = folder.appending(path: "Second")
        let file = folder.appending(path: "Second.flowstate")
        let library = try Project.open(file, cache: cache, create: true, rendering: 1)
        let engine = Imaging(previews: library.previews)
        var photos = [Photo]()
        for (index, name) in ["here.jpg", "here2.jpg", "away.jpg", "away2.jpg"].enumerated() {
            let url = folder.appending(path: "second-" + name)
            try fixture(at: url, stripes: index == 0)
            // Another byte at the end gives each file its own hash and preview.
            try (Data(contentsOf: url) + Data([UInt8(index)])).write(to: url)
            var photo = try await engine.ingest(url)
            photo.edits = edited(photo)[index % 2].edits
            photo.edits.basic = BasicEdits()
            photo.edits.basic?.highlights = -30
            photo.rating = index + 1
            photo.albums = ["Set"]
            photos.append(photo)
        }
        try library.save(photos)
        // As a version 1 build leaves them: its number beside each record, and its preview names.
        try run(file, #"UPDATE photos SET rendering='{"version":1}'"#)
        let first = try library.load()
        for (now, before) in zip(photos, first) {
            try manager.moveItem(at: library.previews.appending(path: previewFile(now, "1")),
                                 to: library.previews.appending(path: previewFile(before, "1")))
        }
        for photo in first[2...] { try manager.removeItem(at: photo.url) }
        let before = try storedPhotos(file)

        let copy = folder.appending(path: "SecondCopy.flowstate")
        try manager.copyItem(at: file, to: copy)
        let opened = try Project.open(copy, cache: cache, rendering: 2), moved = try opened.loadUpdated()
        try expect(before.count == 4 && storedPhotos(copy) == before && storedPhotos(file) == before, "the second version changes no record")
        try expect(moved.map(\.id) == first.map(\.id) && moved.map(\.edits) == photos.map(\.edits) && moved.map(\.rating) == [1, 2, 3, 4] &&
                   moved.allSatisfy { $0.renderingVersion == 2 && $0.albums == ["Set"] } &&
                   moved.map(\.rendering?.earlier?.version) == [1, 1, 1, 1] &&
                   moved.map(\.rendering?.earlier?.edits) == photos.map(\.edits),
                   "edited JPEG and offline photos move to the second version with their edits")
        let next = Imaging(previews: opened.previews)
        for (index, photo) in moved.enumerated() {
            for edge in [640, 2048] {
                let shown = try await next.load(photo, edge: edge)
                try expect(shown.outdated == (index > 1), "\(photo.name) shows \(index > 1 ? "its older preview, marked" : "a new preview") at \(edge)")
            }
        }
    }

    // A project exactly as builds before versions wrote it: two columns and no
    // version in the record.
    @MainActor private static func existingProjectChecks(_ folder: URL) async throws {
        let cache = folder.appending(path: "Existing")
        let source = folder.appending(path: "existing.jpg")
        try fixture(at: source, stripes: true)
        let file = folder.appending(path: "Existing.flowstate")
        let digest = "example"
        func record(_ edits: String, _ copy: String = "") -> String {
            """
            {"url":"\(source.absoluteString)","digest":"\(digest)","width":768,"height":512,"camera":"RICOH GR III",\
            "lens":"","capture":"","settings":"","tags":[],"focus":1,"correctable":false,"requiresLensWarp":false,\(copy)\
            "flag":"pick","rating":3,"photographer":"","albums":["Set"],"edits":{\(edits),\
            "centerX":0.5,"centerY":0.5,"lens":true}}
            """
        }
        let master = record(#""exposure":0.8,"contrast":1,"saturation":1,"warmth":0,"crop":"1:1","turns":0"#)
        let proof = record(#""exposure":-0.4,"contrast":1.1,"saturation":0.9,"warmth":250,"crop":"Original","turns":1"#,
                           #""virtualCopy":"proof","#)
        let copyID = "version:5:proof:\(source.path)"
        try run(file, """
            PRAGMA application_id=1397183054;
            CREATE TABLE photos(path TEXT PRIMARY KEY, record TEXT NOT NULL);
            INSERT INTO photos VALUES('\(source.path)','\(master)'),('\(copyID)','\(proof)');
            """)

        let copy = folder.appending(path: "Moved.flowstate")
        try FileManager.default.copyItem(at: file, to: copy)
        let library = try Project.open(file, cache: cache)
        let written = try library.load()
        try expect(written.map(\.id.value) == [source.path, copyID] && written.allSatisfy { $0.renderingVersion == 1 && $0.rendering == nil },
                   "photos and virtual copies in an existing catalogue have the first version")
        let photos = try library.loadUpdated()
        try expect(photos.map(\.renderingVersion) == [Rendering.current, Rendering.current] && photos.map(\.edits) == written.map(\.edits) &&
                   photos.map(\.rendering?.earlier?.edits) == written.map(\.edits), "opening it moves both and keeps their edits")
        let stored = "SELECT group_concat(record || rendering, '|') FROM (SELECT * FROM photos ORDER BY rowid)"
        let once = try text(file, stored)
        _ = try Project.open(file, cache: cache).loadUpdated()
        try expect(try text(file, stored) == once, "opening it again rewrites no photo")

    }

    private static func edited(_ photo: Photo) -> [Photo] {
        var master = photo, proof = photo
        master.edits.exposure = 0.8
        master.edits.crop = .square
        proof.virtualCopy = "proof"
        proof.edits.exposure = -0.4
        proof.edits.contrast = 1.1
        proof.edits.saturation = 0.9
        proof.edits.warmth = 250
        proof.edits.turns = 1
        return [master, proof]
    }

    @MainActor private static func switchChecks(_ folder: URL) async throws {
        let manager = FileManager.default
        let file = folder.appending(path: "Switch.flowstate")
        let source = folder.appending(path: "switch.jpg"), away = folder.appending(path: "switch-away.jpg")
        try fixture(at: source, stripes: true)
        let cache = folder.appending(path: "Switch")
        let library = try Project.open(file, cache: cache, create: true)
        let engine = Imaging(previews: library.previews)
        let photos = edited(try await engine.ingest(source))
        try expect(photos[0].rendering?.version == Rendering.current, "import records the current version")
        try library.save(photos)
        let shown = try await engine.preview(photos[0], edge: 2048)
        try await engine.keepPreview(photos[0])

        let stored = "SELECT group_concat(record || ifnull(rendering, ''), '|') FROM photos"
        let before = try text(file, stored)
        try run(file, """
            DROP TABLE exports;
            DROP TABLE export_values;
            CREATE TRIGGER fail BEFORE UPDATE ON photos WHEN NEW.path LIKE 'version:%'
            BEGIN SELECT RAISE(ABORT, 'injected failure'); END
            """)
        do {
            _ = try Project.open(file, cache: cache, rendering: nextVersion).loadUpdated()
            throw Failure("A failed update was ignored")
        } catch let error as Failure where error.localizedDescription.contains("injected failure") {}
        let schema = "SELECT count(*) FROM sqlite_schema WHERE name IN ('exports','export_values')"
        try expect(try text(file, stored) == before && text(file, schema) == "0",
                   "a failed update rolls back the new tables and every photo together")
        try run(file, "DROP TRIGGER fail")

        let moved = try Project.open(file, cache: cache, rendering: nextVersion).loadUpdated()
        for rows in [moved, try Project.open(file, cache: cache, rendering: nextVersion).load()] {
            try expect(rows.map(\.renderingVersion) == [nextVersion, nextVersion] && rows.map(\.edits) == photos.map(\.edits) &&
                       rows.map(\.rendering?.earlier?.version) == [Rendering.current, Rendering.current] &&
                       rows.map(\.rendering?.earlier?.edits) == photos.map(\.edits),
                       "one update moves every photo and keeps the earlier edits")
        }

        // An older build decodes the record without the version and writes it back.
        try run(file, "UPDATE photos SET record=json_set(json_remove(record,'$.rendering'),'$.rating',4,'$.edits.contrast',1.3)")
        let returned = try Project.open(file, cache: cache, rendering: nextVersion).load()
        try expect(returned.map(\.renderingVersion) == [nextVersion, nextVersion] && returned.allSatisfy { $0.rating == 4 && $0.edits.contrast == 1.3 } &&
                   returned.map(\.rendering?.earlier?.edits) == photos.map(\.edits),
                   "a save from an older build keeps the version, old edits and its own changes")
        // The saved format itself, so a renamed field cannot lose old edits.
        try run(file, """
            UPDATE photos SET rendering='{"version":\(nextVersion),"earlier":{"version":1,"edits":{"exposure":0.7,"contrast":1.1,\
            "saturation":0.9,"warmth":250,"tint":12,"crop":"1:1","centerX":0.5,"centerY":0.4,"turns":1,"lens":false}}}'
            """)
        let written = try Project.open(file, cache: cache, rendering: nextVersion).load()[0].rendering?.earlier?.edits
        try expect(written?.exposure == 0.7 && written?.tint == 12 && written?.crop == .square && written?.centerY == 0.4 &&
                   written?.lens == false, "earlier edits read back from a saved catalogue")

        // This build must leave that project alone, even if it cannot decode the
        // photos. Without this table, opening it would write.
        try run(file, "DROP TABLE saved_filters; UPDATE photos SET record=json_set(record,'$.edits.basic','from a later build')")
        do {
            _ = try JSONDecoder().decode(Photo.self, from: Data(text(file, "SELECT record FROM photos").utf8))
            throw Failure("Expected a record this build cannot decode")
        } catch is DecodingError {}
        let bytes = try Data(contentsOf: file)
        let backup = folder.appending(path: "Refused.flowstate")
        let refused: [(String, () async throws -> Void)] = [
            ("project", { _ = try Project.open(file, cache: cache) }),
            ("backup", { try await Project.restore(from: file, to: backup) })
        ]
        for (name, open) in refused {
            do {
                try await open()
                throw Failure("Opened a newer \(name)")
            } catch {
                try expect(error.localizedDescription ==
                           "Made with a newer version of flowstate. Update to open it.",
                           "a newer \(name) is refused, found \(error.localizedDescription)")
            }
        }
        try expect(try Data(contentsOf: file) == bytes &&
                   !manager.fileExists(atPath: backup.path), "and its bytes stay the same")

        // Offline, the next renderer shows the last saved picture.
        try manager.moveItem(at: source, to: away)
        let next = Imaging(previews: library.previews)
        let last = try await next.load(moved[0], edge: 2048)
        try expect(last.outdated && last.image.width == shown.width && close(last.image, shown),
                   "an offline photo keeps its last edited picture after the switch")
        let approximate = try await next.load(moved[1], edge: 640)
        try expect(approximate.outdated, "without one it shows the edits on an older neutral picture, marked")
        try manager.moveItem(at: away, to: source)
        let old = library.previews.appending(path: previewFile(photos[0], "1"))
        let fresh = try await next.load(moved[0], edge: 640)
        try expect(!fresh.outdated && manager.fileExists(atPath: old.path) &&
                   manager.fileExists(atPath: library.previews.appending(path: previewFile(moved[0], "1")).path),
                   "the next renderer draws its own picture and keeps the older one")
    }

    private static func nameChecks() throws {
        var edits = Edits()
        edits.exposure = 0.8
        edits.crop = .square
        var finishing = FinishingEdits(), colour = ColourEdits(), control = ColourControl()
        finishing.grain = 20
        control.hue = 10
        colour.mixer = ["Red": control]
        edits.curves = CurveEdits()
        edits.curves?.shadows = 12
        edits.curves?.composite.place(CurvePoint(0.25, 0.5))
        edits.framing = CropFraming(rect: [0.1, 0, 1, 1], angle: 2)
        (edits.finishing, edits.colour) = (finishing, colour)
        let today = try PreviewKey.json(edits), defaults = try PreviewKey.json(PreviewKey.defaults)
        // A later build adds a setting to every group, always at its default.
        func extended(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(extended) }
            guard var fields = value as? [String: Any] else { return value }
            for (name, field) in fields { fields[name] = extended(field) }
            fields["added"] = 7.5
            return fields
        }
        let name = PreviewKey.picture(edits: today, defaults: defaults)
        try expect(name == PreviewKey.picture(edits: extended(today), defaults: extended(defaults)),
                   "new settings at their defaults keep the names of finished pictures")
        try expect(name == "edits_fb5c709e4c236f4cfebde87c1a7f210c", "finished pictures from this build keep their names, found \(name)")
        edits.colour?.mixer["Red"]?.hue = 11
        try expect(try name != PreviewKey.picture(edits: PreviewKey.json(edits), defaults: defaults), "a changed setting is another picture")
        var turned = Edits()
        turned.framing = CropFraming(rect: [0, 0, 1, 1], angle: 45)
        try expect(try PreviewKey.picture(edits: PreviewKey.json(turned), defaults: defaults) !=
                       PreviewKey.picture(edits: PreviewKey.json(Edits()), defaults: defaults),
                   "a full-frame crop at 45 degrees is not an uncropped picture")
    }

    private static func close(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height else { return false }
        let sum = zip(levels(a), levels(b)).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(sum) < 3 * Double(a.width * a.height * 3)
    }

    private static func levels(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                      bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    static func run(_ file: URL, _ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(String(cString: sqlite3_errmsg(db)))
        }
    }

    // Every record in row order without its version. The order of the keys is not
    // stable between two writes, so sort them before comparing.
    private static func storedPhotos(_ file: URL) throws -> [String] {
        let sql = "SELECT json_group_array(json(json_remove(record, '$.rendering'))) FROM (SELECT * FROM photos ORDER BY rowid)"
        guard let records = try JSONSerialization.jsonObject(with: Data(text(file, sql).utf8)) as? [Any] else { throw Failure("Cannot read the records.") }
        return try records.map { try String(decoding: JSONSerialization.data(withJSONObject: $0, options: .sortedKeys), as: UTF8.self) }
    }

    static func text(_ file: URL, _ sql: String) throws -> String {
        var db: OpaquePointer?, row: OpaquePointer?
        defer { sqlite3_finalize(row); sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_prepare_v2(db, sql, -1, &row, nil) == SQLITE_OK,
              sqlite3_step(row) == SQLITE_ROW, let text = sqlite3_column_text(row, 0) else { throw Failure("Cannot read the catalogue.") }
        return String(cString: text)
    }
}
