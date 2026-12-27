import GrainZig
import Foundation

package struct PresetScan: Sendable {
    package internal(set) var presets = [Preset]()
    package internal(set) var failures = [String]()
}

package struct Preset: Identifiable, Sendable {
    package static let adobeSettings = URL.applicationSupportDirectory.appending(path: "Adobe/CameraRaw/Settings")
    package static let legacySettings = URL.applicationSupportDirectory.appending(path: "Adobe/Lightroom/Develop Presets")
    package static let defaultLocations = [adobeSettings, legacySettings]
    package static let extensions = ["xmp", "lrtemplate"]
    package private(set) var saved: SavedSettings?
    package let id: URL
    package let name: String
    /// The heading Lightroom files this preset under, or else its folder.
    package let group: String
    package let supported: [String]
    package let unsupported: [String]
    // Local UI only. Never include imported profile names or digests in diagnostics.
    /// Masks that apply, and those kept without an effect. Their names belong to
    /// the preset's author, so they too stay out of diagnostics.
    package let masks, lockedMasks: [MaskItem]
    private let maskRecord: MaskRecord?
    package let adaptedProfile: String?
    package let adaptedControls: [String: Double]
    private let requestedProfiles: [String]
    private let whiteMode: sg_white_mode
    package var automaticWhiteBalance: Bool { whiteMode == SG_WB_AUTO }
    private let controls: [String: Double]
    private let pointCurves: [Channel: PointCurve]

    init(url: URL, name: String, folder: String, saved: SavedSettings, skipped: [String]) {
        id = url
        self.name = name
        group = folder
        self.saved = saved
        masks = []
        lockedMasks = []
        maskRecord = nil
        supported = EditGroup.allCases.filter(saved.groups.contains).map(\.title)
        unsupported = skipped.sorted()
        adaptedProfile = nil
        adaptedControls = [:]
        requestedProfiles = []
        whiteMode = SG_WB_MANUAL
        controls = [:]
        pointCurves = [:]
    }

    private enum Channel: String, Sendable {
        case composite = "ToneCurvePV2012"
        case red = "ToneCurvePV2012Red"
        case green = "ToneCurvePV2012Green"
        case blue = "ToneCurvePV2012Blue"
    }

    package static func discover(in roots: [URL] = defaultLocations) -> PresetScan {
        let files = FileManager.default
        var result = PresetScan()
        var paths = Set<URL>()
        for root in roots {
            guard root.isFileURL else {
                result.failures.append("Choose local files or folders.")
                continue
            }
            if defaultLocations.contains(root) && !files.fileExists(atPath: root.path) { continue }
            do {
                if try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    var unreadable = false
                    guard let entries = files.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                         errorHandler: { _, _ in unreadable = true; return true }) else {
                        throw Failure("Cannot read folder.")
                    }
                    for case let file as URL in entries where extensions.contains(file.pathExtension.lowercased()) {
                        paths.insert(file.standardizedFileURL)
                    }
                    if unreadable { result.failures.append("Some preset folders could not be read.") }
                } else {
                    paths.insert(root.standardizedFileURL)
                }
            } catch { result.failures.append("Cannot read \(root.lastPathComponent).") }
        }
        for path in paths.sorted(by: { $0.path < $1.path }) {
            do { result.presets.append(try Preset(url: path)) }
            catch { result.failures.append("Cannot load \(path.lastPathComponent).") }
        }
        return result
    }

    /// What a preset does to one photo, in the words of the Develop panels. A part of which only some
    /// settings can be used counts as adapted, as does a profile mapped to sliders.
    package struct Effect: Equatable, Sendable {
        package let changes, adapted, skipped: [String]
    }

    package func effect(on photo: Photo?) -> Effect {
        if let saved {
            let applied = photo.map { saved.applicable(raw: $0.isRaw) } ?? saved.groups
            let skipped = saved.groups.subtracting(applied).map(\.title)
            return Effect(changes: supported.filter { !skipped.contains($0) }, adapted: [], skipped: skipped + unsupported)
        }
        let used = Self.labels(supported)
        var unused = Self.labels(unsupported.filter { $0 != Self.maskField || lockedMasks.isEmpty })
        unused += lockedMasks.map { "\($0.name) (\($0.lockedTitle) mask)" }
        if let photo, !canAddMasks(to: photo) { unused.append("Masks") }
        let treatment = adaptedProfile != nil ? Self.labels([Self.grayscale] + Array(adaptedControls.keys)) : []
        let adapted = used.filter { unused.contains($0) || treatment.contains($0) }
        return Effect(changes: used.filter { !adapted.contains($0) }, adapted: adapted, skipped: unused.filter { !adapted.contains($0) })
    }

    /// What people call the settings behind Camera Raw's field names. Several fields can be one part.
    /// Fields that only describe the file are left out.
    package static func labels(_ keys: [String]) -> [String] {
        let parts: [(String, [String])] = [
            ("", ["ProcessVersion", "Version", "ToneCurveName", "HasCrop", "AlreadyApplied"]),
            ("Masks", Array(maskTitles.keys)),
            ("Profile", ["Look", "CameraProfile", "ProfileName", "RequiresRGBTables"]),
            ("Black and white", ["ConvertToGrayscale", "GrayMixer", "AutoGrayscaleMix"]),
            ("White balance", ["WhiteBalance", "Temperature", "Tint", "IncrementalT"]),
            ("Tone curve", ["ToneCurve", "Parametric", "CurveRefineSaturation"]),
            ("Colour grading", ["SplitToning", "ColorGrade"]),
            ("Colour mixer", ["HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "PointColor"]),
            ("Sharpening", ["Sharp"]),
            ("Noise reduction", ["LuminanceSmoothing", "LuminanceNoise", "ColorNoise"]),
            ("Lens corrections", ["LensProfile", "EmbeddedLens", "LensManual", "Vignette", "AutoLateralCA", "Defringe", "ChromaticAberration"]),
            ("Transform", ["Perspective", "Upright"]),
            ("Vignette", ["PostCropVignette"]),
            ("Grain", ["Grain"]),
            ("Calibration", ["ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"]),
            ("Crop", ["Crop"]),
            ("Healing", ["Retouch", "RedEye"]),
            ("Masks", ["Mask", "PaintBased", "GradientBased", "CircularGradientBased"]),
        ]
        var result = [String]()
        for key in keys {
            let part = parts.first { $0.1.contains { key.hasPrefix($0) } }?.0
            let label = part ?? plain(key)
            if !label.isEmpty, !result.contains(label) { result.append(label) }
        }
        return result
    }

    // Exposure2012 reads as Exposure, and a name we do not know as its separate words.
    private static func plain(_ key: String) -> String {
        let name = key.hasSuffix("2012") ? String(key.dropLast(4)) : key
        var words = ""
        for letter in name {
            if letter.isUppercase, words.last?.isLowercase == true { words += " " + letter.lowercased() } else { words.append(letter) }
        }
        return words.replacingOccurrences(of: "Color", with: "Colour").replacingOccurrences(of: " color", with: " colour")
    }

    private static let crs = "http://ns.adobe.com/camera-raw-settings/1.0/"
    private static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let grayscale = "ConvertToGrayscale"
    package static let maskField = "MaskGroupBasedCorrections"
    /// Where Lightroom keeps masks, now and in presets from before its Masking panel.
    package static let maskTitles = [maskField: "Masks", "LocalCorrections": "Masks", "PaintBasedCorrections": "Brush masks",
                                     "GradientBasedCorrections": "Linear gradient masks", "CircularGradientBasedCorrections": "Radial gradient masks"]
    private static let profileFields = ["CameraProfile", "CameraProfileDigest", "ProfileName", "Look", "RGBTable", "LookTable"]

    package func support(on photo: Photo) -> (supported: [String], unsupported: [String]) {
        (supported, unsupported)
    }

    package struct LensReport: Encodable, Sendable {
        package let requested: [String]
        package let embeddedWarpRequired: Bool
        package let profileApplied = false
        package let pixelEffectVerified = false

        package init(photo: Photo, unsupported: [String]) {
            let toggle = "LensProfileEnable"
            let fields = [toggle, "LensProfileName", "LensProfileDigest", "LensProfileFilename",
                          "LensProfileSetup", "LensProfileIsEmbedded", "EmbeddedLensProfileName",
                          "EmbeddedLensProfileDigest", "EmbeddedLensProfileSetup"]
            requested = fields.filter(unsupported.contains)
            embeddedWarpRequired = photo.requiresLensWarp == true
        }
    }

    package struct ProfileReport: Encodable, Sendable {
        package let requested, applied: [String]
        package let nativeLook: String
    }

    package func profileReport(after edits: Edits) -> ProfileReport {
        ProfileReport(requested: requestedProfiles, applied: [], nativeLook: edits.profile.title)
    }

    private static let metadata: Set<String> = [
        "Name", "ShortName", "SortName", "Description", "Group", "Copyright", "UUID", "Version",
        "PresetType", "HasSettings", "Cluster", "ContactInfo"
    ]

    // Accept only one ordered RDF sequence of 8-bit input/output pairs.
    // Never flatten a nested mask or part of a malformed curve into a global edit.
    private static func pointCurve(_ node: XMLNode, channel: Channel) -> PointCurve? {
        func children(_ element: XMLElement) -> [XMLNode] {
            (element.children ?? []).filter {
                $0.kind != .text || $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) != ""
            }
        }
        guard let property = node as? XMLElement, property.attributes?.isEmpty != false else { return nil }
        let content = children(property)
        guard content.count == 1, let sequence = content.first as? XMLElement,
              sequence.uri == rdf, sequence.localName == "Seq", sequence.attributes?.isEmpty != false else { return nil }
        let items = children(sequence)
        guard (2...256).contains(items.count) else { return nil }
        var pairs = [(UInt8, UInt8)]()
        for item in items {
            guard let entry = item as? XMLElement, entry.uri == rdf, entry.localName == "li",
                  entry.attributes?.isEmpty != false, entry.children?.allSatisfy({ $0.kind == .text }) == true,
                  let pair = entry.stringValue?.split(separator: ",", omittingEmptySubsequences: false),
                  pair.count == 2, let x = UInt8(pair[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                  let y = UInt8(pair[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            pairs.append((x, y))
        }
        return pointCurve(pairs, channel: channel)
    }

    private static func pointCurve(_ pairs: [(UInt8, UInt8)], channel: Channel) -> PointCurve? {
        var points = pairs.map { CurvePoint(Double($0.0) / 255, Double($0.1) / 255) }
        // Keep the composite curve's toe and shoulder. On individual channels
        // extra knots bend the spline through the midtones and shift the hue.
        if channel == .composite, let first = points.first, let last = points.last {
            if first.x > 0 { points.insert(CurvePoint(0, first.y), at: 0) }
            if last.x < 1 { points.append(CurvePoint(1, last.y)) }
        }
        return PointCurve(points: points)
    }

    // Read only the treatment from the profile. Nested controls belong to the
    // profile, never to the global sliders or to a mask.
    private struct Treatment {
        let mono: Bool
        let name: String?
        let controls: [String: Double]

        init?(_ data: Data) {
            var preset: OpaquePointer?
            let status = data.withUnsafeBytes { sg_preset_read($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &preset) }
            guard status == 0, let preset else { return nil }
            defer { sg_preset_release(preset) }
            mono = sg_preset_profile(preset) == SG_MONOCHROME
            name = sg_preset_unavailable_profile(preset).map { String(cString: $0) }
            guard let edits = sg_preset_adapted(preset)?.pointee else { controls = [:]; return }
            controls = mono ? ["Contrast2012": 1 + Double(edits.contrast) / 200,
                               "GrayMixerAqua": Double(edits.grey_mix.4),
                               "GrayMixerBlue": Double(edits.grey_mix.5)]
                            : ["Saturation": 1 + Double(edits.saturation) / 100]
        }
    }

    private init(url: URL) throws {
        let invalid = Failure("Invalid or unsupported preset.")
        let limit = 8 * 1024 * 1024
        let suffix = url.pathExtension.lowercased()
        guard Self.extensions.contains(suffix),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit, !data.contains(0) else { throw invalid }
        if suffix == "lrtemplate" {
            try self.init(url: url, legacy: LegacyTemplate(data), data: data)
            return
        }
        guard let xml = String(data: data, encoding: .utf8),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw invalid }

        let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        guard let root = document.rootElement() else { throw invalid }
        let rdf: XMLElement
        if root.uri == Self.rdf && root.localName == "RDF" {
            rdf = root
        } else if root.uri == "adobe:ns:meta/", root.localName == "xmpmeta",
                  let element = root.elements(forLocalName: "RDF", uri: Self.rdf).first {
            rdf = element
        } else { throw invalid }

        // Only the outer Description contains global controls. Masks and profiles
        // may contain nested descriptions with identical field names.
        var fields = [String: String]()
        var curves = [Channel: PointCurve]()
        var ignored = Set<String>()
        var title: String?, folder: String?
        for description in rdf.elements(forLocalName: "Description", uri: Self.rdf) {
            for node in (description.attributes ?? []) + (description.children ?? []) {
                guard node.uri == Self.crs, let key = node.localName else { continue }
                if key == "Look" {
                    ignored.insert(key)
                    continue
                }
                if let channel = Channel(rawValue: key) {
                    guard curves[channel] == nil, !ignored.contains(key), let curve = Self.pointCurve(node, channel: channel) else {
                        curves[channel] = nil
                        ignored.insert(key)
                        continue
                    }
                    curves[channel] = curve
                    continue
                }
                // Whether the masks are on is part of the masks.
                if key == "Enable" + Self.maskField { continue }
                // Room for masks, but none in it.
                if Self.maskTitles[key] != nil, (try? node.nodes(forXPath: ".//*[local-name()!='Seq']"))?.isEmpty == true { continue }
                let text = node.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if key == "Name" {
                    let alt = (node as? XMLElement)?.elements(forLocalName: "Alt", uri: Self.rdf).first
                    title = alt?.elements(forLocalName: "li", uri: Self.rdf).first?.stringValue ?? text
                }
                if key == "PresetType" && text == "Look" { ignored.insert("Look") }
                if key == "Group" {
                    let alt = (node as? XMLElement)?.elements(forLocalName: "Alt", uri: Self.rdf).first
                    folder = alt?.elements(forLocalName: "li", uri: Self.rdf).first?.stringValue ?? text
                }
                if Self.metadata.contains(key) || key.hasPrefix("AsShot") ||
                    key.hasPrefix("ShowIn") || key.hasPrefix("Supports") { continue }
                if key == "CameraModelRestriction" && text.isEmpty { continue }
                if key == "RequiresRGBTables" && ["false", "0"].contains(text.lowercased()) { continue }
                if node.children?.contains(where: { $0.kind == .element }) == true || fields[key] != nil {
                    ignored.insert(key)
                } else {
                    fields[key] = text
                }
            }
        }
        let masks = ignored.contains(Self.maskField) ? MaskSet.preset(data) : nil
        try self.init(url: url, title: title, group: folder, fields: fields, curves: curves, unmapped: ignored, data: data, masks: masks)
    }

    private init(url: URL, legacy: LegacyTemplate, data: Data) throws {
        var fields = [String: String]()
        var curves = [Channel: PointCurve]()
        var ignored = Set<String>()
        for (key, value) in legacy.settings {
            if let channel = Channel(rawValue: key), let pairs = value.points, let curve = Self.pointCurve(pairs, channel: channel) {
                curves[channel] = curve
            } else if let text = value.text {
                fields[key] = text
            } else if case .table(let fields, let items) = value, fields.isEmpty, items.isEmpty, Self.maskTitles[key] != nil {
                // Room for masks, but none in it.
                continue
            } else {
                // A nested setting (e.g. a mask) must never become a global edit.
                ignored.insert(key)
            }
        }
        try self.init(url: url, title: legacy.title, group: nil, fields: fields, curves: curves, unmapped: ignored, data: data)
    }

    private init(url: URL, title: String?, group folder: String?, fields: [String: String], curves: [Channel: PointCurve],
                 unmapped: Set<String>, data: Data, masks record: MaskRecord? = nil) throws {
        var ignored = unmapped
        let items = record.flatMap { try? MaskSet($0) }?.items(width: 3, height: 2) ?? []
        masks = items.filter { !$0.locked }
        lockedMasks = items.filter(\.locked)
        // Nothing to draw is no reason to take a photo's own masks away.
        maskRecord = masks.isEmpty ? nil : record
        if maskRecord != nil, lockedMasks.isEmpty { ignored.remove(Self.maskField) }
        var settings = [String: Double]()
        if let value = fields[Self.grayscale], !ignored.contains(Self.grayscale) {
            switch value.lowercased() {
            case "true", "1": settings[Self.grayscale] = 1
            case "false", "0": settings[Self.grayscale] = 0
            default: ignored.insert(Self.grayscale)
            }
        }
        requestedProfiles = Self.profileFields.filter { fields[$0] != nil || ignored.contains($0) }
        for key in requestedProfiles { ignored.insert(key) }
        if !requestedProfiles.isEmpty, let treatment = Treatment(data),
           treatment.name != nil || treatment.mono || fields["ProfileName"] != nil || fields["CameraProfile"] != nil {
            settings[Self.grayscale] = treatment.mono ? 1 : 0
            ignored.subtract(requestedProfiles)
            let source = treatment.name?.prefix(120).split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? "Profile"
            adaptedControls = treatment.controls
            let sliders = treatment.controls.isEmpty ? "" : treatment.mono ? ", Contrast, B&W Mix (Aqua, Blue)" : ", Saturation"
            adaptedProfile = "\(source) → \(treatment.mono ? Profile.mono.title : Profile.colour.title)\(sliders)"
        } else {
            adaptedProfile = nil
            adaptedControls = [:]
        }
        whiteMode = ignored.contains("WhiteBalance") ? SG_WB_UNSUPPORTED : sg_preset_white_mode(fields["WhiteBalance"] ?? "")
        let asShot = whiteMode == SG_WB_AS_SHOT
        for (key, text) in fields where !ignored.contains(key) && !requestedProfiles.contains(key) && key != "WhiteBalance" && key != Self.grayscale {
            if whiteMode != SG_WB_MANUAL && (key == "Temperature" || key == "Tint") {
                if !asShot { ignored.insert(key) }
                continue
            }
            // flowstate only uses manual B&W Mix values.
            if key == "AutoGrayscaleMix", ["false", "0"].contains(text.lowercased()) { continue }
            guard let value = Double(text), value.isFinite else { ignored.insert(key); continue }
            switch key {
            case "Exposure2012" where (-5...5).contains(value): settings[key] = value
            case "Contrast2012" where (-100...100).contains(value): settings[key] = 1 + value / 200
            case "Saturation" where (-100...100).contains(value): settings[key] = 1 + value / 100
            case "Vibrance" where (-100...100).contains(value): settings[key] = value / 100
            case "Temperature" where (2000...10000).contains(value): settings[key] = value - 6500
            case "Tint" where (-150...150).contains(value): settings[key] = value
            default:
                var sample = Edits()
                if Self.applyExtra(key, value, to: &sample) { settings[key] = value }
                else { ignored.insert(key) }
            }
        }
        // Old and new names can target the same slider. Resolve conflicts
        // after validation so an invalid setting cannot displace a valid one.
        for (legacy, current) in [
            ("SplitToningShadowHue", "ColorGradeShadowHue"),
            ("SplitToningShadowSaturation", "ColorGradeShadowSat"),
            ("SplitToningHighlightHue", "ColorGradeHighlightHue"),
            ("SplitToningHighlightSaturation", "ColorGradeHighlightSat"),
            ("SplitToningBalance", "ColorGradeBalance"),
        ] {
            if let old = settings[legacy], let new = settings[current], old != new {
                settings[legacy] = nil
                ignored.insert(legacy)
            }
        }
        if !asShot, fields["WhiteBalance"] != nil,
           whiteMode != SG_WB_MANUAL || settings["Temperature"] == nil || settings["Tint"] == nil {
            ignored.insert("WhiteBalance")
        }
        guard asShot || !settings.isEmpty || !curves.isEmpty || !ignored.isEmpty || maskRecord != nil else { throw Failure("No preset settings.") }
        id = url
        name = title.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
        let parent = url.deletingLastPathComponent()
        group = folder.flatMap { $0.isEmpty ? nil : $0 } ??
            (Self.defaultLocations.contains { $0.standardizedFileURL.path == parent.path } ? "User presets" : parent.lastPathComponent)
        settings.merge(adaptedControls) { _, adapted in adapted }
        controls = settings
        pointCurves = curves
        supported = (Array(settings.keys) + curves.keys.map(\.rawValue) + (asShot ? ["WhiteBalance"] : []) +
                     (maskRecord != nil ? [Self.maskField] : [])).sorted()
        unsupported = ignored.sorted()
    }

    private static func applyExtra(_ key: String, _ value: Double, to edits: inout Edits) -> Bool {
        var basic = edits.basic ?? BasicEdits()
        if key == grayscale {
            basic.profile = basic.profile.treatment(monochrome: value == 1)
            edits.basic = basic == BasicEdits() ? nil : basic
            return true
        }
        var curves = edits.curves ?? CurveEdits()
        var colour = edits.colour ?? ColourEdits()
        var finishing = edits.finishing ?? FinishingEdits()
        if basic.setXMP(key, value: value) { edits.basic = basic }
        else if curves.setXMP(key, value: value) { edits.curves = curves }
        else if colour.setXMP(key, value: value) { edits.colour = colour == ColourEdits() ? nil : colour }
        else if finishing.setXMP(key, value: value) { edits.finishing = finishing }
        else { return false }
        return true
    }

    /// False when the photo's own masks can't be combined with the preset's, which then stay away.
    package func canAddMasks(to photo: Photo) -> Bool {
        guard let maskRecord, let own = photo.edits.masks else { return true }
        return MaskSet.add(maskRecord, to: own) != nil
    }

    package func apply(to photo: inout Photo) {
        apply(to: &photo.edits, raw: photo.isRaw)
        if saved == nil, photo.edits.finishing == FinishingEdits() { photo.edits.finishing = nil }
    }

    package func apply(to edits: inout Edits, raw: Bool = false) {
        if let saved {
            edits.apply(saved.edits, groups: saved.applicable(raw: raw))
            return
        }
        for (key, value) in controls { _ = Self.applyExtra(key, value, to: &edits) }
        // Drawn masks are work, so the preset's join them.
        if let maskRecord, let masked = MaskSet.add(maskRecord, to: edits.masks) {
            edits.masks = masked
        }
        if !pointCurves.isEmpty {
            var curves = edits.curves ?? CurveEdits()
            for (channel, curve) in pointCurves {
                switch channel {
                case .composite: curves.composite = curve
                case .red: curves.red = curve
                case .green: curves.green = curve
                case .blue: curves.blue = curve
                }
            }
            edits.curves = curves
        }
        if let value = controls["Exposure2012"] { edits.exposure = value }
        if let value = controls["Contrast2012"] { edits.contrast = value }
        if let value = controls["Saturation"] { edits.saturation = value }
        if let value = controls["Vibrance"] { edits.vibrance = value }
        let asShot = whiteMode == SG_WB_AS_SHOT
        if raw {
            // Lightroom always writes the pair. One alone needs the photo's own white.
            if asShot { edits.white = nil }
            else if let temperature = controls["Temperature"].map({ $0 + 6500 }) ?? edits.white?.temperature,
                    let tint = controls["Tint"] ?? edits.white?.tint {
                edits.white = WhiteBalance(temperature, tint)
            }
        } else if asShot {
            edits.warmth = 0
            edits.tint = nil
        } else {
            if let value = controls["Temperature"] { edits.warmth = value }
            if let value = controls["Tint"] { edits.tint = value }
        }
    }
}
