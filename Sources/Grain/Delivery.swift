import CoreImage
import CryptoKit
import Foundation
import GrainZig
import ImageIO

package enum ExportConflict: String, CaseIterable, Codable, Sendable {
    case skip = "Skip", number = "Add a number", replace = "Replace after asking"

    package static let skipped = "A file with this name already exists. Choose Number in Export to keep both."
}

package enum ExportFormat: String, CaseIterable, Codable, Sendable {
    case jpeg = "JPEG", tiff = "TIFF", raw = "Original RAW", both = "JPEG + RAW"

    package var includesJPEG: Bool { self == .jpeg || self == .both }
    package var includesOriginal: Bool { self == .raw || self == .both }
}

package enum ExportSpace: String, CaseIterable, Codable, Sendable {
    case proPhoto = "ProPhoto RGB", displayP3 = "Display P3", sRGB = "sRGB"
}

package struct Delivery: Sendable {
    enum PreviousFile: Sendable {
        case trashed, kept(String)
        var note: String {
            switch self {
            case .trashed: "Previous file is in the Trash."
            case .kept(let name): "Previous file kept as \(name)."
            }
        }
    }

    fileprivate struct Output: Sendable {
        var source: Photo
        var name: String
        let kind: Kind
        var replacing: (@Sendable (URL, FileStamp, FileHandle, String, DestinationDirectory, Project.Journal?) async throws -> (stamp: FileStamp, previous: PreviousFile))?
        var replacesEdits = false
        var skip: String?
        var problem: String?
        var numberedFrom: String?
        var skippedRaw: Photo.ID?
        var partner: Photo?

        mutating func relink(_ moved: [Photo.ID: Photo]) {
            if let found = moved[source.id] { source = found.restoringChanges(from: source) }
            if let partner, let found = moved[partner.id] { self.partner = found.restoringChanges(from: partner) }
            if let skippedRaw, let found = moved[skippedRaw] { self.skippedRaw = found.id }
        }

        // A failed JPEG can be retried after either half was edited.
        mutating func pair(with other: Photo) {
            let (raw, jpeg) = source.isRaw ? (source, other) : (other, source)
            switch raw.effectiveEdits.paired(with: jpeg.effectiveEdits) {
            case .raw: (source, partner, skippedRaw) = (raw, jpeg, nil)
            case .jpeg: (source, partner, skippedRaw) = (jpeg, raw, nil)
            case .bothEdited: (source, partner, skippedRaw) = (jpeg, raw, raw.id)
            }
        }
    }
    package enum Kind: String, Sendable {
        case jpeg = "JPEG", tiff = "TIFF", original = "RAW"

        // The encoder and its charge use the same output kind. Develop still
        // sees the original dimensions even when the last step is a resize.
        func reservation(for photo: Photo) -> UInt64 {
            let pixels = Double(photo.width) * Double(photo.height)
            func bytes(_ rate: Double, plus overhead: Double = 64e6) -> UInt64 {
                UInt64(min(12e9, max(64e6, pixels * rate + overhead)))
            }
            // Until Add reads the header, startPhoto owns the final estimate.
            guard !photo.needsDetails else { return bytes(Imaging.bytesPerPixel) }
            switch self {
            case .original:
                return bytes(Imaging.bytesPerPixel)
            case .jpeg, .tiff:
                switch photo.format {
                case "DNG", "CR2", "CR3", "ARW", "NEF", "RAF":
                    // Metal bands still need the sensor, colour noise and
                    // RGBA16 output. Their fixed cost took a small RAW to 232 MB
                    // above idle. A DNG can also hold the whole sensor behind a
                    // small crop: the Q3's digital zoom took up to 585 MB.
                    let least: UInt64 = photo.format == "DNG" ? 640_000_000 : 243_000_000
                    // Follow Edges can keep full mask planes. The full rate
                    // already covers the fixed costs on large RAWs. Keep
                    // three 60 MP brushes within 12 GB.
                    if photo.edits.masks?.needsPlane == true { return max(least, bytes(Imaging.bytesPerPixel, plus: 0)) }
                    // The cleaned frame is released before sharpening. Allow for
                    // its fixed cost once, including when Noise is used alone.
                    if self == .tiff { return max(least, bytes(36)) }
                    let cleaned = photo.format != "RAF" && photo.edits.cameraNoise.mixed
                    // An R6 Mark III file took 864 MB. More for every format
                    // would let only two Q3 exports run at 16 GB, not three.
                    let noise = photo.format == "CR3" ? 116e6 : 85e6
                    return max(least, bytes(24, plus: cleaned ? noise : 64e6))
                case "JPG", "JPEG", "HEIC", "TIF", "TIFF", "PNG":
                    // Finished photos also hold a float RGB plane. Mask
                    // workspaces can exceed 64 bytes/pixel on small photos.
                    if photo.edits.masks != nil { return bytes(Imaging.bytesPerPixel, plus: 512e6) }
                    if photo.isJPEG {
                        // Neighbour filters need extra planes. Texture keeps
                        // the whole guide through 4096 × 2048 before banding.
                        let basic = photo.edits.basic ?? BasicEdits()
                        let detail = photo.edits.finishing ?? FinishingEdits()
                        let neighbours = basic.texture != 0 || basic.clarity != 0 || basic.dehaze != 0
                            || detail.sharpen > 0 || detail.luminance > 0 || detail.chroma > 0
                            || photo.edits.glow?.active == true || photo.edits.repairs != nil
                        return neighbours ? bytes(52, plus: 224e6) : bytes(44, plus: 128e6)
                    }
                    return bytes(Imaging.bytesPerPixel)
                default:
                    return bytes(Imaging.bytesPerPixel)
                }
            }
        }
    }

    // Only consecutive rendered copies can borrow the same verified RAW.
    // A brush must bind to the unfiltered original before colour noise reduction.
    // Never keep it around while a replacement waits on the Trash.
    fileprivate var copySource: Photo? {
        guard outputs.count == 1, let output = outputs.first, output.kind != .original,
              output.replacing == nil, output.skip == nil, output.problem == nil, output.source.isRaw,
              output.source.edits.masks?.needsPlane != true else { return nil }
        return output.source
    }

    package var didPublish: (@Sendable (Int32) throws -> Void)?
    fileprivate var outputs = [Output]()
    fileprivate var missingRaw: Photo?
    /// What Try Again no longer has to write.
    fileprivate var exported = [Kind]()
    fileprivate var members = [Photo.ID]()
    fileprivate var skippedRaw: Photo.ID? {
        guard let jpeg = outputs.first, jpeg.skip == nil, jpeg.problem == nil else { return nil }
        return jpeg.skippedRaw
    }

    /// The photo that shows the result. One without a RAW still has a result in Original RAW.
    fileprivate var proof: Photo? { outputs.first?.source ?? missingRaw }
    package var photoIDs: [Photo.ID] { outputs.map(\.source.id) }
    package var filenames: [String] { outputs.map(\.name) }
}

// Only the rendering branch can create a handoff. Recheck the output after
// the entire batch, since another app may replace an early file meanwhile.
package struct RenderedFile: Sendable {
    private let url: URL
    private let stamp: FileStamp
    private let digest: String

    fileprivate init(_ output: URL, stamp: FileStamp, digest: String) {
        url = output
        self.stamp = stamp
        self.digest = digest
    }

    package func verifiedURL() throws -> URL {
        guard try stamp.refreshed(url, digest: digest) != nil,
              url.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL else {
            throw Failure("The exported file \(url.lastPathComponent) changed. Post-processing stopped.")
        }
        return url
    }
}

extension Imaging {
    // Once the old file has moved, finish or restore it even on cancellation.
    package static func publishOrRestore(_ staged: URL, to destination: URL, backup: URL, in directory: Int32,
                                         verify: () throws -> Void) throws {
        do {
            try verify()
            try publishExclusive(staged.lastPathComponent, to: destination.lastPathComponent, in: directory)
        } catch {
            do { try publishExclusive(backup.lastPathComponent, to: destination.lastPathComponent, in: directory) }
            catch {
                throw Failure("Could not restore the previous file. Check \(backup.lastPathComponent) and \(staged.lastPathComponent).")
            }
            throw error
        }
    }
}

// Use the same comparison for planning and for the live project at publication.
struct OriginalFiles: Sendable {
    let folder: URL
    private var folders = [PathKey: Folder]()
    private var grouped = [PathKey: [String]]()
    private(set) var names = Set<String>()
    private(set) var deferred = [String: Set<PathKey>]()

