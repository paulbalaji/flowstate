import CryptoKit
import Foundation
import Grain
import GrainZig

/// Edits written for Lightroom, read back by the same code that reads a Lightroom catalogue.
extension Checks {
    static func lightroomRoundTrips(_ url: URL, photo: Photo) throws {
        try lightroomSettings(url)
        try lightroomCrops(url)
        try lightroomMasks(url, photo: photo)
    }

    private static let sensor = (width: 6000, height: 4000)

    private static func returned(_ edits: Edits, _ url: URL, orientation: Int = 1) throws -> (edits: Edits, notes: LightroomNotes, xmp: XMLDocument) {
        let file = try edits.lightroomSettings(width: sensor.width, height: sensor.height, orientation: orientation)
        let preset = try Preset(url: url, data: file.xmp, source: SG_CATALOGUE, width: sensor.width, height: sensor.height, orientation: orientation)
        guard preset.unsupported.isEmpty else { throw Failure("Our own XMP has settings that we can’t read: \(preset.unsupported)") }
        var again = Edits()
        preset.apply(to: &again, raw: true)
        let xmp = try XMLDocument(data: file.xmp)
        // Our edits keep the user's quarter turns apart from the camera's.
        let quarters = [1: 0, 6: 1, 3: 2, 8: 3]
        guard let shown = try xmp.nodes(forXPath: "//@*[local-name()='Orientation']").first?.stringValue.flatMap(Int.init),
              let turned = quarters[shown], let camera = quarters[orientation] else { throw Failure("Lost the orientation") }
        again.turns = (turned - camera + 4) % 4
        if let masks = again.masks { again.masks = MaskSet.stored(masks, orientation: orientation) }
        return (again, file.notes, xmp)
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
        // Where a perspective came from means nothing to Lightroom.
        return found.filter { !$0.key.contains("perspective.source") && !$0.key.contains("perspective.guides") }
    }

