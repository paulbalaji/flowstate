import Darwin
import Foundation
import Grain

@MainActor final class MCPPhotos {
    private struct Tool {
        let name, description: String
        let properties: [String: [String: Any]]
        let required: [String]

        init(_ name: String, _ description: String, _ properties: [String: [String: Any]], required: [String] = []) {
            (self.name, self.description, self.properties, self.required) = (name, description, properties, required)
        }

        var schema: [String: Any] {
            ["name": name, "description": description, "inputSchema": [
                "type": "object", "properties": properties, "required": required, "additionalProperties": false,
            ], "annotations": ["readOnlyHint": name != "export" && name != "save_preset",
                              "destructiveHint": false, "openWorldHint": false]]
        }
    }

    private static let photo = ["type": "integer", "minimum": 1] as [String: Any]
    private static let edits = ["type": "object", "description": "All edits for this call in Develop slider units. Copy keys from controls."] as [String: Any]
    private static let region = ["type": "object", "properties": [
        "x": ["type": "integer", "minimum": 0], "y": ["type": "integer", "minimum": 0],
        "width": ["type": "integer", "minimum": 1], "height": ["type": "integer", "minimum": 1],
    ], "required": ["x", "y", "width", "height"], "additionalProperties": false] as [String: Any]
    private static let pageSize = 16
    private static let lookBytes = 1024 * 1024

    private static func selection(regions: Bool) -> [String: Any] {
        var fields = ["photo": photo, "edits": edits]
        if regions { fields["region"] = region }
        return ["type": "array", "minItems": 1, "maxItems": pageSize,
                "description": "Photo numbers, or entries with their own edits. Entry values replace the shared values.",
                "items": ["anyOf": [photo, ["type": "object", "properties": fields, "required": ["photo"],
                                          "additionalProperties": false]]]]
    }