    static func fold(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private struct Folder: Sendable {
        let destination: Bool
        private var stamp: FileStamp?
        var links = Set<String>()

        func unchanged(_ path: String) -> Bool {
            var current = stat()
            return stat(path, &current) == 0 && FileStamp(current) == stamp
        }

        init(_ path: String, destination folder: URL, identity: FileStamp.Identity, replacing: Bool) throws {
            var info = stat()
            let found = stat(path, &info) == 0
            let current = FileStamp(info)
            destination = (found && current.identity == identity) || fold(path) == fold(folder.path)
            // Exclusive creation cannot overwrite a link. Only Replace needs its target.
            guard replacing else { return }
            let unavailable = Failure("Cannot replace files because the photos in “\((path as NSString).lastPathComponent)” could not be checked.")
            guard found, let directory = opendir(path) else { throw unavailable }
            defer { closedir(directory) }
            while true {
                try PhotoBudget.progress()
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw unavailable }
                    break
                }
                let type = entry.pointee.d_type
                guard type == DT_LNK || type == DT_UNKNOWN else { continue }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                if type == DT_UNKNOWN {
                    guard fstatat(dirfd(directory), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw unavailable }
                    guard info.st_mode & S_IFMT == S_IFLNK else { continue }
                }
                links.insert(fold(name))
            }
            stamp = current
        }

        // Two mounts of a share can give the same file different device
        // numbers. Reserve the name when either side might be remote.
        private func ambiguous(_ path: String, device: dev_t, folder: URL, identity: FileStamp.Identity) -> Bool {
            guard device != identity.device else { return false }
            func local(_ path: String) -> Bool {
                var disk = statfs()
                return statfs(path, &disk) == 0 && disk.f_flags & UInt32(MNT_LOCAL) != 0
            }
            return !local(path) || !local(folder.path)
        }

        func protected(_ names: [String], in parent: URL, destination folder: URL, identity: FileStamp.Identity,
                       protecting opened: FileStamp.Identity?) throws -> [String] {
            let uncertain = stamp.map { ambiguous(parent.path, device: $0.identity.device, folder: folder, identity: identity) } ?? false
            var reserved = destination || uncertain ? names.map(fold) : []
            guard !links.isEmpty else { return reserved }
            for name in names where links.contains(fold(name)) {
                // A directory in a link's target can move without changing this folder.
                let link = parent.appending(path: name, directoryHint: .notDirectory)
                if let opened, try FileStamp(link)?.identity == opened { throw Failure("Original photo protected.") }
                let target = link.resolvingSymlinksInPath()
                let path = target.deletingLastPathComponent().path
                var info = stat()
                if fold(path) == fold(folder.path) || stat(path, &info) != 0 || FileStamp(info).identity == identity ||
                    ambiguous(path, device: info.st_dev, folder: folder, identity: identity) {
                    reserved.append(fold(target.lastPathComponent))
                }
            }
            return reserved
        }
    }

    init(in folder: URL) { self.folder = folder }

    @concurrent func checking(_ paths: [String], replacing: Bool) async throws -> OriginalFiles {
        var result = OriginalFiles(in: folder)
        for path in paths {
            try Task.checkCancellation()
            let bytes = path.utf8
            // A virtual copy's key starts with a version ID before the absolute path.
            guard let start = bytes.firstIndex(of: 47), let end = bytes.lastIndex(of: 47) else { continue }
            let parent = PathKey(start == end ? "/" : String(decoding: bytes[start..<end], as: UTF8.self))
            result.grouped[parent, default: []].append(String(decoding: bytes[bytes.index(after: end)...], as: UTF8.self))
        }
        // A drive prefix is a scheduling hint, never permission to replace.
        // New files use exclusive publication even when two paths alias.
        let drive = Photo.drive(folder)
        var nearby = [PathKey]()
        for (key, files) in result.grouped {
            if Photo.drive(URL(filePath: key.value, directoryHint: .isDirectory)) == drive { nearby.append(key) }
            else { for name in files { result.deferred[Self.fold(name), default: []].insert(key) } }
        }
        result.folders = folders.filter { result.grouped[$0.key] != nil }
        return try await result.inspected(nearby, replacing: replacing)
    }

    // An absent original still owns its name through a folder alias.
    // Exclusive creation needs only the parents of that particular name.
    func reserving(_ names: [String]) async throws -> OriginalFiles {
        var paths = Set<PathKey>()
        for name in names {
            if let matches = deferred[Self.fold(name)] { paths.formUnion(matches) }
        }
        return try await inspected(Array(paths), replacing: false)
    }

    // A directory or file can become a link after confirmation, even across
    // volumes. Before an overwrite, include every path deferred at planning.
    @concurrent func refreshed(protecting opened: FileStamp.Identity) async throws -> OriginalFiles {
        try await inspected(Array(grouped.keys), replacing: true, protecting: opened)
    }

    private func inspected(_ paths: [PathKey], replacing: Bool, protecting opened: FileStamp.Identity? = nil) async throws -> OriginalFiles {
        guard !paths.isEmpty else { return self }
        let identity = try await PhotoBudget.reading(folder) {
            var info = stat()
            guard stat(folder.path, &info) == 0 else { throw Failure("Cannot check the export folder.") }
            return FileStamp(info).identity
        }
        var result = self
        if replacing { result.names = [] }
        try await withThrowingTaskGroup(of: (PathKey, Folder, [String]).self) { group in
            func collect(_ entry: (PathKey, Folder, [String])) {
                result.folders[entry.0] = entry.1
                result.names.formUnion(entry.2)
            }
            for (index, key) in paths.enumerated() {
                try Task.checkCancellation()
                if index >= 4, let entry = try await group.next() { collect(entry) }
                group.addTask {
                    let parent = URL(filePath: key.value, directoryHint: .isDirectory)
                    return try await PhotoBudget.reading(parent) {
                        let checked: Folder
                        if let saved = folders[key], saved.unchanged(key.value) { checked = saved }
                        else { checked = try Folder(key.value, destination: folder, identity: identity, replacing: replacing) }
                        let names = try checked.protected(grouped[key] ?? [], in: parent, destination: folder,
                                                          identity: identity, protecting: opened)
                        return (key, checked, names)
                    }
                }
            }
            for try await entry in group { collect(entry) }
        }
        return result
    }
}

// XMP sidecars stay in place. A DNG can carry edits inside the file being replaced.
private func hasDevelopEdits(_ url: URL) -> Bool {
    guard let data = try? Data(contentsOf: url) else { return false }
    return data.withUnsafeBytes { bytes in
        var size = 0
        guard let packet = sg_dng_packet(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size), size > 0 else { return false }
        let xml = String(decoding: UnsafeBufferPointer(start: packet, count: size).prefix { $0 != 0 }, as: UTF8.self)
        guard !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let root = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]).rootElement() else { return false }
        let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        let graph = root.localName == "RDF" ? root : root.elements(forLocalName: "RDF", uri: rdf).first
        return graph?.elements(forLocalName: "Description", uri: rdf).contains { node in
            ((node.attributes ?? []) + (node.children ?? [])).contains { field in
                guard field.uri == "http://ns.adobe.com/camera-raw-settings/1.0/" else { return false }
                // Lightroom saves both flags even on untouched DNGs.
                return field.stringValue != "False" || (field.localName != "HasCrop" && field.localName != "HasSettings")
            }
        } == true
    }
}

