import CoreImage
import CryptoKit
import Darwin
import GrainZig
import ImageIO
import Vision

extension Photo {
    // Older imports recorded false for every NEF without inspecting its metadata.
    // An offline ZR with that placeholder must retain its existing lens setting.
    var unresolvedWarp: Bool {
        if format == "DNG" { return requiresLensWarp == nil }
        guard format == "NEF", requiresLensWarp != true, nefWarpChecked != true else { return false }
        let model = camera.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return model.isEmpty || model == "NIKON ZR"
    }

    package mutating func resolveLensWarp() {
        guard requiresLensWarp == nil || unresolvedWarp else { return }
        requiresLensWarp = Imaging.requiredLensWarp(url, expected: digest)
        if format == "NEF", requiresLensWarp != nil { nefWarpChecked = true }
    }
}

extension Imaging {
    package static let extensions = raw + ["jpg", "jpeg", "heic", "png", "tif", "tiff"]

    package func files(in roots: [URL]) throws -> [URL] {
        var paths = Set<URL>()
        let manager = FileManager.default
        func insert(_ url: URL) {
            if Self.extensions.contains(url.pathExtension.lowercased()) {
                paths.insert(url.standardizedFileURL.resolvingSymlinksInPath())
            }
        }
        for root in roots {
            if try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                var failed: Error?
                guard let entries = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                       options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                       errorHandler: { _, error in failed = error; return false }) else {
                    throw Failure("Could not read \(root.lastPathComponent).")
                }
                for case let file as URL in entries {
                    try Task.checkCancellation()
                    if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { insert(file) }
                }
                if let failed { throw failed }
            } else { insert(root) }
        }
        return paths.sorted { $0.path < $1.path }
    }

    static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try digest(handle)
    }

    static func digest(_ handle: FileHandle) throws -> String {
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Publish only complete files. A concurrent writer can win the name even
    // after the export plan has checked it, so never replace the destination.
    static func publish(to destination: URL, write: (URL) throws -> Void) throws {
        try Task.checkCancellation()
        let temporary = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try write(temporary)
        try Task.checkCancellation()
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == ENOTSUP {
                throw Failure("This drive cannot protect existing files from being replaced. Choose another destination.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    package static func flush(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        // Some drives only support fsync. Never mask a write error with a retry.
        if [EINVAL, ENOTSUP, ENOTTY, ENOSYS].contains(errno), fsync(fd) == 0 { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    package static func copyVerified(_ source: URL, to destination: URL, expected: String,
                                     flush: (Int32) throws -> Void = Imaging.flush,
                                     copy: (URL, URL) throws -> Void = FileManager.default.copyItem(at:to:)) throws {
        let directory = open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        try publish(to: destination) { temporary in
            guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Failure("Expected a regular file.")
            }
            try copy(source, temporary)
            let file = try FileHandle(forReadingFrom: temporary)
            defer { try? file.close() }
            guard try digest(file) == expected else { throw Failure("Source changed. Copy discarded.") }
            try flush(file.fileDescriptor)
        }
        try flush(directory)
    }

    // Grid requests and background Add share this actor. A visible photo can
    // jump the queue without another read or a second catalogue entry.
    package func reference(_ photo: Photo) throws -> Photo {
        guard let pending = photo.pending else { return photo }
        if let result = additions[photo.digest] {
            guard try FileStamp(photo.url) == pending.stamp else { throw Failure("The original changed during import.") }
            return try result.get()
        }
        try Task.checkCancellation()
        let result = Result<Photo, Error> {
            try autoreleasepool {
                guard pending.stamp.size <= memory / 4 else { throw Failure("The original is too large to open on this Mac.") }
                let handle = try FolderDiscovery.openLocal(photo.url)
                defer { try? handle.close() }
                let bytes = try handle.readToEnd() ?? Data()
                guard bytes.count == pending.stamp.size, try FileStamp(photo.url) == pending.stamp else {
                    throw Failure("The original changed during import.")
                }
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                let details = try readSource(photo.url, digest: hash, photographer: pending.credit, bytes: bytes)
                guard try FileStamp(photo.url) == pending.stamp else { throw Failure("The original changed during import.") }
                return details
            }
        }
        if !Task.isCancelled { additions[photo.digest] = result }
        return try result.get()
    }

    package func finishAdding() { additions.removeAll() }

    package func ingest(_ input: URL, copyTo folder: URL? = nil, photographer: String = "") throws -> Photo {
        let hash = try Self.digest(input)
        let url = folder?.appending(path: input.lastPathComponent) ?? input
        if folder != nil { try Self.copyVerified(input, to: url, expected: hash) }
        return try read(url, digest: hash, photographer: photographer)
    }

    func read(_ input: URL, digest: String, photographer: String) throws -> Photo {
        // A batch may reuse the same executor thread for many files. Drain ImageIO
        // and Vision's temporary objects before starting the next original.
        try autoreleasepool {
            try readSource(input, digest: digest, photographer: photographer)
        }
    }

    private func readSource(_ input: URL, digest: String, photographer: String, bytes: Data? = nil) throws -> Photo {
        try Task.checkCancellation()
        let imageSource = if let bytes { CGImageSourceCreateWithData(bytes as CFData, nil) }
                          else { CGImageSourceCreateWithURL(input as CFURL, nil) }
        guard let source = imageSource,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw Failure("Invalid or unsupported image.")
        }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let aux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let serialFields = [
            (kCGImagePropertyExifDictionary, kCGImagePropertyExifBodySerialNumber),
            (kCGImagePropertyExifAuxDictionary, kCGImagePropertyExifAuxSerialNumber),
            (kCGImagePropertyDNGDictionary, kCGImagePropertyDNGCameraSerialNumber),
            (kCGImagePropertyMakerCanonDictionary, kCGImagePropertyMakerCanonCameraSerialNumber),
            (kCGImagePropertyMakerNikonDictionary, kCGImagePropertyMakerNikonCameraSerialNumber)
        ]
        var serial: String?
        for (group, field) in serialFields {
            let raw = (properties[group] as? [CFString: Any])?[field]
            if let text = raw as? String ?? (raw as? NSNumber)?.stringValue {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { serial = trimmed; break }
            }
        }
        func positive(_ raw: Any?) -> Double? {
            guard let number = raw as? Double, number.isFinite, number > 0 else { return nil }
            return number
        }
        // EXIF caps PhotographicSensitivity at 65535. The wider tags can retain the actual value.
        func sensitivity(_ raw: Any?) -> Double? {
            guard let value = positive(raw), value != 65_535 else { return nil }
            return value
        }
        let metadata = CameraSettings(
            serial: serial, focalLength: positive(exif[kCGImagePropertyExifFocalLength]),
            aperture: positive(exif[kCGImagePropertyExifFNumber]),
            iso: sensitivity((exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first)
                ?? sensitivity(exif[kCGImagePropertyExifISOSpeed])
                ?? sensitivity(exif[kCGImagePropertyExifRecommendedExposureIndex]),
            shutter: positive(exif[kCGImagePropertyExifExposureTime]))
        var settings = [String]()
        if let mm = metadata.focalLength { settings.append(MetadataField.focalLength.label(.number(mm))) }
        if let f = metadata.aperture { settings.append(MetadataField.aperture.label(.number(f))) }
        if let s = metadata.shutter { settings.append(MetadataField.shutter.label(.number(s))) }
        if let iso = metadata.iso { settings.append("ISO " + MetadataField.iso.label(.number(iso))) }

        let image: CGImage
        if bytes != nil {
            guard let embedded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) else { throw Failure("Cannot open the preview for \(input.lastPathComponent).") }
            image = embedded
        } else {
            image = try render(decode(input, edge: 2048, lens: true), edits: Edits(), edge: 2048)
        }
        let sample = try render(CIImage(cgImage: image), edits: Edits(), edge: 512)
        let tags = Self.classify(sample)
        let camera = tiff[kCGImagePropertyTIFFModel] as? String ?? ""
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? image.width
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? image.height

        let corrections = bytes.flatMap { Self.raw.contains(input.pathExtension.lowercased()) ? LensCorrections.read($0) : nil }
        let correctable = bytes == nil ? Self.supportsLensCorrection(input) : corrections?.adjustable == true
        var photo = Photo(url: input, digest: digest,
                     width: width, height: height,
                     camera: camera,
                     lens: exif[kCGImagePropertyExifLensModel] as? String ?? aux[kCGImagePropertyExifAuxLensModel] as? String ?? "",
                     capture: exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? "",
                     settings: settings.joined(separator: "  ·  "), tags: tags,
                     correctable: correctable)
        photo.exif = metadata
        photo.rendering = Rendering()
        let preview = bytes == nil ? neutralKey(photo, lens: true) : key(photo, "embedded")
        if let file = file(preview) {
            try jpeg(image, quality: 0.94).write(to: file, options: .atomic)
        }
        // Ingest has already verified the original and any destination copy.
        photo.requiresLensWarp = bytes == nil ? Self.requiredLensWarp(input, expected: nil) : corrections?.required ?? false
        if photo.format == "NEF", photo.requiresLensWarp != nil { photo.nefWarpChecked = true }
        let credit = photographer.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (tiff[kCGImagePropertyTIFFArtist] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        photo.photographer = credit.isEmpty ? artist ?? "" : credit
        return photo
    }

    static func classify(_ image: CGImage) -> [String] {
        let request = VNClassifyImageRequest()
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            // A missing Vision model must not block import.
            return []
        }
        return (request.results ?? []).filter { $0.confidence >= 0.35 }.prefix(6)
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
    }

}

// Rebuild the destination index for each import so external changes are visible.
// Size is only a hint. Matching timestamps or camera counters cannot prove identity.
package actor ImportBatch {
    let engine: Imaging
    let destination: URL?
    let photographer: String
    private var unavailable: String?
    private var receipts = [URL: FileStamp]()

    package func recheck() -> [String] {
        receipts.compactMap { url, stamp in
            (try? FileStamp(url)) == stamp ? nil : "\(url.path) · The checked copy changed or disappeared."
        }.sorted()
    }
    var known = [String: String]()
    var candidates = [Int: [URL]]()
    var verified = [String: [(url: URL, stamp: FileStamp)]]()

    package init(engine: Imaging, destination: URL?, photographer: String, library: [Photo]) async throws {
        self.engine = engine
        self.destination = destination
        self.photographer = photographer
        for photo in library {
            known[photo.id] = photo.digest
        }
        if let destination {
            do {
                for url in try await engine.files(in: [destination]) {
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    candidates[size, default: []].append(url)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable = error.localizedDescription }
        }
    }

    package func list(_ urls: [URL]) throws -> [Photo] {
        let credit = photographer.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        var result = [Photo]()
        for url in urls where known[url.path] == nil && seen.insert(url.path).inserted {
            try Task.checkCancellation()
            guard let stamp = try? FileStamp(url), !stamp.placeholder else { continue }
            var photo = Photo(url: url, digest: UUID().uuidString, width: 1, height: 1,
                              camera: "", lens: "", capture: "", settings: "", tags: [], correctable: false)
            photo.pending = Photo.Pending(stamp: stamp, credit: credit)
            photo.photographer = credit
            photo.rendering = Rendering()
            result.append(photo)
        }
        return result
    }

    package struct File: Sendable {
        package let url: URL
        let name: String
        let exact: Bool
        package var sidecar: Bool { url.pathExtension.lowercased() == "xmp" }
    }

    // Scan each immediate directory once. Do not follow sidecar links or
    // silently attach an existing sidecar to an unrelated frame.
    package func plan(_ files: [URL]) throws -> (items: [File], failures: [String]) {
        var fields = Fields()
        let roots = files.map { $0.deletingPathExtension() }
        let inputs = roots.map { root in
            sg_card_file(family: fields.put(root.path), stem: fields.put(root.lastPathComponent.lowercased()))
        }
        var suffixes = [Int](repeating: 0, count: files.count)
        guard sg_card_names(fields.bytes, inputs, inputs.count, &suffixes) else {
            throw Failure("Could not prepare the photo names.")
        }
        var sidecars = [URL: [URL]]()
        var failures = [String]()
        for folder in Set(files.map({ $0.deletingLastPathComponent() })) {
            try Task.checkCancellation()
            do {
                for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                where file.pathExtension.lowercased() == "xmp" {
                    sidecars[file.deletingPathExtension(), default: []].append(file)
                }
            } catch { failures.append("\(folder.path) · Cannot check for sidecars. \(error.localizedDescription)") }
        }
        var items = [File](), companions = [File]()
        let families = Dictionary(grouping: roots, by: { $0 })
        for (i, file) in files.enumerated() {
            let root = roots[i]
            let stem = root.lastPathComponent + (suffixes[i] > 1 ? "-\(suffixes[i])" : "")
            let grouped = families[root]?.count != 1 || sidecars[root] != nil
            items.append(File(url: file, name: stem + "." + file.pathExtension, exact: grouped))
            for sidecar in sidecars.removeValue(forKey: root) ?? [] {
                companions.append(File(url: sidecar, name: stem + "." + sidecar.pathExtension, exact: true))
            }
        }
        return (items + companions, failures)
    }

    package struct Original: Sendable {
        package let source: URL
        let url: URL
        let digest: String
        let stamp: FileStamp
    }

    // Hash the card once for both destinations. A bad drive must not stop
    // the other one, and a second copy never gets its own catalogue entry.
    package func copy(_ file: File, second: ImportBatch?) async throws -> (item: Original?, failures: [String]) {
        guard let stamp = try FileStamp(file.url) else { throw Failure("The original is unavailable.") }
        let digest = try stamp.verifiedDigest(file.url)
        var primary: Original?
        var failures = [String]()
        for drive in [self, second].compactMap({ $0 }) {
            try Task.checkCancellation()
            do {
                let item = try await drive.transfer(file.url, source: stamp, digest: digest, planned: file)
                if drive === self { primary = item }
            } catch is CancellationError { throw CancellationError() }
            catch {
                let path = drive.destination?.path ?? ""
                let label = drive === self ? "Destination" : "Second copy"
                failures.append("\(file.url.path) · \(label) \(path) · \(error.localizedDescription)")
            }
        }
        return (primary, failures)
    }

    package func transfer(_ url: URL, flush: @Sendable (Int32) throws -> Void = Imaging.flush) throws -> Original? {
        guard let stamp = try FileStamp(url) else { throw Failure("The original is unavailable.") }
        return try transfer(url, source: stamp, digest: stamp.verifiedDigest(url), planned: nil, flush: flush)
    }

    private func transfer(_ url: URL, source: FileStamp, digest: String, planned: File?,
                          flush: @Sendable (Int32) throws -> Void = Imaging.flush) throws -> Original? {
        if let unavailable { throw Failure(unavailable) }
        if let expected = known[url.path] {
            guard digest == expected else {
                throw Failure("The original at this path has changed. Existing edits were preserved.")
            }
            if destination == nil { return nil }
        }
        let target = destination?.appending(component: planned?.name ?? url.lastPathComponent) ?? url
        var recovery: (url: URL, stamp: FileStamp)?
        if let destination {
            let size = Int(source.size)
            if let files = candidates[size] {
                for file in files {
                    guard let stamp = try FileStamp(file) else { continue }
                    let hash = try stamp.verifiedDigest(file)
                    verified[hash, default: []].append((file, stamp))
                }
                candidates[size] = nil
            }
            if planned?.sidecar == true, let stamp = try FileStamp(target) {
                verified[try stamp.verifiedDigest(target), default: []].append((target, stamp))
            }
            // A prior lookup may have hashed this file for another same-size original.
            // Stale matches cannot justify skipping a transfer.
            let matches = try verified[digest]?.filter { match in
                if planned?.exact == true && match.url.path != target.path { return false }
                guard match.stamp.identity != source.identity, try FileStamp(match.url) == match.stamp else { return false }
                var relation = FileManager.URLRelationship.other
                try FileManager.default.getRelationship(&relation, ofDirectoryAt: destination, toItemAt: match.url)
                return relation == .contains
            } ?? []
            if let match = matches.first(where: { known[$0.url.path] == digest })
                ?? matches.first(where: { $0.url.path == target.path }) ?? matches.first {
                // A failed directory flush can leave a complete file behind.
                let file = try FolderDiscovery.openLocal(match.url)
                defer { try? file.close() }
                let folder = try FolderDiscovery.openLocal(match.url.deletingLastPathComponent(), directory: true)
                defer { try? folder.close() }
                try flush(file.fileDescriptor)
                try flush(folder.fileDescriptor)
                guard try FileStamp(match.url) == match.stamp else { throw Failure("The destination changed during import.") }
                guard try FileStamp(url) == source else { throw Failure("The original changed during import.") }
                receipts[match.url] = match.stamp
                // Recover only an uncatalogued copy at the exact destination.
                if known[match.url.path] == digest || match.url.path != target.path { return nil }
                recovery = match
            }
            if known[target.path] != nil {
                throw Failure("Another catalogue entry already uses this destination.")
            }
        }
        if destination != nil, recovery == nil {
            try Imaging.copyVerified(url, to: target, expected: digest, flush: flush)
        }
        guard try FileStamp(url) == source else { throw Failure("The original changed during import.") }
        guard let stamp = try FileStamp(target), recovery == nil || stamp == recovery?.stamp else {
            throw Failure("The destination changed during import.")
        }
        if destination != nil, recovery == nil {
            receipts[target] = stamp
            verified[digest, default: []].append((target, stamp))
        }
        return Original(source: url, url: target, digest: digest, stamp: stamp)
    }

    package func open(_ item: Original, publish: @MainActor @Sendable (Photo) async throws -> Void) async throws -> Photo {
        try Task.checkCancellation()
        let photo = try await engine.read(item.url, digest: item.digest, photographer: photographer)
        guard try FileStamp(item.url) == item.stamp else { throw Failure("The file changed during import.") }
        try Task.checkCancellation()
        try await publish(photo)
        known[photo.id] = photo.digest
        return photo
    }
}
