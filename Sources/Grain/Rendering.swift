import CryptoKit
import Foundation
import GrainZig

// Which renderer a photo's edits were made with. Version numbers are saved in
// catalogues, so never reuse one.
package struct Rendering: Codable, Hashable, Sendable {
    // The only version this build draws. Raising it moves every photo when its
    // catalogue opens. See Catalogue.loadUpdated. Older builds then refuse to open it.
    package static let current = 1 + updates.count

    /// Which photos look different since each version, from version 2 on. After update lists them.
    /// Add an entry to raise the version, and examples of both kinds of photo to updateListChecks.
    /// A photo has the edits it was saved with. Its profile only counts before version 3.
    private static let updates: [@Sendable (Photo, _ profile: String?) -> Bool] = [
        // 2, in 0.2.0. Finished pictures left Core Image.
        { photo, _ in !photo.isRaw && photo.hasMoreThanCrop },
        // 3, in 0.3.0. Every RAW has a new decoder. The old profiles, except Monochrome, became Colour.
        { photo, profile in
            if photo.isRaw || !["Standard", "Monochrome", Profile.colour.rawValue].contains(profile ?? "Standard") { return true }
            let edits = photo.edits, basic = edits.basic ?? BasicEdits(), mix = edits.profile.isMonochrome ? edits.colour?.grayMixer : nil
            return edits.exposure > 0 || (edits.vibrance ?? 0) != 0 || basic.shadows > 50 || basic.whites != 0 ||
                basic.texture != 0 || basic.clarity != 0 || basic.dehaze != 0 || (edits.finishing?.chroma ?? 0) > 0 ||
                edits.colour?.mixer.values.contains { $0 != ColourControl() } == true || mix?.values.contains { $0 != 0 } == true
        },
        // 4, in 0.4.0. Transform moved the photo inside its crop before.
        { photo, _ in
            let basic = photo.edits.basic ?? BasicEdits(), finish = photo.edits.finishing ?? FinishingEdits()
            return finish.grain > 0 || photo.showsAnotherPart || photo.isRaw &&
                (finish.chroma > 0 || basic.highlights != 0 || basic.shadows != 0 || basic.whites != 0 || basic.blacks != 0)
        },
        // 5, in 0.5.0. Transform and Distortion left empty edges before.
        { photo, _ in photo.showsAnotherPart },
        // 6, in 0.7.0. Mask Exposure comes before highlight recovery, in both directions.
        { photo, _ in photo.isRaw && photo.edits.masks?.changesExposure() == true },
        // 7, in 0.10.0. Follow Edges used to replay on filtered or repaired pixels.
        { photo, _ in
            if photo.phoneRAW && photo.proRAWColour == true && photo.modifiedGroups.isEmpty { return true }
            guard photo.isRaw, let record = photo.edits.masks, let book = record.book, let set = try? MaskSet(record),
                  withExtendedLifetime((book, set), { sg_brush_changes_edges(book.handle, set.handle) }) else { return false }
            if photo.edits.rawColour.amount > 0 { return true }
            guard let repairs = photo.edits.repairs else { return false }
            return (try? repairs.withSpots { spots in
                var item = sg_repair()
                return (0..<repairs.count).contains { sg_spots_item(spots, $0, &item) && item.opacity > 0 }
            }) == true
        },
        // 8, in 0.11.0. All changes share this decision with the preview cache.
        { photo, _ in photo.changesInEight == true }
    ]

    /// Whether a photo looks different after its update to a version.
    static func changes(_ photo: Photo, profile: String?, to version: Int) -> Bool {
        updates.prefix(version - 1).dropFirst(photo.renderingVersion - 1).contains { $0(photo, profile) }
    }

    package struct Earlier: Codable, Hashable, Sendable {
        package let version: Int
        package var edits: Edits
        package let profile: String?

        var relativeBalance: Bool {
            guard let profile else { return false }
            return ["Standard", "Vivid", "Soft", "Monochrome"].contains(profile)
        }
    }

    package var version = current
    // The edits as they were before the last update.
    package var earlier: Earlier?
    // Older updates can still identify the only saved preview of an offline RAW.
    package var history: [Earlier]?
    /// Every version this photo had before, the newest first.
    var previous: [Earlier] { ((history ?? []) + [earlier].compactMap(\.self)).reversed() }
}

extension Photo {
    // A displayed picture belongs to a particular copy, file and rendering
    // version. Unedited camera samples can still be shared by digest.
    package struct RenderID: Hashable, Sendable {
        let photo: Photo.ID
        let digest: String
        let version: Int
    }

    package var renderID: RenderID { RenderID(photo: id, digest: digest, version: renderingVersion) }

    /// Edits other than turns, a level crop or a lower Exposure.
    fileprivate var hasMoreThanCrop: Bool {
        var rest = self
        (rest.edits.turns, rest.edits.crop, rest.edits.exposure) = (0, .original, max(0, edits.exposure))
        if edits.framing?.angle == 0 { rest.edits.framing = nil }
        return rest.hasDeliveryEdits
    }

