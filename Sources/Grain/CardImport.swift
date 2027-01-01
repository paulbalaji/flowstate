import DiskArbitration
import Foundation
import IOKit
import ImageIO

// A single decoder bounds simultaneous reads from a card. A new scan gets a
// new cache, since two cards can mount at exactly the same path.
package actor ImportPreviews {
    private let images = NSCache<NSURL, CGImage>()

    private var first: (URL, FileStamp, Imaging.Preview)?

    package func leading(_ url: URL) async -> (URL, FileStamp, Imaging.Preview)? {
        if first?.0 != url { _ = await thumbnail(url, leading: true) }
        return first?.0 == url ? first : nil
    }

    package init() {
        images.countLimit = 128
        images.totalCostLimit = 32 * 1024 * 1024
    }

    package func thumbnail(_ url: URL, leading: Bool = false, enlarged: Bool = false) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let large = enlarged && ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
        if let image = images.object(forKey: url as NSURL), !large || max(image.width, image.height) > 320 { return image }
        let stamp = leading ? try? await FileStamp.read(url) : nil
        let thumbnail = try? await PhotoBudget.reading(url, large ? .separate(UUID()) : .thumbnail) {
            Self.picture(url, create: CardImport.volume(containing: url) == nil, large: large)
        }
        if let thumbnail {
            if let stamp, (try? await FileStamp.read(url)) == stamp {
                first = (url, stamp, Imaging.Preview(thumbnail, source: .camera))
            }
            images.setObject(thumbnail, forKey: url as NSURL, cost: thumbnail.bytesPerRow * thumbnail.height)
        }
        return thumbnail
    }

    // The camera thumbnail is only for unedited rows awaiting verification.
    @concurrent package static func pending(_ photo: Photo, viewer: Imaging) async -> Imaging.Preview? {
        guard let stamp = photo.pendingStamp, photo.isRaw, !photo.hasEdits else { return nil }
        return try? await viewer.withPhoto(photo, .grid) {
            try await PhotoBudget.reading(photo.url) {
                guard (try? FileStamp(photo.url)) == stamp, let image = picture(photo.url, create: false),
                      (try? FileStamp(photo.url)) == stamp else { return nil }
                return Imaging.Preview(image, source: .camera)
            }
        }
    }

    private static func picture(_ url: URL, create: Bool, large: Bool = false) -> CGImage? {
        autoreleasepool {
            // A JPEG can carry a 160 px preview. On a card keep using the embedded image.
            let detailed = large && create
            // A damaged card can claim any size. ImageIO on macOS 15 crashes from 141 TB.
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1 << 40,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: detailed,
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: create,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: detailed ? 1600 : 320,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { return nil }
            return image
        }
    }
}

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

        package init(_ url: URL, subfolder: Bool) {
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

    /// What the volume could take, including what macOS can clear for it.
    package static func freeSpace(_ folder: URL) -> Int64? {
        let disk = URL(fileURLWithPath: folder.path, isDirectory: true)
        guard let values = try? disk.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              values.volumeTotalCapacity ?? 0 > 0, let free = values.volumeAvailableCapacity else { return nil }
        return max(Int64(free), values.volumeAvailableCapacityForImportantUsage ?? 0)
    }

    /// The only person whose photos come from the camera of these files, going by the first and the last one.
    @concurrent package static func regular(_ files: [URL], in photos: [Photo]) async -> String? {
        guard let first = files.first, let last = files.last else { return nil }
        func body(_ file: URL) -> [String]? {
            guard let properties = autoreleasepool(invoking: { Photo.properties(at: file) }) else { return nil }
            let photo = Imaging.details(file, properties: properties, digest: "", photographer: "", correctable: false, width: 0, height: 0)
            return photo.exif?.serial.map { [photo.camera, $0] }
        }
        guard let camera = body(first), body(last) == camera else { return nil }
        var person: String?
        for photo in photos where photo.exif?.serial == camera[1] && photo.camera == camera[0] {
            let credit = photo.photographer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !credit.isEmpty, credit == person ?? credit else { return nil }
            person = credit
        }
        return person
    }

    package struct Space: Sendable {
        package var count = 0, pairs = 0, bytes: Int64 = 0, upper = false
        package var free: Int64?
        mutating func include(photo: Bool, size: Int64, uncertain: Bool = false) {
            if photo { count += 1 }
            bytes += size
            upper = upper || uncertain
        }

        func checking(_ folder: URL) -> Self {
            var result = self
            result.free = CardImport.freeSpace(folder)
            return result
        }

        package func shortage(in folder: URL) -> String? {
            guard !upper, let free, bytes > free else { return nil }
            func text(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            return "Not enough space in \(folder.lastPathComponent): \(text(bytes)) needed, \(text(free)) free"
        }
    }

    /// A project copy can be on either drive, even inside one of the chosen folders.
    struct Drives {
        enum Place { case first, second, unknown }
        private var places = [URL: Place]()

        mutating func place(_ folder: URL, beside: Bool, second: URL) -> Place {
            if let known = places[folder] { return known }
            let result: Place
            do {
                let apart = try checkDrives(second, nil, cards: [folder])
                result = apart || beside ? .first : .unknown
            } catch { result = .second }
            if !Task.isCancelled { places[folder] = result }
            return result
        }

        /// The unlisted copy can be in the matching shoot on the other drive.
        static func mirrors(_ copy: URL, in destination: URL) -> [URL] {
            let folder = copy.deletingLastPathComponent()
            let names = folder.pathComponents.dropFirst().suffix(4)
            var base = destination.standardizedFileURL, info = stat(), found = [URL]()
            guard stat(base.path, &info) == 0 else { return [] }
            let device = info.st_dev
            while true {
                for start in names.indices {
                    let other = names[start...].reduce(base) { $0.appending(component: $1, directoryHint: .isDirectory) }
                    let url = other.appending(component: copy.lastPathComponent)
                    if other.path != folder.path, stat(url.path, &info) == 0, info.st_dev == device { found.append(url) }
                }
                if base.path == "/" || testDrives.contains(where: { $0.standardizedFileURL.path == base.path }) { break }
                base = base.deletingLastPathComponent()
                if stat(base.path, &info) != 0 || info.st_dev != device { break }
            }
            return found
        }
    }

    package struct Copies: Sendable {
        package let folder: URL
        package let second: URL?
        package let sources: Set<URL>
        package let parent: Destination
        /// Photographer folders that did not exist before.
        package let made: [URL]
    }

    /// Takes away the folders in which nothing arrived.
    @concurrent package static func removeEmpty(_ folders: [URL]) async {
        for folder in folders { _ = rmdir(folder.path) }
    }

    @concurrent package static func prepareCopies(_ first: URL, second: URL?, photographer: String?, saved: Destination?,
                                                   cards: Set<URL>, files: [URL]) async throws -> Copies {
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
        var made = [URL]()
        func folder(in shoot: URL) throws -> URL {
            let new = try photographer != nil && !FileManager.default.fileExists(atPath: destination(in: shoot, photographer: photographer).path)
            let folder = try prepare(in: shoot, photographer: photographer, cards: cards)
            if new { made.append(folder) }
            return folder
        }
        do {
            let backup = try second.map(folder)
            return try Copies(folder: folder(in: first), second: backup, sources: sources, parent: parent, made: made)
        } catch {
            await removeEmpty(made)
            throw error
        }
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

    /// Folders that count as drives of their own, for checks on a Mac with one disk.
    @TaskLocal package static var testDrives = [URL]()

    private static func testDrive(_ url: URL) -> URL? {
        testDrives.first { url.standardizedFileURL.pathComponents.starts(with: $0.standardizedFileURL.pathComponents) }
    }

    /// Drives that aren't connected still have their photos. A folder missing from a connected drive has lost them.
    /// Goes by what the system already knows and asks no drive. A card doesn't count, because it gets formatted.
    struct Absent {
        private let mounted = ProjectList.mountedDrives()

        func contains(_ original: URL) -> Bool {
            let root: URL
            if let drive = testDrive(original) {
                guard !FileManager.default.fileExists(atPath: drive.path) else { return false }
                root = drive
            } else {
                guard let name = ProjectList.drive(of: original), !mounted.contains(name) else { return false }
                root = URL(filePath: "/Volumes/" + name)
            }
            return original.standardizedFileURL.pathComponents.dropFirst(root.standardizedFileURL.pathComponents.count).first != "DCIM"
        }
    }

    package static func checkDrives(_ first: URL, _ second: URL?, cards: Set<URL>, sources: Set<URL> = []) throws -> Bool {
        try Task.checkCancellation()
        if cards.isEmpty && second == nil { return true }
        let session = testDrives.isEmpty ? DASessionCreate(nil) : nil
        func drive(_ url: URL) -> Drive {
            var drive = Drive()
            if let session { drive.trace(url, session: session) }
            return drive
        }
        func distinct(_ folder: URL, from others: Set<URL>, copy: String) throws -> Bool {
            guard !others.isEmpty else { return true }
            if !testDrives.isEmpty {
                guard others.allSatisfy({ testDrive($0) != testDrive(folder) }) else { throw Failure("Choose another drive for the \(copy) copy.") }
                return true
            }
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
