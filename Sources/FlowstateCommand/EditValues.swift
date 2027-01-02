import CoreFoundation
import Foundation
import Grain

/// A sparse recipe in Develop's units. The edit record remains the project's
/// Codable type and is never used as the hand-written input format.
package struct EditValues: Sendable {
    struct Slider: Encodable {
        let key, name, group, description: String
        let range: [Double]
        let start, value: Double?
        let unit: String
        let template: String

        enum CodingKeys: String, CodingKey {
            case key, name, group, description, range, start, value, unit
        }
    }

    private struct Field: Sendable {
        let control: EditControl
        let key: String
        let path: [String]
        let colourChannel: Bool

        init(_ control: EditControl, replacing names: [String] = [], colourChannel: Bool = false) {
            self.control = control
            self.colourChannel = colourChannel
            func expand(_ path: String) -> [String] {
                var names = names[...]
                return path.split(separator: ".").map { $0 == "*" ? names.popFirst() ?? "*" : String($0) }
            }
            key = expand(control.editKey).joined(separator: ".")
            path = expand(control.slider.path)
        }
    }

    private static let fields: [Field] = EditControl.allCases.flatMap { control -> [Field] in
        return switch control {
        case .grayMix, .mixerHue, .mixerSaturation, .mixerLuminance:
            ColourEdits.names.map { Field(control, replacing: [$0], colourChannel: control != .grayMix) }
        case .gradingHue, .gradingSaturation, .gradingLuminance:
            ColourEdits.zones.map { Field(control, replacing: [$0], colourChannel: true) }
        case .primaryHue, .primarySaturation:
            ColourEdits.primaryNames.map { Field(control, replacing: [$0], colourChannel: true) }
        case .curvePoint:
            ["composite", "red", "green", "blue"].flatMap { channel in
                ["0", "1"].map { Field(control, replacing: [channel, $0]) }
            }
        case .glowAmount, .glowRange, .glowSpread, .glowWarmth, .glowSoftness, .glowDirection,
             .healSize, .healFeather, .healOpacity, .healThreshold,
             .brushSize, .brushFeather, .brushFlow, .maskAmount, .gradientFeather, .maskLow, .maskHigh, .maskWidth:
            [] // These sliders need a mask, a Heal pin or a Glow entry.
        default: [Field(control)]
        }
    }

    static let profiles = Profile.allCases.map(\.title)
    private static let filmControls: [EditControl] = [.filmStrength, .filmPush, .filmGrain]
    private static let splitControls: [EditControl] = [.curveShadowSplit, .curveMidtoneSplit, .curveHighlightSplit]

    struct Notes: Encodable {
        var noEffect = [String]()
        var used = [String: Double]()
    }

    private struct Change: Sendable {
        let field: Field
        let input: Double

        var number: Double {
            let slider = field.control.slider
            return SliderScale(slider.range, digits: slider.digits).rounded(input)
        }
    }

    private var changes: [Change] = []
    var used: [String: Double] {
        var values = [String: Double]()
        for change in changes {
            let number = change.number
            if number != change.input { values[change.field.key] = number }
        }
        return values
    }
    private var profile: Profile?
    private var grain: GrainType?

    static func number(_ value: Any) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }

    static func given(_ input: Any?) -> String {
        guard let input else { return "null" }
        if let text = input as? String { return "the text " + String(reflecting: text) }
        if let value = input as? NSNumber {
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return value.boolValue ? "true" : "false" }
            return value.doubleValue.formatted(.number.locale(Locale(identifier: "en_GB"))
                .grouping(.never).precision(.significantDigits(1...15)))
        }
        return String(reflecting: input)
    }

    func notes(for edits: Edits) -> Notes {
        let mono = edits.profile.isMonochrome
        let inactive: [String] = changes.compactMap { change in
            let field = change.field
            return switch field.control {
            case .grayMix: mono ? nil : field.key
            case .mixerHue, .mixerSaturation, .mixerLuminance, .vibrance, .saturation: mono ? field.key : nil
            case .lumaDetail, .lumaContrast: (edits.finishing?.luminance ?? 0) == 0 ? field.key : nil
            case .radius, .sharpenDetail, .edgeMask: (edits.finishing?.sharpen ?? 0) == 0 ? field.key : nil
            case .chromaDetail, .chromaSmoothness: (edits.finishing?.chroma ?? 0) == 0 ? field.key : nil
            case .lensMidpoint: (edits.finishing?.lensAmount ?? 0) == 0 ? field.key : nil
            case .grainSize, .grainRoughness: (edits.finishing?.grain ?? 0) == 0 ? field.key : nil
            case .vignetteMidpoint, .vignetteRoundness, .vignetteFeather: (edits.finishing?.amount ?? 0) == 0 ? field.key : nil
            case .vignetteHighlights: (edits.finishing?.amount ?? 0) >= 0 ? field.key : nil
            default: nil
            }
        }
        return Notes(noEffect: inactive, used: used)
    }

    init(_ values: [String: Any], raw: Bool?) throws {
        var problems = [String]()
        if let value = values["profile"] {
            if let title = value as? String, let selected = Profile.allCases.first(where: { $0.title == title }) {
                profile = selected
            } else {
                problems.append("Profile got \(Self.given(value)). Choose one of \(Self.profiles.joined(separator: ", ")).")
            }
        }
        if let value = values["grainType"] {
            if let text = value as? String, let selected = GrainType(rawValue: text) {
                grain = selected
            } else {
                problems.append("Grain Type got \(Self.given(value)). Choose one of \(GrainType.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
        }
        for key in values.keys.sorted() where key != "profile" && key != "grainType" {
            do { try add(key, value: values[key], raw: raw) }
            catch { problems.append(error.localizedDescription) }
        }
        guard problems.isEmpty else { throw Failure(problems.joined(separator: " ")) }
        let splits = Self.splitControls.compactMap { control in
            changes.first(where: { $0.field.control == control })?.input
        }
        try Self.checkSplits(splits)
    }

    private mutating func add(_ key: String, value: Any?, raw: Bool?) throws {
        if raw == nil, ["temp", "temperature", "tint", "angle"].contains(key) {
            throw Failure("\(key) needs a photo.")
        }
        guard let field = Self.fields.first(where: { $0.key == key && Self.available($0.control, raw: raw) }) else {
            if key == "temp", raw == false {
                throw Failure("Temp in RAW kelvin is unavailable on this photo. Use temperature.")
            }
            if key == "temperature", raw != false { throw Failure("Use temp on this RAW.") }
            let remedy = Self.nearestKey(to: key, raw: raw).map {
                $0.lowercased() == key.lowercased() ? " Use \($0)." : " Did you mean \($0)?"
            } ?? ""
            throw Failure("Unknown edit field \(key).\(remedy)")
        }
        let control = field.control
        if Self.filmControls.contains(control) {
            guard let film = profile?.film else { throw Failure("\(control.slider.name) (\(key)) needs a film in profile.") }
            if control == .filmPush, !film.key.supportsPush { throw Failure("\(film.key.title) has no Push slider. Omit \(key).") }
        }
        let number = value.flatMap(Self.number) ?? .nan
        try control.validate(number, given: Self.given(value))
        changes.append(Change(field: field, input: number))
    }

    private static func nearestKey(to key: String, raw: Bool?) -> String? {
        guard key.utf8.count <= 80 else { return nil }
        func letters(_ text: String) -> [UInt8] {
            text.lowercased().utf8.filter { (97...122).contains($0) || (48...57).contains($0) }
        }
        let input = letters(key)
        guard !input.isEmpty else { return nil }
        let keys = fields.filter { available($0.control, raw: raw) }.map(\.key) + ["profile", "grainType"]
        var nearest: String?
        var best = input.count > 4 ? 3 : 2
        for candidate in keys {
            let reference = letters(candidate)
            guard abs(input.count - reference.count) < best else { continue }
            var row = Array(0...reference.count)
            for (i, letter) in input.enumerated() {
                var previous = row[0]
                row[0] = i + 1
                for (j, other) in reference.enumerated() {
                    let above = row[j + 1]
                    row[j + 1] = min(previous + (letter == other ? 0 : 1), above + 1, row[j] + 1)
                    previous = above
                }
            }
            let distance = row[reference.count]
            if distance < best {
                best = distance
                nearest = candidate
            }
        }
        return nearest
    }

    private static func available(_ control: EditControl, raw: Bool?) -> Bool {
        switch control {
        case .rawTemperature, .rawTint: raw == true
        case .temperature, .tint: raw != true
        default: true
        }
    }

    private static func splitRange(_ control: EditControl, curves: CurveEdits) -> ClosedRange<Double>? {
        switch control {
        case .curveShadowSplit: 1...(curves.midtoneSplit - 1)
        case .curveMidtoneSplit: (curves.shadowSplit + 1)...(curves.highlightSplit - 1)
        case .curveHighlightSplit: (curves.midtoneSplit + 1)...99
        default: nil
        }
    }

    private static let splitOrder = "Curve boundaries must run from Shadows to Midtones to Highlights, at least one step apart."

    static func checkSplits(_ splits: [Double]) throws {
        guard zip(splits, splits.dropFirst()).allSatisfy({ $0 + 1 <= $1 }) else {
            let values = splits.map { given($0) }.joined(separator: ", ")
            throw CommandError(.input, "\(splitOrder) Got [\(values)].")
        }
    }

    var needsAsShot: Bool { changes.contains { $0.field.control == .rawTemperature || $0.field.control == .rawTint } }

    func applying(to source: Photo, asShot: WhiteBalance?) throws -> Photo {
        var photo = source
        photo.edits = try applying(to: source.edits, initial: source.initialEdits, size: source.uprightSize, asShot: asShot)
        return photo
    }

    func applying(to edits: Edits, initial: Edits, size: CGSize, asShot: WhiteBalance?) throws -> Edits {
        var edits = edits
        let splitChanges = changes.filter { Self.splitControls.contains($0.field.control) }
        if let change = splitChanges.first {
            let current = edits.curves ?? CurveEdits()
            if splitChanges.count == 1, let allowed = Self.splitRange(change.field.control, curves: current) {
                do { try change.field.control.validate(change.input, given: Self.given(change.input), range: allowed) }
                catch { throw CommandError(.input, "\(Self.splitOrder) \(error.localizedDescription)") }
            }
            let byControl = Self.splitControls.map { control in splitChanges.first { $0.field.control == control } }
            let input = byControl.enumerated().map { offset, change in
                change?.input ?? current.splits[offset + 1]
            }
            try Self.checkSplits(input)
            let rounded = byControl.enumerated().map { offset, change in
                change?.number ?? current.splits[offset + 1]
            }
            try Self.checkSplits(rounded)
        }
        if needsAsShot {
            guard var white = edits.white ?? asShot, let asShot else { throw Failure("This RAW has no As Shot white balance.") }
            for change in changes {
                if change.field.control == .rawTemperature { white.temperature = change.number }
                if change.field.control == .rawTint { white.tint = change.number }
            }
            edits.white = abs(white.temperature - asShot.temperature) < 0.5 && abs(white.tint - asShot.tint) < 0.5 ? nil : white
        }
        if let profile, profile != edits.profile, profile.film == nil || profile.film?.key != edits.profile.film?.key {
            edits.profile = profile
        }
        if let grain {
            if edits.finishing == nil { edits.finishing = initial.finishing ?? FinishingEdits() }
            edits.finishing?.grainType = grain
        }
        if let angle = changes.first(where: { $0.field.control == .cropAngle })?.number {
            let shown = edits.turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
            edits.setCrop(edits.cropFrame(photo: shown).turned(to: EditControl.cropAngle.stored(angle)))
        }
        let defaults = try Self.object(Edits.neutralGroups)
        var record = try Self.object(edits)
        let channel = try Self.object(ColourControl())
        for change in changes {
            let field = change.field
            switch field.control {
            case .rawTemperature, .rawTint, .cropAngle: break
            default:
                let key = field.path[0]
                if record[key] == nil { record[key] = defaults[key] }
                if field.colourChannel, let colour = record["colour"] as? [String: Any] {
                    let path = field.path
                    let bands = colour[path[1]] as? [String: Any]
                    if bands?[path[2]] == nil {
                        record = Self.setting(channel, at: path.prefix(3), in: record) as? [String: Any] ?? record
                    }
                }
                let stored = field.control.stored(change.number)
                record = Self.setting(stored, at: field.path[...], in: record) as? [String: Any] ?? record
            }
        }
        return try JSONDecoder().decode(Edits.self, from: JSONSerialization.data(withJSONObject: record))
    }

    static func sliders(_ photo: Photo?, asShot: WhiteBalance?) throws -> [Slider] {
        let edits = try object(photo?.edits ?? Edits())
        let initial = try object(photo?.initialEdits ?? Edits())
        let defaults = try object(Edits.neutralGroups)
        let raw = photo?.isRaw
        return fields.compactMap { field in
            let control = field.control
            guard available(control, raw: raw) else { return nil }
            if control == .filmPush, photo?.edits.profile.film?.key.supportsPush == false { return nil }
            let display = control.slider(for: photo)
            let range = splitRange(control, curves: photo?.edits.curves ?? CurveEdits()) ?? display.range
            func sliderValue(_ record: [String: Any]) -> Double? {
                let stored = lookup(field.path[...], in: record) ?? lookup(field.path[...], in: defaults)
                if let stored, let number = number(stored) {
                    let scale = pow(10.0, Double(display.digits))
                    return (control.displayed(number) * scale).rounded() / scale
                }
                if control == .rawTemperature { return asShot?.temperature.rounded() }
                if control == .rawTint { return asShot?.tint.rounded() }
                return display.start
            }
            return Slider(key: field.key, name: display.name, group: display.group, description: display.action,
                          range: [range.lowerBound, range.upperBound], start: sliderValue(initial), value: sliderValue(edits), unit: display.unit, template: control.editKey)
        }
    }

    static func object(_ value: some Encodable) throws -> [String: Any] {
        guard let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] else {
            throw Failure("Expected edit settings.")
        }
        return fields
    }

    private static func lookup(_ path: ArraySlice<String>, in value: Any?) -> Any? {
        guard let key = path.first else { return value }
        if let items = value as? [Any], let index = Int(key), items.indices.contains(index) {
            return lookup(path.dropFirst(), in: items[index])
        }
        return lookup(path.dropFirst(), in: (value as? [String: Any])?[key])
    }

    private static func setting(_ value: Any, at path: ArraySlice<String>, in current: Any?) -> Any {
        guard let key = path.first else { return value }
        if var items = current as? [Any], let index = Int(key), items.indices.contains(index) {
            items[index] = setting(value, at: path.dropFirst(), in: items[index])
            return items
        }
        var fields = current as? [String: Any] ?? [:]
        fields[key] = setting(value, at: path.dropFirst(), in: fields[key])
        return fields
    }
    /// AppChecks reads the recipe through the same parser as the CLI and MCP.
    package static func panelKeys(_ photo: Photo, asShot: WhiteBalance?) throws -> Set<String> {
        Set(try sliders(photo, asShot: asShot).map(\.key))
    }

    package static func panelValues(_ key: String, _ photo: Photo, asShot: WhiteBalance?) throws -> [Double]? {
        guard let slider = try sliders(photo, asShot: asShot).first(where: { $0.key == key }) else { return nil }
        return slider.range + [slider.start ?? slider.value].compactMap { $0 }
    }

    package static func checkPanelValue(_ key: String, control: EditControl, value: Double,
                                        before: Photo, actual: Edits, asShot: WhiteBalance?) throws {
        guard let field = fields.first(where: { $0.key == key && $0.control == control }) else {
            throw Failure("No recipe field for this panel's \(key).")
        }
        var input: [String: Any] = [key: value]
        if before.edits.profile.film != nil { input["profile"] = before.edits.profile.title }
        let expected = try EditValues(input, raw: before.isRaw).applying(to: before, asShot: asShot).edits
        if control == .cropAngle {
            guard actual.framing == expected.framing else {
                throw Failure("\(key) at \(value): panel framing \(String(describing: actual.framing)), recipe \(String(describing: expected.framing)).")
            }
            return
        }
        let defaults = try object(Edits.neutralGroups)
        func number(_ edits: Edits) throws -> Double? {
            let record = try object(edits)
            if control == .rawTemperature { return (edits.white ?? asShot)?.temperature }
            if control == .rawTint { return (edits.white ?? asShot)?.tint }
            let value = lookup(field.path[...], in: record) ?? lookup(field.path[...], in: defaults)
            return value.flatMap(Self.number) ?? control.slider.start.map(control.stored)
        }
        let a = try number(actual), b = try number(expected)
        guard let a, let b, abs(a - b) <= 1e-10 else {
            throw Failure("\(key) at \(value): panel stored \(String(describing: a)), recipe \(String(describing: b)).")
        }
    }

    package static func checkPanelRecord(_ edits: Edits, raw: Bool) throws {
        let bytes = try JSONEncoder().encode(EditRecord(renderingVersion: Rendering.current, edits: edits))
        guard try EditRecord.read(bytes, raw: raw).edits == edits else {
            throw Failure("The panel's edits changed on a full record round trip.")
        }
    }
}
