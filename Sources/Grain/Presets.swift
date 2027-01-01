import GrainZig
import Foundation

package func skippedPhotoNames(_ photos: [String]) -> String {
    let names = photos.prefix(3).joined(separator: ", ")
    return photos.count > 3 ? names + " and \((photos.count - 3).formatted()) more" : names
}

private extension Profile {
    // A preset that brings a film replaces the whole profile. A treatment
    // alone can uncover a colour film that V put behind Monochrome.
    func applyingPreset(_ incoming: Profile) -> Profile {
        switch incoming {
        case .film: return incoming
        case .mono: return isMonochrome ? self : .mono
        case .colour:
            guard case .film(let stock) = self, !stock.key.monochrome else { return .colour }
            return isMonochrome ? toggled : self
        }
    }
}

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
    /// Every reading of the file. Another program can change it under the same name.
    package let reading = UUID()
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
    private var perspective: Perspective?
    private var sourceSize: CGSize?
    private var sourceOrientation: Int?
    private var framing: CropFraming?
    private(set) var transformInCrop = false
    private let glow: GlowList?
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
        glow = nil
        pointCurves = [:]
    }

    private enum Channel: String, CaseIterable, Sendable {
        case composite = "ToneCurvePV2012"
        case red = "ToneCurvePV2012Red"
        case green = "ToneCurvePV2012Green"
        case blue = "ToneCurvePV2012Blue"
    }

    package static func discover(in roots: [URL], within home: URL? = nil) -> PresetScan {
        // A saved location or a link inside it can also lead out of a disposable home.
        let boundary = home?.resolvingSymlinksInPath().pathComponents
        func allowed(_ url: URL) -> Bool {
            guard let boundary else { return true }
            return url.resolvingSymlinksInPath().pathComponents.starts(with: boundary)
        }
        let files = FileManager.default
        var result = PresetScan()
        var paths = Set<URL>()
        for root in roots {
            guard root.isFileURL else {
                result.failures.append("Choose local files or folders.")
                continue
            }
            guard allowed(root) else { continue }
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
        for path in paths.sorted(by: { $0.path < $1.path }) where allowed(path) {
            do { result.presets.append(try Preset(url: path)) }
            catch { result.failures.append("Cannot load \(path.lastPathComponent).") }
        }
        return result
    }

    /// What a preset does to one photo, in the words of the Develop panels. A part of which only some
    /// settings can be used counts as adapted, as does a profile mapped to sliders.
    package struct Effect: Codable, Equatable, Sendable {
        var applied: Bool { !changes.isEmpty || !adapted.isEmpty }
        package let changes, adapted, skipped: [String]
    }

    package func effect(on photo: Photo?) -> Effect {
        effect(on: photo, omitted: photo.map(omissions) ?? [])
    }

    private func effect(on photo: Photo?, omitted: [String]) -> Effect {
        if let saved {
            let applied = photo.map { saved.applicable(raw: $0.isRaw) } ?? saved.groups
            var skipped = saved.groups.subtracting(applied).map(\.title)
            if let photo, !canAddMasks(to: photo) { skipped.append(EditGroup.masks.title) }
            let groups = Set(omitted.map { key in
                switch key {
                case "Crop": EditGroup.crop.title
                case "PerspectiveRotate": EditGroup.rotation.title
                default: EditGroup.transform.title
                }
            })
            let changes = supported.filter { !skipped.contains($0) && !groups.contains($0) }
            return Effect(changes: changes, adapted: [], skipped: skipped + Self.labels(omitted) + unsupported)
        }
        let (included, omitted) = support(omitting: omitted)
        let used = Self.labels(included)
        var unused = Self.labels(omitted.filter { $0 != Self.maskField || lockedMasks.isEmpty })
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
            ("Vignette style", ["PostCropVignetteStyle"]),
            ("Remove Chromatic Aberration", ["AutoLateralCA"]),
            ("Lens Blur", ["LensBlur"]),
            ("Missing camera profile", ["MissingCameraProfile"]),
            ("Profile", ["Look", "CameraProfile", "ProfileName", "RequiresRGBTables"]),
            ("Black and white", ["ConvertToGrayscale", "GrayMixer", "AutoGrayscaleMix"]),
            ("White balance", ["WhiteBalance", "Temperature", "Tint", "IncrementalT"]),
            ("Tone curve", ["ToneCurve", "Parametric", "CurveRefineSaturation"]),
            ("Colour grading", ["SplitToning", "ColorGrade"]),
            ("Colour mixer", ["HueAdjustment", "SaturationAdjustment", "LuminanceAdjustment", "PointColor"]),
            ("Sharpening", ["Sharp"]),
            ("Noise reduction", ["LuminanceSmoothing", "LuminanceNoise", "ColorNoise"]),
            ("Lens corrections", ["LensProfile", "EmbeddedLens", "LensManual", "Vignette", "AutoLateralCA", "Defringe", "ChromaticAberration"]),
            ("Upright", ["PerspectiveUpright", "Upright"]),
            ("Vertical", ["PerspectiveVertical"]),
            ("Horizontal", ["PerspectiveHorizontal"]),
            ("Aspect", ["PerspectiveAspect"]),
            ("Rotate", ["PerspectiveRotate"]),
            ("Scale", ["PerspectiveScale"]),
            ("X", ["PerspectiveX"]),
            ("Y", ["PerspectiveY"]),
            ("Transform", ["Perspective"]),
            ("Vignette", ["PostCropVignette"]),
            ("Glow", ["Glow"]),
            ("Grain", ["Grain"]),
            ("Calibration", ["ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"]),
            ("Crop", ["Crop"]),
            ("Healing", ["Retouch", "RedEye"]),
            ("Masks", ["Mask", "LocalCorrections", "PaintBased", "GradientBased", "CircularGradientBased"]),
        ]
        var result = [String]()
        for key in keys {
            let part = parts.first { $0.1.contains { key.hasPrefix($0) } }?.0
            let label = maskTitles[key] ?? part ?? plain(key)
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

    private static let grayscale = "ConvertToGrayscale"
    package static let maskField = "MaskGroupBasedCorrections"
    /// Where Lightroom keeps masks, now and in presets from before its Masking panel.
    package static let maskTitles = [maskField: "Masks", "LocalCorrections": "Masks", "PaintBasedCorrections": "Brush masks",
                                     "GradientBasedCorrections": "Linear gradient masks", "CircularGradientBasedCorrections": "Radial gradient masks"]

    // A preset has no aspect ratio until it is applied to a photo.
    private static let manual: Set<String> = ["PerspectiveRotate", "PerspectiveScale", "PerspectiveX", "PerspectiveY"]

    private func translated(_ turned: TurnedSize) -> [String: Double]? {
        guard !Self.manual.isDisjoint(with: controls.keys) else { return [:] }
        let size = turned.size
        var angle = controls["PerspectiveRotate"] ?? 0, scale = controls["PerspectiveScale"] ?? 100
        var x = controls["PerspectiveX"] ?? 0, y = controls["PerspectiveY"] ?? 0
        guard sg_preset_axes(size.width, size.height, Int64(turned.orientation), &angle, &scale, &x, &y) else { return nil }
        var result = ["PerspectiveRotate": angle, "PerspectiveScale": scale, "PerspectiveX": x, "PerspectiveY": y]
        // A preset can specify just one axis. Leave the other slider untouched.
        let swapped = (5...8).contains(turned.orientation)
        if controls["PerspectiveX"] == nil { result[swapped ? "PerspectiveY" : "PerspectiveX"] = nil }
        if controls["PerspectiveY"] == nil { result[swapped ? "PerspectiveX" : "PerspectiveY"] = nil }
        if controls["PerspectiveRotate"] == nil { result["PerspectiveRotate"] = nil }
        if controls["PerspectiveScale"] == nil { result["PerspectiveScale"] = nil }
        return result
    }

    private func omissions(on photo: Photo) -> [String] {
        guard !Self.manual.isDisjoint(with: controls.keys) ||
                saved?.groups.isDisjoint(with: [.rotation, .transform, .crop]) == false else { return [] }
        return applying(to: photo).omitted
    }

    package func support(on photo: Photo) -> (supported: [String], unsupported: [String]) {
        support(omitting: omissions(on: photo))
    }

    func support(omitting keys: [String]) -> (supported: [String], unsupported: [String]) {
        (supported.filter { !keys.contains($0) }, unsupported + keys)
    }

    /// Two settings can miss the same number of photos but different recipients.
    package static func transformNotice(_ omissions: [(photo: String, keys: [String])]) -> String? {
        var recipients = [String: [Int]](), order = [String]()
        for (index, item) in omissions.enumerated() where !item.keys.isEmpty {
            for name in labels(item.keys) {
                if recipients[name] == nil { order.append(name) }
                recipients[name, default: []].append(index)
            }
        }
        guard !order.isEmpty else { return nil }
        var messages = [String](), seen = Set<[Int]>()
        for name in order {
            guard let indices = recipients[name], seen.insert(indices).inserted else { continue }
            let settings = order.filter { recipients[$0] == indices }.formatted(.list(type: .and))
            // One member of a pair can accept a setting that the other cannot.
            let count = omissions.count == 1 ? "this photo" : "\(indices.count) of " + PhotoCount.fileLabel(omissions.count)
            let photos = skippedPhotoNames(indices.map { omissions[$0].photo })
            messages.append("\(settings) left out on \(count) · \(photos).")
        }
        return messages.joined(separator: " ")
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

    private init(url: URL) throws {
        let invalid = Failure("Invalid or unsupported preset.")
        let limit = 8 * 1024 * 1024
        let suffix = url.pathExtension.lowercased()
        guard Self.extensions.contains(suffix),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit else { throw invalid }
        try self.init(url: url, data: data, source: suffix == "xmp" ? SG_XMP : SG_TEMPLATE)
    }

    enum TranslationFailure: Error {
        case unknownProcess, invalid
    }

    package init(url: URL, data: Data, source: sg_preset_source, width: Int = 0, height: Int = 0, orientation: Int = 0) throws {
        var handle: OpaquePointer?
        let status = data.withUnsafeBytes {
            sg_preset_translate(source, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &handle)
        }
        if status == 5 { throw TranslationFailure.unknownProcess }
        guard status == 0, let handle, let edits = sg_preset_settings(handle)?.pointee.develop?.pointee else {
            throw TranslationFailure.invalid
        }
        defer { sg_preset_release(handle) }
        let info = sg_preset_info(handle)
        id = url
        name = info.title.map { String(cString: $0) } ?? url.deletingPathExtension().lastPathComponent
        let parent = url.deletingLastPathComponent()
        group = info.group.map { String(cString: $0) } ??
            (Self.defaultLocations.contains { $0.standardizedFileURL.path == parent.path } ? "User presets" : parent.lastPathComponent)
        whiteMode = info.mode
        func keys(_ read: (Int) -> UnsafePointer<CChar>?) -> [String] {
            var result = [String]()
            while let key = read(result.count) { result.append(String(cString: key)) }
            return result
        }
        requestedProfiles = keys { sg_preset_requested(handle, $0) }
        var used = keys { sg_preset_key(handle, true, $0) }
        var ignored = keys { sg_preset_key(handle, false, $0) }
        var settings = [String: Double](), adapted = [String: Double]()
        var index = 0
        while let entry = sg_preset_control(handle, index)?.pointee {
            let key = String(cString: entry.key)
            settings[key] = entry.value
            if entry.adapted { adapted[key] = entry.value }
            index += 1
        }
        if width > 0, height > 0 {
            sourceOrientation = orientation
            sourceSize = Photo.uprightSize(width: width, height: height, orientation: orientation)
        }
        adaptedControls = adapted
        if info.treatment {
            let mono = sg_preset_profile(handle) == SG_MONOCHROME
            let original = sg_preset_unavailable_profile(handle).map { String(cString: $0) }
            let label = original?.prefix(120).split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? "Profile"
            let sliders = adapted.isEmpty ? "" : mono ? ", Contrast, B&W Mix (Aqua, Blue)" : ", Saturation"
            adaptedProfile = "\(label) → \(mono ? Profile.mono.title : Profile.colour.title)\(sliders)"
        } else { adaptedProfile = nil }
        var curves = [Channel: PointCurve]()
        for (channel, list) in zip(Channel.allCases, [edits.curves.0, edits.curves.1, edits.curves.2, edits.curves.3])
            where used.contains(channel.rawValue) {
            let points = UnsafeBufferPointer(start: list.points, count: list.count)
            curves[channel] = points.isEmpty ? PointCurve() : PointCurve(points: points.map { CurvePoint($0.x, $0.y) })
        }
        if used.contains("PerspectiveUpright") {
            let matrix = withUnsafeBytes(of: edits.upright) { Array($0.bindMemory(to: Double.self)) }
            if matrix != [1,0,0,0,1,0,0,0,1] { perspective = Perspective(.lightroom, matrix) }
        }
        pointCurves = curves
        glow = edits.glow.count > 0 ? GlowList(edits.glow) : nil
        if info.crop {
            framing = CropFraming.fromSensor(rect: [edits.crop.0, edits.crop.1, edits.crop.2, edits.crop.3],
                                             angle: edits.straighten, width: width, height: height, orientation: orientation)
            if framing != nil { used.append("Crop") } else { ignored.append("Crop") }
        }
        if let crop = framing, let size = sourceSize, !Self.manual.isDisjoint(with: settings.keys),
           !ignored.contains(where: { $0.hasPrefix("Perspective") }) {
            let rect = crop.rect
            var frame = sg_crop_open(.init(left: rect[0], top: rect[1], right: rect[2], bottom: rect[3]),
                                     crop.angle, size.width, size.height, 0)
            if sg_preset_inset(handle, size.width, size.height, Int64(orientation), &frame) {
                let box = sg_crop_store(frame, size.width, size.height, 0)
                framing = CropFraming(rect: [box.left, box.top, box.right, box.bottom], angle: frame.degrees)
                transformInCrop = true
                for key in Self.manual { settings[key] = nil }
            }
        }
        controls = settings
        let record = MaskSet.preset(handle)
        let items = try record.map { try MaskSet($0).items(width: 3, height: 2) } ?? []
        masks = items.filter { !$0.locked }
        lockedMasks = items.filter(\.locked)
        maskRecord = masks.isEmpty ? nil : record
        supported = used.sorted()
        unsupported = ignored.sorted()
    }

    private static func assign(_ key: String, _ value: Double, to edits: inout Edits) {
        var basic = edits.basic ?? BasicEdits()
        if key == grayscale {
            basic.profile = basic.profile.applyingPreset(value == 1 ? .mono : .colour)
            edits.basic = basic == BasicEdits() ? nil : basic
            return
        }
        var curves = edits.curves ?? CurveEdits()
        var colour = edits.colour ?? ColourEdits()
        var finishing = edits.finishing ?? FinishingEdits()
        if basic.assign(key, value: value) { edits.basic = basic }
        else if curves.assign(key, value: value) { edits.curves = curves }
        else if colour.assign(key, value: value) { edits.colour = colour == ColourEdits() ? nil : colour }
        else if finishing.assign(key, value: value) { edits.finishing = finishing }
    }

    /// False when the photo's own masks can't be combined with the preset's, which then stay away.
    package func canAddMasks(to photo: Photo) -> Bool {
        let saved = saved.flatMap { $0.groups.contains(.masks) ? $0.edits.masks : nil }
        guard let added = maskRecord ?? saved, let own = photo.edits.masks else { return true }
        return MaskSet.add(added, to: own) != nil
    }

    /// A saved crop has to fit the photo, so its sides have to be known.
    package func needsOrientation(of photo: Photo) -> Bool {
        guard let saved, saved.groups.contains(.crop), saved.edits.framing != nil, saved.cropSize != nil else { return false }
        return photo.needsOrientation
    }

    /// The parts that only some photos go without, such as White Balance from a RAW on a JPEG.
    package func missing(on photo: Photo, omitted: [String]) -> [String] {
        let everywhere = effect(on: nil).skipped
        return effect(on: photo, omitted: omitted).skipped.filter { !everywhere.contains($0) }
    }

    @discardableResult package func apply(to photo: inout Photo) -> [String] {
        let result = applying(to: photo)
        photo.edits = result.edits
        return result.omitted
    }

    package func applying(to photo: Photo) -> Edits.Transfer {
        applying(to: photo, catalogueTurns: 0)
    }

    func applying(to photo: Photo, catalogueTurns: Int) -> Edits.Transfer {
        applying(to: photo.edits, raw: photo.isRaw, upright: sourceSize ?? photo.uprightSize,
                 orientation: sourceOrientation ?? photo.exifOrientation ?? photo.orientationRead ?? 1,
                 catalogueTurns: catalogueTurns, omitCrop: needsOrientation(of: photo))
    }

    func apply(to edits: inout Edits, raw: Bool = false, size: CGSize? = nil) {
        edits = applying(to: edits, raw: raw, upright: sourceSize ?? size ?? .zero, orientation: sourceOrientation ?? 1).edits
    }

    private func applying(to original: Edits, raw: Bool, upright: CGSize, orientation: Int,
                          catalogueTurns: Int = 0, omitCrop: Bool = false) -> Edits.Transfer {
        var edits = original
        let size = TurnedSize(upright: upright, turns: original.turns, orientation: orientation)
        let manual = translated(size)
        merge(into: &edits, raw: raw, manual: manual ?? [:], omitCrop: omitCrop)
        // The catalogue describes the picture after its turn. Store the
        // frame relative to the file before checking the finished edits.
        if catalogueTurns != 0 {
            let frame = edits.cropFrame(photo: upright)
            edits.turns = catalogueTurns
            edits.setCrop(frame)
        }
        let file = TurnedSize(upright: upright, turns: catalogueTurns).size
        if raw, edits.finishing == nil, original.finishing != nil || saved?.groups.contains(.colorNoise) == true {
            edits.finishing = FinishingEdits()
        }
        if !raw, saved == nil, edits.finishing == FinishingEdits() { edits.finishing = nil }
        var result = original.receiving(edits, upright: file, cropFrom: omitCrop ? nil : saved?.cropSize)
        if omitCrop { result.omitted.append("Crop") }
        if saved != nil { return result }
        if manual == nil { result.omitted = supported.filter(Self.manual.contains); return result }
        guard !result.omitted.isEmpty, (5...8).contains(orientation) else { return result }
        // Report the slider in the incoming file even when EXIF swapped the axes.
        result.omitted = result.omitted.map { key in
            switch key {
            case "PerspectiveX": "PerspectiveY"
            case "PerspectiveY": "PerspectiveX"
            default: key
            }
        }
        return result
    }

    private func merge(into edits: inout Edits, raw: Bool, manual: [String: Double], omitCrop: Bool) {
        if let saved {
            // Hover can show the other settings while the drive is silent.
            // Don't fit either the incoming crop or the one already there.
            var groups = saved.applicable(raw: raw)
            if omitCrop { groups.remove(.crop) }
            var incoming = saved.edits
            if groups.contains(.profile) {
                incoming.profile = edits.profile.applyingPreset(incoming.profile)
            }
            edits.apply(incoming, groups: groups.subtracting([.masks]))
            if groups.contains(.masks), let masks = saved.edits.masks {
                edits.masks = MaskSet.add(masks, to: edits.masks) ?? edits.masks
            }
            return
        }
        if supported.contains("PerspectiveUpright") {
            var finish = edits.finishing ?? FinishingEdits()
            finish.perspective = perspective
            edits.finishing = finish
        }
        if let framing { edits.framing = framing }
        // An Amount of zero turns every glow off.
        if controls["Glow"] != nil { edits.glow = glow }
        // Treatment may clear a neutral Basic record. Apply it first so
        // explicitly supplied zero sliders survive in either field order.
        if let mono = controls[Self.grayscale] { Self.assign(Self.grayscale, mono, to: &edits) }
        for (key, value) in manual { Self.assign(key, value, to: &edits) }
        for (key, value) in controls where key != Self.grayscale && !Self.manual.contains(key) {
            Self.assign(key, value, to: &edits)
        }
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
            // A finished picture has less room to warm than a RAW.
            if let value = controls["Temperature"] { edits.warmth = min(value, 3500) }
            if let value = controls["Tint"] { edits.tint = value }
        }
    }
}
