import GrainZig

// Persist just the occupied entries. Keep list order for editing. The shared
// Develop stage sorts its own copy before adding light.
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

    package init(_ list: sg_glow_list) throws {
        guard list.count <= SG_MAX_GLOWS else { throw Failure("Too many glows.") }
        version = .first
        entries = withUnsafeBytes(of: list.entries) {
            $0.bindMemory(to: sg_glow.self).prefix(Int(list.count)).map(Entry.init)
        }
    }

    package init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
        version = try record.decode(Version.self, forKey: .version)
        entries = try record.decode([Entry].self, forKey: .entries)
        guard entries.count <= SG_MAX_GLOWS, entries.allSatisfy({ $0.style <= 4 }) else {
            throw DecodingError.dataCorruptedError(forKey: .entries, in: record, debugDescription: "Invalid glow list.")
        }
    }

    package var active: Bool { entries.contains { $0.enabled && $0.amount > 0 } }

    package var value: sg_glow_list {
        var settings = sg_develop_settings()
        sg_develop_defaults(&settings)
        settings.glow.count = UInt32(entries.count)
        withUnsafeMutableBytes(of: &settings.glow.entries) {
            let target = $0.bindMemory(to: sg_glow.self)
            for (i, entry) in entries.enumerated() { target[i] = entry.value }
        }
        return settings.glow
    }
}
