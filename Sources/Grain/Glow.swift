import GrainZig

/// The glows of a photo, one of each style at most and in the order of the menu.
/// The order has no effect on the picture.
package struct GlowList: Codable, Hashable, Sendable {
    private enum Version: UInt8, Codable { case first = 1 }
    private let version: Version
    private let entries: [Entry]

    private struct Entry: Codable, Hashable, Sendable {
        let style: UInt32
        let amount, range, spread, warmth, direction, softness: Float
        let enabled: Bool

        init(_ g: sg_glow) {
            style = g.style
            amount = g.amount
            range = g.range
            spread = g.spread
            warmth = g.warmth
            direction = g.direction
            softness = g.softness
            enabled = g.enabled
        }

        var value: sg_glow {
            sg_glow(style: style, amount: amount, range: range, spread: spread,
                    warmth: warmth, direction: direction, softness: softness, enabled: enabled)
        }
    }

    package init(_ list: sg_glow_list) {
        version = .first
        entries = withUnsafeBytes(of: list.entries) { bytes in
            Self.oneOfEach(bytes.bindMemory(to: sg_glow.self).prefix(Int(list.count)).map(Entry.init))
        }
    }

    private init(_ entries: [Entry]) { (version, self.entries) = (.first, entries) }

    private static func oneOfEach(_ found: [Entry]) -> [Entry] {
        (0..<UInt32(SG_MAX_GLOWS)).compactMap { style in found.first { $0.style == style } }
    }

    package init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
        version = try record.decode(Version.self, forKey: .version)
        let found = try record.decode([Entry].self, forKey: .entries)
        guard found.allSatisfy({ $0.style < SG_MAX_GLOWS }) else {
            throw DecodingError.dataCorruptedError(forKey: .entries, in: record, debugDescription: "Invalid glow list.")
        }
        entries = Self.oneOfEach(found)
    }

    package var glows: [sg_glow] { entries.map(\.value) }
    /// The one the sliders belong to. Without that style it is the first.
    package func shown(_ style: UInt32) -> sg_glow? { (entries.first { $0.style == style } ?? entries.first)?.value }

    package func setting(_ key: WritableKeyPath<sg_glow, Float>, to amount: Float, on style: UInt32) -> GlowList {
        GlowList(entries.map { entry in
            var glow = entry.value
            if glow.style == style { glow[keyPath: key] = amount }
            return Entry(glow)
        })
    }

    package var active: Bool { entries.contains { $0.enabled && $0.amount > 0 } }

    package var value: sg_glow_list {
        var list = sg_glow_list()
        list.count = UInt32(entries.count)
        withUnsafeMutableBytes(of: &list.entries) {
            let target = $0.bindMemory(to: sg_glow.self)
            for (i, entry) in entries.enumerated() { target[i] = entry.value }
        }
        return list
    }
}
