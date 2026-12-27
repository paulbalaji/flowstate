import Foundation
import GrainZig

package struct ExportPreset: Codable, Sendable {
    package let name: String
    package let settings: ExportOptions

    private struct Change: Encodable {
        let presets: [ExportPreset]
        let original, name: String?
        let settings: ExportOptions?
    }

    package static func load(_ data: Data) throws -> [ExportPreset] {
        try change(JSONDecoder().decode([Self].self, from: data))
    }

    package static func change(_ presets: [ExportPreset], original: String? = nil, name: String? = nil,
                               settings: ExportOptions? = nil) throws -> [ExportPreset] {
        let change = Change(presets: presets, original: original, name: name, settings: settings)
        let input = [UInt8](try JSONEncoder().encode(change))
        var output = [UInt8](repeating: 0, count: input.count * 2 + 256)
        let length = sg_delivery_presets(input, input.count, &output, output.count)
        if length == -1 { throw Failure("An export preset already has that name.") }
        guard length > 0 else { throw Failure("Could not save the export presets.") }
        return try JSONDecoder().decode([Self].self, from: Data(output.prefix(length)))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
