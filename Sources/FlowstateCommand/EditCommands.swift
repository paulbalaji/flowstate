import Foundation
import Grain

enum EditCommands {
    struct Guide: Encodable {
        let sliders: [EditValues.Slider]
        let profiles: [String]
        let grainTypes: [GrainType]
        let noEffect: [String]
        let used: [String: Double]
    }

    struct Saved: Encodable {
        let output, name: String
        let unsupported: [String]
        let noEffect: [String]
        let used: [String: Double]
    }

    static func edits(_ arguments: Arguments) async throws -> Guide {
        guard arguments.paths.count <= 1 else { throw CommandError(.usage, "Supply at most one photo.") }
        let session = ExportPreviewSession(imaging: PictureCommand.engine())
        guard let source = arguments.paths.first else {
            guard arguments["--edits"] == nil, arguments["--record"] == nil else {
                throw CommandError(.usage, "Supply a photo with the edits.")
            }
            return try await guide(nil, session: session)
        }
        let (photo, _, notes) = try await PictureCommand.photo(source, arguments: arguments, engine: session.imaging, session: session)
        return try await guide(photo, session: session, notes: notes)
    }

    static func guide(_ photo: Photo?, session: ExportPreviewSession, notes: EditValues.Notes = .init()) async throws -> Guide {
        let white: WhiteBalance?
        if let photo { white = try await session.asShot(photo) } else { white = nil }
        return Guide(sliders: try EditValues.sliders(photo, asShot: white), profiles: EditValues.profiles,
                     grainTypes: GrainType.allCases, noEffect: notes.noEffect, used: notes.used)
    }

    static func preset(_ arguments: Arguments) async throws -> Saved {
        let source = try arguments.onePath()
        guard arguments.file("--edits") != nil || arguments.file("--record") != nil, let output = arguments.file("--output") else {
            throw CommandError(.usage, "Supply --edits FILE or --record FILE, and --output FILE.fspreset.")
        }
        guard output.pathExtension == "fspreset" else {
            throw CommandError(.usage, file: output, reason: "The output extension is unsupported.",
                               next: "Choose a name ending in .fspreset.")
        }
        try PictureCommand.possibleOutput(output)
        let name = (arguments["--name"] ?? output.deletingPathExtension().lastPathComponent)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CommandError(.usage, "Give the preset a name.") }
        let (photo, _, notes) = try await PictureCommand.photo(source, arguments: arguments, engine: PictureCommand.engine())
        do {
            let preset = try PresetStore.writeNew(output, name: name, folder: "Command Line", photo: photo, groups: arguments["--edits"] == nil ? nil : photo.modifiedGroups)
            var unsupported = preset.effect(on: nil).skipped
            if photo.edits.repairs != nil { unsupported.append(EditGroup.heal.title) }
            return Saved(output: output.path, name: preset.name, unsupported: unsupported, noEffect: notes.noEffect, used: notes.used)
        } catch {
            throw PictureCommand.outputError(output, error)
        }
    }
}