private func replace(_ url: URL, confirmed: FileStamp, previousDigest: String,
                     with temporary: URL, stamp: FileStamp, file: FileHandle, digest: String,
                     parent: DestinationDirectory, reserved: Set<String>, originals: OriginalFiles, journal: Project.Journal?, trash: (URL) throws -> Void) async throws -> (FileStamp, Delivery.PreviousFile) {
    let directory = parent.fileDescriptor
    let stem = url.deletingPathExtension().lastPathComponent
    var number = 2
    let previous = try FolderDiscovery.openLocal(url)
    defer { try? previous.close() }
    var prior = confirmed
    func checkConfirmed(requireDigest: Bool = false) async throws {
        let opened = try FileStamp(descriptor: previous.fileDescriptor).identity
        let protected: Bool
        if let journal { protected = try await journal.isOriginal(url, replacing: opened) }
        else { protected = try await originals.refreshed(protecting: opened).names.contains(OriginalFiles.fold(url.lastPathComponent)) }
        if protected { throw Failure("Original photo protected.") }
        var info = stat()
        try parent.checkDirectory(url.deletingLastPathComponent(), during: "export")
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure("File changed since confirmation.") }
        guard info.st_nlink == 1 else { throw Failure("Original photo protected.") }
        guard let current = try prior.refreshed(url, digest: previousDigest, file: previous, requireDigest: requireDigest)
        else { throw Failure("File changed since confirmation.") }
        prior = current
    }
    func moveAside(_ source: URL) async throws -> URL {
        while true {
            let name = try numbered(stem, number) + "." + url.pathExtension
            number += 1
            if reserved.contains(OriginalFiles.fold(name)) { continue }
            let destination = url.deletingLastPathComponent().appending(path: name)
            if try await journal?.isOriginal(destination) == true { continue }
            if source == url { try await checkConfirmed() }
            else {
                try parent.checkDirectory(url.deletingLastPathComponent(), during: "export")
                guard try stamp.refreshed(source, digest: digest, file: file) != nil else { throw Failure("File changed during export.") }
            }
            try Task.checkCancellation()
            do { try Imaging.publishExclusive(source.lastPathComponent, to: name, in: directory) }
            catch POSIXError.EEXIST { continue }
            return destination
        }
    }

    // A crash between moves leaves two complete, numbered photos.
    let staged = try await moveAside(temporary)
    var backup = staged
    var ready = stamp
    do {
        guard let current = try stamp.refreshed(staged, digest: digest, file: file, afterRename: true) else {
            throw Failure("File changed during export.")
        }
        ready = current
        // FAT32 can report a successful swap while overwriting the old file.
        let folder = URL(filePath: url.deletingLastPathComponent().path, directoryHint: .isDirectory)
        let swaps = try folder.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey]).volumeSupportsSwapRenaming == true
        try await checkConfirmed(requireDigest: confirmed.coarseTimes)
        try Task.checkCancellation()
        if !swaps || renameatx_np(directory, staged.lastPathComponent, directory, url.lastPathComponent, UInt32(RENAME_SWAP)) != 0 {
            guard !swaps || errno == ENOTSUP || errno == EOPNOTSUPP else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            backup = try await moveAside(url)
            try Imaging.publishOrRestore(staged, to: url, backup: backup, in: directory) {
                guard let old = try prior.refreshed(backup, digest: previousDigest, file: previous, afterRename: true),
                      let current = try ready.refreshed(staged, digest: digest, file: file) else {
                    throw Failure("File changed during replacement.")
                }
                prior = old
                ready = current
            }
        }
    } catch {
        // If another writer prevented restoration, keep both numbered files.
        let restored = (try? prior.refreshed(url, digest: previousDigest, file: previous, afterRename: true)) != nil
        if backup == staged || restored, (try? ready.refreshed(staged, digest: digest, file: file, afterRename: true)) != nil {
            unlinkat(directory, staged.lastPathComponent, 0)
        }
        throw error
    }
    let name = backup.lastPathComponent
    guard try prior.refreshed(backup, digest: previousDigest, file: previous, afterRename: true) != nil,
          let published = try ready.refreshed(url, digest: digest, file: file, afterRename: true) else {
        throw Failure("File changed during replacement. Check \(name).")
    }
    do {
        try parent.checkDirectory(url.deletingLastPathComponent(), during: "export")
        try trash(backup)
        return (published, .trashed)
    } catch { return (published, .kept(name)) }
}

package struct DeliveryReport: Sendable {
    /// The photo that shows this result. A pair shares one.
    package let photo: Photo.ID?
    /// The files that are in the folder, also from before Try Again.
    package fileprivate(set) var exported: [Delivery.Kind]
    /// JPEG + RAW of a photo with no RAW selected. Its JPEG is all there is to export, so no file was skipped.
    package let withoutRaw: Photo?
    package fileprivate(set) var skippedRaw: Photo.ID?
    package fileprivate(set) var renderedFile: RenderedFile?
    package fileprivate(set) var written = [URL]()
    package fileprivate(set) var replaced = [URL: String]()
    package fileprivate(set) var retainedPrevious = false
    package struct Notice: Equatable, Sendable {
        package let filename, reason: String
        package init(_ filename: String, _ reason: String) { self.filename = filename; self.reason = reason }
    }
    package fileprivate(set) var warnings = [Notice]()
    package struct Skipped: Sendable {
        fileprivate let output: Delivery.Output? // nil for a RAW that isn’t there
        package let kind: Delivery.Kind
        package let filename, reason: String
        package var details: String { "\(filename) · \(reason)" }
    }

    package fileprivate(set) var skippedFiles = [Skipped]()
    package var skipped: [String] { skippedFiles.map(\.details) }

    fileprivate init(_ item: Delivery) {
        photo = item.proof?.id
        exported = item.exported
        withoutRaw = item.outputs.isEmpty ? nil : item.missingRaw
        if item.outputs.isEmpty, let photo = item.missingRaw {
            skippedFiles = [Skipped(output: nil, kind: .original, filename: photo.name, reason: "No RAW selected.")]
        }
    }

    fileprivate mutating func skip(_ output: Delivery.Output, _ reason: String) {
        skippedFiles.append(Skipped(output: output, kind: output.kind, filename: output.name, reason: reason))
    }

    package struct Missing: Sendable {
        fileprivate var output: Delivery.Output
        package let reason: String? // nil when the batch stopped before publication
        package var kind: Delivery.Kind { output.kind }
        package var source: Photo { output.source }
        package var partner: Photo? { output.partner }
        package var filename: String { output.name }

        package mutating func relink(_ moved: [Photo.ID: Photo]) { output.relink(moved) }
    }

    package fileprivate(set) var missing = [Missing]()
    package var failed: [String] {
        missing.compactMap { item in item.reason.map { "\(item.filename) · \($0)" } }
    }

    fileprivate mutating func finish(_ data: inout Data, picture: Data?, at url: URL, output: Delivery.Output, options: ExportOptions,
                                        parent: DestinationDirectory, release: inout PhotoBudget.Turn?,
                                        didPublish: (@Sendable (Int32) throws -> Void)?, originals: OriginalFiles?, journal: Project.Journal?) async throws {
        guard !data.isEmpty else { throw Failure("The exported file is empty.") }
        var digest = SHA256.hash(data: data)
        var expected = PreviewKey.hex(digest)
        var unchangedTime: String?
        if output.kind == .original {
            guard output.source.matchesAcceptedBytes(data, hash: expected) else { throw Failure.changedOriginal }
            Imaging.recordBaseline(output.source, data)
            switch output.source.newTime(data) {
            case .right: break
            case .missing: unchangedTime = "No capture time. Copied unchanged."
            case .refused: unchangedTime = "Couldn’t update the capture time. Copied unchanged."
            case .corrected(let copy):
                // The journal and replacement checks must describe the published bytes.
                data = copy
                digest = SHA256.hash(data: data)
                expected = PreviewKey.hex(digest)
            }
        }
        try Task.checkCancellation()
        let temporary = url.deletingLastPathComponent().appending(path: ".flowstate-\(UUID().uuidString).partial")
        let directory = parent.fileDescriptor
        try parent.checkDirectory(url.deletingLastPathComponent(), during: "export")
        let fd = openat(directory, temporary.lastPathComponent, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Says that the file is in use. Where a drive has no locks, clearPartials can’t take one and leaves it alone.
        flock(fd, LOCK_EX | LOCK_NB)
        var info = stat()
        defer {
            var current = stat()
            if fstat(fd, &info) == 0, fstatat(directory, temporary.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
               current.st_ino == info.st_ino, current.st_dev == info.st_dev {
                unlinkat(directory, temporary.lastPathComponent, 0)
            }
            try? file.close()
        }
        try file.write(contentsOf: data)
        try Imaging.flush(fd)
        try file.seek(toOffset: 0)
        guard try Imaging.digest(file) == expected else { throw Failure("File changed during export.") }
        // Allocating the first cluster can change the file number on a card.
        guard fstat(fd, &info) == 0, let stamp = try FileStamp(temporary),
              stamp.identity == .init(device: info.st_dev, inode: info.st_ino) else {
            throw Failure("File changed during export.")
        }
        // Only the verified file is needed for replacement. Trash can block
        // after Stop, so give back both the encoded bytes and the render slot.
        let bytes = data.count
        data = Data()
        release?()
        release = nil
        func publish() async throws -> (FileStamp, Delivery.PreviousFile?) {
            try Task.checkCancellation()
            if output.replacing == nil {
                let protected: Bool
                if let journal { protected = try await journal.isOriginal(url) }
                else { protected = try await originals?.reserving([output.name]).names.contains(OriginalFiles.fold(output.name)) == true }
                if protected { throw Failure("Original photo protected.") }
            }
            guard let ready = try stamp.refreshed(temporary, digest: expected, file: file) else { throw Failure("File changed during export.") }
            try parent.checkDirectory(url.deletingLastPathComponent(), during: "export")
            try Task.checkCancellation()
            let replacement = try await output.replacing?(temporary, ready, file, expected, parent, journal)
            if replacement == nil {
                try Imaging.publishExclusive(temporary.lastPathComponent, to: output.name, in: directory)
            }
            try parent.checkDirectory(url.deletingLastPathComponent(), during: "export")
            try didPublish?(fd)
            guard let published = try (replacement?.stamp ?? ready).refreshed(url, digest: expected, file: file, afterRename: true) else {
                throw Failure("File changed after export." + (replacement.map { " " + $0.previous.note } ?? ""))
            }
            return (published, replacement?.previous)
        }
        let (published, previous) = try await publish()
        // A failed receipt must never put an already published file back in Retry.
        if let journal {
            do {
                try await journal.record(output.source, options: options, digest: Data(digest),
                                         filename: url.lastPathComponent, bytes: bytes, picture: picture)
            } catch {
                warnings.append(Notice(url.lastPathComponent, "Export record could not be saved. \(error.localizedDescription)"))
            }
        }
        if case .kept = previous { retainedPrevious = true }
        replaced[url] = previous?.note
        if output.kind != .original { renderedFile = RenderedFile(url, stamp: published, digest: expected) }
        if let unchangedTime { warnings.append(Notice(output.name, unchangedTime)) }
        if output.kind == .jpeg { skippedRaw = output.skippedRaw }
        written.append(url)
        exported.append(output.kind)
    }
}

extension Photo {
    package var isRaw: Bool { Imaging.raw.contains(url.pathExtension.lowercased()) }

    // Check Originals can accept a DNG metadata change without changing the picture.
    package func sameOriginal(as other: Photo) -> Bool {
        digest == other.digest || (dngDigest != nil && dngDigest == other.dngDigest)
    }

    /// Reading an original can wait for its drive. Checks count the reads that would hold up the window.
    package nonisolated(unsafe) private(set) static var headerReadsOnMain = 0

    var originalOrientation: Int? {
        if Thread.isMainThread { Self.headerReadsOnMain += 1 }
        guard let stamp = try? FileStamp(url), !stamp.placeholder,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return Self.orientation(source)
    }

    static func orientation(_ source: CGImageSource) -> Int? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] != nil else { return nil }
        return properties[kCGImagePropertyOrientation] as? Int ?? 1
    }

    func verifiedOrientation(_ value: Int?) -> OriginalAudit.Orientation? {
        guard exifOrientation == nil, !needsDetails, let value, (1...8).contains(value) else { return nil }
        return OriginalAudit.Orientation(url: url, digest: digest, value: value)
    }

    var isJPEG: Bool { ["JPG", "JPEG"].contains(format) }
}

