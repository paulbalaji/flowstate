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
        try publishExclusive(temporary.path, to: destination.path)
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

    package func ingest(_ input: URL, copyTo folder: URL? = nil, photographer: String = "") throws -> Photo {
        let hash = try Self.digest(input)
        return try read(input, digest: hash, copyTo: folder, photographer: photographer)
    }

    func read(_ input: URL, digest: String, copyTo folder: URL?, photographer: String) throws -> Photo {
        // A batch may reuse the same executor thread for many files. Drain ImageIO
        // and Vision's temporary objects before starting the next original.
        try autoreleasepool {
            try readSource(input, digest: digest, copyTo: folder, photographer: photographer)
        }
    }

    private func readSource(_ input: URL, digest: String, copyTo folder: URL?, photographer: String) throws -> Photo {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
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
                ?? sensitivity(exif[kCGImagePropertyExifRecommendedExposureIndex])
                ?? sensitivity(exif[kCGImagePropertyExifStandardOutputSensitivity]),
            shutter: positive(exif[kCGImagePropertyExifExposureTime]))
        var settings = [String]()
        if let mm = metadata.focalLength { settings.append(MetadataField.focalLength.label(.number(mm))) }
        if let f = metadata.aperture { settings.append(MetadataField.aperture.label(.number(f))) }
        if let s = metadata.shutter { settings.append(MetadataField.shutter.label(.number(s))) }
        if let iso = metadata.iso { settings.append("ISO " + MetadataField.iso.label(.number(iso))) }

        let image: CGImage
        if Self.raw.contains(input.pathExtension.lowercased()) {
            let data = try Self.readCameraFile(input, limit: Self.originalLimit)
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
                throw Failure("Original changed during import.")
            }
            let frame = try EngineFrame(data).reduced(edge: 2048)
            image = try develop(frame, edits: Edits(), edge: 2048)
        } else {
            image = try thumbnail(decodePicture(input, edge: 2048), edge: 2048)
        }
        let sample = try thumbnail(CIImage(cgImage: image), edge: 512)
        let tags = Self.classify(sample)
        let camera = tiff[kCGImagePropertyTIFFModel] as? String ?? ""
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? image.width
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? image.height

        let url: URL
        if let folder {
            url = folder.appending(path: input.lastPathComponent)
            try Self.copyVerified(input, to: url, expected: digest)
        } else { url = input }
        var photo = Photo(url: url, digest: digest,
                     width: width, height: height,
                     camera: camera,
                     lens: exif[kCGImagePropertyExifLensModel] as? String ?? aux[kCGImagePropertyExifAuxLensModel] as? String ?? "",
                     capture: exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? "",
                     settings: settings.joined(separator: "  ·  "), tags: tags,
                     correctable: Self.supportsLensCorrection(input))
        photo.exif = metadata
        photo.rendering = Rendering()
        if let file = file(photo.isRaw ? Self.engineKey(photo) : neutralKey(photo, lens: true)) {
            try jpeg(image, quality: 0.94).write(to: file, options: .atomic)
        }
        // Ingest has already verified the original and any destination copy.
        photo.requiresLensWarp = Self.requiredLensWarp(url, expected: nil)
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
    var known = [Photo.ID: String]()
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
            for url in try await engine.files(in: [destination]) {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                candidates[size, default: []].append(url)
            }
        }
    }

    package func add(_ url: URL,
                     flush: @Sendable (Int32) throws -> Void = Imaging.flush,
                     publish: @MainActor @Sendable (Photo) async throws -> Void = { _ in }) async throws -> Photo? {
        guard let source = try FileStamp(url) else { throw Failure("The original is unavailable.") }
        let digest = try source.verifiedDigest(url)
        if let expected = known[PathKey(url.path)] {
            guard digest == expected else {
                throw Failure("The original at this path has changed. Existing edits were preserved.")
            }
            if destination == nil { return nil }
        }
        // A card can round the time when it flushes a previously verified copy.
        func recheck(_ url: URL, _ stamp: FileStamp, using file: FileHandle? = nil) throws -> FileStamp? {
            guard let current = try FileStamp(url), current.identity == stamp.identity,
                  current.size == stamp.size, !current.placeholder else { return nil }
            if current == stamp { return current }
            let handle = try file ?? FolderDiscovery.openLocal(url)
            defer { if file == nil { try? handle.close() } }
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0, info.st_dev == current.identity.device,
                  info.st_ino == current.identity.inode, try Imaging.digest(handle) == digest,
                  try FileStamp(url) == current else { return nil }
            return current
        }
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
            let target = destination.appending(path: url.lastPathComponent)
            // A prior lookup may have hashed this file for another same-size original.
            // Stale matches cannot justify skipping a transfer.
            let matches = try verified[digest]?.compactMap { match -> (url: URL, stamp: FileStamp)? in
                guard match.stamp.identity != source.identity,
                      let current = try recheck(match.url, match.stamp) else { return nil }
                var relation = FileManager.URLRelationship.other
                try FileManager.default.getRelationship(&relation, ofDirectoryAt: destination, toItemAt: match.url)
                return relation == .contains ? (match.url, current) : nil
            } ?? []
            // The directory can return a different Unicode spelling for a
            // published file. Compare the verified file on this volume.
            let targetStamp = try matches.isEmpty ? nil : FileStamp(target)
            if let match = matches.first(where: { known[PathKey($0.url.path)] == digest })
                ?? matches.first(where: { $0.stamp.identity == targetStamp?.identity }) ?? matches.first {
                // A failed directory flush can leave a complete file behind.
                let file = try FolderDiscovery.openLocal(match.url)
                defer { try? file.close() }
                let folder = try FolderDiscovery.openLocal(match.url.deletingLastPathComponent(), directory: true)
                defer { try? folder.close() }
                try flush(file.fileDescriptor)
                try flush(folder.fileDescriptor)
                guard let current = try recheck(match.url, match.stamp, using: file) else {
                    throw Failure("The destination changed during import.")
                }
                guard try FileStamp(url) == source else { throw Failure("The original changed during import.") }
                if let index = verified[digest]?.firstIndex(where: { $0.url == match.url }) {
                    verified[digest]?[index].stamp = current
                }
                let registered = known[PathKey(match.url.path)]
                if registered == digest || current.identity != targetStamp?.identity { return nil }
                guard try recheck(target, current) != nil else { throw Failure("The destination changed during import.") }
                if known[PathKey(target.path)] == digest { return nil }
                guard registered == nil else { throw Failure("Another catalogue entry already uses this destination.") }
                recovery = (match.url, current)
            }
            if known[PathKey(target.path)] != nil {
                throw Failure("Another catalogue entry already uses this destination.")
            }
        }
        let photo = try await engine.read(recovery?.url ?? url, digest: digest,
                                          copyTo: recovery == nil ? destination : nil, photographer: photographer)
        if let recovery {
            guard try recheck(recovery.url, recovery.stamp) != nil else { throw Failure("The destination changed during import.") }
            guard try FileStamp(url) == source else { throw Failure("The original changed during import.") }
        }
        // Keep a verified copy available for recovery even if the save fails.
        if destination != nil, recovery == nil, let stamp = try FileStamp(photo.url) {
            candidates[Int(stamp.size), default: []].append(photo.url)
        }
        try Task.checkCancellation()
        try await publish(photo)
        known[photo.id] = digest
        return photo
    }
}
