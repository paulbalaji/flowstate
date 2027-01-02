import Foundation
import os
import GrainZig

// Only visible tiles and sliders keep tables warm. Dropping the cache
// also keeps a late tile render from putting its table back after a fold.
package final class FilmCache: @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock(initialState: (users: 0, cache: FilmCache?.none))
    fileprivate let tables = NSCache<NSString, FilmTable>()
    private init() { tables.countLimit = 12 }

    package static func showing(_ visible: Bool) {
        state.withLock {
            $0.users += visible ? 1 : -1
            if $0.users == 0 {
                $0.cache?.tables.removeAllObjects()
                $0.cache = nil
            } else if $0.cache == nil {
                $0.cache = FilmCache()
            }
        }
    }

    fileprivate static var active: FilmCache? { state.withLock { $0.cache } }
}

private final class FilmTable {
    let profile: sg_film_profile

    private init(_ value: sg_film_profile) { profile = value }
    deinit { sg_film_release(profile.table) }

    static func get(_ film: Film, mix: [Float], raw: Bool) throws -> FilmTable {
        let id = "\(raw)/\(film.key.rawValue)/\(film.push)/\(mix)" as NSString
        let cache = FilmCache.active
        if let cached = cache?.tables.object(forKey: id) { return cached }
        var profile = sg_film_profile()
        guard sg_film_build(film.key.rawValue, film.push, mix, !raw, &profile) else {
            throw Failure("Could not prepare the \(film.key.title) profile.")
        }
        let table = FilmTable(profile)
        cache?.tables.setObject(table, forKey: id)
        return table
    }
}

// The one place that turns saved Develop settings into the engine's. Exposure,
// Temp and Tint act before these, on the RAW or on the light of a finished picture.
extension Edits {
    // Saved settings that the engine cannot draw yet. The checks fail when a row
    // is missing, or when one stays after its stage has arrived.
    package static let undrawn: [(setting: String, isSet: @Sendable (Edits) -> Bool)] = [
        ("Lens corrections off", { !$0.lens })
    ]

    // The curve points live only for the call. Edge 0 keeps the original size.
    package func withEngineSettings<T>(edge: Int, geometryOnly: Bool = false, raw: Bool = false, mixed: Bool = false, profileApplied: Bool = false, prepared: MaskSet? = nil,
                               _ body: (UnsafePointer<sg_develop_settings>) throws -> T) throws -> T {
        var settings = sg_develop_settings()
        sg_develop_defaults(&settings)
        settings.edge = edge
        frame(&settings)
        guard !geometryOnly else { return try body(&settings) }
        if let reason = masks?.brushFailure { throw Failure(reason) }
        tone(&settings)
        let film = profile.film
        let printFilm = (film?.strength ?? 0) > 0
        colour(&settings, printFilm: printFilm)
        var table: FilmTable?
        defer { withExtendedLifetime(table) {} }
        if let film {
            settings.film_grain = sg_film_grain(film.key.rawValue, Float(film.grain))
        }
        if printFilm, let film, !profileApplied || film.key.monochrome {
            let mix = ColourEdits.names.map { Float(film.key.monochrome ? colour?.grayMixer?[$0] ?? 0 : 0) }
            let active = try FilmTable.get(film, mix: mix, raw: raw)
            table = active
            settings.film = active.profile
            if profileApplied { settings.film.table = nil } // Only the paper tint remains.
            settings.film.strength = Float(film.strength / 100)
        }
        finish(&settings)
        if let glow { settings.glow = glow.value }
        // RAW colour noise was removed on the sensor grid before the profile.
        if raw { settings.chroma = 0 }
        // So was Noise, if the frame holds the cleaned mosaic.
        if mixed { (settings.luminance, settings.noise_done) = (0, true) }
        var local: OpaquePointer?
        defer { sg_masks_release(local) }
        defer { withExtendedLifetime(prepared) {} }
        if let prepared {
            if sg_masks_active(prepared.handle) { settings.masks = prepared.handle }
        } else if let masks {
            let status = Array(masks.json.utf8).withUnsafeBufferPointer {
                sg_masks_read($0.baseAddress, $0.count, &local)
            }
            guard status == 0 else {
                throw Failure(status == 3 ? "This photo’s masks were made in a newer version of flowstate." : "Could not read the saved masks.")
            }
            // Masks that change nothing must leave the photo exactly as it was.
            if sg_masks_active(local) { settings.masks = local }
        }
        let lines = curves.map { [$0.composite, $0.red, $0.green, $0.blue] } ?? []
        let knots = lines.map { $0.isIdentity ? [] : $0.knots }
        return try knots.flatMap(\.self).withUnsafeBufferPointer { points in
            var start = 0
            let curves = knots.map { line in
                defer { start += line.count }
                return sg_develop_curve(points: line.isEmpty ? nil : points.baseAddress.map { $0 + start }, count: line.count)
            }
            Self.fill(&settings.curves, curves)
            return try body(&settings)
        }
    }