extension Fields {
    mutating func deliverySources(_ selection: [Photo]) -> [sg_delivery_source] {
        selection.map { photo in
            let stem = photo.url.deletingPathExtension().lastPathComponent
            // Only the camera originals form a pair. Each virtual copy is a separate edit.
            let family = photo.virtualCopy == nil ? ImportedPhotos.family(photo.url).value : photo.projectKey
            return sg_delivery_source(id: raw(photo.projectKey), family: raw(family),
                                      camera: put(photo.camera), capture: put(photo.capture),
                                      stem: raw(stem), folded: put(stem.lowercased()),
                                      raw: photo.isRaw, jpeg: photo.isJPEG)
        }
    }
}

extension ExportOptions {
    private struct Output: Decodable {
        let source: Int
        let jpeg, raw: Int?
        let raw_sibling: Bool
        let name: String
    }

    package struct Example: Sendable {
        package let format: ExportFormat
        package let count: Int
        package let selection: ImportedPhotos.Listing
        fileprivate let groups: Int
        fileprivate let files: [(index: Int, name: String)]

        package func filenames(_ options: ExportOptions) throws -> [String] {
            let prefix = try options.validPrefix()
            guard !prefix.isEmpty else { return files.map(\.name) }
            var digits = [UInt8](repeating: 0, count: 19)
            return try files.map { index, name in
                let n = sg_delivery_sequence(Int64(options.startNumber), index, groups, options.padSequence, &digits, digits.count)
                guard n > 0 else { throw Failure("Choose a positive start number that fits the whole sequence.") }
                return prefix + "-" + String(decoding: digits.prefix(n), as: UTF8.self) + "." + (name as NSString).pathExtension
            }
        }
    }

    @concurrent package func example(_ selection: [Photo]) async throws -> Example {
        var options = ExportOptions()
        options.format = format
        var totals = sg_delivery_counts()
        let plans = try options.plan(selection, example: &totals)
        let files = plans.enumerated().flatMap { index, plan in plan.filenames.map { (index, $0) } }
        return Example(format: format, count: totals.files, selection: .init(export: selection),
                       groups: totals.groups, files: files)
    }

    private func validPrefix() throws -> String {
        let prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.contains("/"), !prefix.contains(":"), !prefix.utf8.contains(0) else {
            throw Failure("Choose a prefix without path separators.")
        }
        return prefix.projectText
    }

    package func plan(_ selection: [Photo]) throws -> [Delivery] {
        try plan(selection, example: nil)
    }

    private func plan(_ selection: [Photo], example: UnsafeMutablePointer<sg_delivery_counts>?) throws -> [Delivery] {
        let prefix = try validPrefix()
        var fields = Fields()
        let inputs = fields.deliverySources(selection)
        // Only Original RAW skips numbering for JPEG-only photos. TIFF also
        // needs a name for these, but prefers the RAW in a selected pair.
        let batch = sg_delivery_batch(prefix: fields.raw(prefix), first: Int64(startNumber),
                                      padded: padSequence, jpeg: format != .raw, both: format == .both)
        var size = 0
        guard let result = sg_delivery_plan(fields.bytes, inputs, inputs.count, batch, example, &size) else {
            if size == 1 { throw Failure("Choose a positive start number that fits the whole sequence.") }
            throw Failure("Could not prepare the export.")
        }
        defer { sg_bytes_free(result, size) }
        let bytes = Data(bytesNoCopy: result, count: size, deallocator: .none)
        return try JSONDecoder().decode([Output].self, from: bytes).map { plan in
            let source = selection[plan.source]
            var item = Delivery()
            let raw = plan.raw.map { selection[$0] }
            item.members = [plan.raw, plan.jpeg].compactMap { $0.map { selection[$0].id } }
            if item.members.isEmpty { item.members = [source.id] }
            if format.includesJPEG, let slot = plan.jpeg {
                var jpeg = Delivery.Output(source: selection[slot], name: plan.name + ".jpg", kind: .jpeg)
                if example == nil, slot != plan.raw, let raw {
                    jpeg.pair(with: raw)
                }
                item.outputs.append(jpeg)
            }
            if format == .tiff {
                // TIFF prefers the RAW, unless only the JPEG remains on retry.
                var tiff = Delivery.Output(source: raw ?? source, name: plan.name + ".tif", kind: .tiff)
                if let slot = plan.jpeg, raw != nil, slot != plan.raw { tiff.partner = selection[slot] }
                item.outputs.append(tiff)
            }
            if format.includesOriginal {
                if let raw {
                    item.outputs.append(.init(source: raw, name: plan.name + "." + raw.url.pathExtension, kind: .original))
                } else if !plan.raw_sibling { item.missingRaw = source }
            }
            return item
        }
    }
}

