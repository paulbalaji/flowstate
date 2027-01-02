import CoreGraphics
import Darwin
import Foundation
import Grain

struct EditRecord: Codable {
    let renderingVersion: Int
    var edits: Edits
    var brushes: Data?

    static func read(_ bytes: Data, raw: Bool) throws -> EditRecord {
        let input = try UniqueJSON.read(bytes)
        if let root = input as? [String: Any], let fields = root["edits"] {
            try checkNumbers(fields, path: [], raw: raw)
        }
        let recipe = try JSONDecoder().decode(Self.self, from: bytes)
        guard recipe.renderingVersion == Rendering.current else {
            throw Failure("Edits use rendering version \(recipe.renderingVersion). This build uses \(Rendering.current).")
        }
        // Codable accepts unused keys. Compare with its own encoding to catch
        // fields it would otherwise drop, including in nested edit groups.
        try checkFields(input,
                        against: JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe)), path: "")
        if let colour = recipe.edits.colour {
            try checkNames(Array(colour.mixer.keys), in: ColourEdits.names, field: "mixer")
            try checkNames(Array((colour.grayMixer ?? [:]).keys), in: ColourEdits.names, field: "grayMixer")
            try checkNames(Array(colour.grading.keys), in: ColourEdits.zones, field: "grading")
            try checkNames(Array(colour.primaries.keys), in: ColourEdits.primaryNames, field: "primaries")
        }
        if let curves = recipe.edits.curves {
            try EditValues.checkSplits([curves.shadowSplit, curves.midtoneSplit, curves.highlightSplit])
        }
        try recipe.edits.repairs?.withSpots { _ in }
        return recipe
    }

    private static func checkNumbers(_ input: Any, path: [String], raw: Bool) throws {
        let key = path.joined(separator: ".")
        if key == "white", !raw, let fields = input as? [String: Any] {
            if let unknown = fields.keys.first(where: { $0 != "temperature" && $0 != "tint" }) {
                throw Failure("Unknown edit field edits.white.\(unknown).")
            }
            throw Failure("Temp in RAW kelvin is unavailable on this photo.")
        }
        if key == "masks", let text = input as? String,
           let list = try UniqueJSON.read(Data(text.utf8)) as? [String: Any],
           let masks = list["masks"] as? [[String: Any]] {
            for mask in masks {
                guard let limits = mask["limit"] as? [String: Any] else { continue }
                let low = try maskValue(.maskLow, limits["low"], fallback: 0)
                let high = try maskValue(.maskHigh, limits["high"], fallback: 100)
                _ = try maskValue(.maskWidth, limits["width"], fallback: 50)
                guard low <= high else { throw Failure("Mask From must be no higher than To. Got \(low) and \(high).") }
            }
        }
        let recordRange: ClosedRange<Double>? = switch key {
            case "turns": 0...3
            case "centerX", "centerY", "framing.rect.*", "curves.*.points.*.x": 0...1
            default: nil
        }
        if let range = recordRange {
            let value = EditValues.number(input) ?? .nan
            guard range.contains(value) else {
                throw Failure("\(key) got \(EditValues.given(input)). Use \(range.lowerBound) to \(range.upperBound).")
            }
        }
        if raw && ((key == "warmth" && EditValues.number(input) != 0) || key == "tint") {
            throw Failure("Use the RAW white balance in white.temperature and white.tint.")
        }
        if key == "framing.rect", let rect = input as? [Double], rect.count == 4,
           (rect[0] >= rect[2] || rect[1] >= rect[3]) {
            throw Failure("Crop left and top must precede right and bottom. Got \(rect).")
        }
        if key == "repairs.entries.*.json", let text = input as? String {
            _ = try UniqueJSON.read(Data(text.utf8))
        }
        if let control = EditControl.allCases.first(where: { $0.slider.path == key && key != "masks" && $0 != .healThreshold }) {
            let value = EditValues.number(input) ?? .nan
            let range = control.slider.range
            let a = control.stored(range.lowerBound), b = control.stored(range.upperBound)
            guard (min(a, b)...max(a, b)).contains(value) else {
                try control.validate(control.displayed(value), given: EditValues.given(input))
                throw Failure("\(control.slider.name) got an invalid stored value at \(key).")
            }
        }
        if let object = input as? [String: Any] {
            for (name, value) in object {
                let band = (path == ["curves"] && ["composite", "red", "green", "blue"].contains(name))
                    || (path.count == 2 && path.first == "colour" && ["mixer", "grayMixer", "grading", "primaries"].contains(path[1]))
                try checkNumbers(value, path: path + [band ? "*" : name], raw: raw)
            }
        } else if let items = input as? [Any] {
            for value in items { try checkNumbers(value, path: path + ["*"], raw: raw) }
        }
    }

    private static func maskValue(_ control: EditControl, _ value: Any?, fallback: Double) throws -> Double {
        guard let value else { return fallback }
        let number = EditValues.number(value) ?? .nan
        try control.validate(number, given: EditValues.given(value))
        return number
    }

    private static func checkNames(_ names: [String], in allowed: [String], field: String) throws {
        if let name = names.sorted().first(where: { !allowed.contains($0) }) {
            throw Failure("Unknown edit field edits.colour.\(field).\(name).")
        }
    }

    private static func checkFields(_ input: Any, against decoded: Any, path: String) throws {
        if let object = input as? [String: Any], let fields = decoded as? [String: Any] {
            for (key, inputValue) in object.sorted(by: { $0.key < $1.key }) {
                let name = path.isEmpty ? key : "\(path).\(key)"
                guard let value = fields[key] else { throw Failure("Unknown or unused edit field \(name).") }
                try checkFields(inputValue, against: value, path: name)
            }
        } else if let items = input as? [Any], let values = decoded as? [Any] {
            guard items.count == values.count else { throw Failure("Unused entries in edit field \(path).") }
            for (index, pair) in zip(items, values).enumerated() {
                try checkFields(pair.0, against: pair.1, path: "\(path)[\(index)]")
            }
        } else if let text = input as? String, let value = decoded as? String, text != value {
            throw Failure("Unknown value in edit field \(path).")
        }
    }
}

