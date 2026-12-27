import Foundation

package struct ExportPreset: Codable, Sendable {
    package let name: String
    package let settings: ExportOptions

    private static let invalid = Failure("Could not save the export presets.")
    private static let duplicate = Failure("An export preset already has that name.")

    private static func key(_ name: String) throws -> String {
        guard !name.isEmpty, !name.utf8.contains(0) else { throw invalid }
        return name.folding(options: .caseInsensitive, locale: nil).catalogueText
    }

    package static func load(_ data: Data) throws -> [ExportPreset] {
        let presets = try JSONDecoder().decode([Self].self, from: data)
        guard Set(try presets.map { try key($0.name) }).count == presets.count else { throw duplicate }
        return presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    package static func change(_ presets: [ExportPreset], original: String? = nil, name: String? = nil,
                               settings: ExportOptions? = nil) throws -> [ExportPreset] {
        let old = try original.map(key), new = try name.map(key)
        var previous: ExportOptions?
        var result = [ExportPreset]()
        for preset in presets {
            let saved = try key(preset.name)
            if saved == old {
                guard previous == nil else { throw duplicate }
                previous = preset.settings
            } else {
                guard saved != new else { throw duplicate }
                result.append(preset)
            }
        }
        guard original == nil || previous != nil else { throw invalid }
        if let name {
            guard let value = settings ?? previous else { throw invalid }
            result.append(Self(name: name, settings: value))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