package struct DeliveryBatch: Sendable {
    fileprivate var plans: [Delivery]
    fileprivate let location: WriteLocation
    fileprivate let parent: DestinationDirectory
    fileprivate var originals: OriginalFiles?
    package var folder: URL { location.folder }
    package let options: ExportOptions
    fileprivate var existing = 0
    /// What to ask about the drive before this starts.
    package var shortage: String?

    /// One question covers everything there is to confirm.
    package func asks(reviewed: Set<Photo.ID> = []) -> Bool {
        shortage != nil || !replacements.isEmpty || !skippedRaw.isSubset(of: reviewed)
    }

    /// Keep the project folder open so a drive change cannot create Exports on a different disk.
    package struct Suggestion: Sendable {
        private let parent: DestinationDirectory
        package let folder: URL
        package let new: Bool

        @concurrent package static func beside(_ project: URL) async -> Self? {
            let base = project.deletingLastPathComponent().resolvingSymlinksInPath()
            let folder = base.appending(path: "Exports", directoryHint: .isDirectory)
            let files = FileManager.default
            guard files.isWritableFile(atPath: base.path), let parent = try? DestinationDirectory(base, ejectable: true) else { return nil }
            var info = stat()
            let new = lstat(folder.path, &info) != 0
            guard new ? errno == ENOENT : info.st_mode & S_IFMT == S_IFDIR && files.isWritableFile(atPath: folder.path) else { return nil }
            return Suggestion(parent: parent, folder: folder, new: new)
        }

        @concurrent package func confirm() async throws {
            try Task.checkCancellation()
            try parent.checkDirectory(folder.deletingLastPathComponent(), during: "export")
            if new && mkdirat(parent.fileDescriptor, folder.lastPathComponent, 0o755) != 0 && errno != EEXIST {
                throw Failure("Couldn’t create Exports. Choose another folder.")
            }
            var info = stat()
            guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw Failure("The export folder has changed. Choose another folder.")
            }
        }
    }

    // Remember the destination and choices, never a selection or an authorisation to replace files.
    package struct Previous: Codable, Sendable {
        fileprivate let location: WriteLocation
        package var options: ExportOptions

        package var folder: URL { location.folder }

        @concurrent package func availableFolder() async -> URL? {
            let folder = URL(fileURLWithPath: location.folder.path, isDirectory: true)
            return try? await PhotoBudget.reading(folder) {
                guard !location.disconnected, folder.resolvingSymlinksInPath().path == folder.path,
                      try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return nil }
                return folder
            }
        }
    }

    package var previous: Previous { Previous(location: location, options: options) }

    // Keep exact names, both pair members and the confirmed file stamps.
    // Replanning a shorter selection could renumber it over a successful file.
    package func retry(_ reports: [DeliveryReport]) -> DeliveryBatch? {
        let remaining = reports.compactMap { report -> Delivery? in
            guard !report.missing.isEmpty else { return nil }
            let missing = report.missing.map { item in
                var output = item.output
                // A failed destination check never authorised a replacement.
                output.problem = nil
                return output
            }
            // The other file of a pair stays skipped and the photo's result keeps saying so.
            let skipped = report.skippedFiles.compactMap { item in
                var output = item.output
                output?.skip = item.reason
                return output
            }
            let outputs = (skipped + missing).sorted { $0.kind != .original && $1.kind == .original }
            return Delivery(outputs: outputs, missingRaw: report.withoutRaw, exported: report.exported)
        }
        return remaining.isEmpty ? nil : DeliveryBatch(plans: remaining, location: location, parent: parent, originals: originals, options: options)
    }

    // A report still shows the edits used at export, even after Locate Original.
    // A later import can reuse a removed photo’s path. Relink only the
    // originals in this batch, including their entries in the report. Update moves a photo on to another picture.
    @discardableResult
    package mutating func relink(_ candidates: [Photo.ID: Photo], from before: [Photo.ID: Photo]) -> [Photo.ID: Photo] {
        var moved = [Photo.ID: Photo]()
        func match(_ photo: Photo?) {
            guard let photo, let found = candidates[photo.id], before[photo.id]?.sameOriginal(as: photo) == true else { return }
            moved[photo.id] = found
        }
        for plan in plans {
            match(plan.missingRaw)
            for output in plan.outputs { match(output.source); match(output.partner) }
        }
        for i in plans.indices {
            plans[i].members = plans[i].members.map { moved[$0]?.id ?? $0 }
            if let photo = plans[i].missingRaw, let found = moved[photo.id] {
                plans[i].missingRaw = found.restoringChanges(from: photo)
            }
            for j in plans[i].outputs.indices { plans[i].outputs[j].relink(moved) }
        }
        return moved
    }

    /// Keep the checked filenames, but choose from the photos still in the project.
    package func updating(_ current: (Photo) -> Photo?) -> DeliveryBatch {
        var batch = self
        batch.plans = plans.compactMap { plan in
            var updated = plan
            updated.missingRaw = plan.missingRaw.flatMap(current)
            updated.outputs = plan.outputs.compactMap { output in
                let source = current(output.source), partner = output.partner.flatMap(current)
                guard let remaining = source ?? partner else { return nil }
                var file = output
                file.source = remaining
                file.partner = source == nil ? nil : partner
                file.skippedRaw = nil
                if file.kind == .jpeg, let partner = file.partner { file.pair(with: partner) }
                return file
            }
            return updated.proof == nil ? nil : updated
        }
        return batch
    }

    /// The proof and filename for each selected file. A RAW and JPEG can
    /// share a proof even before the suggested destination exists.
    package struct Preview: Sendable {
        package private(set) var names = [Photo.ID: String]()
        package private(set) var paired = [Photo.ID: Photo]()
        package let skippedRaw: Set<Photo.ID>
        package struct File: Sendable { let photo: Photo, kind: Delivery.Kind }
        /// What will be written. A replaced file still takes its space until the new one is there, and then in the Trash.
        package let files: [File]

        fileprivate init(_ plans: [Delivery]) {
            skippedRaw = Set(plans.compactMap(\.skippedRaw))
            files = plans.flatMap(\.outputs).filter { $0.skip == nil && $0.problem == nil }.map { File(photo: $0.source, kind: $0.kind) }
            for plan in plans {
                guard let source = plan.outputs.first?.source else { continue }
                let label = plan.filenames.joined(separator: " + ")
                for id in plan.members.isEmpty ? plan.photoIDs : plan.members {
                    names[id] = label
                    if id != source.id { paired[id] = source }
                }
            }
        }
    }

    package var preview: Preview { Preview(plans) }
    package var skippedRaw: Set<Photo.ID> { Set(plans.compactMap(\.skippedRaw)) }
    package var skippedRawPhotos: [Photo] { plans.compactMap { $0.skippedRaw == nil ? nil : $0.outputs.first?.partner } }

    @concurrent package static func preview(_ photos: [Photo], options: ExportOptions) async throws -> Preview {
        Preview(try options.plan(photos))
    }

    package var pictures: [Photo] { plans.compactMap(\.proof) }
    /// Each proof represents one of the planner's groups.
    package var photoCount: PhotoCount { PhotoCount(files: pictures.count, pairs: 0) }

    package var existingFiles: String? {
        existing > 1 ? "\(PhotoCount.fileLabel(existing)) already exist." : nil
    }

    package var warning: String? {
        // A conflict in the first photo must not hide a failure in a later one.
        var skipped: String?
        for plan in plans {
            if let missing = plan.missingRaw, skipped == nil { skipped = missing.name + " · No RAW selected." }
            for file in plan.outputs {
                if let problem = file.problem { return file.name + " · " + problem }
                if let reason = file.skip, reason != ExportConflict.skipped, skipped == nil { skipped = file.name + " · " + reason }
            }
        }
        if let skipped { return skipped }
        if existing > 1 {
            switch options.conflict {
            case .skip: return "Choose Number to keep both."
            case .number: return "New files will be numbered."
            case .replace: return "Review before replacing."
            }
        }
        for plan in plans {
            for file in plan.outputs {
                if let skip = file.skip { return file.name + " · " + skip }
                if let from = file.numberedFrom { return "Saving " + from + " as " + file.name + " to keep both." }
                if file.replacing != nil { return file.name + " exists. Replace asks before overwriting." }
            }
        }
        return nil
    }

    package var replacements: [String] {
        plans.flatMap { $0.outputs.compactMap { $0.replacing == nil ? nil : $0.name } }
    }
    /// How many of them have edits for Lightroom inside, which Replace takes along.
    package var replacedEdits: Int { plans.flatMap(\.outputs).count { $0.replacing != nil && $0.replacesEdits } }
    package var count: Int { plans.count }
    package var photoIDs: [Photo.ID] { plans.flatMap(\.photoIDs) }
    package func workers(memory: UInt64) -> Int {
        workers(in: plans.indices, memory: memory)
    }

    fileprivate func workers(in order: some Sequence<Int>, memory: UInt64) -> Int {
        // Stop after a confirmed replacement before touching the next file.
        guard replacements.isEmpty else { return 1 }
        // Partners in one delivery run in series on the same actor.
        let charges = order.map { plans[$0].outputs.map { $0.kind.reservation(for: $0.source) }.max() ?? 0 }
        return PhotoBudget.exportWorkers(charges, memory: memory)
    }
}