    private static let tools = [
        Tool("photos", "List numbered photos and capture settings in the chosen folder.", [
            "start": ["type": "integer", "minimum": 1],
        ]),
        Tool("controls", "Read the shared recipe keys and ranges once for a set. Supply a photo only for its own starting values.", [
            "photo": photo, "group": ["type": "string", "description": "Defaults to All for a set or Basic for one photo."],
        ]),
        Tool("look", #"See a set of 512-pixel previews with numbers. Use photos for a set, or photo for one. Each preview can have its own edits and preview-pixel region. Example: {"photos":[1,2],"edits":{"exposure":0.25,"contrast":20}}."#, [
            "photo": photo, "photos": selection(regions: true), "edits": edits, "region": region,
        ]),
        Tool("export", #"Export a set as new JPEGs or 16-bit TIFFs. Use photos for a set, or photo for one. Reports success or failure for each entry. Example: {"photos":[{"photo":1,"edits":{"exposure":0.3}},{"photo":2,"edits":{"exposure":-0.2}}],"format":"jpeg"}."#, [
            "photo": photo, "photos": selection(regions: false), "edits": edits, "format": ["type": "string", "enum": ["jpeg", "tiff"]],
        ], required: ["format"]),
        Tool("save_preset", "Write the edits as a new flowstate preset in the chosen output folder.", [
            "edits": edits, "name": ["type": "string", "maxLength": 80],
        ], required: ["edits", "name"]),
    ]
    private let photos, export: MCPFolder
    private let names: Bool
    private let savePresets: Bool
    private lazy var session = ExportPreviewSession(imaging: PictureCommand.engine(), location: names)
    private var files: [Int: (entry: MCPFolder.Entry, row: [String: Any]?)]?
    private var listedAt = 0.0
    private var lastNumber = 0

    init(photos: URL, export: URL, names: Bool, savePresets: Bool) throws {
        self.photos = try MCPFolder(photos)
        self.export = try MCPFolder(export)
        self.names = names
        self.savePresets = savePresets
        guard !self.photos.sameDirectory(as: self.export) else {
            throw Failure("Choose separate folders for photos and exports.")
        }
    }

    private var enabledTools: [Tool] { Self.tools.filter { savePresets || $0.name != "save_preset" } }
    var schemas: [[String: Any]] { enabledTools.map(\.schema) }
    func hasTool(_ name: String) -> Bool { enabledTools.contains { $0.name == name } }

    func call(_ name: String, _ arguments: [String: Any], rendering: () -> Void) async throws -> [String: Any] {
        guard let tool = enabledTools.first(where: { $0.name == name }),
              Set(arguments.keys).isSubset(of: tool.properties.keys),
              Set(tool.required).isSubset(of: arguments.keys) else {
            throw Failure("Check the tool’s arguments.")
        }
        if name == "save_preset" { return try savePreset(arguments) }
        if name == "controls", arguments["photo"] == nil {
            return try await controls(nil, group: arguments["group"])
        }
        if name == "photos" {
            let start = try arguments["start"].map { try Self.integer($0, label: "start", in: 1...Int.max) } ?? 1
            if files == nil || start == 1 { try refresh() }
            return try await photoPage(start: start)
        }
        if files == nil { try refresh() }
        if name == "controls" {
            let (id, file) = try original(arguments["photo"])
            return try await withPhoto(id, file) { url in
                let photo = try await self.session.inspect(url)
                return try await self.controls(photo, group: arguments["group"])
            }
        }
        let shared = try Self.edits(arguments)
        let looking = name == "look"
        let region = try Self.previewRegion(arguments["region"])
        let format = arguments["format"] as? String
        if !looking, format != "jpeg" && format != "tiff" { throw Failure("Choose jpeg or tiff.") }
        if let batch = arguments["photos"] {
            guard arguments["photo"] == nil, let entries = batch as? [Any],
                  (1...Self.pageSize).contains(entries.count) else {
                throw Failure("Use photo or a photos list with one to \(Self.pageSize) entries.")
            }
            var reports = [[String: Any]](), pictures = [[String: String]]()
            // Leave space for the JSON-RPC envelope and deferred photo reports.
            var budget = Self.lookBytes - 4096
            for (offset, entry) in entries.enumerated() {
                try Task.checkCancellation()
                let item = entry as? [String: Any] ?? ["photo": entry]
                var problem: [String: Any] = ["entry": offset + 1]
                problem["photo"] = item["photo"].flatMap(EditValues.number)
                do {
                    let allowed: Set<String> = looking ? ["photo", "edits", "region"] : ["photo", "edits"]
                    guard Set(item.keys).isSubset(of: allowed) else { throw Failure("Check the photo entry's arguments.") }
                    let (id, file) = try original(item["photo"])
                    let recipe = item["edits"] == nil ? shared : try Self.edits(item)
                    if looking {
                        guard budget > 0 else { throw Failure("Preview reply is full. Call look for this photo separately.") }
                        let crop = item["region"] == nil ? region : try Self.previewRegion(item["region"])
                        let picture = try await look(id, file: file, edits: recipe, region: crop, rendering: rendering)
                        let bytes = try JSONSerialization.data(withJSONObject: picture).count
                        guard bytes <= budget else {
                            budget = 0
                            throw Failure("Preview reply is full. Call look for this photo separately.")
                        }
                        budget -= bytes
                        pictures += picture
                    } else {
                        reports.append(try await deliver(id, file: file, edits: recipe, tiff: format == "tiff", rendering: rendering))
                    }
                } catch {
                    try Task.checkCancellation()
                    problem["error"] = error.localizedDescription
                    if looking {
                        var text = try Self.content(problem)
                        let bytes = try JSONSerialization.data(withJSONObject: text).count
                        if bytes > budget {
                            budget = 0
                            problem["error"] = "Preview reply is full. Call look for this photo separately."
                            text = try Self.content(problem)
                        } else {
                            budget -= bytes
                        }
                        pictures += text
                    } else {
                        reports.append(problem)
                    }
                }
            }
            return looking ? ["content": pictures, "isError": false] : try Self.reply(["photos": reports])
        }
        let (id, file) = try original(arguments["photo"])
        if looking { return ["content": try await look(id, file: file, edits: shared, region: region, rendering: rendering),
                             "isError": false] }
        let report = try await deliver(id, file: file, edits: shared, tiff: format == "tiff", rendering: rendering)
        return try Self.reply(report)
    }

    private func original(_ value: Any?) throws -> (Int, MCPFolder.Entry) {
        let id = try Self.integer(value, label: "photo", in: 1...Int.max)
        if let file = files?[id], settled(file.entry.stamp) { return (id, file.entry) }
        if id <= lastNumber { throw Self.changed(id) }
        throw Failure("Photo \(id) is unavailable. Use a number from photos.")
    }

    private func controls(_ photo: Photo?, group: Any?) async throws -> [String: Any] {
        let guide = try await EditCommands.guide(photo, session: session)
        let selected = group.map { $0 as? String ?? "" } ?? (photo == nil ? "All" : "Basic")
        let text = try controlText(guide, group: selected, shared: photo == nil)
        return ["content": [["type": "text", "text": text]], "isError": false]
    }

    private func look(_ id: Int, file: MCPFolder.Entry, edits: [String: Any], region: PreviewRegion?,
                      rendering: () -> Void) async throws -> [[String: String]] {
        let raw = Imaging.raw.contains(URL(fileURLWithPath: file.name).pathExtension.lowercased())
        let values = try EditValues(edits, raw: raw)
        return try await withPhoto(id, file) { url in
            let photo = try await self.edited(url, values: values)
            var options = ExportOptions()
            options.longEdge = 512
            rendering()
            let frame = try await self.session.preview(photo, options: options)
            let image = try region.map {
                guard let image = $0.cropped(frame.image) else {
                    throw CommandError(.input, "The region is outside the preview of photo \(id).")
                }
                return image
            } ?? frame.image
            let data = try await self.session.imaging.renderedJPEG(image, options: options)
            let stats = try PreviewNumbers(image, white: frame.whiteBalance, edits: photo.edits)
            var metadata = try EditValues.object(stats)
            metadata.removeValue(forKey: "histogram")
            metadata["noEffect"] = values.notes(for: photo.edits).noEffect
            metadata["used"] = values.used
            metadata["photo"] = id
            metadata["width"] = image.width
            metadata["height"] = image.height
            return try Self.content(metadata, image: data)
        }
    }

    private func deliver(_ id: Int, file: MCPFolder.Entry, edits: [String: Any], tiff: Bool,
                         rendering: () -> Void) async throws -> [String: Any] {
        let raw = Imaging.raw.contains(URL(fileURLWithPath: file.name).pathExtension.lowercased())
        let values = try EditValues(edits, raw: raw)
        let (data, notes) = try await withPhoto(id, file) { url in
            let photo = try await self.edited(url, values: values)
            var options = ExportOptions()
            options.format = tiff ? .tiff : .jpeg
            rendering()
            return (try await self.session.imaging.exportData(photo, options: options), values.notes(for: photo.edits))
        }
        let suffix = tiff ? "tif" : "jpg"
        let output = try export.write(data, stem: "Photo-\(id)", suffix: suffix, number: true)
        return ["photo": id, "file": output, "noEffect": notes.noEffect, "used": notes.used]
    }

    private func refresh() throws {
        let started = Date.now.timeIntervalSince1970
        let found = try photos.list()
        try Task.checkCancellation()
        listedAt = started
        // Match the on-disk name byte for byte. Keep rows with their number.
        let previous = Dictionary(uniqueKeysWithValues: (files ?? [:]).map { (Data($0.value.entry.name.utf8), $0.key) })
        files = Dictionary(uniqueKeysWithValues: found.map { entry in
            if let id = previous[Data(entry.name.utf8)], let file = files?[id], file.entry.stamp == entry.stamp {
                return (id, file)
            }
            lastNumber += 1
            return (lastNumber, (entry, nil))
        })
    }

    private func photoPage(start: Int) async throws -> [String: Any] {
        let ids = (files ?? [:]).keys.sorted().drop(while: { $0 < start })
        var page = [[String: Any]]()
        for id in ids.prefix(Self.pageSize) {
            try Task.checkCancellation()
            guard let file = files?[id] else { continue }
            guard settled(file.entry.stamp) else {
                page.append(["photo": id, "error": Self.changed(id).localizedDescription])
                continue
            }
            if let row = file.row { page.append(row); continue }
            do {
                let row = try await withPhoto(id, file.entry) { url in
                    let (photo, coordinates) = try await self.session.listing(url)
                    return self.row(photo, id: id, coordinates: coordinates)
                }
                files?[id]?.row = row
                page.append(row)
            } catch {
                try Task.checkCancellation()
                page.append(["photo": id, "error": "Could not read this photo."])
            }
        }
        var data: [String: Any] = ["photos": page, "total": files?.count ?? 0]
        data["next"] = ids.dropFirst(Self.pageSize).first
        return try Self.reply(data)
    }

    private func edited(_ url: URL, values: EditValues) async throws -> Photo {
        let photo = try await session.inspect(url)
        let white = try await values.needsAsShot ? session.asShot(photo) : nil
        return try values.applying(to: photo, asShot: white)
    }

    private func settled(_ stamp: FileStamp) -> Bool {
        guard let written = stamp.wholeSecondWrite else { return true }
        return !(0.0..<2.0).contains(listedAt - Double(written))
    }

    private static func changed(_ id: Int) -> Failure { Failure("Photo \(id) changed. List the photos again.") }

    private func withPhoto<T>(_ id: Int, _ entry: MCPFolder.Entry, _ body: (URL) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let url = photos.url.appending(component: entry.name)
        guard let input = try? photos.open(entry.name),
              let original = try? ScopedOriginal(url, file: input), original.stamp == entry.stamp else {
            throw Self.changed(id)
        }
        do {
            return try await ScopedOriginal.$current.withValue(original) { try await body(url) }
        } catch is CancellationError {
            throw CancellationError()
        } catch let issue as CommandError {
            // Input and region errors are safe to report without the selected path.
            throw issue
        } catch {
            throw Failure("Could not process this photo. Check that it is readable and still in the photos folder.")
        }
    }

    private func savePreset(_ arguments: [String: Any]) throws -> [String: Any] {
        let name = (arguments["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let valid = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        guard (1...80).contains(name.utf8.count), name.unicodeScalars.allSatisfy(valid.contains) else {
            throw Failure("Give the preset a name with up to 80 bytes of letters, numbers, spaces, hyphens or underscores.")
        }
        let values = try EditValues(Self.edits(arguments), raw: nil)
        let settings = try values.applying(to: Edits(), initial: Edits(), size: .zero, asShot: nil)
        let data = try PresetStore.newData(name: name, folder: "Command Line", edits: settings, raw: false,
                                           groups: settings.modifiedGroups, cropSize: nil)
        let file = try export.write(data, stem: name, suffix: "fspreset", number: false)
        return try Self.reply(["file": file, "name": name, "noEffect": values.notes(for: settings).noEffect, "used": values.used])
    }

    private func row(_ photo: Photo, id: Int, coordinates: [String: Double]?) -> [String: Any] {
        let settings = photo.cameraSettings
        var row: [String: Any] = ["photo": id, "raw": photo.isRaw, "width": Int(photo.uprightSize.width), "height": Int(photo.uprightSize.height)]
        row["iso"] = settings.iso
        row["aperture"] = settings.aperture
        row["shutterSeconds"] = settings.shutter
        row["focalLengthMM"] = settings.focalLength
        if names {
            if !photo.lens.isEmpty { row["lens"] = String(photo.lens.prefix(120)) }
            row["name"] = photo.name
            row["captureTime"] = photo.displayCapture
            row["location"] = coordinates
        }
        return row
    }

    private func controlText(_ guide: EditCommands.Guide, group: String, shared: Bool) throws -> String {
        let groups = Set(guide.sliders.map(\.group))
        guard group == "All" || groups.contains(group) else {
            throw CommandError(.input, "Choose All or one of \(groups.sorted().joined(separator: ", ")).")
        }
        var seen = Set<String>()
        let templates = Dictionary(grouping: guide.sliders, by: \.template)
        func printed(_ value: Double) -> String {
            value.formatted(.number.locale(Locale(identifier: "en_GB")).grouping(.never))
        }
        let rows = guide.sliders.compactMap { slider -> String? in
            guard group == "All" || group == slider.group else { return nil }
            let common = templates[slider.template]?.filter { $0.range == slider.range && $0.start == slider.start } ?? [slider]
            guard seen.insert(common.first?.key ?? slider.key).inserted else { return nil }
            let scale = slider.range.map(printed).joined(separator: "…")
            let start = slider.start.map { " start " + printed($0) } ?? ""
            let keys = common.map(\.key).joined(separator: ", ")
            return "\(keys) \(scale)\(start): \(slider.description)."
        }
        var lines = ["Copy these keys into edits. Omitted controls keep their starting values."]
        if shared, group == "All" || group == "Basic" {
            let raw = EditControl.rawTemperature.slider.range
            lines.append("RAW uses temp \(printed(raw.lowerBound))…\(printed(raw.upperBound)) kelvin instead of temperature. RAW temp and tint start at As Shot.")
        }
        if group == "All" || group == "Profile" {
            lines.append("profile: \(guide.profiles.joined(separator: ", ")). Choose a film by name before setting its sliders. A different film resets Strength, Push and Film Grain. Fast has no Push.")
        }
        if group == "All" || group == "Grain" {
            lines.append("grainType: \(guide.grainTypes.map(\.rawValue).joined(separator: ", ")).")
        }
        if group != "All" {
            lines.append("Groups: \(groups.sorted().joined(separator: ", ")).")
        }
        return (lines + rows).joined(separator: "\n")
    }

    private static func edits(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let input = arguments["edits"] else { return [:] }
        guard let values = input as? [String: Any] else { throw Failure("Edits must be an object of slider values.") }
        return values
    }

    private static func integer(_ value: Any?, label: String, in range: ClosedRange<Int>) throws -> Int {
        guard let value, let number = EditValues.number(value), let integer = Int(exactly: number), range.contains(integer) else {
            throw Failure("\(label) needs a whole number from \(range.lowerBound) to \(range.upperBound).")
        }
        return integer
    }

    private static func previewRegion(_ value: Any?) throws -> PreviewRegion? {
        guard let value else { return nil }
        guard let fields = value as? [String: Any], Set(fields.keys) == ["x", "y", "width", "height"] else {
            throw Failure("Region needs x, y, width and height in preview pixels.")
        }
        let bounds = try ["x", "y", "width", "height"].map { key in
            try integer(fields[key], label: key, in: (key == "x" || key == "y" ? 0 : 1)...512)
        }
        return try PreviewRegion(bounds.map(String.init).joined(separator: ","))
    }

    private static func content(_ data: [String: Any], image: Data? = nil) throws -> [[String: String]] {
        let encoded = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys, .withoutEscapingSlashes])
        var content = [["type": "text", "text": String(decoding: encoded, as: UTF8.self)]]
        if let image { content.append(["type": "image", "mimeType": "image/jpeg", "data": image.base64EncodedString()]) }
        return content
    }

    private static func reply(_ data: [String: Any]) throws -> [String: Any] {
        ["content": try content(data), "isError": false]
    }

    static func failed(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }
}
