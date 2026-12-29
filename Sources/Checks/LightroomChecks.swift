import CryptoKit
import Foundation
@testable import Grain
import GrainZig
import ImageIO

/// Edits written for Lightroom, read back by the same code that reads a Lightroom catalogue.
extension Checks {
    static func lightroomRoundTrips(_ url: URL, photo: Photo) throws {
        try lightroomSettings(url)
        try lightroomCrops(url)
        try lightroomMasks(url, photo: photo)
        try lightroomAtRandom(url, photo: photo)
    }

    private static let sensor = (width: 6000, height: 4000)

    private static func returned(_ edits: Edits, _ url: URL, orientation: Int = 1) throws -> (edits: Edits, notes: LightroomNotes, xmp: XMLDocument) {
        let file = try edits.lightroomSettings(width: sensor.width, height: sensor.height, orientation: orientation)
        let (again, xmp) = try read(file.xmp, url, orientation: orientation)
        return (again, file.notes, xmp)
    }

    private static func read(_ file: Data, _ url: URL, orientation: Int) throws -> (Edits, XMLDocument) {
        let preset = try Preset(url: url, data: file, source: SG_CATALOGUE, width: sensor.width, height: sensor.height, orientation: orientation)
        guard preset.unsupported.isEmpty else { throw Failure("Our own XMP has settings that we can’t read: \(preset.unsupported)") }
        var again = Edits()
        preset.apply(to: &again, raw: true)
        let xmp = try XMLDocument(data: file)
        // Lightroom goes by the look's own flag. Our reader would settle for the look's name.
        let mono = again.basic?.profile == .mono, sent = try fields(xmp)
        guard sent["ConvertToGrayscale"] == [mono ? "True" : "False"], sent["Look/Parameters/ConvertToGrayscale"] == (mono ? ["True"] : nil),
              !sent.keys.contains(where: { $0.hasPrefix("Look") && !mono || $0.contains("Upright") || $0.contains("Perspective") }) else {
            throw Failure("The look is not \(again.basic?.profile.rawValue ?? "Colour"), or Transform is in the file")
        }
        // Our edits keep the user's quarter turns apart from the camera's.
        let quarters = [1: 0, 6: 1, 3: 2, 8: 3]
        guard let shown = try xmp.nodes(forXPath: "//@*[local-name()='Orientation']").first?.stringValue.flatMap(Int.init),
              let turned = quarters[shown], let camera = quarters[orientation] else { throw Failure("Lost the orientation") }
        again.turns = (turned - camera + 4) % 4
        if let masks = again.masks { again.masks = MaskSet.stored(masks, orientation: orientation) }
        return (again, xmp)
    }

    /// What our two descriptions hold, by place. An attribute and an element are the same to XMP.
    private static func fields(_ xmp: XMLDocument) throws -> [String: Set<String>] {
        var found = [String: Set<String>]()
        func walk(_ element: XMLElement, _ path: [String]) {
            let children = (element.children ?? []).compactMap { $0 as? XMLElement }, rdf = element.prefix == "rdf"
            let here = rdf ? path : path + [element.localName ?? ""]
            for item in element.attributes ?? [] where !["rdf", "xml"].contains(item.prefix) {
                found[(here + [item.localName ?? ""]).joined(separator: "/"), default: []].insert(item.stringValue ?? "")
            }
            if children.isEmpty, !here.isEmpty, element.attributes?.isEmpty != false || rdf, let text = element.stringValue, !text.isEmpty {
                found[here.joined(separator: "/"), default: []].insert(text)
            }
            for child in children { walk(child, here) }
        }
        for node in try xmp.nodes(forXPath: "/*/*/*[position()<3]") { walk(node as! XMLElement, []) }
        return found
    }

    /// A name or a kind of value that Lightroom never saved fails here, not in Lightroom.
    private static func lightroomSpelling(_ written: [String: Set<String>]) throws {
        let saved = try LightroomSaved.files.reduce(into: [String: Set<String>]()) { all, file in
            all.merge(try fields(XMLDocument(xmlString: file))) { $0.union($1) }
        }
        let words = ["WhiteBalance", "ToneCurveName2012", "CameraProfile", "Look/Name", "What"]
        func kind(_ name: String, _ value: String) -> String {
            if words.contains(where: name.hasSuffix) { return value }
            if ["true", "false"].contains(value.lowercased()) { return "yes or no" }
            let parts = value.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
            return parts.contains(nil) ? "text" : "\(parts.count) numbers"
        }
        let names = Set(written.keys).subtracting(saved.keys).sorted()
        let values = written.filter { name, values in
            guard let known = saved[name] else { return false }
            return !Set(values.map { kind(name, $0) }).isSubset(of: known.map { kind(name, $0) })
        }.keys.sorted()
        try expect(names.isEmpty && values.isEmpty, "\(written.count - names.count) fields for Lightroom are spelt as Lightroom saves them"
            + (names.isEmpty ? "" : ": not \(names)") + (values.isEmpty ? "" : ": other values in \(values)"))
    }

    /// Every number in the edits by name. What isn't saved counts as its default.
    private static func numbers(_ edits: Edits) throws -> [String: Double] {
        var full = edits
        full.basic = edits.basic ?? BasicEdits()
        full.curves = edits.curves ?? CurveEdits()
        full.finishing = edits.finishing ?? FinishingEdits()
        full.vibrance = edits.vibrance ?? 0
        full.white = edits.white ?? WhiteBalance(0, 0)
        var colour = edits.colour ?? ColourEdits()
        for name in ColourEdits.names {
            colour.mixer[name] = colour.mixer[name] ?? ColourControl()
            colour.setGrayMixer(name, value: colour.grayMixer?[name] ?? 0)
        }
        for zone in ColourEdits.zones { colour.grading[zone] = colour.grading[zone] ?? ColourControl() }
        for name in ColourEdits.primaryNames { colour.primaries[name] = colour.primaries[name] ?? ColourControl() }
        full.colour = colour
        var found = [String: Double]()
        func walk(_ value: Any, _ path: String) {
            if let fields = value as? [String: Any] { for (key, field) in fields { walk(field, path + "." + key) } }
            else if let list = value as? [Any] { for (i, field) in list.enumerated() { walk(field, path + ".\(i)") } }
            else if let number = value as? Double { found[path] = number }
            else { found[path + "=\(value)"] = 1 }
        }
        walk(try JSONSerialization.jsonObject(with: JSONEncoder().encode(full)), "")
        return found
    }

    private typealias Field = (name: String, range: ClosedRange<Double>, step: Double, set: (inout Edits, Double) -> Void)