func numbered(_ stem: String, _ number: Int) throws -> String {
    var bytes = [UInt8](repeating: 0, count: stem.utf8.count + 21)
    let count = sg_delivery_number(stem, number, &bytes, bytes.count)
    guard count > 0 else { throw Failure("Could not number the exported files.") }
    return String(decoding: bytes.prefix(count), as: UTF8.self)
}

private extension Photo.RawClock {
    // Use the same interpretation as Add. Only a disagreement between two
    // recorded fields can exclude a candidate. The old path can now contain
    // an entirely different file, so its length cannot rule anything out.
    func possibleDates(_ photos: [Photo], at url: URL, excluding tried: Set<String>) throws -> Set<String> {
        let details = Imaging.details(url, bytes: data)
        func differs<T: Equatable>(_ a: T?, _ b: T?) -> Bool {
            guard let a, let b else { return false }
            return a != b
        }
        var dates = Set<String>()
        for photo in photos where photo.hasRawClock && !tried.contains(photo.capture) {
            try Task.checkCancellation()
            if let details {
                if !photo.camera.isEmpty && !details.camera.isEmpty && photo.camera != details.camera { continue }
                let a = photo.exif, b = details.exif
                if differs(a?.serial, b?.serial) || differs(a?.iso, b?.iso) || differs(a?.shutter, b?.shutter)
                    || differs(a?.aperture, b?.aperture) || differs(a?.focalLength, b?.focalLength) { continue }
                // An accepted DNG metadata rewrite can change the fraction.
                if photo.dngDigest == nil && differs(a?.subsecond, b?.subsecond) { continue }
            }
            dates.insert(photo.capture)
        }
        return dates
    }

    func search(_ dates: Set<String>, known: [String: [Photo]], memory: UInt64) async throws -> [String] {
        try await withThrowingTaskGroup(of: String?.self) { group in
            var remaining = dates.makeIterator()
            func enqueue(_ date: String) {
                group.addTask {
                    let release = await PhotoBudget.start(.export, bytes: UInt64(data.count), memory: memory)
                    defer { release() }
                    try Task.checkCancellation()
                    guard let key = restoring(date), known[key] != nil else { return nil }
                    return key
                }
            }
            for _ in 0..<max(1, ProcessInfo.processInfo.activeProcessorCount / 2) {
                guard let date = remaining.next() else { break }
                enqueue(date)
            }
            var matches = [String]()
            while let result = try await group.next() {
                try Task.checkCancellation()
                if let result { matches.append(result) }
                if let date = remaining.next() { enqueue(date) }
            }
            return matches
        }
    }
}

// Every path that could own the same DNG picture must still be intact.
// A metadata rewrite can change both its length and its full checksum.
private struct ProjectOriginals {
    var exact = [String: [Photo]]()
    var pictures = [String: [Photo]]()
    var rewrites = [String: [Photo]]()
    var unfinished = [String: [Photo]]()

    init(_ photos: [Photo]) {
        for photo in photos {
            if photo.needsDetails {
                unfinished[photo.name, default: []].append(photo)
                continue
            }
            if exact[photo.digest] == nil, photo.canRecogniseRewrite {
                rewrites[photo.format, default: []].append(photo)
            }
            exact[photo.digest, default: []].append(photo)
            if let picture = photo.dngDigest { pictures[picture, default: []].append(photo) }
        }
    }

    func owners(_ digest: String) -> [Photo] {
        guard let photos = exact[digest] else { return [] }
        if let picture = photos.first?.dngDigest, let all = pictures[picture] { return all }
        return photos
    }
}

private extension FileStamp {
    // Nil means the picture matches but the date cannot be verified. Protect it.
    func replacement(_ url: URL, source: Photo, project: ProjectOriginals,
                     memory: UInt64) async throws -> (String, [Photo]?) {
        guard let candidates = project.rewrites[url.pathExtension.uppercased()], size <= Imaging.originalLimit(url) else {
            let hash = try await originalDigest(url)
            return (hash, project.owners(hash))
        }
        let turn = await PhotoBudget.start(.export, bytes: UInt64(size), memory: memory)
        let clock: Photo.RawClock, hash: String, dates: Set<String>
        var owners: [Photo]
        do {
            defer { turn() }
            try Task.checkCancellation()
            var file = try await turn.hold {
                try await PhotoBudget.reading(url) { try originalFile(url) }
            }
            hash = file.hash
            owners = project.owners(hash)
            // A matching DNG checksum identifies every owner with that picture
            // checksum. Records without one can still differ only in the date.
            if owners.isEmpty, source.dngDigest != nil {
                let first = file.match(source)
                if first == .uncertain { return (hash, nil) }
                if first.verified { owners = project.owners(source.digest) }
            }
            let picture = owners.first?.dngDigest ?? file.picture
            if owners.first?.dngDigest == nil, let picture, let group = project.pictures[picture], let owner = group.first {
                guard file.match(owner).verified else { return (hash, nil) }
                owners += group
            }
            let remaining = picture == nil ? candidates : candidates.filter { $0.dngDigest == nil }
            guard !remaining.isEmpty, let fields = file.clock else { return (hash, owners) }
            clock = fields
            owners += file.restored.values.flatMap(project.owners)
            dates = try clock.possibleDates(remaining, at: url, excluding: Set(file.restored.keys))
        }
        // Release the reader's place before asking for workers. Under
        // pressure the budget can have just one place for the whole batch.
        let matches = try await clock.search(dates, known: project.exact, memory: memory)
        return (hash, owners + matches.flatMap(project.owners))
    }
}

extension Imaging {
    @concurrent package nonisolated func prepareExport(_ selection: [Photo], project: [Photo],
                               repeating previous: DeliveryBatch.Previous, journal: Project.Journal? = nil) async throws -> DeliveryBatch? {
        guard let folder = await previous.availableFolder() else { return nil }
        return try await prepareExport(selection, project: project, folder: folder, options: previous.options, journal: journal)
    }

    // Snapshot existing files before the single confirmation. Never extend
    // permission to another file which appears while a batch is running.
    @concurrent package nonisolated func prepareExport(_ selection: [Photo], project: [Photo], folder: URL, options: ExportOptions,
                               journal: Project.Journal? = nil,
                               trash: @escaping @Sendable (URL) throws -> Void = Imaging.moveToTrash) async throws -> DeliveryBatch {
        let folder = try await PhotoBudget.reading(folder) { folder.standardizedFileURL.resolvingSymlinksInPath() }
        let replaces = options.conflict == .replace
        let snapshot = try await OriginalFiles(in: folder).checking(project.map(\.url.path) + selection.map(\.url.path), replacing: replaces)
        let plans = try options.plan(selection)
        // Numbering must choose a free name for both members of a pair.
        let originals = options.conflict == .number ? try await snapshot.reserving(plans.flatMap(\.filenames)) : snapshot
        var (batch, checks) = try await PhotoBudget.reading(folder) {
            try Self.planExport(plans, originals: originals, options: options, replaces: replaces)
        }
        guard !checks.isEmpty else { return batch }
        let projectOriginals = ProjectOriginals(project + selection)
        for (i, j, stamp, reserved) in checks {
            let output = batch.plans[i].outputs[j]
            let url = folder.appending(path: output.name, directoryHint: .notDirectory)
            // Capture the baseline before confirmation. A moved original may
            // have a corrected clock or new DNG metadata.
            guard let (digest, matches) = try? await stamp.replacement(url, source: output.source, project: projectOriginals, memory: memory) else {
                try Task.checkCancellation()
                batch.plans[i].outputs[j].problem = "Cannot verify the previous file."
                continue
            }
            // A rating can be saved before Add has a checksum. Use Locate's evidence.
            var owners = matches
            if let pending = projectOriginals.unfinished[url.lastPathComponent] {
                owners?.append(contentsOf: try await PhotoBudget.reading(url) {
                    pending.filter { $0.pendingMatch(url, stamp) }
                })
            }
            // A metadata edit may have changed the checksum of a moved RAW.
            if output.kind == .original, owners?.isEmpty == true, await journal?.hasExported(digest) != true {
                batch.plans[i].outputs[j].skip = "Unrecognised RAW left in place. Choose Number to keep both."
                continue
            }
            // Only a copy if every matching original still exists on its own drive.
            var copy = owners != nil
            var checked = Set<URL>()
            for original in owners ?? [] where copy && checked.insert(original.url).inserted {
                let same = output.kind == .original && output.source.url == original.url && output.source.digest == original.digest
                copy = try await stamp.isCopy(of: original, redelivering: same)
            }
            guard copy else {
                batch.plans[i].outputs[j].skip = "Original photo protected."
                continue
            }
            if url.pathExtension.lowercased() == "dng" {
                batch.plans[i].outputs[j].replacesEdits = try await PhotoBudget.reading(url) { hasDevelopEdits(url) }
            }
            batch.plans[i].outputs[j].replacing = { temporary, finished, file, expected, parent, journal in
                try await replace(url, confirmed: stamp, previousDigest: digest, with: temporary,
                                  stamp: finished, file: file, digest: expected, parent: parent, reserved: reserved, originals: originals, journal: journal, trash: trash)
            }
        }
        return batch
    }

