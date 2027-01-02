import Foundation
import GrainZig

package struct PresetConflict: Swift.Error {
    package let existing: Preset
}

package struct SavedSettings: Sendable {
    package let edits: Edits
    package let raw: Bool
    package let groups: Set<EditGroup>
    /// The photo a saved crop was made for, the right way up.
    package let cropSize: CGSize?
    fileprivate let bytes: Data

    func applicable(raw target: Bool) -> Set<EditGroup> {
        target == raw && !(raw && edits.relativeBalance) ? groups : groups.subtracting([.whiteBalance])
    }
}

package struct PresetStore: Sendable {
    package enum Error: LocalizedError {
        case changed, readOnly, damaged
        package var errorDescription: String? {
            switch self {
            case .changed: "The preset has changed. Read presets again and retry."
            case .readOnly: "The Presets folder is read-only."
            case .damaged: "Incomplete or invalid preset settings."
            }
        }
    }

    private let root: URL
    private let retained: @MainActor @Sendable (String) -> Void
    package init(root: URL, retained: @escaping @MainActor @Sendable (String) -> Void = { _ in }) {
        self.root = root.standardizedFileURL
        self.retained = retained
    }

    private struct Request: Encodable {
        let defaults = Edits.neutralGroups
        var name, folder: String?
        var raw = false
        var source: Edits?
        var selected = [String]()
        var size: [Double]?
        var brushes: Data?
    }

    private struct Contents: Decodable {
        let name, folder: String
        let raw: Bool
        let edits: Edits
        let selected: Set<EditGroup>
        let skipped: [String]
        let size: [Double]?
        let brushes: String?
    }

    private static func convert(_ request: Data, _ file: Data) throws -> Data {
        var size = 0
        let bytes = request.withUnsafeBytes { input in
            file.withUnsafeBytes { data in
                sg_edit_preset(input.bindMemory(to: UInt8.self).baseAddress, input.count,
                               data.bindMemory(to: UInt8.self).baseAddress, data.count, &size)
            }
        }
        guard let bytes else { throw Error.damaged }
        defer { sg_bytes_free(bytes, size) }
        return Data(bytes: bytes, count: size)
    }

    private static let read = Result { try JSONEncoder().encode(Request()) }

    private static func encode(name: String, folder: String, edits: Edits?, raw: Bool,
                               groups: Set<EditGroup>, cropSize: CGSize?, previous: Data = Data()) throws -> Data {
        let size = groups.contains(.crop) ? cropSize.map { [Double($0.width), Double($0.height)] } : nil
        var request = Request(name: name, folder: folder, raw: raw, source: edits, selected: groups.map(\.rawValue), size: size)
        if groups.contains(.masks) { request.brushes = try edits?.masks?.book?.packed() }
        return try convert(JSONEncoder().encode(request), previous)
    }

    package static func newData(name: String, folder: String, edits: Edits, raw: Bool,
                                groups: Set<EditGroup>, cropSize: CGSize?) throws -> Data {
        guard !name.isEmpty, !folder.isEmpty else { throw Error.damaged }
        return try encode(name: name, folder: folder, edits: edits, raw: raw,
                          groups: groups.subtracting([.heal]), cropSize: cropSize)
    }

    package static func writeNew(_ file: URL, name: String, folder: String, photo: Photo, groups: Set<EditGroup>? = nil) throws -> Preset {
        guard file.pathExtension == "fspreset", !name.isEmpty, !folder.isEmpty else { throw Error.damaged }
        let bytes = try newData(name: name, folder: folder, edits: photo.edits, raw: photo.isRaw,
                                groups: groups ?? Set(EditGroup.allCases), cropSize: photo.uprightSize)
        let preset = try PresetStore(root: file.deletingLastPathComponent()).decode(file, bytes)
        try Imaging.publish(bytes, to: file)
        return preset
    }

    private func decode(_ file: URL, _ bytes: Data) throws -> Preset {
        let json = try Self.convert(Self.read.get(), bytes)
        let value: Contents
        do { value = try JSONDecoder().decode(Contents.self, from: json) }
        catch let error as Failure { throw error }
        catch { throw Error.damaged }
        var size: CGSize?
        if value.selected.contains(.crop), let sides = value.size, sides.count == 2, sides.allSatisfy({ $0 > 0 }) {
            size = CGSize(width: sides[0], height: sides[1])
        }
        var edits = value.edits
        try edits.masks?.readBrushes(from: value.brushes.flatMap { Data(base64Encoded: $0) } ?? Data())
        let saved = SavedSettings(edits: edits, raw: value.raw, groups: value.selected, cropSize: size, bytes: bytes)
        return Preset(url: file.standardizedFileURL, name: value.name, folder: value.folder, saved: saved, skipped: value.skipped)
    }

    package func read(_ file: URL) throws -> Preset {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= 120 * 1024 * 1024 else { throw Error.damaged }
        return try decode(file, Data(contentsOf: file))
    }

    package func scan() -> PresetScan {
        var result = PresetScan()
        do {
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                                      options: [.skipsHiddenFiles])
            for file in entries where file.pathExtension == "fspreset" {
                do { result.presets.append(try read(file)) }
                catch { result.failures.append("\(file.lastPathComponent) · \(error.localizedDescription)") }
            }
        } catch CocoaError.fileReadNoSuchFile {} catch { result.failures.append(error.localizedDescription) }
        return result
    }

    // Serialise the name check and write across windows and running copies.
    // Names are display text only, never components of a path.
    private func writing<T>(_ action: () throws -> T) throws -> T {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw Error.readOnly }
        defer { close(fd) }
        guard files.isWritableFile(atPath: root.path) else { throw Error.readOnly }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Error.changed }
        return try action()
    }

    private func verify(_ preset: Preset) throws {
        guard let saved = preset.saved, preset.id.pathExtension == "fspreset",
              preset.id.deletingLastPathComponent().path == root.path,
              (try? Data(contentsOf: preset.id)) == saved.bytes else { throw Error.changed }
    }

    private func matching(_ name: String, _ folder: String, except: URL?) -> Preset? {
        scan().presets.first {
            $0.id != except && $0.group.caseInsensitiveCompare(folder) == .orderedSame &&
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    package func save(name: String, folder: String, edits: Edits? = nil, raw: Bool = false,
                      groups: Set<EditGroup> = [], cropSize: CGSize? = nil, original: Preset? = nil, replacing: Preset? = nil) throws -> Preset {
        // A repair belongs to one original.
        let groups = groups.subtracting([.heal])
        return try writing {
            if let original { try verify(original) }
            if let replacing { try verify(replacing) }
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let folder = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !folder.isEmpty, edits == nil ? original != nil : !groups.isEmpty else { throw Error.damaged }
            if let match = matching(name, folder, except: original?.id) {
                guard match.id == replacing?.id else { throw PresetConflict(existing: match) }
            } else if replacing != nil { throw Error.changed }
            let prior = original ?? replacing
            let url = prior?.id ?? root.appending(path: UUID().uuidString + ".fspreset")
            let bytes = try Self.encode(name: name, folder: folder, edits: edits, raw: raw, groups: groups,
                                        cropSize: cropSize, previous: prior?.saved?.bytes ?? Data())
            let result = try decode(url, bytes)
            if let prior { try replace(prior, with: result, removing: original == nil ? nil : replacing) }
            else { try bytes.write(to: url, options: .withoutOverwriting) }
            return result
        }
    }

    // Restore the exact bytes, including any settings this build cannot read.
    // A rename over another preset also has a second file to put back.
    package func restore(_ preset: Preset, over current: Preset, restoring: Preset?, removing: Preset?) throws {
        try writing {
            try verify(current)
            if let removing { try verify(removing) }
            guard matching(preset.name, preset.group, except: current.id)?.id == removing?.id else { throw Error.changed }
            if let restoring, matching(restoring.name, restoring.group, except: current.id) != nil { throw Error.changed }
            try replace(current, with: preset, restoring: restoring, removing: removing)
        }
    }

    private func replace(_ current: Preset, with preset: Preset, restoring: Preset? = nil, removing: Preset?) throws {
        guard current.id == preset.id, let saved = preset.saved, let previous = current.saved else { throw Error.changed }
        try saved.bytes.write(to: current.id, options: .atomic)
        do {
            if let removing { try moveToTrash(removing) }
            if let restoring {
                guard let old = restoring.saved, restoring.id.deletingLastPathComponent().path == root.path else { throw Error.changed }
                try old.bytes.write(to: restoring.id, options: .withoutOverwriting)
            }
        } catch {
            try previous.bytes.write(to: current.id, options: .atomic)
            throw error
        }
    }

    // Vacate the local name under the preset lock so Undo can restore it
    // immediately. Trash must never see a newer preset at the original path.
    private func moveToTrash(_ preset: Preset) throws {
        let removed = root.appending(path: "Removed", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        let file = removed.appending(path: UUID().uuidString + ".fspreset", directoryHint: .notDirectory)
        try Imaging.publishExclusive(preset.id.path, to: file.path)
        Task.detached(priority: .utility) {
            do { try Imaging.moveToTrash(file) }
            catch { await retained("Could not move “\(preset.name)” to the Trash. Kept at \(file.path).") }
        }
    }

    package func trash(_ preset: Preset) throws {
        try writing {
            try verify(preset)
            try moveToTrash(preset)
        }
    }

    package func restore(_ preset: Preset) throws {
        try writing {
            guard let saved = preset.saved, preset.id.deletingLastPathComponent().path == root.path,
                  matching(preset.name, preset.group, except: nil) == nil else { throw Error.changed }
            try saved.bytes.write(to: preset.id, options: .withoutOverwriting)
        }
    }
}