    /// Only a finished transfer can be saved or shown in Try. Fit the incoming
    /// crop before checking the combination. A rejected crop is already in
    /// the recipient's coordinates and must never be fitted a second time.
    package struct Transfer: Sendable {
        package let edits: Edits
        package internal(set) var omitted: [String]

        fileprivate init(_ edits: Edits, _ omitted: [String]) {
            self.edits = edits
            self.omitted = omitted
        }
    }

    func receiving(_ change: Edits, upright: CGSize, cropFrom source: CGSize? = nil) -> Transfer {
        var proposed = change
        if let source, proposed.framing != nil, upright.width > 0, upright.height > 0 {
            let old = TurnedSize(upright: source, turns: proposed.turns).size
            let new = TurnedSize(upright: upright, turns: proposed.turns).size
            if abs(old.width / old.height - new.width / new.height) > 0.005 {
                proposed.setCrop(proposed.cropFrame(photo: old).moved(to: new))
            }
        }
        let old = finishing ?? FinishingEdits()
        var next = proposed.finishing ?? FinishingEdits()
        var keys = [String]()
        if old.rotation != next.rotation { keys.append("PerspectiveRotate") }
        if old.scale != next.scale { keys.append("PerspectiveScale") }
        if old.offsetX != next.offsetX { keys.append("PerspectiveX") }
        if old.offsetY != next.offsetY { keys.append("PerspectiveY") }
        let turned = turns % 2 != proposed.turns % 2
        // A copied crop can take away the border that a zoom out needs.
        let newFrame = old.scale < 100 && framing != proposed.framing
        guard !keys.isEmpty || newFrame || turned && (next.rotation != 0 || next.offsetX != 0 || next.offsetY != 0),
              !proposed.manualFits(upright) else { return Transfer(proposed, []) }
        var result = proposed
        (next.rotation, next.scale, next.offsetX, next.offsetY) = (old.rotation, old.scale, old.offsetX, old.offsetY)
        result.finishing = next == FinishingEdits() && finishing == nil ? nil : next
        if turned || newFrame, !result.manualFits(upright) {
            result.restoreCrop(self)
            keys.append("Crop")
        }
        return Transfer(result, keys)
    }

    /// The same edits once the photo itself has another shape. Everything keeps its
    /// place in the frame, and a crop its shape.
    package func fitted(from old: CGSize, to new: CGSize) -> Edits {
        var next = receiving(self, upright: new, cropFrom: old).edits
        if let repairs = try? next.repairs?.fitted(width: Int(new.width), height: Int(new.height)) { next.repairs = repairs }
        return next
    }

    private func manualFits(_ upright: CGSize) -> Bool {
        let size = TurnedSize(upright: upright, turns: turns).size
        var settings = sg_develop_settings()
        sg_develop_defaults(&settings)
        frame(&settings)
        return sg_manual_fits(size.width, size.height, &settings)
    }

    private func frame(_ settings: inout sg_develop_settings) {
        settings.turns = UInt32((turns % 4 + 4) % 4)
        if let framing {
            Self.fill(&settings.crop, framing.rect)
            settings.straighten = framing.angle
            settings.sensor_orientation = UInt32(framing.sensorOrientation ?? 0)
        } else if let ratio = crop.ratio {
            settings.crop_ratio = ratio
            settings.centre_x = centerX
            settings.centre_y = centerY
        }
        guard let finishing else { return }
        settings.distortion = Float(finishing.distortion)
        settings.lens_amount = Float(finishing.lensAmount)
        settings.lens_midpoint = Float(finishing.lensMidpoint)
        if let perspective = finishing.perspective {
            Self.fill(&settings.upright, perspective.matrix)
        }
        settings.vertical = Float(finishing.vertical)
        settings.horizontal = Float(finishing.horizontal)
        settings.rotation = Float(finishing.rotation)
        settings.aspect = Float(finishing.aspect)
        settings.scale = Float(finishing.scale)
        settings.offset_x = Float(finishing.offsetX)
        settings.offset_y = Float(finishing.offsetY)
    }

    private func tone(_ settings: inout sg_develop_settings) {
        settings.contrast = Self.percent((contrast - 1) * 200)
        if let basic {
            settings.whites = Float(basic.whites)
            settings.blacks = Float(basic.blacks)
            settings.highlights = Float(basic.highlights)
            settings.shadows = Float(basic.shadows)
            settings.texture = Float(basic.texture)
            settings.clarity = Float(basic.clarity)
            settings.dehaze = Float(basic.dehaze)
        }
        guard let curves else { return }
        Self.fill(&settings.regions, [curves.shadows, curves.darks, curves.lights, curves.highlights].map(Float.init))
        Self.fill(&settings.splits, curves.splits[1...3].map(Float.init))
    }