enum PictureCommand {
    struct Preview: Encodable {
        let width, height: Int
        let renderingVersion = Rendering.current
        let jpeg: String?
        let numbers: PreviewNumbers?
        let unsupported: [String]
        let noEffect: [String]
        let used: [String: Double]
    }

    struct Render: Encodable {
        let output, format: String
        let unsupported: [String]
        let noEffect: [String]
        let used: [String: Double]
    }

    static func cache() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    }

    static func engine() -> Imaging {
        // Export and inspection do not use the saved-preview cache.
        Imaging(previews: cache(), alone: { false })
    }

    static func readFile(_ url: URL, limit: Int) throws -> Data {
        try requireFile(url)
        let info = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = info.fileSize, size <= limit else { throw Failure("The edit file exceeds \(limit) bytes.") }
        let data = try Data(contentsOf: url)
        guard data.count <= limit else { throw Failure("The edit file exceeds \(limit) bytes.") }
        return data
    }

    static func requireFile(_ source: URL) throws {
        var info = stat()
        if stat(source.path, &info) != 0 {
            if errno == ENOENT || errno == ENOTDIR { throw Failure("The file is missing. Check the path.") }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure("Choose a regular file.") }
    }

    static func inspect(_ source: URL, session: ExportPreviewSession) async throws -> Photo {
        do {
            try requireFile(source)
            return try await session.inspect(source)
        } catch {
            throw CommandError(.input, file: source, reason: error.localizedDescription,
                               next: "Use a supported original.")
        }
    }

    static func photo(_ source: URL, arguments: Arguments, engine: Imaging, session: ExportPreviewSession? = nil) async throws -> (Photo, [String], EditValues.Notes) {
        let edits = arguments.file("--edits"), record = arguments.file("--record"), preset = arguments.file("--preset")
        guard [edits, record, preset].compactMap({ $0 }).count <= 1 else {
            throw CommandError(.usage, "Choose one of --edits, --record or --preset.")
        }
        let session = session ?? ExportPreviewSession(imaging: engine)
        let raw = Imaging.raw.contains(source.pathExtension.lowercased())
        var values: EditValues?
        if let edits {
            do {
                let bytes = try readFile(edits, limit: 64 * 1024)
                guard let object = try UniqueJSON.read(bytes) as? [String: Any] else {
                    throw Failure("Edits must be a JSON object of slider values.")
                }
                values = try EditValues(object, raw: raw)
            } catch {
                throw CommandError(.input, file: edits, reason: error.localizedDescription,
                                   next: "Run flowstate edits FILE for slider names and ranges.")
            }
        }
        var recipe: EditRecord?
        if let record {
            do {
                let read = try EditRecord.read(readFile(record, limit: 120 * 1024 * 1024), raw: raw)
                guard read.brushes == nil || read.edits.masks != nil else { throw Failure("Brush data needs a mask record.") }
                recipe = read
                try recipe?.edits.masks?.readEditBrushes(read.brushes)
            } catch {
                throw CommandError(.input, file: record, reason: error.localizedDescription,
                                   next: "Use a complete record for this rendering version.")
            }
        }
        var photo = try await inspect(source, session: session)
        if let recipe { photo.edits = recipe.edits }
        if let values, let edits {
            let white = try await values.needsAsShot ? session.asShot(photo) : nil
            do {
                photo = try values.applying(to: photo, asShot: white)
            } catch {
                throw CommandError(.input, file: edits, reason: error.localizedDescription,
                                   next: "Run flowstate edits FILE for slider names and ranges.")
            }
        }
        if let preset {
            do {
                try requireFile(preset)
                guard preset.pathExtension == "fspreset" else { throw Failure("The file needs the .fspreset extension.") }
                let saved = try PresetStore(root: preset.deletingLastPathComponent()).read(preset)
                let omitted = saved.apply(to: &photo)
                return (photo, saved.effect(on: photo, omitted: omitted).skipped, EditValues.Notes())
            } catch {
                throw CommandError(.input, file: preset, reason: error.localizedDescription,
                                   next: "Choose a .fspreset file saved by flowstate.")
            }
        }
        return (photo, [], values?.notes(for: photo.edits) ?? EditValues.Notes())
    }

    static func preview(_ arguments: Arguments, session: ExportPreviewSession) async throws -> Preview {
        let source = try arguments.onePath()
        let output = arguments.file("--jpeg")
        let numbers = arguments["--numbers"] != nil
        guard output != nil || numbers else {
            throw CommandError(.usage, file: source, reason: "No preview output was selected.",
                               next: "Supply --jpeg OUTPUT, --numbers, or both.")
        }
        guard let edge = Int(arguments["--edge"] ?? "640"), (1...4096).contains(edge) else {
            throw CommandError(.usage, file: source, reason: "Invalid preview size.", next: "Set --edge to 1 to 4096 pixels.")
        }
        let region: PreviewRegion?
        do { region = try arguments["--region"].map(PreviewRegion.init) }
        catch { throw CommandError(.usage, file: source, reason: "Invalid region.", next: error.localizedDescription) }
        if let output { try possibleOutput(output) }
        let engine = await session.imaging
        let (photo, unsupported, notes) = try await photo(source, arguments: arguments, engine: engine, session: session)
        var options = ExportOptions()
        options.longEdge = edge
        let image: CGImage
        let report: PreviewNumbers?
        do {
            let frame = try await session.preview(photo, options: options)
            image = try region?.crop(frame.image, source: source) ?? frame.image
            report = numbers ? try PreviewNumbers(image, white: frame.whiteBalance, edits: photo.edits) : nil
        } catch let error as CommandError {
            throw error
        } catch {
            throw CommandError(.processing, file: source, reason: error.localizedDescription,
                               next: "Try opening the original in flowstate.")
        }
        if let output {
            do { try await engine.writeRenderedJPEG(image, to: output, options: options) }
            catch { throw outputError(output, error) }
        }
        return Preview(width: image.width, height: image.height, jpeg: output?.path, numbers: report, unsupported: unsupported, noEffect: notes.noEffect, used: notes.used)
    }

    static func render(_ arguments: Arguments) async throws -> Render {
        let source = try arguments.onePath()
        guard let output = arguments.file("--output") else {
            throw CommandError(.usage, file: source, reason: "No export destination was supplied.", next: "Supply --output FILE.")
        }
        var options = ExportOptions()
        switch output.pathExtension.lowercased() {
        case "tif", "tiff": options.format = .tiff
        case "jpg", "jpeg": options.format = .jpeg
        default: throw CommandError(.usage, file: output, reason: "The output extension is unsupported.",
                                    next: "Choose a name ending in .tif, .tiff, .jpg or .jpeg.")
        }
        try possibleOutput(output)
        let engine = engine()
        let (photo, unsupported, notes) = try await photo(source, arguments: arguments, engine: engine)
        try await write(photo, to: output, options: options, engine: engine)
        return Render(output: output.path, format: options.format.rawValue, unsupported: unsupported, noEffect: notes.noEffect, used: notes.used)
    }

    static func write(_ photo: Photo, to output: URL, options: ExportOptions, engine: Imaging) async throws {
        let data: Data
        do { data = try await engine.exportData(photo, options: options) }
        catch {
            throw CommandError(.processing, file: photo.url, reason: error.localizedDescription,
                               next: "Try opening the original in flowstate and verify that the edits can be applied.")
        }
        do { try Imaging.publish(data, to: output) }
        catch { throw outputError(output, error) }
    }

    static func possibleOutput(_ output: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: output.path) {
            throw CommandError(.output, file: output, reason: "The output already exists.", next: "Choose a new output name.")
        }
        var directory: ObjCBool = false
        let parent = output.deletingLastPathComponent()
        guard files.fileExists(atPath: parent.path, isDirectory: &directory), directory.boolValue else {
            throw CommandError(.output, file: output, reason: "The output folder is missing.",
                               next: "Create \(parent.path) or choose an existing folder.")
        }
    }

    static func outputError(_ output: URL, _ error: Error) -> CommandError {
        if let full = Imaging.fullDestination(error) {
            return CommandError(.output, "\(output.path) · \(full.localizedDescription)")
        }
        return CommandError(.output, file: output, reason: error.localizedDescription,
                            next: "Choose a new name in a writable output folder.")
    }
}