    private static func planExport(_ initial: [Delivery], originals: OriginalFiles, options: ExportOptions,
                                   replaces: Bool) throws -> (DeliveryBatch, [(Int, Int, FileStamp, Set<String>)]) {
        let folder = originals.folder
        let parent = try DestinationDirectory(folder, ejectable: true)
        let location = WriteLocation(folder)
        var plans = initial, existing = 0
        var checks = [(Int, Int, FileStamp, Set<String>)]()
        var reserved = originals.names.union(plans.flatMap(\.filenames).map(OriginalFiles.fold))
        for i in plans.indices {
            try PhotoBudget.progress()
            let outputs = plans[i].outputs
            guard let first = outputs.first else { continue }
            let stem = (first.name as NSString).deletingPathExtension
            var suffix = 1
            // Keep both halves of a RAW + JPEG pair together when numbering.
            while true {
                try PhotoBudget.progress()
                let base = suffix == 1 ? stem : try numbered(stem, suffix)
                var resolved = [Delivery.Output](), renumber = false
                for var output in outputs {
                    let name = base + "." + (output.name as NSString).pathExtension
                    let url = folder.appending(path: name, directoryHint: .notDirectory)
                    var info = stat()
                    let exists = lstat(url.path, &info) == 0
                    let code = errno
                    if exists && suffix == 1 { existing += 1 }
                    if name != output.name { output.numberedFrom = output.name }
                    output.name = name
                    let original = originals.names.contains(OriginalFiles.fold(name)) ||
                        (replaces && exists && info.st_mode & S_IFMT == S_IFREG && info.st_nlink > 1)
                    if !exists && code != ENOENT && !original {
                        output.problem = location.exportFailure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
                        resolved.append(output)
                        continue
                    }
                    let linked = info.st_nlink != 1 || info.st_mode & S_IFMT != S_IFREG
                    let occupied = exists || (suffix > 1 && reserved.contains(OriginalFiles.fold(name)))
                    switch Int(sg_delivery_conflict(options.conflict == .number, replaces,
                                                    occupied, original, !linked)) {
                    case SG_NUMBER: renumber = true
                    case SG_ORIGINAL: output.skip = "Original photo protected."
                    case SG_SKIP: output.skip = ExportConflict.skipped
                    case SG_LINK: output.skip = "Cannot replace links or folders."
                    case SG_REPLACE:
                        guard let stamp = try FileStamp(url), !stamp.placeholder,
                              stamp.identity == FileStamp.Identity(device: info.st_dev, inode: info.st_ino) else {
                            output.skip = "File changed or unavailable."
                            resolved.append(output)
                            continue
                        }
                        checks.append((i, resolved.count, stamp, reserved))
                    default: break
                    }
                    resolved.append(output)
                }
                // A collision renumbers both files. Count only the names actually taken.
                if renumber { suffix += 1; continue }
                plans[i].outputs = resolved
                if suffix > 1 { for output in resolved { reserved.insert(OriginalFiles.fold(output.name)) } }
                break
            }
        }
        return (DeliveryBatch(plans: plans, location: location, parent: parent, originals: originals, options: options, existing: existing), checks)
    }

    package func deliver(_ item: Delivery, folder: URL, options: ExportOptions,
                         journal: Project.Journal? = nil) async throws -> DeliveryReport {
        try Task.checkCancellation()
        let parent = try DestinationDirectory(folder)
        return try await deliver(item, location: WriteLocation(folder), parent: parent, options: options, journal: journal)
    }

    private func deliver(_ item: Delivery, location: WriteLocation, parent: DestinationDirectory, options: ExportOptions,
                         originals: OriginalFiles? = nil, journal: Project.Journal?, original: ExportOriginal? = nil) async throws -> DeliveryReport {
        var report = DeliveryReport(item)
        for output in item.outputs {
            let destination = location.folder.appending(path: output.name)
            if let problem = output.problem {
                report.missing.append(.init(output: output, reason: problem))
                continue
            }
            if let skip = output.skip {
                report.skip(output, skip)
                continue
            }
            // Unfinished Add records still need the original header and file stamp.
            let turn = output.source.needsDetails
                ? await startPhoto(output.source, .export, bytesPerPixel: Int(Self.bytesPerPixel))
                : await PhotoBudget.start(.export, bytes: output.kind.reservation(for: output.source), memory: memory)
            var release: PhotoBudget.Turn? = turn
            defer { release?() }
            await journal?.started(output.name)
            do {
                try Task.checkCancellation()
                guard !location.disconnected else { throw POSIXError(.ENODEV) }
                try parent.checkDirectory(location.folder, during: "export")
                if output.replacing == nil, FileManager.default.fileExists(atPath: destination.path) {
                    report.skip(output, ExportConflict.skipped)
                    await journal?.finished(output.name)
                    continue
                }
                var (data, picture) = try await turn.hold { try await render(output, options: options, original: original) }
                guard !location.disconnected else { throw POSIXError(.ENODEV) }
                try await report.finish(&data, picture: picture, at: destination, output: output, options: options,
                                        parent: parent, release: &release, didPublish: item.didPublish, originals: originals, journal: journal)
            } catch is CancellationError {
                report.missing.append(.init(output: output, reason: nil))
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                report.missing.append(.init(output: output, reason: "Original missing. Reconnect the drive or locate the original in Library."))
            } catch {
                report.missing.append(.init(output: output, reason: location.exportFailure(error)))
            }
            await journal?.finished(output.name)
        }
        return report
    }

    package func exportPreview(_ photo: Photo, options: ExportOptions) async throws -> CGImage {
        try Task.checkCancellation()
        // Add lists a photo with a temporary digest until it reads the original.
        let photo = photo.needsDetails ? try await reference(photo).restoringChanges(from: photo) : photo
        if options.format == .raw {
            guard photo.isRaw else { throw Failure("No RAW selected for this photo.") }
            return try await preview(photo, edge: 2048, original: true)
        }
        return try await exportPreviewFrame(photo, options: options).image
    }

    func exportPreviewFrame(_ photo: Photo, options: ExportOptions, original: ExportOriginal? = nil) async throws -> (image: CGImage, whiteBalance: WhiteBalance?) {
        let shared = try await photo.isRaw ? original?.open(photo, imaging: self) : nil
        let finished = photo.isRaw ? nil : original
        let frame = try await exportPicture(photo, options: options, includeCredit: nil, shared: shared, finished: finished)
        return (frame.image, frame.whiteBalance)
    }

    private func exportPicture(_ photo: Photo, options: ExportOptions, includeCredit: Bool?,
                               shared: (Data, EngineFrame)? = nil, finished: ExportOriginal? = nil) async throws -> (image: CGImage, metadata: [CFString: Any], whiteBalance: WhiteBalance?) {
        guard let working = Self.proPhotoSpace() else { throw Failure("Cannot read the image.") }
        do {
            let source: CGImage, metadata: [CFString: Any]
            let white: WhiteBalance?
            if let (data, frame) = shared {
                let image = try frame.repaired(photo.edits.repairs).image(photo.edits, edge: options.longEdge, geometryOnly: false)
                source = try context.convert(image, format: .RGBA16, space: working)
                metadata = includeCredit.map { photo.deliveryProperties(includeCredit: $0, raw: data) } ?? [:]
                white = frame.exportWhite(photo.edits)
            } else {
                (source, metadata, _, _, white) = try await exportFrame(photo, edge: options.longEdge, format: .RGBA16,
                                                                        outputSpace: working, includeCredit: includeCredit, guide: activeGuide, finished: finished)
            }
            return (try Self.exportRGB(source, tiff: options.format == .tiff ? options.space : nil), metadata, white)
        }
    }

    /// The app's encoder for one JPEG or TIFF, without a project journal.
    package func exportData(_ photo: Photo, options: ExportOptions) async throws -> Data {
        guard options.format == .jpeg || options.format == .tiff else { throw Failure("Choose JPEG or TIFF.") }
        let output = Delivery.Output(source: photo, name: photo.name, kind: options.format == .jpeg ? .jpeg : .tiff)
        let turn = await PhotoBudget.start(.export, bytes: output.kind.reservation(for: photo), memory: memory)
        defer { turn() }
        return try await turn.hold { try await render(output, options: options, original: nil).0 }
    }