    /// Transform, Distortion and the crop no longer show what they did in this photo's version.
    fileprivate var showsAnotherPart: Bool {
        guard edits.finishing != nil else { return false }
        let size = uprightSize, sideways = CGSize(width: size.height, height: size.width)
        // The catalogue may not know yet which way up the photo is. Its original can be away.
        return (exifOrientation ?? orientationRead == nil ? [size, sideways] : [size]).contains { size in
            (try? edits.withEngineSettings(edge: 0, geometryOnly: true) {
                sg_develop_moved(Int(size.width), Int(size.height), $0, UInt32(renderingVersion))
            }) ?? true
        }
    }

    package var pendingBalance: Bool {
        edits.relativeBalance && isRaw
    }

    package mutating func resolveBalance(_ asShot: WhiteBalance) {
        guard pendingBalance else { return }
        edits.white = edits.rawWhite(asShot)
        edits.warmth = 0
        edits.tint = nil
    }

    // raw2 corrected blue lamps. raw3 corrects JPEG XL. Projects record
    // the camera but not the compression, so refresh this phone's RAWs once.
    package var rawDecoder: String { camera == "iPhone 18 Pro" ? "raw3" : "raw2" }

    fileprivate var phoneRAW: Bool { camera == "iPhone 18 Pro" && isRaw }
    var needsPhoneColour: Bool { phoneRAW && proRAWColour == nil }
    private var beforeSeven: Rendering.Earlier? { rendering?.previous.first { $0.version < 7 } }
    package var pendingPhoneColour: Bool {
        needsPhoneColour && beforeSeven != nil
    }

    func phoneColour(_ bytes: Data) -> Bool? {
        guard needsPhoneColour else { return nil }
        let result = bytes.withUnsafeBytes { sg_proraw_colour($0.bindMemory(to: UInt8.self).baseAddress, bytes.count) }
        return result < 0 ? nil : result == 1
    }

    // The decision to preserve a saved edit is made at upgrade, even offline.
    // While pending, only a frame with a usable map can act on that decision.
    package mutating func resolveColour(_ available: Bool) {
        proRAWColour = available
        if !available {
            edits.earlierProRAW = nil
            if var saved = snapshots {
                for i in saved.indices { saved[i].edits.earlierProRAW = nil }
                snapshots = saved
            }
        }
    }

    package var changedPhoneColour: Bool {
        guard proRAWColour == true, let earlier = beforeSeven else { return false }
        var previous = self
        previous.edits = earlier.edits
        return previous.modifiedGroups.isEmpty
    }

    // Nil means the original still needs checking. Reductions lack the
    // sensor noise measurement. ISO alone cannot stand in for it.
    fileprivate var changesInEight: Bool? {
        if !isRaw { return edits.exposure < 0 || edits.masks?.changesExposure(lowerOnly: true) == true }
        let amount = edits.rawColour.amount
        guard amount > 0 else { return false }
        return shadowLimit.map { amount > Float($0) }
    }

    // Use the edits at upgrade, even if a drive returns after an edit.
    private var shadowChangeAtUpdate: Bool? {
        guard renderingVersion == 8, let earlier = rendering?.earlier, earlier.version < 8, isRaw else { return false }
        var saved = self
        saved.edits = earlier.edits
        return saved.changesInEight
    }

    package var pendingShadows: Bool { shadowLimit == nil && shadowChangeAtUpdate == nil }
    package var changedShadows: Bool { shadowChangeAtUpdate == true }

    // Only the exact picture from before the update can keep its old name.
    // A later edit (including switching Colour Noise on) gets a fresh key.
    var previewVersion: Int {
        guard renderingVersion == 8, let prior = rendering?.earlier, (6...7).contains(prior.version),
              edits == prior.edits, changesInEight == false else { return renderingVersion }
        if prior.version == 6 {
            var previous = self
            previous.rendering?.version = 6
            if previous.needsPhoneColour || Rendering.changes(previous, profile: nil, to: 7) { return 8 }
        }
        return prior.version
    }

    package var renderingVersion: Int { max(1, rendering?.version ?? 1) }

    // Before version 7, an edited ProRAW preview had no Colour flag in its key.
    var beforeProRAWColour: Photo? {
        guard edits.earlierProRAW == true, let last = beforeSeven else { return nil }
        var prior = self
        prior.rendering?.version = last.version
        prior.edits.earlierProRAW = nil
        return prior
    }

    package mutating func updateRendering(to version: Int, previousProfile: String? = nil) {
        guard version > renderingVersion else { return }
        let earlier = Rendering.Earlier(version: renderingVersion, edits: edits, profile: previousProfile)
        var history = rendering?.history
        if let last = rendering?.earlier { history = (history ?? []) + [last] }
        if renderingVersion < 7, version >= 7, phoneRAW, proRAWColour != false {
            if !modifiedGroups.isEmpty { edits.earlierProRAW = true }
            // A snapshot stores a particular picture, even one taken before editing.
            if var saved = snapshots {
                for i in saved.indices { saved[i].edits.earlierProRAW = true }
                snapshots = saved
            }
        }
        rendering = Rendering(version: version, earlier: earlier, history: history)
        guard previousProfile != nil else { return }
        if isRaw {
            // A relative adjustment stays pending until this original is available.
            // A dormant absolute pair must never replace it.
            if earlier.relativeBalance {
                edits.white = nil
                if edits.tint == 0 { edits.tint = nil }
            } else {
                edits.warmth = 0
                edits.tint = nil
            }
        } else {
            edits.white = nil
        }
    }
}