    private static func lightroomFields() -> [Field] {
        func glow(_ style: UInt32, _ change: (inout sg_glow) -> Void) -> GlowList {
            var list = sg_glow_list()
            list.count = 1
            list.entries.0 = sg_glow(style: style, amount: 40, range: 50, spread: 50, warmth: 0, direction: 0, softness: 50, enabled: true)
            change(&list.entries.0)
            return GlowList(list)
        }
        let whole: ClosedRange<Double> = -100...100, up: ClosedRange<Double> = 0...100
        var fields: [Field] = [
            ("Exposure", -5...5, 0.01, { $0.exposure = $1 }), ("Contrast", whole, 1, { $0.contrast = 1 + $1 / 200 }),
            ("Saturation", whole, 1, { $0.saturation = 1 + $1 / 100 }), ("Vibrance", whole, 1, { $0.vibrance = $1 / 100 }),
            ("Temp", 2000...50000, 1, { $0.white = WhiteBalance($1, $0.white?.tint ?? 10) }),
            ("Tint", -150...150, 1, { $0.white = WhiteBalance($0.white?.temperature ?? 5000, $1) }),
            ("Treatment", 0...1, 1, { if $1 == 1 { $0.basic = $0.basic ?? BasicEdits(); $0.basic?.profile = .mono } }),
            ("Shadow split", 5...30, 1, { $0.curves = $0.curves ?? CurveEdits(); $0.curves?.shadowSplit = $1 }),
            ("Midtone split", 31...65, 1, { $0.curves = $0.curves ?? CurveEdits(); $0.curves?.midtoneSplit = $1 }),
            ("Highlight split", 66...99, 1, { $0.curves = $0.curves ?? CurveEdits(); $0.curves?.highlightSplit = $1 }),
            ("Blending", up, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.blending = $1 }),
            ("Balance", whole, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.balance = $1 }),
            ("Shadow tint", whole, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.shadowTint = $1 }),
            ("Point curves", 1...254, 1, { edits, value in
                var curves = edits.curves ?? CurveEdits()
                for (i, path) in [\CurveEdits.composite, \.red, \.green, \.blue].enumerated() {
                    curves[keyPath: path].place(CurvePoint((100 + Double(i)) / 255, value / 255))
                }
                edits.curves = curves
            }),
        ]
        func add<Part>(_ part: WritableKeyPath<Edits, Part?>, _ blank: Part, _ range: ClosedRange<Double>, step: Double = 1,
                       _ paths: [WritableKeyPath<Part, Double>]) {
            for path in paths {
                fields.append(("\(path)", range, step, { edits, value in
                    var changed = edits[keyPath: part] ?? blank
                    changed[keyPath: path] = value
                    edits[keyPath: part] = changed
                }))
            }
        }
        let finish = FinishingEdits()
        add(\.basic, BasicEdits(), whole, [\.highlights, \.shadows, \.whites, \.blacks, \.texture, \.clarity, \.dehaze])
        add(\.curves, CurveEdits(), whole, [\.shadows, \.darks, \.lights, \.highlights])
        add(\.finishing, finish, whole, [\.distortion, \.lensAmount, \.amount, \.roundness])
        add(\.finishing, finish, 0...150, [\.sharpen])
        add(\.finishing, finish, 0.5...3, step: 0.1, [\.radius])
        add(\.finishing, finish, up, [\.detail, \.masking, \.luminance, \.lumaDetail, \.lumaContrast, \.chroma, \.chromaDetail, \.smoothness,
                                       \.lensMidpoint, \.midpoint, \.feather, \.highlights, \.grain, \.size, \.roughness])
        for name in ColourEdits.names {
            for path in [\ColourControl.hue, \.saturation, \.luminance] {
                fields.append(("\(name) \(path)", whole, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.mixer[name, default: ColourControl()][keyPath: path] = $1 }))
            }
            fields.append(("\(name) B&W", whole, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.setGrayMixer(name, value: $1) }))
        }
        for zone in ColourEdits.zones {
            for (path, range) in [(\ColourControl.hue, 0.0...360.0), (\.saturation, up), (\.luminance, whole)] {
                fields.append(("\(zone) \(path)", range, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.grading[zone, default: ColourControl()][keyPath: path] = $1 }))
            }
        }
        for name in ColourEdits.primaryNames {
            for path in [\ColourControl.hue, \.saturation] {
                fields.append(("\(name) primary \(path)", whole, 1, { $0.colour = $0.colour ?? ColourEdits(); $0.colour?.primaries[name, default: ColourControl()][keyPath: path] = $1 }))
            }
        }
        for style in UInt32(0)..<UInt32(SG_MAX_GLOWS) {
            fields.append(("Glow \(style)", 1...100, 1, { edits, value in edits.glow = glow(style) { $0.amount = Float(value) } }))
        }
        for (path, range) in [(\sg_glow.range, up), (\.spread, up), (\.warmth, whole), (\.direction, -180...180), (\.softness, up)] {
            fields.append(("Glow \(path)", range, 1, { edits, value in edits.glow = glow(UInt32(SG_MAX_GLOWS) - 1) { $0[keyPath: path] = Float(value) } }))
        }

        return fields
    }

    private static func lightroomSettings(_ url: URL) throws {
        let settings = lightroomFields(), finish = FinishingEdits()
        let blank = try numbers(Edits())
        var never = Set(blank.keys)
        func check(_ name: String, _ edits: Edits) throws {
            let sent = try numbers(edits), back = try returned(edits, url)
            let received = try numbers(back.edits)
            for key in Set(sent.keys).union(received.keys) where !(abs((sent[key] ?? .infinity) - (received[key] ?? .infinity)) < 1e-6) {
                throw Failure("\(name) came back from XMP with \(key) \(String(describing: received[key])), not \(String(describing: sent[key]))")
            }
            guard back.notes.left.isEmpty, back.notes.changed.isEmpty else {
                throw Failure("\(name) was reported as different: \(back.notes)")
            }
            never.subtract(sent.filter { blank[$0.key] != $0.value }.keys)
        }
        for place in [0, 0.37, 1] {
            var all = Edits()
            for field in settings {
                let raw = field.range.lowerBound + place * (field.range.upperBound - field.range.lowerBound)
                let value = (raw / field.step).rounded() * field.step
                var one = Edits()
                field.set(&one, value)
                field.set(&all, value)
                try check("\(field.name) \(value)", one)
            }
            try check("Every setting at \(place)", all)
        }
        // A setting added later has to appear here or in the list of what stays behind.
        never = never.filter { key in
            !(key.contains("primaries") && key.hasSuffix("luminance")) && !key.contains(".points.0.") &&
                ![".centerX", ".centerY", ".turns", ".warmth", ".lens", ".crop=Original", ".finishing.grainType=Standard", ".basic.profile=Colour"].contains(key) &&
                !["vertical", "horizontal", "rotation", "aspect", "scale", "offsetX", "offsetY"].map({ ".finishing." + $0 }).contains(key)
        }
        try expect(never.isEmpty, "every Develop setting returns from Lightroom XMP at its ends and between\(never.isEmpty ? "" : ": not tried \(never.sorted())")")

        var edits = Edits()
        edits.finishing = finish
        edits.finishing?.grain = 20
        edits.finishing?.grainType = .coarse
        edits.lens = false
        var list = sg_glow_list()
        list.count = 2
        list.entries.0 = sg_glow(style: 1, amount: 30, range: 50, spread: 50, warmth: 0, direction: 0, softness: 50, enabled: true)
        list.entries.1 = sg_glow(style: 2, amount: 20, range: 50, spread: 50, warmth: 0, direction: 0, softness: 50, enabled: true)
        edits.glow = GlowList(list)
        let notes = try returned(edits, url).notes
        try expect(notes.left == ["Halation glow"] && notes.changed == ["Lens corrections aren’t switched off", "Grain uses the Standard type"],
                   "names what Lightroom has no place for")
        // The last one is Guided.
        let transforms = [\FinishingEdits.vertical, \.horizontal, \.rotation, \.aspect, \.scale, \.offsetX, \.offsetY]
        for i in 0...transforms.count {
            var moved = Edits(), finish = FinishingEdits()
            if i < transforms.count { finish[keyPath: transforms[i]] += 5 } else {
                finish.perspective = Perspective.guided([.init(x: 0.2, y: 0.1, endX: 0.23, endY: 0.9), .init(x: 0.8, y: 0.1, endX: 0.78, endY: 0.9)], aspect: 1.5)
            }
            moved.finishing = finish
            let whole = try returned(moved, url)
            moved.crop = .square
            let cropped = try returned(moved, url)
            let omissions = [0: "Vertical", 1: "Horizontal", 3: "Aspect", 7: "Guides"]
            if let left = omissions[i] {
                guard whole.notes.left == [left], whole.notes.changed.isEmpty, cropped.notes.left == [left],
                      cropped.notes.changed == ["Check the crop, which was made with Transform on"],
                      try numbers(whole.edits) == numbers(Edits()) else { throw Failure("Missing \(left) warning") }
            } else {
                guard whole.notes.left.isEmpty, whole.notes.changed.isEmpty, cropped.notes.left.isEmpty, cropped.notes.changed.isEmpty,
                      whole.edits.framing != nil, cropped.edits.framing != nil else {
                    throw Failure("Transform \(i) lost its crop")
                }
            }
        }
        var steep = Edits(), manual = FinishingEdits()
        steep.framing = CropFraming(rect: [0.38, 0.4, 0.62, 0.6], angle: 44)
        (manual.rotation, manual.scale, manual.offsetX, manual.offsetY) = (-5, 123, 3, -4)
        steep.finishing = manual
        guard try returned(steep, url).notes.left == ["Rotate", "Scale", "X", "Y"] else {
            throw Failure("Missing settings when Straighten and Rotate exceed Lightroom’s range")
        }
        print("PASS Rotate, Scale and offsets travel as a crop and the other controls are named")
    }

    private static func lightroomCrops(_ url: URL) throws {
        var worst = 0.0, count = 0, steep = 0
        for orientation in [1, 3, 6, 8] {
            let sideways = orientation > 4
            for turns in 0..<4 {
                let tall = sideways != (turns % 2 == 1)
                let shown = tall ? CGSize(width: sensor.height, height: sensor.width) : CGSize(width: sensor.width, height: sensor.height)
                func check(_ edits: Edits, _ name: String) throws {
                    let back = try returned(edits, url, orientation: orientation)
                    let a = edits.cropFrame(photo: shown), b = back.edits.cropFrame(photo: shown)
                    guard back.notes.changed.isEmpty, back.edits.turns == turns else { throw Failure("Lost the turn of \(name)") }
                    if back.notes.left == ["Crop"] {
                        // Past this angle the two corners Lightroom stores change sides.
                        guard tan(abs(a.degrees) * .pi / 180) > min(a.size.width / a.size.height, a.size.height / a.size.width) - 0.01 else { throw Failure("Left out \(name)") }
                        steep += 1
                        return
                    }
                    guard back.notes.left.isEmpty else { throw Failure("Left out \(back.notes.left) of \(name)") }
                    let off = [a.centre.x - b.centre.x, a.centre.y - b.centre.y, a.size.width - b.size.width, a.size.height - b.size.height].map(abs).max()!
                    guard abs(a.degrees - b.degrees) < 1e-6 else { throw Failure("Lost the angle of \(name)") }
                    worst = max(worst, off)
                    count += 1
                }
                for ratio in [Crop.original, .square, .portrait, .wide] {
                    for centre in [0, 0.5, 1] {
                        var edits = Edits()
                        (edits.turns, edits.crop, edits.centerX, edits.centerY) = (turns, ratio, centre, centre)
                        try check(edits, "\(ratio) \(orientation) \(turns)")
                    }
                }
                for angle in [-45, -30, -7.3, 0, 0.1, 12, 30, 45] {
                    for rect in [[0.4, 0.42, 0.58, 0.6], [0.42, 0.3, 0.55, 0.65]] {
                        var edits = Edits()
                        edits.turns = turns
                        edits.framing = CropFraming(rect: rect, angle: angle)
                        try check(edits, "\(angle)° \(orientation) \(turns)")
                    }
                }
            }
        }
        try expect(worst <= 1.01 && count > 4 * steep, "\(count) crops return from Lightroom XMP within \(worst) px with rotation and quarter turns, \(steep) too steep to store")
    }

    private static func difference(_ a: MaskRecord, _ b: MaskRecord, mask: Int, photo: Photo, sideways: Bool) throws -> Int {
        func picture(_ record: MaskRecord) throws -> [UInt8] {
            var photo = photo
            photo.edits.masks = record
            guard let image = MaskFrame(photo, sideways: sideways).paint(record, mask: mask, edge: 300, colour: nil) else { throw Failure("No mask") }
            return try codes(image)
        }
        return zip(try picture(a), try picture(b)).map { abs(Int($0) - Int($1)) }.max() ?? 255
    }

    private static func lightroomMasks(_ url: URL, photo: Photo) throws {
        func gradient(_ radial: Bool, _ a: (Double, Double), _ b: (Double, Double), angle: Double = 0, feather: Double = 50) -> String {
            radial ? #"{"radial":{"centre":[\#(a.0),\#(a.1)],"radii":[\#(b.0),\#(b.1)],"angle":\#(angle),"feather":\#(feather / 100)}}"#
                : #"{"linear":{"start":[\#(a.0),\#(a.1)],"end":[\#(b.0),\#(b.1)]}}"#
        }
        func record(_ parts: [(shape: String, combine: String, invert: Bool)], invert: Bool, orientation: Int, edits: String) throws -> MaskRecord {
            let list = parts.enumerated().map { i, part in
                #"{"id":"part\#(i)","combine":"\#(part.combine)","invert":\#(part.invert),"shape":\#(part.shape)}"#
            }.joined(separator: ",")
            return try MaskSet(MaskRecord(json: #"{"version":1,"orientation":\#(orientation),"masks":[{"id":"one","name":"Sky & <sea>","amount":80,"invert":\#(invert),"components":[\#(list)],"edits":{\#(edits)}}]}"#)).record!
        }
        var shapes = [gradient(false, (0.5, 0.1), (0.5, 0.8)), gradient(false, (0.9, 0.3), (0.2, 0.45))]
        for angle in [-170.0, -90, -30, 0, 12, 45, 90, 135] {
            shapes.append(gradient(true, (0.45, 0.55), (0.3, 0.12), angle: angle, feather: 0))
            shapes.append(gradient(true, (0.3, 0.4), (0.02, 0.35), angle: angle, feather: 100))
        }
        for angle in stride(from: -180.0, through: 180, by: 15) { shapes.append(gradient(true, (0.5, 0.5), (0.2, 0.2), angle: angle)) }
        shapes += [44.9999, 45.0001, -135].flatMap { angle in [0.2, 0.20001, 0.2001].map { gradient(true, (0.4, 0.5), (0.2, $0), angle: angle) } }
        let oval = gradient(true, (0.6, 0.5), (0.25, 0.2), angle: 20)
        var worst = 0, count = 0
        for orientation in [1, 3, 6, 8] {
            let size = orientation > 4 ? (sensor.height, sensor.width) : sensor
            func check(_ masks: MaskRecord, exact: Bool = true) throws {
                var edits = Edits()
                edits.masks = masks
                let back = try returned(edits, url, orientation: orientation)
                guard let again = back.edits.masks, back.notes.changed.isEmpty == exact, back.notes.left.isEmpty else { throw Failure("Lost a mask") }
                let was = try MaskSet(masks).items(width: size.0, height: size.1)[0], now = try MaskSet(again).items(width: size.0, height: size.1)[0]
                guard now.name == was.name, now.enabled == was.enabled, !now.locked, abs(now.amount - was.amount) < 1e-4,
                      zip(was.values, now.values).allSatisfy({ abs($0 - $1) < 1e-3 }) else { throw Failure("Lost mask settings: \(was.values) \(now.values)") }
                let off = try difference(masks, again, mask: 0, photo: photo, sideways: orientation > 4)
                if exact { worst = max(worst, off) }
                count += 1
            }
            var combined = Edits()
            var manual = FinishingEdits()
            (manual.rotation, manual.scale, manual.offsetX, manual.offsetY, manual.distortion) = (3.4, 118, -7, 3, 12)
            combined.finishing = manual
            combined.framing = CropFraming(rect: [0.13, 0.17, 0.87, 0.81], angle: -2)
            combined.turns = 1
            combined.repairs = try repairFixture(
                #"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"heal","target":[0.4,0.3],"source":[0.5,0.6],"size":0.02}]}"#)
            let mask = try record([(oval, "add", false)], invert: false, orientation: orientation, edits: #""exposure":1"#)
            combined.masks = mask
            let back = try returned(combined, url, orientation: orientation)
            guard back.notes.left == ["Heal"], back.notes.changed.isEmpty, back.edits.framing != nil,
                  back.edits.turns == 1, back.edits.finishing?.distortion == 12, let again = back.edits.masks,
                  try difference(mask, again, mask: 0, photo: photo, sideways: orientation > 4) <= 1 else {
                throw Failure("Transform lost the gradient or changed what was left out")
            }
            for shape in shapes {
                for invert in [false, true] {
                    let linear = shape.contains("linear")
                    try check(record([(shape, "add", invert)], invert: false, orientation: orientation, edits: #""exposure":-4,"highlights":-100,"noise":100"#))
                    try check(record([(shape, "add", invert)], invert: true, orientation: orientation, edits: #""exposure":4,"tint":100,"sharpness":100"#), exact: !linear)
                }
            }
            for combine in ["add", "subtract", "intersect"] {
                for invert in [false, true] {
                    for part in [false, true] {
                        try check(record([(shapes[4], "add", false), (oval, combine, part), (shapes[7], "add", false), (oval, "intersect", part)],
                                         invert: invert, orientation: orientation, edits: #""temperature":37,"clarity":-20,"dehaze":15"#))
                    }
                }
            }
        }
        try expect(worst <= 1, "\(count) masks return from Lightroom XMP within \(worst) of 255 in every orientation, inverted and combined")
    }
}

extension Checks {
    /// A DNG with another app's metadata in it.
    private static func embed(_ xml: String, in original: Data) throws -> Data {
        let xml = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Other"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description rdf:about="Other" xmlns:xap="http://ns.adobe.com/xap/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/" \
            xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" xmlns:tiff="http://ns.adobe.com/tiff/1.0/" \
            xmlns:lr="http://ns.adobe.com/lightroom/1.0/" \(xml)</rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)
        return try original.withUnsafeBytes { bytes in
            try xml.withUnsafeBytes { xml in
                var size = 0
                guard let copy = sg_dng_embed(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, xml.bindMemory(to: UInt8.self).baseAddress, xml.count, 1, &size)
                else { throw Failure("Could not embed metadata") }
                defer { sg_bytes_free(copy, size) }
                return Data(bytes: copy, count: size)
            }
        }
    }

    private static func packet(_ dng: Data) throws -> Data {
        try dng.withUnsafeBytes { bytes in
            var size = 0
            guard let ptr = sg_dng_packet(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size) else { throw Failure("Missing DNG metadata") }
            return Data(bytes: ptr, count: size)
        }
    }

    private static func photo(_ template: Photo, at url: URL, _ bytes: Data, size: (width: Int, height: Int)? = nil) throws -> Photo {
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(template)) as? [String: Any] ?? [:]
        fields["url"] = url.absoluteString
        fields["digest"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        fields["dngDigest"] = Imaging.dngDigest(url, bytes)
        if let size { (fields["width"], fields["height"]) = (size.width, size.height) }
        return try JSONDecoder().decode(Photo.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    /// Everything the format carries, at random and all at once: settings, crop, masks and metadata, in both kinds of copy.
    /// The DNG brings another app's metadata, so what the user cleared has to go and what they never saw has to stay.
    private static func lightroomAtRandom(_ url: URL, photo template: Photo) throws {
        struct Dice: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9e3779b97f4a7c15
                var z = state
                z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
                z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
                return z ^ (z >> 31)
            }
        }
        let settings = lightroomFields(), folder = url.deletingLastPathComponent()
        let blank = folder.appending(path: "blank.dng")
        try syntheticDNG(model: "RICOH GR III", at: blank)
        defer { try? FileManager.default.removeItem(at: blank) }
        let dngBytes = try embed("""
            xap:Rating="2" xap:Label="Red" photoshop:Credit="Theirs" tiff:Artist="Theirs"><dc:creator><rdf:Seq><rdf:li>Theirs</rdf:li></rdf:Seq></dc:creator>\
            <dc:rights><rdf:Alt><rdf:li xml:lang="x-default">Theirs</rdf:li></rdf:Alt></dc:rights><dc:subject><rdf:Bag><rdf:li>Theirs</rdf:li></rdf:Bag></dc:subject>\
            <lr:hierarchicalSubject><rdf:Bag><rdf:li>Theirs</rdf:li></rdf:Bag></lr:hierarchicalSubject>
            """, in: Data(contentsOf: blank))
        // Any bytes do for the other kind, which is copied as it is.
        let otherBytes = try Data(contentsOf: template.url)
        var written = [String: Set<String>]()
        for seed in 1...200 {
            var dice = Dice(state: UInt64(seed))
            func some(_ range: ClosedRange<Double>) -> Double { .random(in: range, using: &dice) }
            func one<T>(_ list: [T]) -> T { list.randomElement(using: &dice)! }
            do {
                let dng = seed % 2 == 0, raw = dng ? dngBytes : otherBytes
                var photo = try photo(template, at: folder.appending(path: dng ? "random.dng" : "random.CR3"), raw, size: sensor)
                for field in settings where Bool.random(using: &dice) {
                    field.set(&photo.edits, (some(field.range) / field.step).rounded() * field.step)
                }
                photo.edits.turns = one([0, 1, 2, 3])
                let left = some(0.2...0.45), top = some(0.2...0.45)
                if Bool.random(using: &dice) {
                    photo.edits.framing = CropFraming(rect: [left, top, some(0.55...0.8), some(0.55...0.8)], angle: (some(-45...45) * 100).rounded() / 100)
                } else { photo.edits.crop = one([.original, .square, .portrait, .wide]) }
                let masks = (0..<one([0, 1, 2, 3])).map { mask in
                    let parts = (0..<one([1, 1, 2, 3])).map { part in
                        let size = some(0.02...0.5), other = one([size, some(0.02...0.5)])
                        let angle = one([some(-180...180), Double(one(Array(-12...12))) * 15])
                        let shape = Bool.random(using: &dice) ? #"{"linear":{"start":[\#(some(0...1)),\#(some(0...1))],"end":[\#(some(0...1)),\#(some(0...1))]}}"#
                            : #"{"radial":{"centre":[\#(some(0...1)),\#(some(0...1))],"radii":[\#(size),\#(other)],"angle":\#(angle),"feather":\#(some(0...1))}}"#
                        return #"{"id":"\#(mask)-\#(part)","combine":"\#(one(["add", "subtract", "intersect"]))","invert":\#(Bool.random(using: &dice)),"shape":\#(shape)}"#
                    }
                    return #"{"id":"\#(mask)","name":"M & \#(mask)","amount":\#(some(0...100).rounded()),"invert":\#(Bool.random(using: &dice)),"components":[\#(parts.joined(separator: ","))],"edits":{"exposure":\#(some(-4...4)),"tint":\#(some(-100...100).rounded())}}"#
                }
                if !masks.isEmpty { photo.edits.masks = try MaskSet(MaskRecord(json: #"{"version":1,"orientation":1,"masks":[\#(masks.joined(separator: ","))]}"#)).record }
                photo.rating = one([0, 1, 5])
                photo.flag = one([.none, .pick, .reject])
                photo.photographer = one(["", "“A&B” <📷>"])
                photo.copyright = one([nil, "", "© Ours"])
                let words = one([nil, "", "one, two & three"])
                if let words { photo.editKeywords(words, replacing: photo.keywords) }
                let shifted = Bool.random(using: &dice)
                if shifted { TimeCorrection.shift(seconds: 90).apply(to: &photo) }

                let copy = try LightroomCopy(photo, data: raw)
                guard !copy.notes.changed.contains(where: { $0.contains("credit") }) else { throw Failure("credit reported as kept") }
                if photo.photographer.isEmpty, photo.copyright != nil, words != nil, copy.raw.range(of: Data("Theirs".utf8)) != nil { throw Failure("cleared text is still in the file") }
                let file = try copy.sidecar ?? packet(copy.raw)
                var (again, xml) = try read(file, url, orientation: 1)
                written.merge(try fields(xml)) { $0.union($1) }
                var sent = photo.edits
                let shown = sent.turns % 2 == 1 ? CGSize(width: sensor.height, height: sensor.width) : CGSize(width: sensor.width, height: sensor.height)
                guard again.turns == sent.turns else { throw Failure("turn") }
                if !copy.notes.left.contains("Crop") {
                    let a = sent.cropFrame(photo: shown), b = again.cropFrame(photo: shown)
                    guard hypot(a.centre.x - b.centre.x, a.centre.y - b.centre.y) < 1.5, hypot(a.size.width - b.size.width, a.size.height - b.size.height) < 1.5,
                          abs(a.degrees - b.degrees) < 1e-3 else { throw Failure("crop \(a) \(b)") }
                }
                if let was = sent.masks {
                    guard let now = again.masks else { throw Failure("masks") }
                    let a = try MaskSet(was).items(width: 300, height: 200), b = try MaskSet(now).items(width: 300, height: 200)
                    guard a.count == b.count else { throw Failure("\(b.count) of \(a.count) masks") }
                    for (i, (a, b)) in zip(a, b).enumerated() {
                        guard !b.locked, a.name == b.name, zip(a.values, b.values).allSatisfy({ abs($0 - $1) < 1e-3 }) else { throw Failure("mask \(i), can't be read: \(b.locked)") }
                        if copy.notes.changed.contains(where: { $0.hasPrefix("The edge of mask “\(a.name)”") }) { continue }
                        let off = try difference(was, now, mask: i, photo: template, sideways: false)
                        guard off <= 2 else { throw Failure("mask \(i) is \(off) of 255 off") }
                    }
                }
                for path in [\Edits.masks] { sent[keyPath: path] = nil; again[keyPath: path] = nil }
                (sent.framing, again.framing, sent.turns, again.turns, sent.crop, again.crop) = (nil, nil, 0, 0, .original, .original)
                (sent.centerX, sent.centerY, again.centerX, again.centerY) = (0.5, 0.5, 0.5, 0.5)
                let a = try numbers(sent), b = try numbers(again)
                for key in Set(a.keys).union(b.keys) where !(abs((a[key] ?? .infinity) - (b[key] ?? .infinity)) < 1e-6) {
                    throw Failure("\(key) \(String(describing: a[key])) \(String(describing: b[key]))")
                }
                func all(_ name: String) throws -> [String] {
                    try xml.nodes(forXPath: "/*/*/*/*[local-name()='\(name)']|/*/*/*/@*[local-name()='\(name)']").compactMap(\.stringValue)
                }
                // Add shows the artist, so an empty credit was cleared. It never shows copyright or keywords.
                let theirs = dng ? ["Theirs"] : [], credit = photo.photographer.isEmpty ? [] : [photo.photographer]
                let expected: [(String, [String])] = [
                    ("Rating", ["\(photo.rating)"]), ("pick", []),
                    ("Credit", credit), ("creator", credit), ("Artist", []),
                    ("rights", photo.copyright.map { $0.isEmpty ? [] : [$0] } ?? theirs),
                    ("subject", words == nil ? theirs : photo.keywords.isEmpty ? [] : [photo.keywords.joined()]),
                    ("hierarchicalSubject", words == nil ? theirs : []), ("Label", dng ? ["Red"] : []),
                    ("DateTimeOriginal", shifted ? [photo.displayCapture.prefix(10).replacingOccurrences(of: ":", with: "-") + "T" + photo.displayCapture.suffix(8)] : [])
                ]
                for (name, values) in expected { guard try all(name) == values else { throw Failure("\(name) is \(try all(name)), not \(values)") } }
            } catch { throw Failure("Edits for Lightroom at random, seed \(seed): \(error.localizedDescription)") }
        }
        try lightroomSpelling(written)
        for (name, bytes) in [("mono.CR3", otherBytes), ("mono.dng", dngBytes)] {
            for mix in [0.0, -60] {
                var photo = try photo(template, at: folder.appending(path: name), bytes, size: sensor)
                photo.edits.basic = BasicEdits()
                photo.edits.basic?.profile = .mono
                photo.edits.colour = ColourEdits()
                photo.edits.colour?.setGrayMixer("Blue", value: mix)
                let copy = try LightroomCopy(photo, data: bytes), sent = try fields(read(copy.sidecar ?? packet(copy.raw), url, orientation: 1).1)
                try expect(sent["Look/Name"] == ["Adobe Monochrome"] && sent["GrayMixerBlue"] == ["\(Int(mix))"],
                           "Monochrome reaches \(name.hasSuffix("dng") ? "a DNG" : "a RAW") with B&W Mix at \(Int(mix))")
            }
        }
        print("PASS 200 random edits return from both kinds of Lightroom copy with their crop, masks and metadata, and what was cleared is gone")
    }

    /// Public photos on the development Mac. A made-up layout once hid that a turned DNG could not be exported at all.
    static func lightroomOriginals(_ engine: Imaging, folder: URL) async throws {
        let names = ["GRIII/pixls51870_200_1.DNG", "GRIII/ct1904_RicohGRIII_F5-6_100.DNG", "Q3/fotopolis_L1000161.DNG"]
        var up = URL(fileURLWithPath: FileManager.default.currentDirectoryPath), found = [URL]()
        while found.isEmpty, up.path != "/" {
            found = names.map { up.appending(path: ".build/samples/" + $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            up.deleteLastPathComponent()
        }
        guard found.count == names.count else { return print("SKIP Lightroom copies of public DNGs · .build/samples is not on this Mac") }
        let out = folder.appending(path: "Turned", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }
        var options = ExportOptions()
        (options.format, options.includeLightroomEdits, options.conflict) = (.raw, true, .number)
        let clockwise = [1, 6, 3, 8]
        func orientation(_ data: Data) throws -> Int {
            guard let image = CGImageSourceCreateWithData(data as CFData, nil),
                  let fields = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] else { throw Failure("Unreadable copy") }
            return fields[kCGImagePropertyOrientation] as? Int ?? 1
        }
        for url in found {
            let before = try Data(contentsOf: url), original = try await engine.ingest(url)
            for turns in 0..<4 {
                var photo = original
                photo.edits.turns = turns
                photo.edits.exposure = 0.5
                if turns > 0 { TimeCorrection.shift(seconds: 90).apply(to: &photo) }
                let report = try await engine.export(engine.prepareExport([photo], catalogue: [photo], folder: out, options: options))[0]
                guard let copy = report.written.first else { throw Failure("\(url.lastPathComponent) turned \(turns) times: \(report.failed) \(report.skipped)") }
                let bytes = try Data(contentsOf: copy), again = try await engine.ingest(copy)
                guard try before == Data(contentsOf: url), let picture = again.dngDigest, (picture == original.dngDigest) == (turns == 0),
                      again.capture == original.capture, again.displayCapture == photo.displayCapture, again.edits.turns == 0,
                      let from = clockwise.firstIndex(of: try orientation(before)), try orientation(bytes) == clockwise[(from + turns) % 4] else {
                    throw Failure("\(url.lastPathComponent) turned \(turns) times came back as \(try orientation(bytes)), \(again.displayCapture)")
                }
                // The same copy with one bit of the picture changed is another picture.
                var damaged = bytes
                damaged[before.count / 2] ^= 1
                guard Imaging.dngDigest(copy, damaged) != picture else { throw Failure("A damaged copy of \(url.lastPathComponent) passes") }
                try FileManager.default.removeItem(at: copy)
            }
        }
        print("PASS \(found.count) public DNGs reach Lightroom at every quarter turn with their corrected time, and a damaged copy shows")
    }

    /// The files as they are exported, through Add: where they are and with Copy.
    static func lightroomThroughAdd(_ jpeg: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default, base = folder.appending(path: "Lightroom Add")
        defer { try? files.removeItem(at: base) }
        func make(_ name: String) throws -> URL {
            let url = base.appending(path: name)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            return url.resolvingSymlinksInPath()
        }
        func add(_ url: URL, copy: URL? = nil) async throws -> Photo {
            let batch = try await ImportBatch(engine: engine, destination: copy, photographer: "", library: [])
            defer { Task { await engine.finishAdding() } }
            guard copy != nil else { return try await engine.reference(try await batch.list([url])[0]) }
            var ready: ImportBatch.Original?
            for file in try await batch.plan([url]).items {
                let result = try await batch.copy(file, second: nil)
                guard result.failures.isEmpty else { throw Failure("\(result.failures)") }
                if !file.sidecar { ready = result.item }
            }
            // The stand-in has a picture to list but no sensor data, so it's added where it now is.
            if let ready, url.pathExtension == "NEF" { return try await add(ready.url) }
            guard let ready, let photo = try await batch.open(ready, publish: { _ in true }) else { throw Failure("Copy added nothing") }
            return photo
        }
        for ext in ["NEF", "dng"] {
            let first = try ext == "dng" ? noisyDNG : Data(contentsOf: jpeg.url), second = first + [0, 0]
            let a = try make("A \(ext)").appending(path: "IMG_0001.\(ext)"), b = try make("B \(ext)").appending(path: "IMG_0001.\(ext)")
            try first.write(to: a)
            try second.write(to: b)
            var photo = try await add(a)
            let other = try await add(b)
            guard photo.displayCapture == photo.capture, !photo.capture.isEmpty else { throw Failure("The original \(ext) has the time “\(photo.capture)” and shows “\(photo.displayCapture)”") }
            TimeCorrection.shift(seconds: 90).apply(to: &photo)
            photo.edits.exposure = 2
            photo.rating = 5
            let out = try make("Out \(ext)")
            func export(_ photo: Photo, edits: Bool, _ conflict: ExportConflict, format: ExportFormat = .raw) async throws -> DeliveryReport {
                var options = ExportOptions()
                (options.format, options.includeLightroomEdits, options.conflict) = (format, edits, conflict)
                return try await engine.export(engine.prepareExport([photo], catalogue: [photo], folder: out, options: options))[0]
            }
            guard let copy = try await export(photo, edits: true, .skip).written.first else { throw Failure("No copy") }
            for back in [try await add(copy), try await add(copy, copy: make("Copied \(ext)"))] {
                guard back.capture == photo.capture, back.displayCapture == photo.displayCapture, back.edits == back.initialEdits, back.rating == 0
                else { throw Failure("Add of a \(ext) took \(back.capture) and \(back.displayCapture), not \(photo.displayCapture)") }
                // Add doesn't take the edits, so another export says that they are left out or replaced.
                let again = try await engine.export(engine.prepareExport([back], catalogue: [back], folder: make("Again \(ext) \(UUID())"), options: {
                    var options = ExportOptions()
                    (options.format, options.includeLightroomEdits) = (.raw, true)
                    return options
                }()))[0]
                guard LightroomNotes.summary(again.lightroom).contains(where: { $0.contains("XMP file next to") || $0.contains("already in the DNG") })
                else { throw Failure("Exporting a copy again hides that its edits are lost") }
            }
            guard ext == "NEF" else {
                // A DNG has its edits inside, so Replace has to ask about them.
                var options = ExportOptions()
                (options.format, options.conflict) = (.raw, .replace)
                func ask() async throws -> DeliveryBatch { try await engine.prepareExport([other], catalogue: [other], folder: out, options: options) }
                let edited = try await ask()
                try first.write(to: copy)
                let plain = try await ask()
                guard edited.replacements == [copy.lastPathComponent], edited.replacedEdits == 1, plain.replacements == edited.replacements, plain.replacedEdits == 0
                else { throw Failure("Replace doesn't say that a DNG holds edits") }
                try embed("""
                    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:HasCrop="False">
                    """, in: first).write(to: copy)
                try expect(try await ask().replacedEdits == 0, "Replace doesn't warn about a DNG that Lightroom left without edits")
                let external = try embed("""
                    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:HasSettings="True" crs:Exposure2012="+1.50">
                    """, in: first)
                try external.write(to: copy)
                let revised = try await ask()
                try expect(revised.replacements == [copy.lastPathComponent] && revised.replacedEdits == 1,
                           "Replace warns about Develop settings saved in a DNG by another editor")
                continue
            }
            // A RAW never lands beside the settings of another photo, whatever the tick says.
            let xmp = out.appending(path: "IMG_0001.xmp"), pair = try [copy, xmp].map { try Data(contentsOf: $0) }
            func untouched() throws -> Bool { try [copy, xmp].map { try Data(contentsOf: $0) } == pair }
            let reason = "IMG_0001.NEF · An XMP file with another photo’s edits already has this name."
            guard try await export(other, edits: false, .replace).skipped == [reason], try untouched() else { throw Failure("A RAW took the place of another beside its XMP file") }
            guard try await export(other, edits: false, .number).written.map(\.lastPathComponent) == ["IMG_0001-2.NEF"], try untouched() else { throw Failure("Number") }
            let both = try await export(other, edits: false, .replace, format: .both)
            guard both.skipped == [reason], try untouched() else { throw Failure("JPEG + RAW: \(both.skipped) \(both.failed)") }
            guard try await export(photo, edits: false, .replace).written == [copy], try untouched() else { throw Failure("A photo can't replace its own copy") }
            // The XMP file can come after the plan, or belong to another app.
            try files.removeItem(at: xmp)
            let batch = try await engine.prepareExport([other], catalogue: [other], folder: out, options: { var o = ExportOptions(); (o.format, o.conflict) = (.raw, .replace); return o }())
            try pair[1].write(to: xmp)
            let late = try await engine.export(batch)[0]
            guard late.written.isEmpty, late.failed == [reason], try untouched() else { throw Failure("A late XMP file: \(late.failed)") }
            try files.removeItem(at: copy)
            guard try await export(other, edits: false, .skip).skipped == [reason], try Data(contentsOf: xmp) == pair[1] else { throw Failure("A stray XMP file") }
            let foreign = Data("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"Other\"/>".utf8)
            try foreign.write(to: xmp)
            for conflict in [ExportConflict.skip, .replace] {
                guard try await export(photo, edits: false, conflict).skipped == ["IMG_0001.NEF · An XMP file from another app already has this name."],
                      try Data(contentsOf: xmp) == foreign, !files.fileExists(atPath: copy.path) else { throw Failure("Another app's XMP file") }
            }
            // Even if someone puts another RAW there by hand, it doesn't get the time.
            try pair[1].write(to: xmp)
            try second.write(to: copy)
            let stray = try await add(copy)
            guard stray.displayCapture == stray.capture, stray.capture == photo.capture else { throw Failure("Another photo took the corrected time") }
        }
        print("PASS exported copies go through Add with their corrected time, and no RAW or time ends up with another photo's XMP file")
    }

    static func lightroomDelivery(_ input: Photo, engine: Imaging, folder: URL) async throws {
        let files = FileManager.default
        let out = folder.appending(path: "Lightroom")
        try files.createDirectory(at: out, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: out) }
        var photo = input
        photo.rating = 4
        photo.flag = .reject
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
        // Settings from before this choice, and with it switched off, are the same bytes.
        var options = ExportOptions()
        let before = try JSONEncoder().encode(options)
        try expect(!String(decoding: before, as: UTF8.self).contains("lightroom") && !JSONDecoder().decode(ExportOptions.self, from: before).includeLightroomEdits,
                   "saved export settings from 0.6 still open")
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
        try expect(try late.skipped.count == 1 && conflict.skipped.count == 1 && !files.fileExists(atPath: copy.path) &&
                   Data(contentsOf: sidecar) == existing, "an existing or late Lightroom sidecar protects the whole pair")
        options.conflict = .number
        let result = try await deliver(photo)
        let numbered = out.appending(path: "sample-2.xmp")
        let doc = try XMLDocument(contentsOf: numbered)
        func value(_ name: String) throws -> String? {
            try doc.nodes(forXPath: "//*[local-name()='\(name)']|//@*[local-name()='\(name)']").first?.stringValue
        }
        try expect(try result.written.map(\.lastPathComponent) == ["sample-2.CR3"] &&
                   LightroomNotes.summary(result.lightroom) == ["Changed · Grain uses the Standard type · sample-2.CR3"] &&
                   Data(contentsOf: result.written[0]) == Data(contentsOf: input.url) && Data(contentsOf: sidecar) == existing &&
                   value("Orientation") == "6" && value("CropLeft") == "0" && value("HasCrop") == "True" && value("Rating") == "4" && value("pick") == nil &&
                   value("Credit") == photo.photographer && value("rights") == photo.copyright &&
                   value("DateTimeOriginal") == "2026-04-20T05:13:39" && value("subject") == photo.keywords.joined(),
                   "numbered Lightroom copy preserves bytes, rotation, crop, rating, credit, keywords and corrected capture")
        let bytes = try Data(contentsOf: result.written[0]), theirs = out.appending(path: "theirs.xmp")
        try Data(String(contentsOf: numbered, encoding: .utf8).replacingOccurrences(of: "xmptk=\"flowstate\"", with: "xmptk=\"Other\"").utf8).write(to: theirs)
        try expect(try LightroomCopy.correctedTime(Self.photo(input, at: result.written[0], bytes), bytes) == photo.displayCapture && photo.displayCapture != photo.capture &&
                   LightroomCopy.correctedTime(Self.photo(input, at: out.appending(path: "theirs.CR3"), bytes), bytes) == nil, "a corrected time returns from our own XMP only")
        // The numbered name for the previous file is longer than the drive allows.
        var longest = ExportOptions()
        longest.conflict = .replace
        let long = String(repeating: "a", count: 250) + ".jpg", source = folder.appending(path: long), taken = out.appending(path: long)
        try files.copyItem(at: input.url, to: source)
        defer { try? files.removeItem(at: source) }
        try existing.write(to: taken)
        let lengthy = try Self.photo(input, at: source, Data(contentsOf: source))
        let stuck = try await engine.export(engine.prepareExport([lengthy], catalogue: [lengthy], folder: out, options: longest))[0]
        try expect(try stuck.written.isEmpty && stuck.failed.count == 1 && stuck.failed[0].contains("too long") && Data(contentsOf: taken) == existing,
                   "a file name that can’t take a number ends its export with a reason and leaves the previous file")
        options.prefix = "renamed"
        let home = photo.url.deletingLastPathComponent()
        let same = try await engine.export(engine.prepareExport([photo], catalogue: [photo], folder: home, options: options))[0]
        options.prefix = ""
        try expect(same.skipped == ["renamed-0001.CR3 · Choose a different folder for Lightroom copies."] && same.written.isEmpty &&
                   !files.fileExists(atPath: home.appending(path: "renamed-0001.xmp").path), "nothing written beside an original")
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
                   ["DateTimeOriginal", "DateCreated", "CreateDate"].allSatisfy { try xml.nodes(forXPath: "//*[local-name()='\($0)']").isEmpty },
                   "DNG has embedded settings, unchanged strips, no added capture time and no external sidecar")

        // Another app's metadata stays in the copy, but its time never turns into a correction. Our own is written afresh.
        let foreign = try embed("""
            xap:Rating="2" xap:Label="Red"><exif:DateTimeOriginal>2001-02-03T04:05:06+09:00</exif:DateTimeOriginal>
            """, in: noisyDNG)
        func copied(_ bytes: Data, corrected: Bool) throws -> (raw: Data, time: String?, times: [String], ratings: Int, abouts: Set<String>, label: Int) {
            var photo = sample
            if corrected { TimeCorrection.shift(seconds: 90).apply(to: &photo) }
            let raw = try LightroomCopy(photo, data: bytes).raw
            let xml = try XMLDocument(data: Self.packet(raw))
            func all(_ name: String) throws -> [String] {
                try xml.nodes(forXPath: "//*[local-name()='\(name)']|//@*[local-name()='\(name)']").compactMap(\.stringValue)
            }
            return try (raw, LightroomCopy.correctedTime(Self.photo(input, at: dng, raw), raw), all("DateTimeOriginal"), all("Rating").count, Set(all("about")), all("Label").count)
        }
        let theirsKept = try copied(foreign, corrected: false), ours = try copied(foreign, corrected: true)
        let reset = try copied(ours.raw, corrected: false)
        try expect(theirsKept.time == nil && theirsKept.times == ["2001-02-03T04:05:06+09:00"] && ours.time == "2026:04:20 05:13:39" && ours.times.count == 1 &&
                   reset.time == nil && reset.times.isEmpty && [theirsKept, ours, reset].allSatisfy { $0.ratings == 1 && $0.abouts == [""] && $0.label == 1 },
                   "a DNG keeps another app’s metadata, whose time is no correction, and a time that was reset goes")

        // A layout with a digest, turned. The copy proves its picture and brings a corrected time back.
        guard let before = Imaging.dngDigest(dng, foreign) else { throw Failure("The GR III fixture has no digest") }
        for turns in 0..<4 {
            for corrected in [false, true] {
                var photo = try Self.photo(input, at: dng, foreign)
                photo.edits.turns = turns
                if corrected { TimeCorrection.shift(seconds: 90).apply(to: &photo) }
                var copy = try LightroomCopy(photo, data: foreign).raw
                let after = Imaging.dngDigest(dng, copy), time = try LightroomCopy.correctedTime(Self.photo(input, at: dng, copy), copy)
                copy[foreign.count / 2] ^= 1
                guard after != nil, (after == before) == (turns == 0), time == (corrected ? photo.displayCapture : nil), Imaging.dngDigest(dng, copy) != after else {
                    throw Failure("A DNG turned \(turns) times, corrected \(corrected): time \(time ?? "none")")
                }
            }
        }
        print("PASS a DNG with a digest reaches Lightroom at every quarter turn with its corrected time, and a damaged copy shows")

        // A RAW with the same name can arrive once the XMP file is there.
        let parent = open(out.path, O_RDONLY | O_DIRECTORY)
        defer { close(parent) }
        let pair = try LightroomCopy(photo, data: bytes), arrived = out.appending(path: "race.CR3"), note = out.appending(path: "race.xmp")
        let mine = try pair.publishSettings(for: "race.CR3", in: parent)
        try Data([7]).write(to: arrived)
        mine?.withdraw()
        let gone = !files.fileExists(atPath: note.path)
        try files.removeItem(at: arrived)
        let edited = try pair.publishSettings(for: "race.CR3", in: parent)
        try existing.write(to: note)
        edited?.withdraw()
        try expect(try mine != nil && gone && edited != nil && Data(contentsOf: note) == existing, "a failed RAW takes back our XMP file and no other")
    }
}