    private func render(_ output: Delivery.Output, options: ExportOptions, original: ExportOriginal?) async throws -> (Data, Data?) {
        let photo = output.source
        if output.kind == .original {
            return (try await PhotoBudget.reading(photo.url) {
                try Imaging.readCameraFile(photo.url.resolvingSymlinksInPath(), limit: Int.max)
            }, nil)
        }
        let shared = try await original?.open(photo, imaging: self)
        let (image, metadata, _) = try await exportPicture(photo, options: options, includeCredit: options.includeCredit, shared: shared)
        return try autoreleasepool {
            try Task.checkCancellation()
            if output.kind == .jpeg {
                var tags = metadata
                // ImageIO needs a resolution to keep Artist on large bitmap exports.
                if options.includeCredit, !photo.photographer.isEmpty, max(image.width, image.height) > 4096 {
                    tags[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFArtist: photo.photographer, kCGImagePropertyTIFFResolutionUnit: 2,
                                                            kCGImagePropertyTIFFXResolution: 72, kCGImagePropertyTIFFYResolution: 72]
                }
                let data = try exportJPEG(image, options: options, metadata: tags)
                return (data, Picture(try Self.onWhite(image, maxEdge: 512))?.signature)
            }
            let signature = autoreleasepool { Picture(image)?.signature }
            try Task.checkCancellation()
            return (try exportTIFF(image, metadata: metadata), signature)
        }
    }
}

// Two workers can overlap decoding and encoding while taking turns
// on full-size Develop. A longer queue needs more than one renderer.
actor ExportRender {
    func image(_ frame: EngineFrame, edits: Edits, edge: Int) throws -> CGImage {
        try Task.checkCancellation()
        return try frame.repaired(edits.repairs).image(edits, edge: edge, geometryOnly: false)
    }
}

// One decode for a run of copies. Noise and Colour Noise are already applied to
// this frame. Each copy still applies its own repairs, other edits and credit.
actor ExportOriginal {
    private var frame: EngineFrame?
    private var saved: (stamp: FileStamp, data: Data)?
    private var picture: (stamp: FileStamp, opened: Imaging.FinishedOriginal)?
    // Copies can wait between turns. Keep the shared RGB16 frame and
    // verified file charged until the last copy releases this actor.
    private var retained: UInt64 = 0

    deinit { PhotoBudget.detail(from: retained, to: 0) }

    func openFinished(_ photo: Photo, imaging: Imaging, stamp: FileStamp) async throws -> Imaging.FinishedOriginal {
        try Task.checkCancellation()
        if let picture, picture.stamp == stamp, !stamp.coarseTimes { return picture.opened }
        let opened = try await imaging.readFinished(photo)
        picture = (stamp, opened)
        let extent = opened.image.extent
        let pixels = UInt64(exactly: extent.width * extent.height * 4) ?? 0
        let bytes = pixels + UInt64(opened.data.count)
        PhotoBudget.detail(from: retained, to: bytes)
        retained = bytes
        return opened
    }

    func open(_ photo: Photo, imaging: Imaging) async throws -> (Data, EngineFrame) {
        try Task.checkCancellation()
        if let reason = photo.edits.masks?.brushFailure { throw Failure(reason) }
        let scoped = ScopedOriginal.current
        let stamp: FileStamp?
        if let scoped {
            try scoped.require(photo.url)
            stamp = scoped.stamp
        } else { stamp = try await FileStamp.read(photo.url) }
        if let saved, let frame, saved.stamp == stamp, !saved.stamp.coarseTimes {
            return (saved.data, frame)
        }
        let data = try await imaging.engine.read(photo)
        // Other copies can enter while we recheck the stamp. Those that
        // verified the same digest can already use the decoded frame.
        let frame = try self.frame ?? EngineFrame.forExport(data, edits: photo.edits, imaging: imaging).0
        self.frame = frame
        defer {
            let bytes = UInt64(frame.width * frame.height * 6 + (saved?.data.count ?? 0))
            PhotoBudget.detail(from: retained, to: bytes)
            retained = bytes
        }
        if let scoped {
            try scoped.require(photo.url)
            saved = (scoped.stamp, data)
        } else if let stamp, try await FileStamp.read(photo.url) == stamp {
            saved = (stamp, data)
        }
        return (data, frame)
    }
}

extension Imaging {
    // Set the journal's snapshot before yielding the main actor to Grid.
    // Folder access and rendering stay off the main actor.
    @MainActor package func export(_ batch: DeliveryBatch, journal: Project.Journal? = nil,
                                   progress: @MainActor @Sendable (Int, [Photo.ID], DeliveryReport) async -> Void = { _, _, _ in }) async throws -> [DeliveryReport] {
        journal?.beginExport(batch.originals)
        return try await exportFiles(batch, journal: journal, progress: progress)
    }

    // Each Imaging actor serialises its own decoder. Submit one more item
    // only when that actor has released the previous render.
    private nonisolated func exportFiles(_ batch: DeliveryBatch, journal: Project.Journal?,
                                         progress: @MainActor @Sendable (Int, [Photo.ID], DeliveryReport) async -> Void) async throws -> [DeliveryReport] {
        let options = batch.options
        if options.format != .raw {
            // The visible frame owns its texture. Return the drag's working
            // picture before reserving the full-size export.
            await releasePaintedFit()
            if memory < 16 << 30 { await releaseNativeSamples() }
        }
        let parent = batch.parent.reconnected(at: batch.location)
        let hold = parent.hold()
        defer { try? hold?.close() }
        try? Self.clearPartials(in: batch.location.folder, directory: parent.fileDescriptor)
        // Leave only the files that may need another drive until last.
        // Keep the numbering and reports in the photographer's order.
        var order = Array(batch.plans.indices)
        let deferred = batch.originals?.deferred ?? [:]
        @Sendable func waits(_ file: Delivery.Output) -> Bool {
            file.replacing != nil || deferred[OriginalFiles.fold(file.name)] != nil
        }
        if !deferred.isEmpty {
            order.sort { !batch.plans[$0].outputs.contains(where: waits) && batch.plans[$1].outputs.contains(where: waits) }
        }
        let workers = batch.workers(in: order, memory: memory)
        return try await withThrowingTaskGroup(of: (Int, Imaging, DeliveryReport).self) { group in
            var results = batch.plans.map(DeliveryReport.init)
            var queue = JobQueue(count: batch.count, workers: workers)
            var nextOriginal: ExportOriginal?
            func submit(_ worker: Imaging) {
                guard let slot = queue.next() else { return }
                let i = order[slot]
                let original: ExportOriginal?
                if slot + 1 < batch.count, let photo = batch.plans[i].copySource, let next = batch.plans[order[slot + 1]].copySource,
                   photo.url == next.url, photo.digest == next.digest, photo.edits.cameraNoise == next.edits.cameraNoise {
                    if nextOriginal == nil { nextOriginal = ExportOriginal() }
                    original = nextOriginal
                } else {
                    original = nextOriginal
                    nextOriginal = nil
                }
                group.addTask(priority: .utility) {
                    var item = batch.plans[i]
                    if !deferred.isEmpty { item.outputs.sort { !waits($0) && waits($1) } }
                    let result = try await worker.deliver(item, location: batch.location, parent: parent, options: options,
                                                          originals: batch.originals, journal: journal, original: original)
                    return (i, worker, result)
                }
            }
            // Leave the viewer's actor free for navigation and Develop.
            let render = workers == 2 ? ExportRender() : nil
            for _ in 0..<min(workers, batch.count) {
                submit(Imaging(sharingContextWith: self, guide: await activeGuide, render: render))
            }
            while let (index, worker, report) = try await group.next() {
                results[index] = report
                queue.finish(written: report.written.count, skipped: report.skipped.count, failed: report.missing.count)
                await progress(queue.progress.completed, batch.plans[index].photoIDs, report)
                submit(worker)
            }
            // The queue issues consecutive slots. After the workers drain,
            // only this tail was never started.
            for i in order.dropFirst(queue.progress.completed) {
                for output in batch.plans[i].outputs {
                    if let skip = output.skip { results[i].skip(output, skip) }
                    else { results[i].missing.append(.init(output: output, reason: nil)) }
                }
            }
            return results
        }
    }
}
