import CryptoKit
import Foundation
import GrainZig

extension Edits {
    var sharpens: Bool {
        if (finishing?.sharpen ?? 0) > 0 { return true }
        guard let masks, let set = try? MaskSet(masks) else { return false }
        return withExtendedLifetime(set) { sg_masks_sharpen(set.handle) }
    }
}

// Which renderer a photo's edits were made with. Version numbers are saved in
// projects, so never reuse one.
package struct Rendering: Codable, Hashable, Sendable {
    // The only version this build draws. Raising it moves every photo when its
    // project opens. See Project.loadUpdated. Older builds then refuse to open it.
    package static let current = 1 + updates.count

    /// Which photos may look different since each version, from version 2 on.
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
            guard photo.isRaw, let record = photo.edits.masks, let book = record.book, let set = try? MaskSet(record),
                  withExtendedLifetime((book, set), { sg_brush_changes_edges(book.handle, set.handle) }) else { return false }
            if photo.edits.rawColour.amount > 0 { return true }
            return photo.edits.repairs?.active == true
        },
        // 8, in 0.11.0. The project knows the camera even offline, but cannot tell which photos have bright blues.
        { photo, _ in
            if photo.isRaw {
                if photo.camera.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "ILCE-7M4" { return true }
                return (photo.cameraSettings.iso ?? 0) >= 6400 && photo.edits.rawColour.amount > 0
            }
            return photo.edits.exposure < 0 || photo.edits.masks?.changesExposure(lowerOnly: true) == true
        },
        // 9, in 0.13.0. Fine Bayer detail can change even with Colour Noise off.
        // A project cannot distinguish a linear or reduced RAW from a mosaic offline.
        { photo, _ in photo.isRaw && photo.format != "RAF" },
        // 10, in 0.16.0. Clipped colours are rebuilt on every Bayer mosaic.
        // A project cannot tell offline whether anything in a photo clipped.
        { photo, _ in photo.isRaw && photo.format != "RAF" },
        // 11, in 0.17.0. Sharpening, warm colours, mosaic Noise and measured greens in noisy photos.
        { photo, _ in
            // Offline a project cannot tell which Sony lens tables apply or which DNGs list dead pixels.
            if photo.format == "ARW" || photo.format == "DNG" { return true }
            let mosaic = photo.isRaw && photo.format != "RAF"
            // ISO is a guide. Offline we can't measure noise.
            if mosaic, photo.cameraSettings.iso.map({ $0 > 400 }) ?? true { return true }
            func affected(_ edits: Edits) -> Bool {
                edits.sharpens || (mosaic && edits.cameraNoise.mixed) ||
                    (!edits.profile.isMonochrome && (edits.saturation != 1 || edits.masks?.changesSaturation == true))
            }
            return affected(photo.edits) || photo.snapshots?.contains { affected($0.edits) } == true
        },
        // 12, in 0.18.0. Only positive Shadows change, on the current picture.
        { photo, _ in
            let shadows = Float(photo.edits.basic?.shadows ?? 0)
            if shadows > 0 { return true }
            guard let masks = photo.edits.masks, let set = try? MaskSet(masks) else { return false }
            return withExtendedLifetime(set) { sg_masks_raise_shadows(set.handle, shadows) }
        },
        // 13, after 0.19.0. ORF colour and green phases, and RW2 missing sites.
        // A project cannot see these properties in the original while it is offline.
        { photo, _ in photo.format == "RW2" || photo.format == "ORF" }
    ]

    /// Whether to list the photo in After update.
    static func changes(_ photo: Photo, profile: String?, record: Data, to version: Int) throws -> Bool {
        if updates.prefix(version - 1).dropFirst(photo.renderingVersion - 1).contains(where: { $0(photo, profile) }) { return true }
        guard version >= 8, photo.renderingVersion < 8, photo.isRaw, photo.camera == "iPhone 18 Pro" else { return false }
        // Before 0.10.0 a project couldn't distinguish ProRAW from Bayer DNG.
        if photo.renderingVersion < 7 { return true }
        // Version 7 marked individual edits and snapshots. Read the marker only here.
        func marked(_ item: [String: Any]) -> Bool {
            (item["edits"] as? [String: Any])?["earlierProRAW"] as? Bool == true
        }
        let fields = try JSONSerialization.jsonObject(with: record) as? [String: Any] ?? [:]
        return marked(fields) || (fields["snapshots"] as? [[String: Any]])?.contains(where: marked) == true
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
        return rest.hasEdits
    }

    /// Transform, Distortion and the crop no longer show what they did in this photo's version.
    fileprivate var showsAnotherPart: Bool {
        guard edits.finishing != nil else { return false }
        let size = uprightSize, sideways = CGSize(width: size.height, height: size.width)
        // The project may not know yet which way up the photo is. Its original can be away.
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

    package var renderingVersion: Int { max(1, rendering?.version ?? 1) }

    package mutating func updateRendering(to version: Int, previousProfile: String? = nil) {
        guard version > renderingVersion else { return }
        let earlier = Rendering.Earlier(version: renderingVersion, edits: edits, profile: previousProfile)
        var history = rendering?.history
        if let last = rendering?.earlier { history = (history ?? []) + [last] }
        rendering = Rendering(version: version, earlier: earlier, history: history)
        // From v4 Add set Colour Noise to 25. Through v8, turning it off
        // could omit finishing entirely. Older imports started without it.
        if version >= 9, earlier.version < 9, isRaw, rendering?.previous.allSatisfy({ $0.version >= 4 }) == true {
            if edits.finishing == nil { edits.finishing = FinishingEdits() }
            if var saved = snapshots {
                for i in saved.indices where saved[i].edits.finishing == nil { saved[i].edits.finishing = FinishingEdits() }
                snapshots = saved
            }
        }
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
