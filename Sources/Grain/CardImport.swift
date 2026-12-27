import DiskArbitration
import Foundation
import IOKit

package enum CardImport {
    @concurrent package static func mountedCard(_ volume: URL) async -> URL? {
        Self.volume(containing: volume)
    }

    @concurrent package static func sources(_ folders: Set<URL>) async -> Set<URL> {
        Set(folders.compactMap { Task.isCancelled ? nil : removable(containing: $0) })
    }

    package struct Destination: Codable, Sendable, Equatable {
        package let folder: URL
        package let subfolder: Bool
        private let volume: String?

        init(_ url: URL, subfolder: Bool) {
            folder = url.standardizedFileURL.resolvingSymlinksInPath()
            self.subfolder = subfolder
            volume = WriteLocation(folder).uuid
        }

        // A folder with the same path can be on a different drive after a remount.
        @concurrent package func available() async -> Bool {
            guard folder.isFileURL, let volume else { return false }
            let fresh = URL(fileURLWithPath: folder.path, isDirectory: true)
            let values = try? fresh.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey])
            return values?.isDirectory == true && values?.volumeUUIDString == volume &&
                fresh.resolvingSymlinksInPath().path == folder.path
        }
    }

    @concurrent package static func prepareCopies(_ first: URL, second: URL?, photographer: String?, saved: Destination?,
                                                   cards: Set<URL>, files: [URL]) async throws -> (URL, URL?, Set<URL>, Destination) {
        if let saved {
            guard saved.folder == first, await saved.available() else {
                throw Failure("The saved destination is unavailable. Choose the folder again.")
            }
        }
        let parent = Destination(first, subfolder: photographer != nil)
        try Task.checkCancellation()
        var sources = Set<URL>()
        if second != nil {
            for folder in Set(files.map({ $0.deletingLastPathComponent() })) {
                try Task.checkCancellation()
                sources.insert((try? folder.resourceValues(forKeys: [.volumeURLKey]).volume) ?? folder)
            }
        }
        _ = try checkDrives(first, second, cards: cards, sources: sources)
        let backup = try second.map { try prepare(in: $0, photographer: photographer, cards: cards) }
        let destination = try prepare(in: first, photographer: photographer, cards: cards)
        return (destination, backup, sources, parent)
    }

    // Mounted camera media gets a prompt. Other volumes remain available via the manual picker.
    package static func volume(containing source: URL) -> URL? {
        guard let values = try? source.resourceValues(forKeys: [
            .volumeURLKey, .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey
        ]), values.volumeIsLocal == true,
              values.volumeIsRemovable == true || values.volumeIsEjectable == true,
              let root = values.volume, cameraFolder(on: root) != nil else { return nil }
        return root
    }

    /// The medium a folder is on, if it leaves the Mac again. A card counts, and so does a stick without
    /// camera folders. A folder on this Mac or on an ordinary external drive doesn't.
    package static func removable(containing source: URL) -> URL? {
        guard let values = try? source.resourceValues(forKeys: [.volumeURLKey, .volumeIsLocalKey, .volumeIsRemovableKey]),
              values.volumeIsLocal == true, let root = values.volume,
              leaves(removable: values.volumeIsRemovable == true, camera: cameraFolder(on: root) != nil) else { return nil }
        return root
    }

    package static func leaves(removable: Bool, camera: Bool) -> Bool { removable || camera }

    package static func cameraFolder(on volume: URL) -> URL? {
        let folder = volume.appending(component: "DCIM", directoryHint: .isDirectory)
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true else { return nil }
        return folder
    }

    // A partition, an APFS volume and a mounted image can all describe the
    // same hardware. Walk every provider, including both stores of a Fusion
    // Drive. Treat a missing provider as unknown, never as a separate disk.
    private struct Drive {
        var devices = Set<UInt64>()
        var complete = true
        var visited = Set<UInt64>()

        mutating func trace(_ folder: URL, session: DASession) {
            guard let volume = try? folder.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeURLKey]).volume,
                  let disk = DADiskCreateFromVolumePath(nil, session, volume as CFURL) else {
                complete = false
                return
            }
            visit(DADiskCopyIOMedia(disk), session: session)
        }

        mutating func visit(_ entry: io_registry_entry_t, session: DASession) {
            guard entry != 0 else { complete = false; return }
            defer { IOObjectRelease(entry) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS else { complete = false; return }
            guard visited.insert(id).inserted else { return }
            if IOObjectConformsTo(entry, "IOBlockStorageDevice") != 0 {
                let properties = IORegistryEntryCreateCFProperty(entry, "Protocol Characteristics" as CFString, nil, 0)?
                    .takeRetainedValue() as? [String: Any]
                if let bytes = properties?["Virtual Interface Location Path"] as? Data,
                   let path = String(data: bytes, encoding: .utf8), path.hasPrefix("/") {
                    trace(URL(fileURLWithPath: path), session: session)
                } else if let bus = properties?["Physical Interconnect"] as? String, bus != "Virtual Interface" {
                    devices.insert(id)
                } else { complete = false }
                return
            }
            var parents: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(entry, kIOServicePlane, &parents) == KERN_SUCCESS else {
                complete = false
                return
            }
            defer { IOObjectRelease(parents) }
            var parent = IOIteratorNext(parents)
            if parent == 0 { complete = false }
            while parent != 0 {
                visit(parent, session: session)
                parent = IOIteratorNext(parents)
            }
        }
    }

    package static func checkDrives(_ first: URL, _ second: URL?, cards: Set<URL>, sources: Set<URL> = []) throws -> Bool {
        try Task.checkCancellation()
        if cards.isEmpty && second == nil { return true }
        let session = DASessionCreate(nil)
        func drive(_ url: URL) -> Drive {
            var drive = Drive()
            if let session { drive.trace(url, session: session) }
            return drive
        }
        func distinct(_ folder: URL, from others: Set<URL>, copy: String) throws -> Bool {
            guard !others.isEmpty else { return true }
            let target = drive(folder)
            var separate = target.complete && !target.devices.isEmpty
            for other in others {
                try Task.checkCancellation()
                let source = drive(other)
                var a = stat(), b = stat()
                let sameVolume = stat(other.path, &a) == 0 && stat(folder.path, &b) == 0 && a.st_dev == b.st_dev
                guard !sameVolume, source.devices.isDisjoint(with: target.devices) else {
                    throw Failure("Choose another drive for the \(copy) copy.")
                }
                separate = separate && source.complete && !source.devices.isEmpty
            }
            return separate
        }
        let separate = try distinct(first, from: cards, copy: "first")
        guard let second else { return separate }
        return try distinct(second, from: cards.union(sources).union([first]), copy: "second") && separate
    }

    // Previewing an import never creates a folder.
    package static func destination(in shoot: URL, photographer: String?) throws -> URL {
        guard let photographer else { return shoot }
        let name = photographer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil, name.utf8.count <= 255 else {
            throw Failure("Enter a photographer name that can be used as one folder name.")
        }
        return shoot.appending(component: name, directoryHint: .isDirectory)
    }

    package static func prepare(in shoot: URL, photographer: String?, cards: Set<URL>) throws -> URL {
        try Task.checkCancellation()
        let root = shoot.standardizedFileURL.resolvingSymlinksInPath()
        let dest = try destination(in: root, photographer: photographer)
        let manager = FileManager.default
        for card in cards {
            guard (try? card.checkResourceIsReachable()) == true else { throw Failure("The memory card was disconnected.") }
            let volume = card.standardizedFileURL.resolvingSymlinksInPath()
            if dest.pathComponents.starts(with: volume.pathComponents) {
                throw Failure("Choose a destination outside the source card.")
            }
        }
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw Failure("Choose an available shoot folder.")
        }
        if photographer != nil {
            if manager.fileExists(atPath: dest.path) {
                let values = try dest.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values.isSymbolicLink != true && values.isDirectory == true else {
                    throw Failure("The photographer folder must be a directory inside the shoot.")
                }
            } else {
                try Task.checkCancellation()
                try manager.createDirectory(at: dest, withIntermediateDirectories: false)
            }
        }
        return dest
    }
}
