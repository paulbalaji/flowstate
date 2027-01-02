import Foundation
import Grain

// The Lightroom tools supply a private scratch directory and an ordered
// manifest. Indices and preset fields are enough to identify the results.
enum PairBatch {
    struct Pair: Decodable {
        let raw, settings: String
        let record: Photo?
        let neutral, tiff: Bool?
        let proPhotoReference, matched: String?
    }

    struct Result: Encodable {
        let index: Int
        let written: Bool
        var supported = [String]()
        var unsupported = [String]()
        var profile: Preset.ProfileReport?
        var lens: Preset.LensReport?
        var estimatedColour: Bool?
    }

    static func render(_ root: URL) async throws -> [Result] {
        let pairs: [Pair]
        guard isatty(STDIN_FILENO) == 0 else {
            throw CommandError(.usage, file: root, reason: "The comparison manifest is missing.", next: "Run Scripts/compare.py to send it on stdin.")
        }
        do { pairs = try JSONDecoder().decode([Pair].self, from: FileHandle.standardInput.readDataToEndOfFile()) }
        catch { throw CommandError(.input, file: root, reason: error.localizedDescription, next: "Run Scripts/compare.py to send a valid manifest on stdin.") }
        let engine = PictureCommand.engine()
        var results = [Result]()
        for (index, pair) in pairs.enumerated() {
            var result: Result
            do { result = try await render(pair, index: index, engine: engine, root: root) }
            catch {
                result = Result(index: index, written: false)
                let files = [pair.raw, pair.proPhotoReference].compactMap { $0 }.joined(separator: " and ")
                FileHandle.standardError.write(Data("Pair \(index + 1) · \(files) · \(error.localizedDescription) Check the input and use a fresh comparison directory.\n".utf8))
            }
            results.append(result)
        }
        return results
    }

    private static func render(_ pair: Pair, index: Int, engine: Imaging, root: URL) async throws -> Result {
        guard pair.matched == nil, pair.proPhotoReference == nil || pair.tiff == true else {
            throw Failure("Use an explicit TIFF reference profile for this comparison.")
        }
        let source = URL(fileURLWithPath: pair.raw).standardizedFileURL
        var photo: Photo
        var preset: Preset?
        if var record = pair.record {
            guard record.url.standardizedFileURL == source else { throw Failure("Project record does not match this RAW.") }
            guard record.renderingVersion <= Rendering.current else { throw Failure("The record needs a newer version of flowstate.") }
            record.resolveLensWarp()
            photo = record
        } else {
            photo = try await engine.inspect(source)
            if pair.neutral != true { preset = try Preset(url: URL(fileURLWithPath: pair.settings)) }
        }
        preset?.apply(to: &photo)
        let (supported, unsupported) = preset?.support(on: photo) ?? ([], [])

        let folder = root.appending(path: String(index))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var estimatedColour: Bool?
        if pair.tiff == true {
            estimatedColour = try await engine.writeComparisonTIFF(photo, to: folder.appending(path: "frame-0001.tif"),
                proPhotoReference: pair.proPhotoReference.map { URL(fileURLWithPath: $0) })
        } else {
            var options = ExportOptions()
            options.quality = 1
            try await PictureCommand.write(photo, to: folder.appending(path: "frame-0001.jpg"), options: options, engine: engine)
        }
        return Result(index: index, written: true, supported: supported, unsupported: unsupported, profile: preset?.profileReport(after: photo.edits),
                      lens: Preset.LensReport(photo: photo, unsupported: unsupported), estimatedColour: estimatedColour)
    }
}