    private static func lightroomSettings(_ url: URL) throws {
        typealias Field = (name: String, range: ClosedRange<Double>, step: Double, set: (inout Edits, Double) -> Void)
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
            ("Upright", -1...1, 0.001, { edits, value in
                edits.finishing = edits.finishing ?? FinishingEdits()
                edits.finishing?.perspective = Perspective.guided([
                    .init(x: 0.2, y: 0.1, endX: 0.2 + value / 20, endY: 0.9), .init(x: 0.8, y: 0.1, endX: 0.8 - value / 30, endY: 0.9)
                ], aspect: 1.5)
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
        add(\.finishing, finish, whole, [\.distortion, \.lensAmount, \.vertical, \.horizontal, \.aspect, \.amount, \.roundness])
        add(\.finishing, finish, whole, step: 0.01, [\.offsetX, \.offsetY])
        add(\.finishing, finish, -10...10, step: 0.1, [\.rotation])
        add(\.finishing, finish, 50...150, [\.scale])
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

        let blank = try numbers(Edits())
        var never = Set(blank.keys)
        func check(_ name: String, _ edits: Edits) throws {
            let sent = try numbers(edits), back = try returned(edits, url)
            let received = try numbers(back.edits)
            for key in Set(sent.keys).union(received.keys) where !(abs((sent[key] ?? .infinity) - (received[key] ?? .infinity)) < 1e-6) {
                throw Failure("\(name) came back from XMP with \(key) \(String(describing: received[key])), not \(String(describing: sent[key]))")
            }
            guard back.notes.left.isEmpty, back.notes.changed.isEmpty || edits.finishing?.perspective != nil else {
                throw Failure("\(name) was reported as different: \(back.notes)")
            }
            never.subtract(sent.filter { blank[$0.key] != $0.value }.keys)
        }
        for place in [0, 0.37, 1] {
            var all = Edits()
            for field in fields {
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
                ![".centerX", ".centerY", ".turns", ".warmth", ".lens", ".crop=Original", ".finishing.grainType=Standard", ".basic.profile=Colour"].contains(key)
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
                func picture(_ record: MaskRecord) throws -> [UInt8] {
                    var photo = photo
                    photo.edits.masks = record
                    guard let image = MaskFrame(photo, sideways: orientation > 4).paint(record, mask: 0, edge: 300, colour: nil) else { throw Failure("No mask") }
                    return try codes(image)
                }
                let off = zip(try picture(masks), try picture(again)).map { abs(Int($0) - Int($1)) }.max() ?? 255
                if exact { worst = max(worst, off) }
                count += 1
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
                   value("Orientation") == "6" && value("CropLeft") == "0" && value("HasCrop") == "True" && value("Rating") == "4" && value("pick") == "-1" &&
                   value("Credit") == photo.photographer && value("rights") == photo.copyright &&
                   value("DateTimeOriginal") == "2026-04-20T05:13:39" && value("subject") == photo.keywords.joined(),
                   "numbered Lightroom copy preserves bytes, rotation, crop, rating, flag, credit, keywords and corrected capture")
        let bytes = try Data(contentsOf: result.written[0]), theirs = out.appending(path: "theirs.xmp")
        try Data(String(contentsOf: numbered, encoding: .utf8).replacingOccurrences(of: "xmptk=\"flowstate\"", with: "xmptk=\"Other\"").utf8).write(to: theirs)
        try expect(LightroomCopy.correctedTime(result.written[0], bytes) == photo.displayCapture && photo.displayCapture != photo.capture &&
                   LightroomCopy.correctedTime(out.appending(path: "theirs.CR3"), bytes) == nil, "a corrected time returns from our own XMP only")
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
        let foreign = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Other"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="Other" \
            xmlns:xap="http://ns.adobe.com/xap/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/" xap:Rating="2" xap:Label="Red">\
            <exif:DateTimeOriginal>2001-02-03T04:05:06+09:00</exif:DateTimeOriginal></rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)
        func embed(_ xml: Data) throws -> Data {
            try original.withUnsafeBytes { bytes in
                try xml.withUnsafeBytes { xml in
                    var size = 0
                    guard let copy = sg_dng_embed(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, xml.bindMemory(to: UInt8.self).baseAddress, xml.count, 1, &size)
                    else { throw Failure("Could not embed metadata") }
                    defer { sg_bytes_free(copy, size) }
                    return Data(bytes: copy, count: size)
                }
            }
        }
        func copied(_ bytes: Data, corrected: Bool) throws -> (raw: Data, time: String?, times: [String], ratings: Int, abouts: Set<String>, label: Int) {
            var photo = sample
            if corrected { TimeCorrection.shift(seconds: 90).apply(to: &photo) }
            let raw = try LightroomCopy(photo, data: bytes).raw
            let xml = try raw.withUnsafeBytes { bytes in
                var size = 0
                guard let ptr = sg_dng_packet(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size) else { throw Failure("Missing DNG metadata") }
                return try XMLDocument(data: Data(bytes: ptr, count: size))
            }
            func all(_ name: String) throws -> [String] {
                try xml.nodes(forXPath: "//*[local-name()='\(name)']|//@*[local-name()='\(name)']").compactMap(\.stringValue)
            }
            return try (raw, LightroomCopy.correctedTime(dng, raw), all("DateTimeOriginal"), all("Rating").count, Set(all("about")), all("Label").count)
        }
        let theirsKept = try copied(embed(foreign), corrected: false), ours = try copied(embed(foreign), corrected: true)
        let reset = try copied(ours.raw, corrected: false)
        try expect(theirsKept.time == nil && theirsKept.times == ["2001-02-03T04:05:06+09:00"] && ours.time == "2026:04:20 05:13:39" && ours.times.count == 1 &&
                   reset.time == nil && reset.times.isEmpty && [theirsKept, ours, reset].allSatisfy { $0.ratings == 1 && $0.abouts == [""] && $0.label == 1 },
                   "a DNG keeps another app’s metadata, whose time is no correction, and a time that was reset goes")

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
