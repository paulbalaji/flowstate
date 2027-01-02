import CoreImage
import Foundation
@testable import Grain
import ImageIO
import Metal
import GrainZig
import UniformTypeIdentifiers

extension Checks {
    // One control over its whole slider. Its measure must move one way at every
    // step, so a reversed, swapped or clipped control fails, and so does one
    // whose last tenth does nothing.
    private struct Control {
        let name: String
        let range: ClosedRange<Double>
        let neutral: Double
        let set: (inout Edits, Double) -> Void
        let measure: (Shot) -> Double
        var falls = false
        var geometry = false
        var before: (inout Edits) -> Void = { _ in }
    }

    static func editSettingsChecks(root: URL) async throws {
        let previews = root.appending(path: "settings")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: previews) }
        let engine = Imaging(previews: previews), controls = Self.controls()

        // Nobody can add a saved setting without a check here.
        let elsewhere: Set = ["white", "basic", "curves", "colour", "finishing", "framing", "crop", "turns", "lens", "basic.profile",
                              "finishing.roughness", "finishing.grainType", "finishing.perspective", "masks", "repairs", "glow"]
        func fields(_ value: Any, _ prefix: String = "") -> [String] {
            Mirror(reflecting: value).children.compactMap { $0.label.map { prefix + $0 } }
        }
        let saved = Set(fields(Edits()) + fields(BasicEdits(), "basic.") + fields(CurveEdits(), "curves.") +
                        fields(ColourEdits(), "colour.") + fields(FinishingEdits(), "finishing."))
        let tested = Set(controls.map { $0.name.split(separator: " ")[0] }.map(String.init))
        try expect(saved == tested.union(elsewhere), "every saved setting is checked \(saved.symmetricDifference(tested.union(elsewhere)).sorted())")

        let chart = try settingsChart(), squares = try settingsChart(squares: true)
        func shot(_ edits: Edits, geometry: Bool = false) async throws -> Shot {
            Shot(try await develop(geometry ? squares : chart, on: engine, edits: edits))
        }
        try await neutralSettings(controls, chart: chart, engine: engine, folder: previews)
        var wrong = [String]()
        for control in controls {
            var values = [Double]()
            for step in [-1, -0.9, -0.5, 0, 0.5, 0.9, 1] {
                let end = step < 0 ? control.range.lowerBound : control.range.upperBound
                guard step == 0 || end != control.neutral else { continue }
                var edits = Edits()
                control.before(&edits)
                control.set(&edits, control.neutral + abs(step) * (end - control.neutral))
                values.append(try await control.measure(shot(edits, geometry: control.geometry)))
            }
            let steps = zip(values, values.dropFirst()).map { control.falls ? $0 - $1 : $1 - $0 }
            if !steps.allSatisfy({ $0 > 1e-7 }) {
                wrong.append(control.name)
                print("Not in order:", control.name, values.map { String(format: "%.6f", $0) })
            }
        }
        try expect(wrong.isEmpty, "each control moves the picture one way over its whole slider \(wrong)")

        // Hue on the grading wheels is a circle.
        for (hue, channel) in [(0.0, 0), (120, 1), (240, 2)] {
            var edits = Edits(), colour = ColourEdits(), control = ColourControl()
            (control.hue, control.saturation) = (hue, 60)
            colour.grading["Global"] = control
            edits.colour = colour
            let means = try await shot(edits).means(Shot.flat)
            try expect(means[channel] == means.max(), "grading hue \(hue) tints the picture")
        }
        // Roughness blends two grain patterns, so measure how far the first one has gone.
        func grain(_ roughness: Double) async throws -> Shot {
            var edits = Edits(), finishing = FinishingEdits()
            (finishing.grain, finishing.roughness) = (60, roughness)
            edits.finishing = finishing
            return try await shot(edits)
        }
        let smooth = try await grain(0)
        var rough = [Double]()
        for value in [5.0, 25, 50, 75, 95, 100] { rough.append(try await grain(value).gap(smooth, Shot.flat)) }
        try expect(zip(rough, rough.dropFirst()).allSatisfy { $0 < $1 }, "grain gets rougher over the whole slider \(rough)")

        // The same preset can be applied to both colour and monochrome photos.
        var textures = [Shot]()
        for type in GrainType.allCases {
            var edits = Edits(), finish = FinishingEdits()
            finish.grain = 50
            finish.grainType = type
            edits.finishing = finish
            let sample = try await shot(edits)
            try expect(textures.allSatisfy { sample.gap($0, Shot.flat) > 0.001 }, "distinct grain textures")
            textures.append(sample)
            edits.profile = .mono
            try expect(try await shot(edits).spread(Shot.flat) < 1e-3, "grain preserves monochrome")
        }

        // Monochrome is grey, and profiles leave the sliders their range.
        var grey = Edits()
        grey.profile = .mono
        try expect(try await shot(grey).spread(Shot.hues) < 1e-3, "Monochrome is grey")
        for profile in [Profile.colour] {
            var edits = Edits()
            edits.profile = profile
            edits.saturation = 0
            try expect(try await shot(edits).spread(Shot.hues) < 1e-3, "Saturation at the minimum is grey with \(profile.title)")
        }
        let drawn = Edits.undrawn.map(\.setting)
        try expect(drawn == ["Lens corrections off"], "only lens corrections are missing, found \(drawn)")
        try await pictureChecks(engine, folder: previews)
        try await transparencyChecks(engine, folder: previews)
        try await jpegBackgroundChecks(engine, folder: previews)
        try await memoryChecks(chart, folder: previews)
    }

    private static func neutralSettings(_ controls: [Control], chart: CGImage, engine: Imaging, folder: URL) async throws {
        let start = Shot(try await develop(chart, on: engine, edits: Edits()))
        func photo(_ name: String) -> Photo {
            Photo(url: folder.appending(path: name), digest: name, width: start.width, height: start.height,
                  camera: "Test Camera", lens: "", capture: "2026:04:20 05:12:09", settings: "", correctable: false)
        }
        var raw = photo("A.DNG"), jpeg = photo("A.JPG")
        raw.edits = raw.initialEdits
        raw.edits.profile = .mono
        var neutral = controls.map { control in
            var edits = Edits()
            control.set(&edits, control.neutral)
            return (control.name, edits)
        }
        func check(_ label: String, _ set: (inout Edits) -> Void) {
            var edits = Edits.neutralGroups
            set(&edits)
            neutral.append((label, edits))
        }
        check("crop") {
            $0.centerX = 0.9
            $0.centerY = 0.1
            $0.framing = CropFraming(rect: [0, 0, 1, 1], angle: 0)
            $0.turns = 4
        }
        check("unused fields") {
            $0.lens = false
            $0.white = WhiteBalance(4200, 15)
            $0.colour?.grayMixer = ["Red": 40]
            $0.finishing?.perspective = Perspective(.auto, [1, 0, 0, 0, 1, 0, 0, 0, 1])
        }
        check("inactive amounts") {
            $0.finishing?.radius = 2.3
            $0.finishing?.detail = 60
            $0.finishing?.masking = 75
            $0.finishing?.lumaDetail = 25
            $0.finishing?.lumaContrast = 10
            $0.finishing?.chromaDetail = 40
            $0.finishing?.smoothness = 15
            $0.finishing?.lensMidpoint = 90
            $0.finishing?.midpoint = 70
            $0.finishing?.feather = 10
            $0.finishing?.roundness = 40
            $0.finishing?.highlights = 80
            $0.finishing?.size = 90
            $0.finishing?.grainType = .coarse
            $0.finishing?.roughness = 30
        }
        check("grading and splits") {
            $0.colour?.grading["Shadows", default: .init()].hue = 240
            $0.colour?.blending = 0
            $0.colour?.balance = -40
            $0.curves?.shadowSplit = 10
            $0.curves?.midtoneSplit = 60
            $0.curves?.highlightSplit = 85
        }
        var list = sg_glow_list()
        _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), 0)
        check("zero Glow") { $0.glow = GlowList(list).setting(\.amount, to: 0, on: 0) }
        _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_TOGGLE), 0)
        check("hidden Glow") { $0.glow = GlowList(list) }
        for extra in ["", #""enabled":false,"edits":{"exposure":1},"#, #""amount":0,"edits":{"exposure":1},"#] {
            check("inactive mask \(extra)") {
                $0.masks = MaskRecord(json: #"{"version":1,"masks":[{"id":"sky",\#(extra)"components":[{"id":"a","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.6]}}}]}]}"#)
            }
        }
        let repair = try repairFixture(
            #"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"heal","target":[0.2,0.3],"source":[0.5,0.6],"size":0.02,"opacity":0}]}"#)
        check("transparent repair") { $0.repairs = repair }
        var failures = [String]()
        for (label, edits) in neutral {
            jpeg.edits = edits
            let rendered = Shot(try await develop(chart, on: engine, edits: edits))
            if rendered.width != start.width || rendered.height != start.height || rendered.values != start.values {
                failures.append(label + " pixels")
            }
            let plan = try ExportOptions().plan([raw, jpeg])
            if jpeg.developed || jpeg.hasEdits || plan.first?.photoIDs != [raw.id] { failures.append(label + " source") }
        }
        jpeg.edits = Edits()
        raw.edits = Edits()
        let old = try ExportOptions().plan([raw, jpeg])
        if raw.developed || raw.hasEdits || old.first?.photoIDs != [jpeg.id] { failures.append("missing finishing") }
        raw.edits = raw.initialEdits
        raw.edits.finishing?.chroma = 0
        let saved = try JSONEncoder().encode(raw.edits)
        raw.edits = try JSONDecoder().decode(Edits.self, from: saved)
        for group in EditGroup.allCases where group != .colorNoise {
            var changed = raw
            changed.edits.apply(try editFixture([group]), groups: [group])
            changed.edits.reset([group])
            let plan = try ExportOptions().plan([changed, jpeg])
            if !changed.hasEdits || !changed.developed || changed.copyGroups != [.colorNoise] ||
                changed.presetGroups != [.colorNoise] || plan.first?.photoIDs != [raw.id] {
                failures.append("Colour Noise off after resetting " + group.rawValue)
            }
        }
        try expect(failures.isEmpty, "neutral settings preserve the picture, mark and source in \(neutral.count) cases \(failures)")
    }

    private static func controls() -> [Control] {
        func on<Group>(_ path: WritableKeyPath<Edits, Group?>, _ empty: Group, _ key: WritableKeyPath<Group, Double>) -> (inout Edits, Double) -> Void {
            { edits, value in
                var group = edits[keyPath: path] ?? empty
                group[keyPath: key] = value
                edits[keyPath: path] = group
            }
        }
        let signed = -100.0...100, positive = 0.0...100
        var all = [Control]()
        for profile in [Profile.colour] {
            all += [
                Control(name: "contrast \(profile.title)", range: 0.5...1.5, neutral: 1, set: { $0.contrast = $1 },
                        measure: { $0.light($0.ramp(0.5, 1)) - $0.light($0.ramp(0, 0.5)) }, before: { $0.profile = profile }),
                Control(name: "saturation \(profile.title)", range: 0...2, neutral: 1, set: { $0.saturation = $1 },
                        measure: { $0.spread(Shot.hues) }, before: { $0.profile = profile })
            ]
        }
        all += [
            Control(name: "vibrance", range: -1...1, neutral: 0, set: { $0.vibrance = $1 }, measure: { $0.spread(Shot.hues) }),
            Control(name: "exposure", range: -5...5, neutral: 0, set: { $0.exposure = $1 }, measure: { $0.light($0.ramp(0, 1)) }),
            Control(name: "warmth", range: -4500...3500, neutral: 0, set: { $0.warmth = $1 }, measure: { $0.tint($0.ramp(0.1, 0.25), [1, 0, -1]) }),
            Control(name: "tint", range: -150...150, neutral: 0, set: { $0.tint = $1 }, measure: { $0.tint(Shot.flat, [0.5, -1, 0.5]) }),
            Control(name: "centerX", range: 0...1, neutral: 0.5, set: { $0.centerX = $1 }, measure: { $0.squares.x }, falls: true, geometry: true, before: { $0.crop = .portrait }),
            Control(name: "centerY", range: 0...1, neutral: 0.5, set: { $0.centerY = $1 }, measure: { $0.squares.y }, falls: true, geometry: true, before: { $0.crop = .wide })
        ]

        func basic(_ name: String, _ key: WritableKeyPath<BasicEdits, Double>, _ measure: @escaping (Shot) -> Double) {
            all.append(Control(name: "basic." + name, range: signed, neutral: 0, set: on(\.basic, .init(), key), measure: measure))
        }
        basic("highlights", \.highlights) { $0.light($0.ramp(0.6, 0.95)) }
        basic("shadows", \.shadows) { $0.light($0.ramp(0.05, 0.4)) }
        basic("whites", \.whites) { $0.light($0.ramp(0.7, 0.95)) }
        basic("blacks", \.blacks) { $0.light($0.ramp(0.05, 0.3)) }
        basic("texture", \.texture) { $0.detail(Shot.detail) }
        basic("clarity", \.clarity) { $0.detail(Shot.detail) }
        basic("dehaze", \.dehaze) { -$0.light($0.ramp(0, 1)) }

        for (index, key) in [\CurveEdits.shadows, \.darks, \.lights, \.highlights].enumerated() {
            let name = ["shadows", "darks", "lights", "highlights"][index], from = Double(index) / 4
            all.append(Control(name: "curves." + name, range: signed, neutral: 0, set: on(\.curves, .init(), key),
                               measure: { $0.light($0.ramp(from, from + 0.25)) }))
        }
        // The dark regions lift and the light ones lower, so a later split brightens.
        for (name, key, range) in [("shadowSplit", \CurveEdits.shadowSplit, 10.0...45), ("midtoneSplit", \.midtoneSplit, 30...70),
                                   ("highlightSplit", \.highlightSplit, 55...90)] {
            all.append(Control(name: "curves." + name, range: range, neutral: CurveEdits()[keyPath: key], set: on(\.curves, .init(), key),
                               measure: { $0.light($0.ramp(0, 1)) },
                               before: { $0.curves = $0.curves ?? CurveEdits(); $0.curves?.shadows = 60; $0.curves?.darks = 20
                                         $0.curves?.lights = -20; $0.curves?.highlights = -60 }))
        }
        for (name, key, weights) in [("composite", \CurveEdits.composite, [0.3, 0.6, 0.1]), ("red", \.red, [1, -0.5, -0.5]),
                                     ("green", \.green, [-0.5, 1, -0.5]), ("blue", \.blue, [-0.5, -0.5, 1])] {
            all.append(Control(name: "curves." + name, range: 0.2...0.8, neutral: 0.5, set: { edits, value in
                var curves = CurveEdits()
                curves[keyPath: key].place(CurvePoint(0.5, value))
                edits.curves = curves
            }, measure: { $0.tint($0.ramp(0, 1), weights) }))
        }

        func colour(_ name: String, _ range: ClosedRange<Double>, neutral: Double = 0, falls: Bool = false,
                    before: @escaping (inout ColourEdits) -> Void = { _ in },
                    _ set: @escaping (inout ColourEdits, Double) -> Void, _ measure: @escaping (Shot) -> Double) {
            all.append(Control(name: "colour." + name, range: range, neutral: neutral, set: { edits, value in
                var colour = edits.colour ?? ColourEdits()
                set(&colour, value)
                edits.colour = colour
            }, measure: measure, falls: falls, before: {
                var colour = ColourEdits()
                before(&colour)
                $0.colour = colour
            }))
        }
        for (index, name) in ColourEdits.names.enumerated() {
            let patch = Shot.hue(index)
            colour("mixer \(name) Hue", signed, { $0.mixer[name, default: .init()].hue = $1 }, { $0.hue(patch, around: ColourEdits.hues[index]) })
            colour("mixer \(name) Saturation", signed, { $0.mixer[name, default: .init()].saturation = $1 }, { $0.spread(patch) })
            colour("mixer \(name) Luminance", signed, { $0.mixer[name, default: .init()].luminance = $1 }, { $0.light(patch) })
            all.append(Control(name: "colour.grayMixer \(name)", range: signed, neutral: 0, set: { edits, value in
                var colour = ColourEdits()
                colour.setGrayMixer(name, value: value)
                edits.colour = colour
            }, measure: { $0.light(patch) }, before: { $0.profile = .mono }))
        }
        for (name, from, to) in [("Shadows", 0.1, 0.3), ("Midtones", 0.4, 0.6), ("Highlights", 0.7, 0.9), ("Global", 0.1, 0.9)] {
            colour("grading \(name) Saturation", positive, before: { $0.grading[name] = .init(); $0.grading[name]?.hue = 240 },
                   { $0.grading[name]?.saturation = $1 }, { $0.tint($0.ramp(from, to), [-0.5, -0.5, 1]) })
            colour("grading \(name) Luminance", signed, { $0.grading[name, default: .init()].luminance = $1 }, { $0.light($0.ramp(from, to)) })
        }
        func blueShadows(_ colour: inout ColourEdits) {
            var blue = ColourControl()
            (blue.hue, blue.saturation) = (240, 60)
            colour.grading["Shadows"] = blue
        }
        colour("blending", positive, neutral: 50, before: blueShadows, { $0.blending = $1 }, { $0.tint($0.ramp(0.45, 0.8), [-0.5, -0.5, 1]) })
        colour("balance", signed, falls: true, before: blueShadows, { $0.balance = $1 }, { $0.tint($0.ramp(0.1, 0.8), [-0.5, -0.5, 1]) })
        for (index, name) in ColourEdits.primaryNames.enumerated() {
            let band = [0, 3, 5][index], patch = Shot.hue(band)
            colour("primaries \(name) Hue", signed, { $0.primaries[name, default: .init()].hue = $1 }, { $0.hue(patch, around: ColourEdits.hues[band]) })
            colour("primaries \(name) Saturation", signed, { $0.primaries[name, default: .init()].saturation = $1 }, { $0.spread(patch) })
        }
        colour("shadowTint", signed, { $0.shadowTint = $1 }, { $0.tint($0.ramp(0.02, 0.3), [0.5, -1, 0.5]) })

        func finishing(_ name: String, _ key: WritableKeyPath<FinishingEdits, Double>, _ range: ClosedRange<Double>, neutral: Double = 0,
                       falls: Bool = false, geometry: Bool = false, _ measure: @escaping (Shot) -> Double,
                       before: @escaping (inout FinishingEdits) -> Void = { _ in }) {
            all.append(Control(name: "finishing." + name, range: range, neutral: neutral, set: on(\.finishing, .init(), key), measure: measure,
                               falls: falls, geometry: geometry, before: { var value = FinishingEdits(); before(&value); $0.finishing = value }))
        }
        let detail: (Shot) -> Double = { $0.detail(Shot.detail) }, noise: (Shot) -> Double = { $0.detail(Shot.noise) }
        let colourNoise: (Shot) -> Double = { $0.colourNoise(Shot.noise) }
        finishing("sharpen", \.sharpen, 0...150, detail)
        finishing("radius", \.radius, 0.5...3, neutral: 1, falls: true, { $0.light(Shot.halo) }, before: { $0.sharpen = 80 })
        finishing("detail", \.detail, positive, neutral: 25, noise, before: { $0.sharpen = 80 })
        finishing("masking", \.masking, positive, falls: true, noise, before: { $0.sharpen = 80 })
        finishing("luminance", \.luminance, positive, falls: true, noise)
        finishing("lumaDetail", \.lumaDetail, positive, neutral: 50, noise, before: { $0.luminance = 60 })
        finishing("lumaContrast", \.lumaContrast, positive, noise, before: { $0.luminance = 60 })
        finishing("chroma", \.chroma, positive, falls: true, colourNoise)
        finishing("chromaDetail", \.chromaDetail, positive, neutral: 50, colourNoise, before: { $0.chroma = 60 })
        finishing("smoothness", \.smoothness, positive, neutral: 50, falls: true, { $0.blotches(Shot.noise) }, before: { $0.chroma = 60 })
        // The top line of squares is wider, the left column taller, and so on.
        finishing("distortion", \.distortion, signed, falls: true, geometry: true) { $0.squares.width }
        finishing("vertical", \.vertical, signed, geometry: true) { $0.squares.top / $0.squares.bottom }
        finishing("horizontal", \.horizontal, signed, geometry: true) { $0.squares.left / $0.squares.right }
        finishing("rotation", \.rotation, -10...10, geometry: true) { $0.squares.angle }
        finishing("aspect", \.aspect, signed, geometry: true) { $0.squares.width / $0.squares.height }
        // With empty corners trimmed, only an inset frame has room to zoom out.
        all.append(Control(name: "finishing.scale", range: 50...150, neutral: 100,
                           set: on(\.finishing, .init(), \.scale), measure: { $0.squares.width }, geometry: true,
                           before: { $0.framing = CropFraming(rect: [0.25, 0.25, 0.75, 0.75], angle: 0) }))
        // The ends move the picture out of the frame.
        finishing("offsetX", \.offsetX, -20...20, geometry: true) { $0.squares.x }
        finishing("offsetY", \.offsetY, -20...20, geometry: true) { $0.squares.y }
        finishing("lensAmount", \.lensAmount, signed, { $0.light(Shot.corner) })
        finishing("lensMidpoint", \.lensMidpoint, positive, neutral: 50, { $0.light(Shot.flat) }, before: { $0.lensAmount = -60 })
        finishing("amount", \.amount, signed, { $0.light(Shot.lower) })
        finishing("midpoint", \.midpoint, positive, neutral: 50, { $0.light(Shot.flat) }, before: { $0.amount = -60 })
        finishing("roundness", \.roundness, signed, falls: true, { $0.light(Shot.corner) }, before: { $0.amount = -60 })
        finishing("feather", \.feather, positive, neutral: 50, { $0.light(Shot.rim) }, before: { $0.amount = -60 })
        finishing("highlights", \.highlights, positive, { $0.light(Shot.bright) }, before: { $0.amount = -60 })
        finishing("grain", \.grain, positive, { $0.detail(Shot.flat) })
        finishing("size", \.size, positive, neutral: 25, { $0.coarseness(Shot.flat) }, before: { $0.grain = 60 })
        return all
    }

    // 16-bit ProPhoto pixels of the chart below, in encoded values from 0 to 1.
    private struct Shot {
        typealias Area = (x: Range<Int>, y: Range<Int>)
        static let width = 512, height = 384
        static let space = CGColorSpace(name: CGColorSpace.rommrgb)!
        static let hues: Area = (0..<512, 104..<184), detail: Area = (8..<248, 200..<280), noise: Area = (264..<504, 200..<280)
        static let flat: Area = (120..<240, 296..<376), corner: Area = (0..<40, 350..<384), lower: Area = (0..<512, 200..<384)
        static let halo: Area = (396..<399, 304..<368), rim: Area = (60..<112, 345..<384), bright: Area = (480..<512, 0..<40)
        static func hue(_ index: Int) -> Area { (index * 64 + 8..<index * 64 + 56, 104..<184) }

        let width: Int, height: Int, values: [Double]

        init(_ image: CGImage) {
            (width, height) = (image.width, image.height)
            var pixels = [UInt16](repeating: 0, count: width * height * 4)
            pixels.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 16, bytesPerRow: image.width * 8,
                          space: Self.space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
                    .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            values = pixels.map { Double($0) / 65535 }
        }

        func ramp(_ from: Double, _ to: Double) -> Area { (Int(from * 512)..<Int(to * 512), 8..<88) }

        private func mean(_ area: Area, _ value: (Int) -> Double) -> Double {
            var sum = 0.0
            for y in area.y { for x in area.x { sum += value((y * width + x) * 4) } }
            return sum / Double(area.x.count * area.y.count)
        }

        func means(_ area: Area) -> [Double] { (0..<3).map { c in mean(area) { values[$0 + c] } } }
        func tint(_ area: Area, _ weights: [Double]) -> Double { zip(means(area), weights).reduce(0) { $0 + $1.0 * $1.1 } }
        func gap(_ other: Shot, _ area: Area) -> Double { mean(area) { abs(light(at: $0) - other.light(at: $0)) } }
        func light(_ area: Area) -> Double { tint(area, [0.3, 0.6, 0.1]) }
        func spread(_ area: Area) -> Double { mean(area) { max(values[$0], values[$0 + 1], values[$0 + 2]) - min(values[$0], values[$0 + 1], values[$0 + 2]) } }
        private func light(at i: Int) -> Double { 0.3 * values[i] + 0.6 * values[i + 1] + 0.1 * values[i + 2] }

        // Degrees from the patch's own hue, so red does not wrap.
        func hue(_ area: Area, around centre: Double) -> Double {
            let m = means(area)
            let angle = atan2(sqrt(3) * (m[1] - m[2]), 2 * m[0] - m[1] - m[2]) * 180 / .pi
            return (angle - centre + 540).truncatingRemainder(dividingBy: 360) - 180
        }

        func detail(_ area: Area) -> Double { mean((area.x.dropLast(), area.y)) { abs(light(at: $0 + 4) - light(at: $0)) } }
        func colourNoise(_ area: Area) -> Double {
            mean((area.x.dropLast(), area.y)) { abs(values[$0 + 4] - values[$0 + 6] - values[$0] + values[$0 + 2]) }
        }
        // Coarser grain changes less from one pixel to the next than overall.
        func coarseness(_ area: Area) -> Double {
            let middle = light(area)
            return mean(area) { abs(light(at: $0) - middle) } / detail(area)
        }
        // Differences between the averages of 8 pixel blocks.
        func blotches(_ area: Area) -> Double {
            let blocks = stride(from: area.y.lowerBound, to: area.y.upperBound - 7, by: 8).map { y in
                stride(from: area.x.lowerBound, to: area.x.upperBound - 7, by: 8).map { x in
                    tint((x..<x + 8, y..<y + 8), [1, 0, -1])
                }
            }
            let gaps = blocks.flatMap { row in zip(row, row.dropFirst()).map { abs($0 - $1) } }
            return gaps.reduce(0, +) / Double(gaps.count)
        }
        // Where the four magenta squares went, from the middle of the picture.
        var squares: (x: Double, y: Double, top: Double, bottom: Double, left: Double, right: Double,
                      width: Double, height: Double, angle: Double) {
            var found = [(x: Double, y: Double, weight: Double)](repeating: (0, 0, 0), count: 4)
            for row in 0..<height { for column in 0..<width {
                let i = (row * width + column) * 4
                // Skip the blended edges. Each square has its own blue, so they stay apart wherever they go.
                guard values[i] > 0.85, values[i + 1] < 0.1 else { continue }
                let k = min(3, max(0, Int(((values[i + 2] - 0.1) / 0.2).rounded())))
                found[k] = (found[k].x + Double(column), found[k].y + Double(row), found[k].weight + 1)
            } }
            let p = found.map { SIMD2($0.x / $0.weight - Double(width - 1) / 2, $0.y / $0.weight - Double(height - 1) / 2) }
            let middle = (p[0] + p[1] + p[2] + p[3]) / 4
            let across = p[1] - p[0] + p[3] - p[2], down = p[2] - p[0] + p[3] - p[1]
            return (middle.x, middle.y, p[1].x - p[0].x, p[3].x - p[2].x, p[2].y - p[0].y, p[3].y - p[1].y,
                    across.x / 2, down.y / 2, atan2(across.y, across.x))
        }
    }

    // Core Image pictures stay inside the actor that draws them. Older SDKs do
    // not let them cross.
    private static func develop(_ chart: CGImage, on engine: isolated Imaging, edits: Edits) throws -> CGImage {
        try engine.develop(CIImage(cgImage: chart), edits: edits, edge: 0, nativeEdge: Shot.width, format: .RGBA16, outputSpace: Shot.space)
    }

    // The whole file through Develop.
    private static func draw(_ url: URL, on engine: isolated Imaging, edits: Edits, edge: Int) throws -> CGImage {
        guard let picture = CIImage(contentsOf: url) else { throw Failure("Cannot read \(url.lastPathComponent)") }
        return try engine.develop(picture, edits: edits, edge: edge, nativeEdge: Int(picture.extent.width))
    }

    // From the top: a grey ramp, the eight Mixer hues, grey detail beside colour
    // noise, and flat grey with a step. Or four squares for geometry.
    private static func settingsChart(squares: Bool = false) throws -> CGImage {
        let width = Shot.width, height = Shot.height
        var pixels = [UInt16](repeating: 65535, count: width * height * 4), seed: UInt64 = 7
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 40) / Double(1 << 24) - 0.5
        }
        for y in 0..<height {
            for x in 0..<width {
                var rgb: [Double]
                switch y / 96 {
                case _ where squares:
                    let column = [220, 292].firstIndex { abs(x - $0) < 14 }, row = [156, 228].firstIndex { abs(y - $0) < 14 }
                    if let column, let row { rgb = [0.9, 0.05, 0.1 + 0.2 * Double(row * 2 + column)] } else { rgb = [0.4, 0.4, 0.4] }
                case 0: rgb = Array(repeating: (Double(x) + 0.5) / 512, count: 3)
                case 1:
                    let hue = ColourEdits.hues[x / 64] * .pi / 180
                    rgb = (0..<3).map { 0.5 + 0.15 * cos(hue - Double($0) * 2 * .pi / 3) }
                case 2 where x < 256:
                    let wave = [3.0, 7, 17, 41].reduce(0) { $0 + sin(2 * .pi * Double(x + y / 2) / $1) }
                    rgb = Array(repeating: 0.45 + 0.04 * wave, count: 3)
                case 2: rgb = (0..<3).map { _ in 0.45 + 0.16 * noise() }
                default: rgb = Array(repeating: x < 400 ? 0.45 : 0.6, count: 3)
                }
                for channel in 0..<3 { pixels[(y * width + x) * 4 + channel] = UInt16((65535 * rgb[channel]).rounded()) }
            }
        }
        let layout = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        guard let provider = CGDataProvider(data: pixels.withUnsafeBytes { Data($0) } as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8, space: Shot.space,
                                  bitmapInfo: CGBitmapInfo(rawValue: layout), provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { throw Failure("Chart") }
        return image
    }

    // ImageIO can change writers above 4096 px. A narrow strip exercises
    // both sides of that boundary without rendering a large photo each time.
    private static func jpegBackgroundChecks(_ engine: Imaging, folder: URL) async throws {
        let width = 4608, height = 96
        guard let strip = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failure("Strip") }
        strip.setFillColor(gray: 0, alpha: 0.5)
        strip.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        guard let image = strip.makeImage() else { throw Failure("Clear strip") }
        var failures = [String]()
        for type in [UTType.png, .tiff, .heic] {
            let url = folder.appending(path: "strip." + (type.preferredFilenameExtension ?? ""))
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw Failure("Strip") }
            CGImageDestinationAddImage(file, image, nil)
            guard CGImageDestinationFinalize(file) else { throw Failure("Strip") }
            let photo = try await engine.ingest(url)
            for edge in [2048, 4096, 4097, 0] {
                for percent in 10...100 {
                    let jpeg = try await exportedJPEG(photo, engine: engine, folder: folder, edge: edge, quality: Double(percent) / 100)
                    let clear = try patch(jpeg, at: CGPoint(x: 0.25, y: 0.5))
                    let half = try patch(jpeg, at: CGPoint(x: 0.75, y: 0.5))
                    if jpeg.width != (edge == 0 ? width : edge) || clear.contains(where: { $0 < 248 }) || half.contains(where: { abs($0 - 127) > 8 }) {
                        failures.append("\(url.lastPathComponent) \(jpeg.width) px \(percent)%")
                    }
                }
            }
        }
        try expect(failures.isEmpty, "JPEG puts clear and translucent pixels on white at every quality \(failures)")
    }

    // A clear background stays clear, at the edges of the subject too. Core Image
    // drew these files before, so compare with it.
    private static func transparencyChecks(_ engine: Imaging, folder: URL) async throws {
        let width = 2400, height = 1800, space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.8, green: 0.5, blue: 0.2, alpha: 1)
        context.fillEllipse(in: CGRect(x: 300, y: 200, width: 1200, height: 1200))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 0.5)
        context.fill(CGRect(x: 1500, y: 300, width: 600, height: 900))
        guard let source = context.makeImage() else { throw Failure("Transparent chart") }
        func bytes(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return bytes
        }
        func gap(_ a: CGImage, _ b: CGImage) throws -> (mean: Double, worst: Int) {
            guard (a.width, a.height) == (b.width, b.height) else { throw Failure("Size mismatch \(a.width) x \(a.height), \(b.width) x \(b.height)") }
            let gaps = zip(bytes(a), bytes(b)).map { abs(Int($0) - Int($1)) }
            return (Double(gaps.reduce(0, +)) / Double(gaps.count), gaps.max() ?? 255)
        }
        for type in [UTType.png, .tiff, .heic] {
            let url = folder.appending(path: "clear." + (type.preferredFilenameExtension ?? ""))
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw Failure("Clear") }
            CGImageDestinationAddImage(file, source, nil)
            guard CGImageDestinationFinalize(file) else { throw Failure("Clear") }
            // Include any loss from HEIC compression in the reference.
            guard let decoded = CIImage(contentsOf: url) else { throw Failure("Clear reference") }
            var photo = try await engine.ingest(url)
            if MTLCreateSystemDefaultDevice() != nil {
                let frame = try await engine.canvas(photo, revision: 0)
                try expect(frame.nativeSize == CGSize(width: width, height: height) && frame.width == 2048,
                           "Transparent \(type.identifier) offers the original at 100%")
            }
            for (label, change) in [("no edits", { _ in }), ("a turn and a crop", { $0.turns = 1; $0.crop = .square })] as [(String, (inout Edits) -> Void)] {
                photo.edits = Edits()
                change(&photo.edits)
                // Independent reference for this chart's clockwise turn and centre square.
                func before(_ image: CGImage) throws -> CGImage {
                    var reference = decoded
                    if photo.edits.turns == 1 {
                        reference = reference.oriented(.right).cropped(to: CGRect(x: 0, y: 300, width: 1800, height: 1800))
                    }
                    let scale = CGFloat(image.width) / reference.extent.width
                    let scaled = reference.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    guard let frame = CIContext().createCGImage(scaled, from: scaled.extent) else { throw Failure("Clear reference") }
                    return frame
                }
                let picture = try await draw(url, on: engine, edits: photo.edits, edge: 2048)
                try expect(try gap(picture, before(picture)).mean < 0.2,
                           "\(url.lastPathComponent) keeps its transparency for TIFF with \(label)")
                let preview = try await engine.preview(photo, edge: 2048)
                let white = try await engine.flattened(before(preview))
                try expect(try gap(preview, white).mean < 1,
                           "\(url.lastPathComponent) shows the JPEG background in Develop with \(label)")
                for quality in [ExportOptions().quality, 1] {
                    let exported = try await exportedJPEG(photo, engine: engine, folder: folder, edge: 2048, quality: quality)
                    let flat = try await engine.flattened(before(exported))
                    try expect(try gap(exported, flat).mean < 1,
                               "\(url.lastPathComponent) exports the same background with \(label) at \(quality)")
                }
            }
            photo.edits = Edits()
            photo.edits.exposure = -2
            let rect = CGRect(x: 1460, y: 800, width: 160, height: 160)
            guard let patch = try await engine.nativeImage(photo, rect: rect),
                  let reference = try await draw(url, on: engine, edits: photo.edits, edge: 0).cropping(to: rect) else {
                throw Failure("Missing full-size transparent section")
            }
            try expect(try gap(patch, reference).worst <= 1,
                       "\(url.lastPathComponent) shows the same translucent edge at 100% as the edited TIFF")
            let tile = try await engine.thumbnail(photo).image
            let whole = try await engine.preview(photo, edge: 2048)
            try expect(try difference(tile, whole, scaled: true).size < 2,
                       "\(url.lastPathComponent) keeps the white background in the grid after an exposure edit")

            // Grid saves its finished picture a moment later. Wait for it, or the result depends on how fast this Mac is.
            await engine.tilesSaved()
            let away = url.appendingPathExtension("away")
            try FileManager.default.moveItem(at: url, to: away)
            defer { try? FileManager.default.moveItem(at: away, to: url) }
            let reopened = Imaging(previews: folder)
            let large = try await reopened.load(photo, edge: 2048), grid = try await reopened.thumbnail(photo)
            try expect(large.outdated, "\(url.lastPathComponent) marks the offline approximation")
            try expect(!grid.outdated, "\(url.lastPathComponent) shows its finished Grid picture offline without a mark")
            for (name, preview) in [("large picture", large), ("Grid picture", grid)] {
                try expect(bytes(preview.image)[0] >= 250, "\(url.lastPathComponent) keeps its clear corner white in the offline \(name)")
            }
        }
    }

    private static func memoryChecks(_ chart: CGImage, folder: URL) async throws {
        let needed = UInt64(Double(Shot.width * Shot.height) * Imaging.bytesPerPixel / 0.75)
        let room = Imaging(previews: folder, memory: needed + 100), tight = Imaging(previews: folder, memory: needed - 100)
        _ = try await develop(chart, on: room, edits: Edits())
        do {
            _ = try await develop(chart, on: tight, edits: Edits())
            throw Failure("FAIL a picture larger than memory was accepted")
        } catch {
            try expect(error.localizedDescription == "This photo is too large to edit on this Mac. It needs about 1 GB of memory.",
                       "a picture that needs more memory than the Mac has is refused, found \(error.localizedDescription)")
        }
    }

    // JPEG, HEIC, PNG and TIFF keep their own colours without edits, and Develop
    // shows what the JPEG export will contain.
    private static func pictureChecks(_ engine: Imaging, folder: URL) async throws {
        let viewer = Imaging(previews: folder, memory: 16 << 30)
        for (type, space, depth) in [(UTType.jpeg, CGColorSpace.sRGB, 8), (.heic, CGColorSpace.displayP3, 8),
                                     (.png, CGColorSpace.adobeRGB1998, 16), (.tiff, CGColorSpace.rommrgb, 16)] {
            let name = type.preferredFilenameExtension ?? "", url = folder.appending(path: "chart." + name)
            let source = try chart(width: 2600, height: 1800, space: space, grain: 0.25, deep: depth == 16)
            guard let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw Failure(name) }
            CGImageDestinationAddImage(file, source, [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
            guard CGImageDestinationFinalize(file) else { throw Failure(name) }
            var photo = try await engine.ingest(url)
            // Compare with the file, not the chart. Encoders lose different amounts from Mac to Mac.
            guard let reader = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(reader, 0, nil) else { throw Failure(name) }
            let plain = try await engine.preview(photo, edge: 2048), untouched = try difference(decoded, plain, scaled: true)
            let encoder = try difference(source, decoded).size
            print("Picture \(name): unedited mean \(untouched.size) of 255, encoder \(encoder)")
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
                try expect(matches(mean, label == "every control" ? .maximum : .ordinary), "\(name) with \(label) exports its Develop preview")
            }
            photo.edits = Edits()
            try await maskChecks(photo, engine: engine, folder: folder, label: name)

            // Move within the same saved area after a turn and crop. Compare
            // every 16-bit channel with an independent draw at the new position.
            photo.edits = try editFixture([.crop, .shadows, .grain, .sharpening])
            let centre = CGRect(x: 540, y: 510, width: 180, height: 120)
            let next = centre.offsetBy(dx: 96, dy: 0)
            _ = try await viewer.nativeImage(photo, rect: centre, pan: true)
            await viewer.engine.retainOnly(photo.digest)
            let saved = await viewer.engine.hasPanDetail
            guard let moved = try await viewer.nativeImage(photo, rect: next, pan: true)?.dataProvider?.data,
                  let fresh = try await viewer.nativeImage(photo, rect: next)?.dataProvider?.data else {
                throw Failure("Missing full-size section")
            }
            try expect(saved && moved as Data == fresh as Data, "\(name) keeps the same detail after a pan on a turned crop")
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