extension Edits {
    package var relativeBalance: Bool {
        white == nil && (warmth != 0 || (tint ?? 0) != 0)
    }

    // Used for export too, even if the photo has never been opened in Develop.
    func rawWhite(_ asShot: WhiteBalance) -> WhiteBalance? {
        if let white { return white }
        guard warmth != 0 || (tint ?? 0) != 0 else { return nil }
        return WhiteBalance(min(50_000, max(2000, asShot.temperature + warmth)),
                            min(150, max(-150, asShot.tint + (tint ?? 0))))
    }
}

// Everything that decides the pixels of a saved picture. Previews, thumbnails
// and frames in memory all use this one key.
package struct PreviewKey: Hashable, Sendable {
    let digest: String
    let version: Int
    let decoder: String
    // The lens mode or correction of an unedited picture, or a hash of the edits
    // in a finished one.
    let picture: String

    package init(digest: String, version: Int, decoder: String, picture: String) {
        self.digest = digest
        self.version = version
        self.decoder = Self.token(decoder)
        self.picture = picture
    }

    package var file: String? {
        if decoder == "image", version == 1 { return "\(digest)-\(picture).jpg" }
        return "\(digest)-v\(version).\(decoder).none.\(picture).jpg"
    }

    // An embedded JPEG can replace a bad neutral iPhone render, never someone's edits.
    var edited: Bool { picture.hasPrefix("edits_") || picture.hasPrefix("grid_edits_") }

    // The version of a file that shows this same picture from another decoder,
    // profile revision or older renderer. Names from before versions existed,
    // such as digest-edge-1.jpg, are the first version from an unknown macOS.
    package func version(ofOlder name: String, profile: String? = nil) -> Int? {
        guard name.hasPrefix(digest + "-"), name.hasSuffix(".jpg") else { return nil }
        let parts = name.dropFirst(digest.count + 1).dropLast(4).split(separator: ".", omittingEmptySubsequences: false)
        guard let last = parts.last, last == picture else { return nil }
        if parts.count == 1 { return profile == nil ? 1 : nil }
        guard parts.count == 4, parts[0].first == "v", let found = Int(parts[0].dropFirst()), found <= version,
              found < 3 || parts[2] == "none"
        else { return nil }
        if decoder == "raw3", !edited, parts[1] != decoder { return nil }
        if let profile, !parts[2].hasPrefix(Self.token(profile) + "_") { return nil }
        return found
    }

    // Names a finished picture by its edits. Settings at their defaults don't count,
    // so adding one to a later build keeps the names of pictures saved before it.
    static func picture(_ edits: Edits) throws -> String {
        picture(edits: try json(edits), defaults: try json(defaults))
    }

    package static func picture(edits: Any, defaults: Any) -> String {
        let text = changes(edits, from: defaults, at: "").sorted().joined(separator: "\n")
        return "edits_" + hex(SHA256.hash(data: Data(text.utf8))).prefix(32)
    }

    package static func json(_ edits: Edits) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(edits))
    }

    // Every group of settings that is optional or keyed by name, at its defaults.
    // Framing has none, so compare it with a crop nobody makes.
    package static let defaults: Edits = {
        func controls(_ names: [String]) -> [String: ColourControl] {
            Dictionary(uniqueKeysWithValues: names.map { ($0, ColourControl()) })
        }
        var colour = ColourEdits()
        colour.mixer = controls(ColourEdits.names)
        colour.grading = controls(ColourEdits.zones)
        colour.primaries = controls(ColourEdits.primaryNames)
        var edits = Edits()
        edits.framing = CropFraming(rect: [0, 0, 1e-9, 1e-9], angle: 45)
        (edits.basic, edits.curves, edits.colour, edits.finishing) = (BasicEdits(), CurveEdits(), colour, FinishingEdits())
        return edits
    }()

    // One line per setting. Swift writes the numbers, since the system's JSON
    // text can change between macOS versions.
    private static func changes(_ value: Any, from normal: Any?, at path: String) -> [String] {
        if let fields = value as? [String: Any] {
            let defaults = normal as? [String: Any]
            return fields.flatMap { changes($1, from: defaults?[$0], at: path + "." + $0) }
        }
        if (value as? NSObject) == (normal as? NSObject) { return [] }
        if let list = value as? [Any] {
            let usual = (normal as? [Any])?.first
            return ["\(path)=\(list.count)"] + list.enumerated().flatMap { changes($1, from: usual, at: path + ".\($0)") }
        }
        return ["\(path)=\((value as? NSNumber).map { "\($0.doubleValue)" } ?? "\(value)")"]
    }

    static func token(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) })
    }

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