    // Monochrome keeps the colour settings for the return to colour.
    private func colour(_ settings: inout sg_develop_settings, printFilm: Bool) {
        settings.black_and_white = profile.isMonochrome && !printFilm
        if !profile.isMonochrome {
            settings.vibrance = Float((vibrance ?? 0) * 100)
            settings.saturation = Self.percent((saturation - 1) * 100)
        }
        guard let colour else { return }
        func controls(_ names: [String], _ values: [String: ColourControl]) -> [sg_control] {
            names.map { name in
                let value = values[name] ?? ColourControl()
                return sg_control(hue: value.hue, saturation: value.saturation, luminance: value.luminance)
            }
        }
        if profile.isMonochrome {
            if !printFilm { Self.fill(&settings.grey_mix, ColourEdits.names.map { Float(colour.grayMixer?[$0] ?? 0) }) }
        } else {
            Self.fill(&settings.mixer, controls(ColourEdits.names, colour.mixer))
        }
        Self.fill(&settings.grading, controls(ColourEdits.zones, colour.grading))
        settings.blending = Float(colour.blending)
        settings.balance = Float(colour.balance)
        let primaries = controls(ColourEdits.primaryNames, colour.primaries)
        settings.calibration.shadow_tint = Float(colour.shadowTint)
        Self.fill(&settings.calibration.hue, primaries.map { Float($0.hue) })
        Self.fill(&settings.calibration.saturation, primaries.map { Float($0.saturation) })
    }

    private func finish(_ settings: inout sg_develop_settings) {
        guard let finishing else { return }
        settings.luminance = Float(finishing.luminance)
        settings.luma_detail = Float(finishing.lumaDetail)
        settings.luma_contrast = Float(finishing.lumaContrast)
        settings.chroma = Float(finishing.chroma)
        settings.chroma_detail = Float(finishing.chromaDetail)
        settings.smoothness = Float(finishing.smoothness)
        settings.sharpen = Float(finishing.sharpen)
        settings.radius = Float(finishing.radius)
        settings.detail = Float(finishing.detail)
        settings.masking = Float(finishing.masking)
        settings.vignette = Float(finishing.amount)
        settings.midpoint = Float(finishing.midpoint)
        settings.roundness = Float(finishing.roundness)
        settings.feather = Float(finishing.feather)
        settings.vignette_highlights = Float(finishing.highlights)
        settings.grain_type = switch finishing.grainType {
        case .standard: 0
        case .speckled: 1
        case .coarse: 2
        case .nightColour: 3
        }
        settings.grain = Float(finishing.grain)
        settings.size = Float(finishing.size)
        settings.roughness = Float(finishing.roughness)
    }

    var hasGrain: Bool { finishing?.grain ?? 0 > 0 || profile.film?.grain ?? 0 > 0 }

    private static func percent(_ value: Double) -> Float { Float(max(-100, min(value, 100))) }

    // Light for a picture that arrives finished. Its own white is
    // 6500 K and 0.
    func withPictureSettings<T>(_ develop: UnsafePointer<sg_develop_settings>,
                                _ body: (inout sg_rgb_settings) throws -> T) rethrows -> T {
        var settings = sg_rgb_settings()
        settings.exposure_ev = exposure
        settings.temperature = max(2000, min(6500 + warmth, 50_000))
        settings.tint = max(-150, min(tint ?? 0, 150))
        settings.develop = develop
        return try body(&settings)
    }

    // C arrays arrive in Swift as tuples.
    private static func fill<Field, Value>(_ field: inout Field, _ values: [Value]) {
        withUnsafeMutableBytes(of: &field) { bytes in
            let slots = bytes.bindMemory(to: Value.self)
            for (index, value) in values.enumerated() where index < slots.count { slots[index] = value }
        }
    }
}

extension Photo {
    package func turning(_ step: Int, draft: Edits? = nil) -> Edits.Transfer {
        let original = draft ?? edits
        var value = original
        value.turns = Int(sg_rotate(Int32(truncatingIfNeeded: value.turns), Int32(step)))
        return original.receiving(value, upright: uprightSize)
    }

    package func receiving(_ snapshot: Snapshot) -> Edits.Transfer {
        edits.receiving(snapshot.edits, upright: uprightSize)
    }

    package func receiving(_ recovered: Edits) -> Edits.Transfer {
        edits.receiving(recovered, upright: uprightSize)
    }
}
