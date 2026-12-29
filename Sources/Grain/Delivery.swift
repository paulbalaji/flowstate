import CoreImage
import CryptoKit
import Foundation
import GrainZig
import ImageIO

package enum ExportConflict: String, CaseIterable, Codable, Sendable {
    case skip = "Skip", number = "Add a number", replace = "Replace after asking"

    package static let skipped = "Already exported. To keep both, choose Number in Export."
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
        var replacing: (@Sendable (URL, FileStamp, FileHandle, String, DestinationDirectory, Catalogue.Journal?) async throws -> (stamp: FileStamp, previous: PreviousFile))?
        var replacesEdits = false
        var skip: String?
        var problem: String?
        var numberedFrom: String?
    }
    fileprivate enum Kind { case jpeg, tiff, original }

    // Only consecutive rendered copies can borrow the same verified RAW.
    // A brush must bind to the unfiltered original before colour noise reduction.
    // Never keep it around while a replacement waits on the Trash.
    fileprivate var copySource: Photo? {
        guard outputs.count == 1, let output = outputs.first, output.kind != .original,
              output.replacing == nil, output.skip == nil, output.problem == nil, output.source.isRaw,
              output.source.edits.masks?.book == nil else { return nil }
        return output.source
    }

    package var didPublish: (@Sendable (Int32) throws -> Void)?
    fileprivate var outputs = [Output]()
    fileprivate var missingRaw: String?
    fileprivate var members = [Photo.ID]()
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

// Use the same comparison for planning and for the live catalogue at publication.
struct OriginalFiles: Sendable {
    let folder: URL
    private var folders = [PathKey: Folder]()
    private var grouped = [PathKey: [String]]()
    private(set) var names = Set<String>()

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
            func unavailable() throws {
                if replacing {
                    throw Failure("Cannot replace files because the photos in “\((path as NSString).lastPathComponent)” could not be checked.")
                }
            }
            guard found, let directory = opendir(path) else { try unavailable(); return }
            defer { closedir(directory) }
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { try unavailable(); return }
                    break
                }
                let type = entry.pointee.d_type
                guard type == DT_LNK || type == DT_UNKNOWN else { continue }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }
                if type == DT_UNKNOWN {
                    guard fstatat(dirfd(directory), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { try unavailable(); return }
                    guard info.st_mode & S_IFMT == S_IFLNK else { continue }
                }
                links.insert(fold(name))
            }
            stamp = current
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
        result.folders = folders.filter { result.grouped[$0.key] != nil }
        return try await result.inspected(result.grouped.keys.filter { result.folders[$0] == nil }, replacing: replacing)
    }

    // The catalogue can stay unchanged while a directory or a file in it
    // becomes a link. Check directories off the workspace actor before Replace.
    @concurrent func refreshed() async throws -> OriginalFiles {
        let changed = folders.compactMap { $0.value.unchanged($0.key.value) ? nil : $0.key }
        if changed.isEmpty { return self }
        return try await inspected(changed, replacing: true)
    }

    private func inspected(_ paths: [PathKey], replacing: Bool) async throws -> OriginalFiles {
        var result = self
        if !paths.isEmpty {
            var info = stat()
            guard stat(folder.path, &info) == 0 else { throw Failure("Cannot check the export folder.") }
            let identity = FileStamp.Identity(device: info.st_dev, inode: info.st_ino)
            try await withThrowingTaskGroup(of: (PathKey, Folder).self) { group in
                for (index, key) in paths.enumerated() {
                    try Task.checkCancellation()
                    if index >= 4, let (path, checked) = try await group.next() { result.folders[path] = checked }
                    group.addTask { (key, try Folder(key.value, destination: folder, identity: identity, replacing: replacing)) }
                }
                for try await (path, checked) in group { result.folders[path] = checked }
            }
        }
        result.names = []
        for (parent, names) in grouped {
            guard let checked = result.folders[parent] else { throw CancellationError() }
            if checked.destination { result.names.formUnion(names.map(Self.fold)) }
            if !checked.links.isEmpty {
                for name in names where checked.links.contains(Self.fold(name)) {
                    let target = URL(fileURLWithPath: parent.value + "/" + name, isDirectory: false).resolvingSymlinksInPath()
                    if Self.fold(target.deletingLastPathComponent().path) == Self.fold(folder.path) {
                        result.names.insert(Self.fold(target.lastPathComponent))
                    }
                }
            }
        }
        return result
    }
}

// XMP sidecars stay in place. A DNG can carry edits inside the file being replaced.
private func hasDevelopEdits(_ url: URL) -> Bool {
    guard url.pathExtension.lowercased() == "dng", let data = try? Data(contentsOf: url) else { return false }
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
                     parent: DestinationDirectory, reserved: Set<String>, originals: OriginalFiles, journal: Catalogue.Journal?, trash: (URL) throws -> Void) async throws -> (FileStamp, Delivery.PreviousFile) {
    let directory = parent.fileDescriptor
    let stem = url.deletingPathExtension().lastPathComponent
    var number = 2
    let previous = try FolderDiscovery.openLocal(url)
    defer { try? previous.close() }
    var prior = confirmed
    func checkConfirmed(requireDigest: Bool = false) async throws {
        let protected: Bool
        if let journal { protected = try await journal.isOriginal(url, replacing: true) }
        else { protected = try await originals.refreshed().names.contains(OriginalFiles.fold(url.lastPathComponent)) }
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
    package fileprivate(set) var renderedFile: RenderedFile?
    package fileprivate(set) var written = [URL]()
    package fileprivate(set) var replaced = [URL: String]()
    package fileprivate(set) var retainedPrevious = false
    package fileprivate(set) var skipped = [String]()
    package fileprivate(set) var warnings = [String]()
    package struct Missing: Sendable {
        fileprivate let output: Delivery.Output
        package let reason: String? // nil when the batch stopped before publication
        package var source: Photo { output.source }
        package var filename: String { output.name }
    }

    package fileprivate(set) var missing = [Missing]()
    package var failed: [String] {
        missing.compactMap { item in item.reason.map { "\(item.filename) · \($0)" } }
    }

    fileprivate mutating func finish(_ data: inout Data, picture: Data?, at url: URL, output: Delivery.Output, options: ExportOptions,
                                        parent: DestinationDirectory, release: inout PhotoBudget.Turn?,
                                        didPublish: (@Sendable (Int32) throws -> Void)?, journal: Catalogue.Journal?) async throws {
        guard !data.isEmpty else { throw Failure("The exported file is empty.") }
        var digest = SHA256.hash(data: data)
        var expected = PreviewKey.hex(digest)
        var correcting = false
        if output.kind == .original {
            guard output.source.matchesAcceptedBytes(data, hash: expected) else { throw Failure.changedOriginal }
            Imaging.recordBaseline(output.source, data)
            // Locate may have reconnected a previously corrected copy. Reset
            // then needs a write too, but repeating the same correction doesn’t.
            if let time = Photo.rawCapture(data) {
                correcting = output.source.hasRawClock && time != output.source.displayCapture
            } else {
                correcting = output.source.correctedCapture != nil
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
        let corrected: Bool
        if correcting, let copy = try? output.source.writeCorrectedRAW(in: file, original: data) {
            // The journal and replacement checks must describe the published bytes.
            digest = SHA256.hash(data: copy)
            expected = PreviewKey.hex(digest)
            corrected = true
        } else {
            try Task.checkCancellation()
            if correcting {
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
            }
            try file.write(contentsOf: data)
            try Imaging.flush(fd)
            try file.seek(toOffset: 0)
            guard try Imaging.digest(file) == expected else { throw Failure("File changed during export.") }
            corrected = false
        }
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
            if output.replacing == nil, try await journal?.isOriginal(url) == true { throw Failure("Original photo protected.") }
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
                warnings.append("\(url.lastPathComponent) · File exported, but its record could not be saved. \(error.localizedDescription)")
            }
        }
        if case .kept = previous { retainedPrevious = true }
        replaced[url] = previous?.note
        if output.kind != .original { renderedFile = RenderedFile(url, stamp: published, digest: expected) }
        if correcting && !corrected { warnings.append("\(output.name) couldn’t take the corrected time. Exported an unchanged copy.") }
        written.append(url)
    }
}

extension Photo {
    package var isRaw: Bool { Imaging.raw.contains(url.pathExtension.lowercased()) }
    // Saved settings can be dormant on this photo. Only rendering changes affect pairing.
    var hasDeliveryEdits: Bool {
        let finish = edits.finishing ?? FinishingEdits()
        return modifiedGroups.contains { group in
            switch group {
            case .parametricCurve: edits.curves?.hasParametricAdjustments == true
            case .grading: edits.colour?.hasGrading == true
            case .sharpening: finish.sharpen > 0
            case .luminanceNoise: finish.luminance > 0
            case .colorNoise: finish.chroma > 0
            case .lensVignette: finish.lensAmount != 0
            case .vignette: finish.amount != 0
            case .glow: edits.glow?.active == true
            case .grain: finish.grain > 0
            case .crop: hasDeliveryCrop
            case .whiteBalance: isRaw ? edits.white != nil || pendingBalance : edits.warmth != 0 || (edits.tint ?? 0) != 0
            case .grayMixer: edits.profile.isMonochrome
            default: true
            }
        }
    }

    private var hasDeliveryCrop: Bool {
        if edits.turns % 4 != 0 { return true }
        if let framing = edits.framing {
            return framing.angle != 0 || framing.rect != [0, 0, 1, 1]
        }
        guard let ratio = edits.crop.ratio else { return false }
        // RAW decoder extents can differ from the catalogue's pixel dimensions.
        guard isJPEG else { return true }
        func trims(_ w: Int, _ h: Int) -> Bool {
            var extent = sg_render_rect(x: 0, y: 0, width: Double(w), height: Double(h))
            var crop = sg_render_rect()
            return sg_render_crop(&extent, ratio, edits.centerX, edits.centerY, &crop) != 0 ||
                crop.width != extent.width || crop.height != extent.height
        }
        // Ingest stores sensor dimensions. Only consult EXIF if orientation matters.
        let upright = trims(width, height), sideways = trims(height, width)
        guard upright != sideways else { return upright }
        guard let orientation = exifOrientation ?? orientationRead ?? originalOrientation else { return true }
        return (5...8).contains(orientation) ? sideways : upright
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

extension ExportOptions {
    private struct Output: Decodable {
        let source: Int
        let jpeg, raw: Int?
        let name: String
    }

    package struct Example: Sendable {
        package let format: ExportFormat
        package let count: Int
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
        return Example(format: format, count: totals.files, groups: totals.groups, files: files)
    }

    private func validPrefix() throws -> String {
        let prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.contains("/"), !prefix.contains(":"), !prefix.utf8.contains(0) else {
            throw Failure("Choose a prefix without path separators.")
        }
        return prefix.catalogueText
    }

    package func plan(_ selection: [Photo]) throws -> [Delivery] {
        try plan(selection, example: nil)
    }

    private func plan(_ selection: [Photo], example: UnsafeMutablePointer<sg_delivery_counts>?) throws -> [Delivery] {
        let prefix = try validPrefix()
        var fields = Fields()
        let inputs = selection.map { photo in
            let root = photo.url.deletingPathExtension()
            let stem = root.lastPathComponent
            // Only the camera originals form a pair. Each virtual copy is a separate edit.
            let family = photo.virtualCopy == nil ? root.path : photo.catalogueKey
            return sg_delivery_source(id: fields.raw(photo.catalogueKey), family: fields.raw(family),
                                      camera: fields.put(photo.camera), capture: fields.put(photo.capture),
                                      stem: fields.raw(stem), folded: fields.put(stem.lowercased()),
                                      raw: photo.isRaw, jpeg: photo.isJPEG)
        }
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
                var jpeg = selection[slot]
                if example == nil, slot != plan.raw, let raw, raw.hasDeliveryEdits, !jpeg.hasDeliveryEdits { jpeg = raw }
                item.outputs.append(.init(source: jpeg, name: plan.name + ".jpg", kind: .jpeg))
            }
            if format == .tiff {
                item.outputs.append(.init(source: raw ?? source, name: plan.name + ".tif", kind: .tiff))
            }
            if format.includesOriginal {
                if let raw {
                    item.outputs.append(.init(source: raw, name: plan.name + "." + raw.url.pathExtension, kind: .original))
                } else { item.missingRaw = source.name }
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

    // Remember the destination and choices, never a selection or an authorisation to replace files.
    package struct Previous: Codable, Sendable {
        fileprivate let location: WriteLocation
        package var options: ExportOptions

        package var folder: URL { location.folder }

        @concurrent package func availableFolder() async -> URL? {
            let folder = URL(fileURLWithPath: location.folder.path, isDirectory: true)
            guard !location.disconnected, folder.resolvingSymlinksInPath().path == folder.path,
                  (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            return folder
        }
    }

    package var previous: Previous { Previous(location: location, options: options) }

    // Keep exact names, chosen pair members and the confirmed file stamps.
    // Replanning a shorter selection could renumber it over a successful file.
    package func retry(_ reports: [DeliveryReport]) -> DeliveryBatch? {
        let remaining = reports.compactMap { report -> Delivery? in
            guard !report.missing.isEmpty else { return nil }
            return Delivery(outputs: report.missing.map { item in
                var output = item.output
                // A failed destination check never authorised a replacement.
                output.problem = nil
                return output
            })
        }
        return remaining.isEmpty ? nil : DeliveryBatch(plans: remaining, location: location, parent: parent, options: options)
    }

    /// The same files, drawn with the edits their photos have now.
    package func updating(_ current: (Photo) -> Photo) -> DeliveryBatch {
        var batch = self
        for plan in batch.plans.indices {
            for output in batch.plans[plan].outputs.indices {
                batch.plans[plan].outputs[output].source = current(plans[plan].outputs[output].source)
            }
        }
        return batch
    }

    /// The same names, pairs and conflicts as the job, without publishing anything.
    package var names: [Photo.ID: String] {
        var names = [Photo.ID: String]()
        for plan in plans {
            let label = plan.filenames.joined(separator: " + ")
            for id in plan.members.isEmpty ? plan.photoIDs : plan.members { names[id] = label }
        }
        return names
    }

    /// JPEG + RAW pairs can draw from the edits of either photo.
    package var paired: [Photo.ID: Photo] {
        var pairs = [Photo.ID: Photo]()
        for plan in plans where plan.members.count > 1 {
            guard let source = plan.outputs.first?.source else { continue }
            for id in plan.members where id != source.id { pairs[id] = source }
        }
        return pairs
    }

    package var pictures: [Photo] { plans.compactMap { $0.outputs.first?.source } }

    package var warning: String? {
        for plan in plans {
            if let missing = plan.missingRaw { return missing + " · No RAW selected." }
            for file in plan.outputs {
                if let problem = file.problem ?? file.skip { return file.name + " · " + problem }
                if let from = file.numberedFrom { return from + " exists. Saving as " + file.name + "." }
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
        // Stop after a confirmed replacement before touching the next file.
        guard replacements.isEmpty else { return 1 }
        // Resizing happens after Develop. Account for full originals.
        let largest = plans.flatMap(\.outputs).map { Double($0.source.width) * Double($0.source.height) }.max() ?? 0
        return min(count, PhotoBudget.exportWorkers(largest, memory: memory))
    }
}

private func numbered(_ stem: String, _ number: Int) throws -> String {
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

    func search(_ dates: Set<String>, known: [String: [Photo]], memory: UInt64) async throws -> String? {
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
            while let result = try await group.next() {
                try Task.checkCancellation()
                if let result { group.cancelAll(); return result }
                if let date = remaining.next() { enqueue(date) }
            }
            return nil
        }
    }
}

// Every path that could own the same DNG picture must still be intact.
// A metadata rewrite can change both its length and its full checksum.
private struct ProjectOriginals {
    var exact = [String: [Photo]]()
    var pictures = [String: [Photo]]()
    var rewrites = [String: [Photo]]()

    init(_ photos: [Photo]) {
        for photo in photos {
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
    // A receipt and a filename only decide which date to try next. Nil
    // means the picture matches but the date cannot be verified. Protect it.
    func replacement(_ url: URL, source: Photo, project: ProjectOriginals,
                     journal: Catalogue.Journal?, memory: UInt64) async throws -> (String, [Photo]?) {
        guard let candidates = project.rewrites[url.pathExtension.uppercased()], size <= Imaging.originalLimit else {
            let hash = try verifiedDigest(url)
            return (hash, project.owners(hash))
        }
        let turn = await PhotoBudget.start(.export, bytes: UInt64(size), memory: memory)
        let clock: Photo.RawClock, hash: String, dates: Set<String>
        do {
            defer { turn() }
            try Task.checkCancellation()
            var file = try await turn.hold {
                try await PhotoBudget.reading(url) { try originalFile(url) }
            }
            hash = file.hash
            if project.exact[hash] != nil { return (hash, project.owners(hash)) }
            let first = file.match(source)
            if first == .uncertain { return (hash, nil) }
            if first.verified { return (hash, project.owners(source.digest)) }
            if let receipt = await journal?.exportSource(hash), let owner = project.exact[receipt]?.first {
                let match = file.match(owner)
                if match == .uncertain { return (hash, nil) }
                if match.verified { return (hash, project.owners(receipt)) }
            }
            // The DNG picture check already includes the sensor data and
            // ignores clock edits. Only unrecognised layouts need more dates.
            let picture = file.picture
            if let picture, let owners = project.pictures[picture], let owner = owners.first {
                return (hash, file.match(owner).verified ? owners : nil)
            }
            guard let fields = file.clock else { return (hash, []) }
            clock = fields
            let remaining = picture == nil ? candidates : candidates.filter { $0.dngDigest == nil }
            for photo in remaining where photo.name.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame {
                try Task.checkCancellation()
                if file.match(photo).verified { return (hash, project.owners(photo.digest)) }
            }
            dates = try clock.possibleDates(remaining, at: url, excluding: Set(file.restored.keys))
        }
        // Release the reader's place before asking for workers. Under
        // pressure the budget can have just one place for the whole batch.
        let match = try await clock.search(dates, known: project.exact, memory: memory)
        return (hash, match.map(project.owners) ?? [])
    }
}

extension Imaging {
    @concurrent package nonisolated func prepareExport(_ selection: [Photo], catalogue: [Photo],
                               repeating previous: DeliveryBatch.Previous, journal: Catalogue.Journal? = nil) async throws -> DeliveryBatch? {
        guard let folder = await previous.availableFolder() else { return nil }
        return try await prepareExport(selection, catalogue: catalogue, folder: folder, options: previous.options, journal: journal)
    }

    // Snapshot existing files before the single confirmation. Never extend
    // permission to another file which appears while a batch is running.
    @concurrent package nonisolated func prepareExport(_ selection: [Photo], catalogue: [Photo], folder: URL, options: ExportOptions,
                               journal: Catalogue.Journal? = nil,
                               trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) async throws -> DeliveryBatch {
        let folder = folder.standardizedFileURL.resolvingSymlinksInPath()
        let parent = try DestinationDirectory(folder, ejectable: true)
        let location = WriteLocation(folder)
        var plans = try options.plan(selection)
        let replaces = options.conflict == .replace
        let originals = try await OriginalFiles(in: folder).checking(catalogue.map(\.url.path) + selection.map(\.url.path), replacing: replaces)
        let project = ProjectOriginals(replaces ? catalogue + selection : [])
        var reserved = originals.names.union(plans.flatMap(\.filenames).map(OriginalFiles.fold))
        for i in plans.indices {
            try Task.checkCancellation()
            let outputs = plans[i].outputs
            guard let first = outputs.first else { continue }
            let stem = (first.name as NSString).deletingPathExtension
            var suffix = 1
            // Keep both halves of a RAW + JPEG pair together when numbering.
            retry: while true {
                let base = suffix == 1 ? stem : try numbered(stem, suffix)
                var resolved = [Delivery.Output]()
                for var output in outputs {
                    let name = base + "." + (output.name as NSString).pathExtension
                    let url = folder.appending(path: name, directoryHint: .notDirectory)
                    var info = stat()
                    let exists = lstat(url.path, &info) == 0
                    let code = errno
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
                    case SG_NUMBER: suffix += 1; continue retry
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
                        // Even a precise time can be rounded later. Capture the
                        // baseline now, before the user confirms replacement.
                        guard let (digest, owners) = try? await stamp.replacement(url, source: output.source, project: project,
                                                                                 journal: journal, memory: memory) else {
                            try Task.checkCancellation()
                            output.problem = "Cannot verify the previous file."
                            resolved.append(output)
                            continue
                        }
                        // The project's path can be out of date. The matching file is
                        // only a copy while every original is still in place.
                        var copy = owners != nil
                        var checked = Set<URL>()
                        for original in owners ?? [] where copy && checked.insert(original.url).inserted {
                            let same = output.kind == .original && output.source.url == original.url && output.source.digest == original.digest
                            copy = try await stamp.isCopy(of: original, redelivering: same)
                        }
                        if !copy {
                            output.skip = "Original photo protected."
                            resolved.append(output)
                            continue
                        }
                        output.replacesEdits = hasDevelopEdits(url)
                        output.replacing = { [reserved] temporary, finished, file, expected, parent, journal in
                            try await replace(url, confirmed: stamp, previousDigest: digest, with: temporary,
                                        stamp: finished, file: file, digest: expected, parent: parent, reserved: reserved, originals: originals, journal: journal, trash: trash)
                        }
                    default: break
                    }
                    resolved.append(output)
                }
                plans[i].outputs = resolved
                if suffix > 1 { for output in resolved { reserved.insert(OriginalFiles.fold(output.name)) } }
                break
            }
        }
        return DeliveryBatch(plans: plans, location: location, parent: parent, originals: originals, options: options)
    }

    package func deliver(_ item: Delivery, folder: URL, options: ExportOptions,
                         journal: Catalogue.Journal? = nil) async throws -> DeliveryReport {
        try Task.checkCancellation()
        let parent = try DestinationDirectory(folder)
        return try await deliver(item, location: WriteLocation(folder), parent: parent, options: options, journal: journal)
    }

    private func deliver(_ item: Delivery, location: WriteLocation, parent: DestinationDirectory, options: ExportOptions,
                         journal: Catalogue.Journal?, original: ExportOriginal? = nil) async throws -> DeliveryReport {
        var report = DeliveryReport()
        if let name = item.missingRaw { report.skipped.append("\(name) · No RAW selected.") }
        for output in item.outputs {
            let destination = location.folder.appending(path: output.name)
            if let problem = output.problem {
                report.missing.append(.init(output: output, reason: problem))
                continue
            }
            if let skip = output.skip {
                report.skipped.append("\(output.name) · \(skip)")
                continue
            }
            let turn = await startPhoto(output.source, .export, bytesPerPixel: Int(Self.bytesPerPixel))
            var release: PhotoBudget.Turn? = turn
            defer { release?() }
            await journal?.started(output.name)
            do {
                try Task.checkCancellation()
                guard !location.disconnected else { throw POSIXError(.ENODEV) }
                try parent.checkDirectory(location.folder, during: "export")
                if output.replacing == nil, FileManager.default.fileExists(atPath: destination.path) {
                    report.skipped.append("\(output.name) · \(ExportConflict.skipped)")
                    await journal?.finished(output.name)
                    continue
                }
                var (data, picture) = try await turn.hold { try await render(output, options: options, original: original) }
                guard !location.disconnected else { throw POSIXError(.ENODEV) }
                try await report.finish(&data, picture: picture, at: destination, output: output, options: options,
                                        parent: parent, release: &release, didPublish: item.didPublish, journal: journal)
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
        return try await exportPicture(photo, options: options, includeCredit: nil).image
    }

    private func exportPicture(_ photo: Photo, options: ExportOptions, includeCredit: Bool?,
                               shared: (Data, EngineFrame)? = nil) async throws -> (image: CGImage, metadata: [CFString: Any]) {
        guard let working = Self.proPhotoSpace() else { throw Failure("Cannot read the image.") }
        do {
            let source: CGImage, metadata: [CFString: Any]
            if let (data, frame) = shared {
                let image = try frame.repaired(photo.edits.repairs).image(photo.edits, edge: options.longEdge, geometryOnly: false)
                source = try context.convert(image, format: .RGBA16, space: working)
                metadata = photo.deliveryProperties(includeCredit: options.includeCredit, raw: data)
            } else {
                (source, metadata) = try await exportFrame(photo, edge: options.longEdge, format: .RGBA16,
                                                     outputSpace: working, includeCredit: includeCredit)
            }
            return (try Self.exportRGB(source, tiff: options.format == .tiff ? options.space : nil), metadata)
        }
    }

    private func render(_ output: Delivery.Output, options: ExportOptions, original: ExportOriginal?) async throws -> (Data, Data?) {
        let photo = output.source
        if output.kind == .original {
            return (try await PhotoBudget.reading(photo.url) {
                try Imaging.readCameraFile(photo.url.resolvingSymlinksInPath(), limit: Int.max)
            }, nil)
        }
        let shared = try await original?.open(photo, imaging: self)
        let (image, metadata) = try await exportPicture(photo, options: options, includeCredit: options.includeCredit, shared: shared)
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

// One decode for a run of copies. Colour noise is already applied to this
// frame. Each copy still applies its own repairs, other edits and credit.
private actor ExportOriginal {
    private var frame: EngineFrame?
    private var saved: (stamp: FileStamp, data: Data)?

    func open(_ photo: Photo, imaging: Imaging) async throws -> (Data, EngineFrame) {
        try Task.checkCancellation()
        if let reason = photo.edits.masks?.brushFailure { throw Failure(reason) }
        let stamp = try await FileStamp.read(photo.url)
        if let saved, let frame, saved.stamp == stamp, !saved.stamp.coarseTimes {
            return (saved.data, frame)
        }
        let data = try await Imaging.verifiedOriginal(photo)
        // Other copies can enter while we recheck the stamp. Those that
        // verified the same digest can already use the decoded frame.
        let frame = try self.frame ?? EngineFrame.forExport(data, edits: photo.edits, imaging: imaging).0
        self.frame = frame
        if let stamp, try await FileStamp.read(photo.url) == stamp { saved = (stamp, data) }
        return (data, frame)
    }
}

extension Imaging {
    // Each Imaging actor serialises its own decoder. Submit one more item
    // only when that actor has released the previous render.
    package nonisolated func export(_ batch: DeliveryBatch, journal: Catalogue.Journal? = nil,
                                    progress: @MainActor @Sendable (Int, [Photo.ID], Set<Photo.ID>) async -> Void = { _, _, _ in }) async throws -> [DeliveryReport] {
        await journal?.beginExport(batch.originals)
        let options = batch.options
        if memory < 16 << 30, options.format != .raw {
            await releaseNativeSamples()
        }
        let workers = batch.workers(memory: memory)
        let parent = batch.parent.reconnected(at: batch.location)
        let hold = parent.hold()
        defer { try? hold?.close() }
        try? Self.clearPartials(in: batch.location.folder, directory: parent.fileDescriptor)
        return try await withThrowingTaskGroup(of: (Int, Imaging, DeliveryReport).self) { group in
            var results = [DeliveryReport](repeating: DeliveryReport(), count: batch.count)
            var queue = JobQueue(count: batch.count, workers: workers)
            var nextOriginal: ExportOriginal?
            func submit(_ worker: Imaging) {
                guard let i = queue.next() else { return }
                let original: ExportOriginal?
                if i + 1 < batch.count, let photo = batch.plans[i].copySource, let next = batch.plans[i + 1].copySource,
                   photo.url == next.url, photo.digest == next.digest, photo.edits.rawColour == next.edits.rawColour {
                    if nextOriginal == nil { nextOriginal = ExportOriginal() }
                    original = nextOriginal
                } else {
                    original = nextOriginal
                    nextOriginal = nil
                }
                group.addTask(priority: .utility) {
                    let result = try await worker.deliver(batch.plans[i], location: batch.location, parent: parent,
                                                          options: options, journal: journal, original: original)
                    return (i, worker, result)
                }
            }
            // Leave the viewer's actor free for navigation and Develop.
            for _ in 0..<min(workers, batch.count) { submit(Imaging(sharingContextWith: self)) }
            while let (index, worker, report) = try await group.next() {
                results[index] = report
                queue.finish(written: report.written.count, skipped: report.skipped.count, failed: report.missing.count)
                await progress(queue.progress.completed, batch.plans[index].photoIDs, Set(report.missing.map(\.source.id)))
                submit(worker)
            }
            // The queue issues consecutive slots. After the workers drain,
            // only this tail was never started.
            for i in queue.progress.completed..<batch.count {
                let item = batch.plans[i]
                if let name = item.missingRaw { results[i].skipped.append("\(name) · No RAW selected.") }
                for output in item.outputs {
                    if let skip = output.skip { results[i].skipped.append("\(output.name) · \(skip)") }
                    else { results[i].missing.append(.init(output: output, reason: nil)) }
                }
            }
            return results
        }
    }
}
