import CoreImage
import CryptoKit
import Darwin
import GrainZig
import ImageIO
import UniformTypeIdentifiers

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

    package func files(in roots: [URL], found: (@Sendable (Int) -> Void)? = nil) throws -> [URL] {
        try contents(of: roots, found: found).photos
    }

    /// The photos, and the files that Import leaves alone, such as videos.
    package func contents(of roots: [URL], found: (@Sendable (Int) -> Void)? = nil) throws -> (photos: [URL], others: [URL]) {
        var paths = Set<URL>(), others = Set<URL>()
        let manager = FileManager.default
        func insert(_ url: URL) {
            if Self.extensions.contains(url.pathExtension.lowercased()) {
                paths.insert(url.standardizedFileURL.resolvingSymlinksInPath())
                if paths.count.isMultiple(of: 250) { found?(paths.count) }
            } else { others.insert(url.standardizedFileURL.resolvingSymlinksInPath()) }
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
        let stems = Set(others.isEmpty ? [] : paths.map(ImportedPhotos.family))
        return (paths.sorted { $0.path < $1.path }, others.filter { $0.pathExtension.lowercased() != "xmp" || !stems.contains(ImportedPhotos.family($0)) })
    }

    /// The name of a file, and the one it had if Copy numbered it.
    static func unnumbered(_ stem: String) -> [String] {
        guard let dash = stem.lastIndex(of: "-"), let n = Int(stem[stem.index(after: dash)...]), n > 1, stem.hasSuffix("-\(n)") else { return [stem] }
        return [stem, String(stem[..<dash])]
    }

    static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try digest(handle)
    }

    static func digest(_ handle: FileHandle) throws -> String {
        // Reuse one buffer for every chunk and give its pages back as
        // soon as this read ends, including after a card is removed.
        let size = 1 << 20
        let buffer = try allocatePages(size)
        defer { munmap(buffer, size) }
        let descriptor = handle.fileDescriptor
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            let n = Darwin.read(descriptor, buffer, size)
            if n == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try PhotoBudget.progress(n)
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Publish only complete files. On APFS, unlink the staging name before
    // writing bytes and publish from its descriptor. A killed writer leaves
    // nothing in the export folder.
    package static func publish(_ bytes: Data, to destination: URL) throws {
        let parent = try FolderDiscovery.openLocal(destination.deletingLastPathComponent(), directory: true)
        defer { try? parent.close() }
        _ = try publish(bytes, in: parent.fileDescriptor, names: [destination.lastPathComponent])
    }

    package static func publish(_ bytes: Data, in directory: Int32, names: [String]) throws -> String {
        try Task.checkCancellation()
        let staging = ".flowstate-\(UUID().uuidString).partial"
        let descriptor = openat(directory, staging, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var named = true
        defer {
            var opened = stat(), entry = stat()
            if named, fstat(descriptor, &opened) == 0, fstatat(directory, staging, &entry, AT_SYMLINK_NOFOLLOW) == 0,
               opened.st_dev == entry.st_dev, opened.st_ino == entry.st_ino {
                unlinkat(directory, staging, 0)
            }
            try? file.close()
        }
        var volume = statfs()
        if fstatfs(directory, &volume) == 0, withUnsafePointer(to: &volume.f_fstypename, {
            $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) == "apfs" }
        }) {
            guard unlinkat(directory, staging, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            named = false
        }
        try file.write(contentsOf: bytes)
        try file.synchronize()
        for name in names {
            try Task.checkCancellation()
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
                throw POSIXError(.EINVAL)
            }
            do {
                if named { try publishExclusive(staging, to: name, in: directory) }
                // The clone's exclusive lookup must treat even a dangling link
                // as the destination entry, never open the link's target.
                else if fclonefileat(descriptor, directory, name, UInt32(CLONE_NOFOLLOW)) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                return name
            } catch let issue as POSIXError where issue.code == .EEXIST {
                continue
            }
        }
        throw POSIXError(.EEXIST)
    }

    package static func flush(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        // Some drives only support fsync. Never mask a write error with a retry.
        if [EINVAL, ENOTSUP, ENOTTY, ENOSYS].contains(errno), fsync(fd) == 0 { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    // The exclusive lock covers creation through publication. A retry may
    // only unlink an abandoned regular file with our entire staging name.
    // An empty one may be new and not locked yet. On a network drive a lock may not reach another Mac.
    static func clearPartials(in folder: URL, directory: Int32) throws {
        var disk = statfs()
        guard fstatfs(directory, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) != 0 else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            guard name.hasPrefix(".flowstate-"), name.hasSuffix(".partial"),
                  let id = UUID(uuidString: String(name.dropFirst(11).dropLast(8))),
                  name == ".flowstate-\(id.uuidString).partial" else { continue }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size > 0 else { continue }
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var current = stat()
            guard fstat(fd, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else { continue }
            if unlinkat(directory, name, 0) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    @discardableResult
    nonisolated(nonsending) package static func copyVerified(_ source: URL, to destination: URL, expected: String, in handle: FileHandle? = nil,
                                     flush: (Int32) throws -> Void = Imaging.flush,
                                     copy: ((FileHandle) throws -> Void)? = nil,
                                     afterWrite: () -> Void = {}, beforePublish: () async throws -> Void = {}) async throws -> FileStamp {
        try Task.checkCancellation()
        let folder = destination.deletingLastPathComponent()
        let parent = try handle ?? FolderDiscovery.openLocal(folder, directory: true)
        defer { withExtendedLifetime(parent) {} }
        let directory = parent.fileDescriptor
        let temporary = folder.appending(component: ".flowstate-\(UUID().uuidString).partial")
        let fd = openat(directory, temporary.lastPathComponent, O_CREAT | O_EXCL | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer {
            if !published { unlinkat(directory, temporary.lastPathComponent, 0) }
            try? file.close()
        }
        if let copy { try copy(file) }
        else {
            // Stop can unlink the staging name immediately. Keep a separate
            // descriptor alive for the system call. Only this task publishes.
            let duplicate = dup(fd)
            guard duplicate >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let output = FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
            try await PhotoBudget.reading(source) {
                defer { try? output.close() }
                let input = try FolderDiscovery.openLocal(source)
                defer { try? input.close() }
                _ = try FileStamp(descriptor: input.fileDescriptor)
                guard fcopyfile(input.fileDescriptor, output.fileDescriptor, nil, UInt32(COPYFILE_DATA)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        afterWrite()
        try flush(fd)
        let verified = try FileStamp(descriptor: fd)
        try file.seek(toOffset: 0)
        guard try digest(file) == expected else { throw Failure("Source changed. Copy discarded.") }
        // Finish any cancellable source checks before committing the copy.
        try await beforePublish()
        let changed = Failure("The destination changed during import.")
        guard let ready = try verified.refreshed(temporary, digest: expected, file: file) else { throw changed }
        try Task.checkCancellation()
        try publishExclusive(temporary.lastPathComponent, to: destination.lastPathComponent, in: directory)
        published = true
        try flush(directory)
        guard let stamp = try ready.refreshed(destination, digest: expected, file: file, afterRename: true) else { throw changed }
        return stamp
    }

    static func internalDrive(_ url: URL) -> Bool {
        guard let volume = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey]) else { return false }
        return volume.volumeIsInternal == true && volume.volumeIsLocal == true && CardImport.removable(containing: url) == nil
    }

    // Check the volume once. The read window stops at a different device
    // or a large original, even when their rows arrive later.
    package func referenceReaders(_ first: Photo, count: Int) -> [Imaging] {
        guard count > 1, Self.internalDrive(first.url) else { return [] }
        return (0..<min(memory >= 16 << 30 ? 4 : 1, count)).map { _ in Imaging(sharingContextWith: self) }
    }

    package static func canReadAhead(_ photo: Photo, from first: Photo) -> Bool {
        guard let stamp = photo.pendingStamp else { return false }
        return stamp.size <= 128 << 20 && stamp.identity.device == first.pendingStamp?.identity.device
    }

    private func cancelReferenceWait(_ digest: String, _ id: UUID) {
        readingReferences[digest]?.removeValue(forKey: id)?.resume()
    }

    // Add and Grid can ask for the same provisional photo together.
    // Wait for that photo only, without reserving a second place.
    package func prepareReference(_ photo: Photo, using reader: Imaging? = nil, priority: PhotoBudget.Work = .importing) async throws {
        guard let pending = photo.pending, let stamp = pending.stamp else { return }
        let digest = photo.digest
        while additions[digest] == nil {
            try Task.checkCancellation()
            if readingReferences[digest] != nil {
                let id = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { readingReferences[digest]?[id] = $0 }
                } onCancel: {
                    Task { await self.cancelReferenceWait(digest, id) }
                }
                continue
            }
            // Claim the read only once admitted. Fit can pass a queued Add.
            let release = await startPhoto(photo, priority)
            defer { release() }
            try Task.checkCancellation()
            guard additions[digest] == nil else { return }
            guard readingReferences[digest] == nil else { continue }
            readingReferences[digest] = [:]
            defer { readingReferences.removeValue(forKey: digest)?.values.forEach { $0.resume() } }
            // A slow drive must not occupy the viewer or another tile's reader.
            let worker = reader ?? Imaging(sharingContextWith: self)
            let result = try await release.hold { try await worker.readReference(photo.url, stamp: stamp, credit: pending.credit) }
            if !Task.isCancelled, additions[digest] == nil { additions[digest] = result }
            return
        }
    }

    package func admitReference(_ photo: Photo, priority: PhotoBudget.Work = .importing) async throws -> Photo {
        if let stamp = photo.pendingStamp {
            // Check once at admission, even if opening the file failed. A
            // disconnected folder should give one reason for the whole group.
            var readError: Error?
            do { try await prepareReference(photo, priority: priority) }
            catch { readError = error }
            try Task.checkCancellation()
            guard try await FileStamp.requireOriginal(photo.url) == stamp else {
                throw Failure("The original changed during import.")
            }
            if let readError { throw readError }
            if let result = additions[photo.digest] { return result }
        }
        let release = await startPhoto(photo, priority)
        defer { release() }
        return try await release.hold { try await reference(photo) }
    }

    package func reference(_ photo: Photo) async throws -> Photo {
        guard let pending = photo.pending else { return photo }
        let stamp = try await FileStamp.requireOriginal(photo.url)
        guard stamp == pending.stamp || (pending.stamp == nil && photo.pendingMatch(photo.url, stamp)) else {
            throw Failure("The original changed during import.")
        }
        if pending.stamp != nil, let result = additions[photo.digest] {
            return result
        }
        try Task.checkCancellation()
        let result = try await readReference(photo.url, stamp: stamp, credit: pending.credit)
        if !Task.isCancelled, pending.stamp != nil { additions[photo.digest] = result }
        return result
    }

    private func readReference(_ url: URL, stamp: FileStamp, credit: String) async throws -> Photo {
        try await checkImportSize(url)
        guard stamp.size <= memory / 4 else { throw Failure("The original is too large to open on this Mac.") }
        try Task.checkCancellation()
        let bytes = try await PhotoBudget.reading(url) {
            let handle = try FolderDiscovery.openLocal(url)
            defer { try? handle.close() }
            guard try FileStamp(descriptor: handle.fileDescriptor) == stamp else {
                throw Failure("The original changed during import.")
            }
            return try Self.readFile(handle, limit: Int(stamp.size))
        }
        guard bytes.count == stamp.size, try await FileStamp.requireOriginal(url) == stamp else {
            throw Failure("The original changed during import.")
        }
        let details = try autoreleasepool { try readSource(url, bytes: bytes, photographer: credit, embedded: true) }
        guard try await FileStamp.requireOriginal(url) == stamp else { throw Failure("The original changed during import.") }
        return details.photo
    }

    package func finishAdding(_ abandoned: [Photo]? = nil) {
        guard let abandoned else { additions.removeAll(); return }
        for photo in abandoned { additions[photo.digest] = nil }
    }

    package func ingest(_ input: URL, copyTo folder: URL? = nil, photographer: String = "") async throws -> Photo {
        let url = folder?.appending(path: input.lastPathComponent) ?? input
        if folder != nil {
            try await checkImportSize(input)
            let hash = try await PhotoBudget.reading(input) { try Self.digest(input) }
            try await Self.copyVerified(input, to: url, expected: hash)
            return try await read(url, digest: hash, photographer: photographer).photo
        }
        return try await read(input, digest: nil, photographer: photographer).photo
    }

    /// Read a file as Add would, without developing or storing a library preview.
    package func inspect(_ input: URL) async throws -> Photo {
        try await inspect(input, location: false).photo
    }

    func inspect(_ input: URL, location: Bool) async throws -> (photo: Photo, coordinates: [String: Double]?) {
        let opened = try await read(input, digest: nil, photographer: "", preview: false, location: location)
        return (opened.photo, opened.coordinates)
    }

    typealias Opened = (photo: Photo, reduced: EngineFrame?, camera: Bool, coordinates: [String: Double]?)

    func read(_ input: URL, digest: String?, photographer: String, camera: Bool = false,
              preview: Bool = true, location: Bool = false) async throws -> Opened {
        let raw = Self.raw.contains(input.pathExtension.lowercased())
        let scoped = ScopedOriginal.current
        if scoped == nil { try await checkImportSize(input) }
        let limit = raw ? Self.originalLimit(input) : Int(memory / 4)
        let bytes = try await PhotoBudget.reading(input, scoped.map { .openFile($0.id, limit) } ?? .bytes(limit)) {
            if let scoped { return try scoped.bytes(input, limit: limit) }
            return try Self.readCameraFile(raw ? input : input.resolvingSymlinksInPath(), limit: limit)
        }
        return try autoreleasepool {
            try readSource(input, bytes: bytes, photographer: photographer, expected: digest,
                           embedded: camera && raw, preview: preview, location: location)
        }
    }

    // A buffer has no filename. Without its RAW type ImageIO can
    // mistake a NEF or ARW for a TIFF and miss the camera preview.
    package static func referenceOptions(_ input: URL) -> CFDictionary? {
        let ext = input.pathExtension.lowercased()
        guard raw.contains(ext), let type = UTType(filenameExtension: ext) else { return nil }
        return [kCGImageSourceTypeIdentifierHint: type.identifier] as CFDictionary
    }

    // A reduced decode can succeed after only the first progressive scans.
    // Require an end marker after the last scan, allowing appended metadata.
    static func hasJPEGEnd(_ data: Data) -> Bool {
        guard let scan = data.range(of: Data([0xff, 0xda]), options: .backwards) else { return false }
        return data.range(of: Data([0xff, 0xd9]), in: scan.upperBound..<data.endIndex) != nil
    }

    static func usesSensorSize(_ ext: String) -> Bool {
        ext == "rw2" || ext == "orf" || ext == "pef"
    }

    // ImageIO can report just a thumbnail for an unfamiliar DNG.
    static func needsDevelopedSize(_ ext: String, _ metadata: [CFString: Any]?) -> Bool {
        if usesSensorSize(ext) { return true }
        guard let metadata else { return true }
        // A readable RAF need not have a usable camera JPEG.
        if ext == "raf" {
            return (metadata[kCGImagePropertyPixelWidth] as? Int ?? 0) == 0 ||
                (metadata[kCGImagePropertyPixelHeight] as? Int ?? 0) == 0
        }
        guard ext == "dng" else { return false }
        let tiff = metadata[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        // A merged file holds no small picture. ImageIO would develop all of it for one.
        return tiff?[kCGImagePropertyTIFFSoftware] as? String == "flowstate" || !sg_camera_tuned(tiff?[kCGImagePropertyTIFFModel] as? String ?? "", "DNG")
    }

    private static func coordinates(_ metadata: [CFString: Any]) -> [String: Double]? {
        guard let gps = metadata[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              let latitude = gps[kCGImagePropertyGPSLatitude] as? Double, (0...90).contains(latitude),
              let longitude = gps[kCGImagePropertyGPSLongitude] as? Double, (0...180).contains(longitude),
              let north = gps[kCGImagePropertyGPSLatitudeRef] as? String, north == "N" || north == "S",
              let east = gps[kCGImagePropertyGPSLongitudeRef] as? String, east == "E" || east == "W" else { return nil }
        return ["latitude": north == "S" ? -latitude : latitude, "longitude": east == "W" ? -longitude : longitude]
    }

    private func readSource(_ input: URL, bytes: Data, photographer: String, expected: String? = nil,
                            embedded: Bool, preview: Bool = true, location: Bool = false) throws -> Opened {
        try PhotoBudget.checkReader()
        if Self.raw.contains(input.pathExtension.lowercased()) { try PhotoBudget.checkRaw(bytes, memory: memory) }
        let digest = PreviewKey.hex(SHA256.hash(data: bytes))
        if let expected, digest != expected { throw Failure("Original changed during import.") }
        let source = CGImageSourceCreateWithData(bytes as CFData, Self.referenceOptions(input))
        let metadata = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let ext = input.pathExtension.lowercased()
        guard metadata != nil || ext == "dng" || ext == "arw" || ext == "raf" || Self.usesSensorSize(ext) else {
            if Self.raw.contains(ext) { try EngineFrame.checkDamage(bytes) }
            throw Failure("Invalid or unsupported image.")
        }
        var properties = metadata ?? [:]
        if Self.usesSensorSize(ext) {
            var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            if exif[kCGImagePropertyExifDateTimeOriginal] == nil {
                for (key, value) in Photo.rawTime(bytes) { exif[key] = value }
                properties[kCGImagePropertyExifDictionary] = exif
            }
        }
        let developedSize = Self.needsDevelopedSize(ext, metadata)
        let raw = Self.raw.contains(ext)
        let noiseReduced = ext == "dng" && MergedFile.noiseReduced(bytes)

        func sizeFromFrame(_ frame: EngineFrame) {
            let turn = Int(sg_dng_orientation(frame.handle))
            if turn != 0 { properties[kCGImagePropertyOrientation] = turn }
            let sideways = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
            properties[kCGImagePropertyPixelWidth] = sideways ? frame.height : frame.width
            properties[kCGImagePropertyPixelHeight] = sideways ? frame.width : frame.height
        }

        func makePhoto(_ image: CGImage?) -> Photo {
            let corrections = raw ? LensCorrections.read(bytes) : nil
            var photo = Self.details(input, properties: properties, digest: digest, photographer: photographer,
                                     correctable: corrections?.adjustable == true, width: image?.width ?? 0, height: image?.height ?? 0)
            photo.dngDigest = Self.dngDigest(input, bytes)
            if noiseReduced { photo.startWithoutNoise() }
            if ext == "dng" { photo.recipe = MergedFile.recipe(bytes) }
            photo.picture = image.flatMap(Picture.init)?.signature
            photo.requiresLensWarp = corrections?.required ?? false
            if photo.format == "NEF", photo.requiresLensWarp != nil { photo.nefWarpChecked = true }
            return photo
        }

        if !preview {
            if raw {
                if developedSize || ext == "raf" { try sizeFromFrame(EngineFrame(bytes)) }
                else { try EngineFrame.checkHeader(bytes) }
            }
            return (makePhoto(nil), nil, false, location ? Self.coordinates(properties) : nil)
        }

        var useEmbedded = embedded && !developedSize && source != nil
        var thumbnail: CGImage?
        var reduced: EngineFrame?
        if useEmbedded, let source {
            if Self.raw.contains(ext) { try EngineFrame.checkHeader(bytes) }
            let jpeg = CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString
            let damaged = Failure("The JPEG is damaged or incomplete.")
            if jpeg, !bytes.suffix(2).elementsEqual([0xff, 0xd9]), !Self.hasJPEGEnd(bytes) { throw damaged }
            try Task.checkCancellation()
            // An embedded thumbnail can survive a truncated main scan.
            // Some JPEG decoders (including lossless) cannot supply a
            // lazy scan. Only the full decoder can reject those files.
            let checked = !jpeg || (try? Self.checkedJPEG(source, subsample: 8)) != nil
            try Task.checkCancellation()
            if checked, let tile = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) {
                thumbnail = tile
            } else if jpeg {
                let original = try decodedPicture(input, data: bytes, readOrientation: false)
                thumbnail = try savedPicture(reducedPicture(original.image, edge: 640))
            } else if expected == nil {
                throw Failure("Cannot open the preview for \(input.lastPathComponent).")
            } else {
                // A readable copy need not have a camera JPEG.
                useEmbedded = false
            }
            try Task.checkCancellation()
        }
        let image: CGImage
        if let thumbnail {
            image = thumbnail
        } else if Self.raw.contains(ext) {
            try PhotoBudget.checkReader()
            let start = noiseReduced ? Edits.cleanDefaults : .rawDefaults
            let frame = try EngineFrame.forImport(bytes, start: start)
            if developedSize || ext == "raf" { sizeFromFrame(frame) }
            try PhotoBudget.checkReader()
            let loupe = try frame.forLoupe(start)
            try PhotoBudget.checkReader()
            image = try develop(loupe, edits: start, edge: 2048)
            // High ISO Loupe can keep a full-size plane. Only pass on a
            // self-contained reduction already made for the preview.
            if !frame.needsFit, frame.nativeEdge > 2048 { reduced = loupe }
        } else {
            try PhotoBudget.checkReader()
            let original = try decodedPicture(input, data: bytes, readOrientation: false)
            try PhotoBudget.checkReader()
            image = try savedPicture(reducedPicture(original.image, edge: 2048))
        }
        let photo = makePhoto(image)
        let key = !useEmbedded ? (photo.isRaw ? try Self.engineKey(photo) : neutralKey(photo, lens: true)) : Self.key(photo, "embedded")
        try PhotoBudget.checkReader()
        if let file = file(key) {
            if !useEmbedded { try savePreview(image, for: photo, to: file) }
            else { try jpeg(image, quality: 0.94).write(to: file, options: .atomic) }
        }
        return (photo, reduced, useEmbedded, nil)
    }

    // Read the same fields as Add from the bytes being verified, never
    // from a path that may have changed since the read.
    static func details(_ input: URL, bytes: Data) -> Photo? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(bytes as CFData, referenceOptions(input)),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
            return details(input, properties: properties, digest: "", photographer: "", correctable: false, width: 0, height: 0)
        }
    }

    static func details(_ input: URL, properties: [CFString: Any], digest: String,
                        photographer: String, correctable: Bool, width: Int, height: Int) -> Photo {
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
            guard let value = positive(raw), value != 65_535, value < Double(UInt32.max) else { return nil }
            return value
        }
        let metadata = CameraSettings(
            serial: serial, focalLength: positive(exif[kCGImagePropertyExifFocalLength]),
            aperture: positive(exif[kCGImagePropertyExifFNumber]),
            iso: sensitivity((exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first)
                ?? sensitivity(exif[kCGImagePropertyExifISOSpeed])
                ?? sensitivity(exif[kCGImagePropertyExifRecommendedExposureIndex]),
            shutter: positive(exif[kCGImagePropertyExifExposureTime]))
        let camera = tiff[kCGImagePropertyTIFFModel] as? String ?? ""
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? width
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? height

        var photo = Photo(url: input, digest: digest,
                     width: width, height: height,
                     camera: camera,
                     lens: exif[kCGImagePropertyExifLensModel] as? String ?? aux[kCGImagePropertyExifAuxLensModel] as? String ?? "",
                     capture: exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? "",
                     settings: metadata.display,
                     correctable: correctable)
        photo.exifOrientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        photo.edits = photo.initialEdits
        photo.exif = metadata
        photo.exif?.make = tiff[kCGImagePropertyTIFFMake] as? String
        photo.exif?.subsecond = (exif[kCGImagePropertyExifSubsecTimeOriginal] as? String)?.trimmingCharacters(in: .whitespaces)
        photo.rendering = Rendering()
        let credit = photographer.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = (tiff[kCGImagePropertyTIFFArtist] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Add can list a photo before its first edit and only discover the artist later.
        if credit.isEmpty, let artist, !artist.isEmpty { photo.exif?.artist = artist }
        photo.photographer = photo.exif?.artist ?? credit
        return photo
    }
}

// Rebuild the destination index for each import so external changes are visible.
// Size is only a hint. Matching timestamps or camera counters cannot prove identity.
package actor ImportBatch {
    let engine: Imaging
    let destination: URL?
    let photographer: String
    private var unavailable: String?
    private var receipts = OriginalAudit.Receipts()

    private var originals = [String: [Photo]]()
    private var held = OriginalAudit.Receipts()
    private var drives = CardImport.Drives()
    /// Where the project already has the photos that got no first copy here.
    package private(set) var leftOut = [URL: ImportedPhotos.Copy]()

    /// A complete shot is one stem with every selected format and sidecar. A partial
    /// shoot elsewhere cannot leave the JPEG and RAW in different folders.
    private func complete(_ files: [URL], at original: URL) async -> Bool {
        var checked = OriginalAudit.Receipts()
        for file in files {
            let url = original.deletingPathExtension().appendingPathExtension(file.pathExtension)
            guard let source = try? await FileStamp.read(file), let stamp = try? FileStamp(url),
                  !stamp.placeholder, stamp.identity != source.identity, stamp.size == source.size,
                  let hash = try? await digest(file, stamp: source), (try? await digest(url, stamp: stamp)) == hash else { return false }
            checked[url] = (stamp, hash)
        }
        held.merge(checked) { _, current in current }
        return true
    }

    private func indexCandidates(_ size: Int) async throws {
        if let files = candidates[size] {
            for file in files {
                guard let stamp = try FileStamp(file) else { continue }
                let hash = try await self.digest(file, stamp: stamp)
                verified[hash, default: []].append((file, stamp))
            }
            candidates[size] = nil
        }
    }

    /// A chosen folder may contain older shoots, including backups never added to the project.
    private func unlisted(_ files: [URL]) async -> URL? {
        guard let destination, let source = try? FileStamp(files[0]),
              candidates[Int(source.size)] != nil || !verified.isEmpty else { return nil }
        var info = stat()
        guard stat(destination.path, &info) == 0, let hash = try? await digest(files[0], stamp: source) else { return nil }
        try? await indexCandidates(Int(source.size))
        for (url, stamp) in verified[hash] ?? [] where stamp.identity.device == info.st_dev {
            var relation = FileManager.URLRelationship.other
            try? FileManager.default.getRelationship(&relation, ofDirectoryAt: destination, toItemAt: url)
            if relation == .contains, await complete(files, at: url) { return url }
        }
        return nil
    }

    /// A copied file gets no entry of its own only if the project has the same contents in an original that can be read now.
    /// Copy has usually read that original by now. If not, this does, because a file of the right size can hold anything.
    private func readable(_ hash: String, besides source: FileStamp) async -> Photo? {
        for photo in originals[hash] ?? [] {
            guard let stamp = try? FileStamp(photo.url), stamp.identity != source.identity, !stamp.placeholder, stamp.size == source.size,
                  CardImport.removable(containing: photo.url) == nil else { continue }
            if (try? await digest(photo.url, stamp: stamp)) == hash { return photo }
        }
        return nil
    }

    // Stop can fall between the two project saves. Prefer the saved
    // partner’s folder if the other file can still join it there.
    private func partner(of files: [URL]) async throws -> URL? {
        guard !originals.isEmpty, let pair = ImportedPhotos.pair(files) else { return nil }
        var found: URL?
        for file in [pair.raw, pair.jpeg] {
            guard let stamp = try await FileStamp.read(file) else { return nil }
            let hash = try await digest(file, stamp: stamp)
            let stem = ImportedPhotos.foldedStem(file.deletingPathExtension().lastPathComponent)
            guard let photo = originals[hash]?.first(where: {
                $0.url != file && $0.url.pathExtension.lowercased() == file.pathExtension.lowercased()
                    && Imaging.unnumbered(ImportedPhotos.foldedStem($0.url.deletingPathExtension().lastPathComponent)).contains(stem)
                    && CardImport.removable(containing: $0.url) == nil
            }) else { continue }
            if found != nil { return nil }
            found = photo.url
        }
        return found
    }

    private struct Earlier {
        var first: ImportedPhotos.Copy?
        var second = false
    }

    private func earlierCopies(_ files: [URL], first: URL, second: URL?) async -> Earlier {
        var found = Earlier()
        guard !originals.isEmpty, let file = files.first,
              let source = try? await FileStamp.read(file), let hash = try? await digest(file, stamp: source) else { return found }
        var info = stat()
        let device = stat(first.path, &info) == 0 ? info.st_dev : nil
        for photo in originals[hash] ?? [] {
            let folder = photo.url.deletingLastPathComponent()
            guard CardImport.removable(containing: folder) == nil, let stamp = try? FileStamp(photo.url),
                  await complete(files, at: photo.url) else { continue }
            guard let second else { return Earlier(first: ImportedPhotos.Copy(photo, of: file)) }
            let opposite: URL
            switch drives.place(folder, beside: device == stamp.identity.device, second: second) {
            case .first:
                found.first = ImportedPhotos.Copy(photo, of: file)
                opposite = second
            case .second:
                found.second = true
                opposite = first
            case .unknown: continue
            }
            if found.first != nil && found.second { break }
            for mirror in CardImport.Drives.mirrors(photo.url, in: opposite) where await complete(files, at: mirror) {
                if found.first == nil { found.first = ImportedPhotos.Copy(at: mirror) }
                found.second = true
                return found
            }
        }
        return found
    }

    private var directory: DestinationDirectory?
    private var queued = Set<FileStamp.Identity>()
    /// Photos that were not in the destination before.
    package private(set) var newPhotos = Set<URL>()
    package private(set) var newSidecars = Set<URL>()

    // Keep the folder open across drive validation, transfer and the last
    // check. A replaced path cannot redirect publication or a retry.
    private func checkFolder(_ folder: URL) throws -> dev_t {
        guard let directory else { throw Failure("The destination changed during import.") }
        return try directory.checkDirectory(folder, during: "import")
    }

    package func checkDrives(second: ImportBatch?, cards: Set<URL>, sources: Set<URL>) throws -> Bool {
        guard let destination else { return true }
        return try CardImport.checkDrives(destination, second?.destination, cards: cards, sources: sources)
    }

    // Only project originals that passed the last check can stand in for a new audit.
    package func recheck(added: Set<URL>) -> (changed: [URL], receipts: OriginalAudit.Receipts) {
        let changed = recheck()
        var checked = OriginalAudit.Receipts()
        for url in added.subtracting(changed) { checked[url] = receipts[url] ?? held[url] }
        return (changed, checked)
    }

    package func recheck() -> [URL] {
        let device = try? destination.map(checkFolder)
        var failures = [URL]()
        for (url, receipt) in receipts {
            guard device == receipt.stamp.identity.device,
                  let current = try? receipt.stamp.refreshed(url, digest: receipt.hash) else {
                failures.append(url)
                continue
            }
            if current != receipt.stamp { receipts[url] = (current, receipt.hash) }
        }
        for (url, copy) in held {
            guard let current = try? copy.stamp.refreshed(url, digest: copy.hash) else { failures.append(url); continue }
            held[url] = (current, copy.hash)
        }
        return failures.sorted { $0.path < $1.path }
    }
    var known = [Photo.ID: String]()
    var candidates = [Int: [URL]]()
    var verified = [String: [(url: URL, stamp: FileStamp)]]()

    /// Photos join with the camera's picture. Whoever admits them has to read the RAW's own pixels later.
    private let cameraFirst: Bool

    package init(engine: Imaging, destination: URL?, photographer: String, library: [Photo], cameraFirst: Bool = false) async throws {
        self.cameraFirst = cameraFirst
        self.engine = engine
        self.destination = destination
        self.photographer = photographer
        for photo in library {
            known[photo.id] = photo.digest
            if photo.virtualCopy == nil, !photo.needsDetails { originals[photo.digest, default: []].append(photo) }
        }
        if let destination {
            do {
                let parent = try DestinationDirectory(destination)
                directory = parent
                try Imaging.clearPartials(in: destination, directory: parent.fileDescriptor)
                for url in try await engine.files(in: [destination]) {
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    candidates[size, default: []].append(url)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable = error.localizedDescription }
        }
    }

    @concurrent package nonisolated func referenceStamp(_ photo: Photo) async -> FileStamp? {
        if let stamp = photo.pendingStamp { return stamp }
        return try? await PhotoBudget.reading(photo.url) {
            guard let stamp = try? FileStamp(photo.url), photo.pendingMatch(photo.url, stamp) else { return nil }
            return stamp
        }
    }

    package func list(_ urls: [URL]) async throws -> [Photo] {
        let credit = photographer.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<Photo.ID>()
        var result = [Photo]()
        for url in urls where known[PathKey(url.path)] == nil && seen.insert(PathKey(url.path)).inserted {
            try Task.checkCancellation()
            guard let stamp = try? await FileStamp.read(url), !stamp.placeholder else { continue }
            // The first rating can reach disk before any preview or fingerprint.
            let capture = try await PhotoBudget.reading(url, .date(stamp)) {
                let date = autoreleasepool { Photo.captureTime(at: url) }
                return (try? FileStamp(url)) == stamp ? date : nil
            }
            var photo = Photo(url: url, digest: UUID().uuidString, width: 1, height: 1,
                              camera: "", lens: "", capture: capture ?? "", settings: "", correctable: false)
            photo.edits = photo.initialEdits
            photo.pending = Photo.Pending(stamp: stamp, credit: credit, capture: capture)
            photo.photographer = credit
            photo.rendering = Rendering()
            result.append(photo)
        }
        return result
    }

    package struct File: Sendable {
        package let url: URL
        let name: String
        let backupName: String?
        let exact: Bool
        let companions: [String]
        /// A photo, the other formats of the same shot and their XMP files.
        package let family: Int
        fileprivate var earlier: ImportedPhotos.Copy?
        fileprivate var onSecond = false
        fileprivate enum Admission: Equatable {
            case first, second, verified(URL)
        }
        fileprivate var admission = Admission.first
        fileprivate var checked: String?
        /// Somebody ticked a photo that the project has, to get it in this folder too.
        fileprivate var wanted = false
        package var sidecar: Bool { url.pathExtension.lowercased() == "xmp" }
    }

    package struct Plan: Sendable {
        package let items: [File], failures: [String]
        package var first = CardImport.Space(), second = CardImport.Space()

        @concurrent package func checkSpace(_ destination: URL, backup: URL?) async throws {
            if let message = first.checking(destination).shortage(in: destination) { throw Failure(message + ".") }
            if let backup, let message = second.checking(backup).shortage(in: backup) { throw Failure(message + ".") }
        }

        package struct Progress {
            private enum Step {
                case failed, checked(Original?), opened(URL?)

                var verified: Bool {
                    if case .failed = self { return false }
                    return true
                }
            }

            private let items: [File]
            private let shots: [Int: [URL]]
            private var steps = [URL: Step]()
            private var next = 0
            package var completed: Int { steps.count }
            package private(set) var added = Set<URL>()
            package private(set) var ready = [Original]()
            package private(set) var opened = 0

            package init(_ plan: Plan) {
                items = plan.items
                shots = Dictionary(grouping: items, by: \.family).mapValues { $0.map(\.url) }
            }

            // Publish in selection order, only after every member of a
            // shot has passed on both drives. A checked file behind the
            // first unfinished shot still belongs in the Stop report.
            package mutating func finish(_ file: File, original: Original?, failed: Bool) {
                steps[file.url] = failed ? .failed : .checked(file.sidecar ? nil : original)
                while next < items.count {
                    let item = items[next]
                    guard let shot = shots[item.family], shot.allSatisfy({ steps[$0] != nil }) else { break }
                    if case let .checked(original?) = steps[item.url],
                       shot.allSatisfy({ steps[$0]?.verified == true }) {
                        ready.append(original)
                    }
                    next += 1
                }
            }

            @discardableResult
            package mutating func finishOpening(_ url: URL?) -> Bool {
                let entered = url.flatMap { added.insert($0).inserted ? $0 : nil }
                steps[ready[opened].source] = .opened(entered)
                opened += 1
                return entered != nil
            }

            // Pairing uses card URLs. Review commits only after the last
            // check, whereas a normal Copy saves each admission at once.
            package func imported(excluding invalid: Set<URL>) -> Set<URL> {
                Set(steps.compactMap { source, step in
                    guard case let .opened(url?) = step, !invalid.contains(url) else { return nil }
                    return source
                })
            }

            package var missing: [File] { items.filter { steps[$0.url]?.verified != true } }

            package var waiting: [Original] {
                items.compactMap {
                    if case let .checked(item) = steps[$0.url] { return item }
                    return nil
                }
            }
        }
    }

    // Pair originals by name even on a case-sensitive card. Only the file
    // system can tell us whether an XMP belongs to one of those originals.
    static func families(_ files: [URL], failures: inout [String]) throws -> [[URL]] {
        var groups = [[URL]](), indices = [PathKey: Int]()
        var folders = Set<URL>()
        for file in files {
            let key = ImportedPhotos.family(file)
            if let i = indices[key] { groups[i].append(file) }
            else {
                indices[key] = groups.count
                groups.append([file])
            }
            folders.insert(file.deletingLastPathComponent())
        }
        for folder in folders {
            try Task.checkCancellation()
            do {
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path)
                where (name as NSString).pathExtension.lowercased() == "xmp" {
                    let xmp = folder.appending(component: name)
                    guard let i = indices[ImportedPhotos.family(xmp)] else { continue }
                    let stem = xmp.deletingPathExtension()
                    if groups[i].contains(where: { file in
                        guard file.pathExtension.lowercased() != "xmp" else { return false }
                        let alias = stem.appendingPathExtension(file.pathExtension)
                        if alias == file { return true }
                        guard let entry = try? FileStamp(alias), let current = try? FileStamp(file) else { return false }
                        return entry.identity == current.identity
                    }) { groups[i].append(xmp) }
                }
            } catch { failures.append("\(folder.path) · Cannot check for sidecars. \(error.localizedDescription)") }
        }
        return groups
    }

    private var hashes = [FileStamp: String]()

    private func digest(_ url: URL, stamp: FileStamp) async throws -> String {
        if let hash = hashes[stamp] { return hash }
        let hash = try await stamp.originalDigest(url)
        hashes[stamp] = hash
        return hash
    }

    private func names(_ groups: [[URL]], in folder: URL, reused: inout Set<URL>, restoring: inout [URL: String], progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> [String] {
        let sensitive = (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == true
        // The helpers below use their isolated batch. Capturing self as well gives Swift 6.2 two isolated parameters.
        @Sendable func key(_ name: String) -> String { sensitive ? name : name.folding(options: .caseInsensitive, locale: nil) }
        // A disconnected destination reports its own failure during transfer.
        // Never prevent the other drive from receiving the files.
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // Missing originals still own their names. Reuse one only for the exact bytes the project saved.
        let present = Set(entries.map(key))
        var lost = [String: String]()
        for (path, hash) in known where (path.value as NSString).deletingLastPathComponent == folder.path {
            let name = (path.value as NSString).lastPathComponent
            if !present.contains(key(name)) { lost[name] = hash }
        }
        let existing = Dictionary(grouping: entries + lost.keys) { key(($0 as NSString).deletingPathExtension) }
        var stems = groups.map { $0[0].deletingPathExtension().lastPathComponent }
        let requested = Set(stems.map(key))
        var earlier = [String: [String]]()
        for (stem, names) in existing {
            guard names.contains(where: { Imaging.extensions.contains(($0 as NSString).pathExtension.lowercased()) }) else { continue }
            for base in Imaging.unnumbered(stem) where requested.contains(base) { earlier[base, default: []].append(stem) }
        }
        // Index each numbered copy once. A retry of a whole shoot must
        // not walk all earlier numbers for every file on the card.
        var copies = [String: [String: Set<String>]]()
        func index(_ base: String, on batch: isolated ImportBatch) async throws -> [String: Set<String>]? {
            guard let stems = earlier[base] else { return nil }
            if let known = copies[base] { return known }
            var result = [String: Set<String>]()
            for stem in stems {
                for name in existing[stem] ?? [] where Imaging.extensions.contains((name as NSString).pathExtension.lowercased()) {
                    try Task.checkCancellation()
                    let target = folder.appending(component: name)
                    if let saved = lost[name] { result[saved, default: []].insert(stem) }
                    else if let stamp = try? FileStamp(target), let hash = try? await batch.digest(target, stamp: stamp) {
                        result[hash, default: []].insert(stem)
                    }
                }
            }
            copies[base] = result
            return result
        }
        // Reuse partial families only if an original matches and no
        // other selected member conflicts, including the sidecar.
        func reuse(_ files: [URL], stem: String, on batch: isolated ImportBatch) async throws -> String? {
            guard let indexed = try await index(stem, on: batch) else { return nil }
            var candidates = Set<String>()
            for file in files where file.pathExtension.lowercased() != "xmp" {
                guard let stamp = try await FileStamp.read(file),
                      let matches = indexed[try await batch.digest(file, stamp: stamp)] else { continue }
                candidates.formUnion(matches)
            }
            for candidate in candidates.sorted() {
                guard let names = existing[candidate] else { continue }
                var matched: String?, same = Set<URL>(), missing = [URL: String]()
                var conflict = false
                for file in files {
                    guard let name = names.first(where: { key(($0 as NSString).pathExtension) == key(file.pathExtension) }) else { continue }
                    let target = folder.appending(component: name)
                    guard let src = try await FileStamp.read(file) else { conflict = true; break }
                    if let saved = lost[name] {
                        guard try await batch.digest(file, stamp: src) == saved else { conflict = true; break }
                        missing[file] = name
                    } else {
                        guard let dst = try FileStamp(target), src.identity != dst.identity, src.size == dst.size,
                              try await batch.digest(file, stamp: src) == batch.digest(target, stamp: dst) else { conflict = true; break }
                        same.insert(file)
                    }
                    if file.pathExtension.lowercased() != "xmp" { matched = (name as NSString).deletingPathExtension }
                }
                if !conflict, let matched {
                    reused.formUnion(same)
                    restoring.merge(missing) { _, name in name }
                    return matched
                }
            }
            return nil
        }
        var fields = Fields()
        let occupied = existing.keys.map { fields.put($0) }
        var fresh = [Int]()
        // Each of these is read in full, here and on the card.
        let total = stems.count { earlier[key($0)] != nil }
        var checked = 0
        for i in groups.indices {
            try Task.checkCancellation()
            if earlier[key(stems[i])] != nil {
                checked += 1
                await progress(checked, total)
            }
            if let name = try? await reuse(groups[i], stem: key(stems[i]), on: self) { stems[i] = name }
            else { fresh.append(i) }
        }
        let inputs = fresh.map { fields.put(key(stems[$0])) }
        var suffixes = [Int](repeating: 0, count: inputs.count)
        guard sg_card_names(fields.bytes, inputs, inputs.count, occupied, occupied.count, &suffixes) else {
            throw Failure("Could not prepare the photo names.")
        }
        for (i, suffix) in zip(fresh, suffixes) where suffix > 1 { stems[i] += "-\(suffix)" }
        return stems
    }

    /// `wanted` are copied even if the project has them in another folder.
    package func plan(_ files: [URL], second: ImportBatch? = nil, wanted: Set<URL> = [],
                      progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> Plan {
        var failures = [String]()
        // A reviewed Add opens just the selected originals in place. Only
        // Copy needs to plan names and include sidecars.
        guard let firstFolder = destination else {
            return Plan(items: files.enumerated().map {
                File(url: $1, name: $1.lastPathComponent, backupName: nil, exact: false, companions: [], family: $0)
            }, failures: [])
        }
        // Never give A.JPG and a.JPG the same destination. Keep each exact
        // spelling with its own sidecar when the folded family is ambiguous.
        let groups = try Self.families(files, failures: &failures).flatMap { family -> [[URL]] in
            guard family.count > 1, Set(family.map { $0.pathExtension.lowercased() }).count < family.count else { return [family] }
            let exact = Dictionary(grouping: family, by: { PathKey($0.deletingPathExtension().path) })
            var seen = Set<PathKey>()
            return family.compactMap { file in
                let key = PathKey(file.deletingPathExtension().path)
                return seen.insert(key).inserted ? exact[key] : nil
            }
        }
        var firstSpace = CardImport.Space(), secondSpace = CardImport.Space()
        let other = second?.destination
        var here = Set<URL>(), there = Set<URL>(), restore = [URL: String](), restoreSecond = [URL: String]()
        let primary = try await names(groups, in: firstFolder, reused: &here, restoring: &restore, progress: progress)
        var backup: [String]?
        if let other { backup = try await names(groups, in: other, reused: &there, restoring: &restoreSecond, progress: progress) }
        var items = [URL: File](), sidecars = [Int: [File]](), waiting = [Int: Int]()
        for (index, group) in groups.enumerated() {
            try Task.checkCancellation()
            var earlier = Earlier()
            let inPlace = group.allSatisfy(here.contains)
            // A retry in place still flushes and admits an interrupted first copy.
            // With two drives that same copy also tells us where to look for its mirror.
            if (!inPlace || other != nil) && wanted.isDisjoint(with: group) {
                earlier = await earlierCopies(group, first: firstFolder, second: other)
            }
            if !inPlace, earlier.first == nil, let url = await unlisted(group) {
                earlier.first = ImportedPhotos.Copy(at: url)
            }
            if !earlier.second, !group.allSatisfy(there.contains), let second {
                earlier.second = await second.unlisted(group) != nil
            }
            let photos = group.filter { $0.pathExtension.lowercased() != "xmp" }
            let formats = photos.map(\.pathExtension)
            var admission = File.Admission.first
            if let saved = try await partner(of: photos) {
                // Flush every member, including XMP, on the drive that
                // owns the pair. Never write to an unselected folder.
                let stem = saved.deletingPathExtension()
                if firstFolder.appending(component: primary[index]) == stem {
                    earlier.first = nil
                } else if let other, let backup, other.appending(component: backup[index]) == stem {
                    earlier.second = false
                    admission = .second
                } else if await complete(group, at: saved) {
                    admission = .verified(stem)
                }
            }
            for file in group {
                let ext = "." + file.pathExtension
                let photo = ext.lowercased() != ".xmp"
                let stamp = try? FileStamp(file)
                let size = stamp?.size ?? 0
                if earlier.first == nil && !here.contains(file) {
                    firstSpace.include(photo: photo, size: size)
                }
                if other != nil && !earlier.second && !there.contains(file) {
                    secondSpace.include(photo: photo, size: size)
                }
                var item = File(url: file, name: restore[file] ?? primary[index] + ext,
                                backupName: restoreSecond[file] ?? backup.map { $0[index] + ext }, exact: group.count > 1,
                                companions: photo ? [] : formats, family: index)
                item.earlier = earlier.first
                item.onSecond = earlier.second
                item.wanted = !inPlace && wanted.contains(file)
                if photo { item.admission = admission }
                if earlier.first != nil || earlier.second || item.admission != .first, let stamp {
                    let hash = try await digest(file, stamp: stamp)
                    item.checked = hash
                    // A checked RAW does not claim its unentered JPEG.
                    if photo, inPlace, admission == .first, await readable(hash, besides: stamp) == nil { item.earlier = nil }
                }
                if item.sidecar { sidecars[index, default: []].append(item) }
                else { items[file] = item; waiting[index, default: 0] += 1 }
            }
        }
        // An XMP file follows its photo, so that Stop leaves whole families behind.
        var ordered = [File]()
        // If two names on the card have identical bytes, restore the edited photo before deduplicating.
        let recovering = Set(restore.keys).union(restoreSecond.keys)
        let order = recovering.isEmpty ? files : files.filter(recovering.contains) + files.filter { !recovering.contains($0) }
        for url in order {
            guard let item = items[url] else { throw Failure("Cannot prepare \(url.lastPathComponent) for import.") }
            ordered.append(item)
            waiting[item.family, default: 0] -= 1
            if waiting[item.family] == 0 { ordered += sidecars[item.family] ?? [] }
        }
        return Plan(items: ordered, failures: failures, first: firstSpace, second: secondSpace)
    }

    package struct Original: Sendable {
        package let source: URL
        package let url: URL
        let digest: String
        let stamp: FileStamp
        fileprivate var prepared: Result<Imaging.Opened, Error>?
    }

    // Only warm the same stamp-keyed digest that planning can supply.
    // Copy still opens the source again, checks its bytes on each drive
    // and rechecks the original before publication. Never cache an XMP.
    package func readAhead(_ file: File?) async {
        guard let file, !file.sidecar, !Task.isCancelled,
              let stamp = try? await FileStamp.read(file.url), !stamp.placeholder else { return }
        _ = try? await digest(file.url, stamp: stamp)
    }

    // Hash the card once for both destinations. A bad drive must not stop
    // the other one. Only the planned copy can enter the project.
    package func copy(_ file: File, second: ImportBatch?) async throws -> (item: Original?, failures: [String], known: Photo?) {
        guard let stamp = try await FileStamp.read(file.url) else { throw Failure("The original is unavailable.") }
        if !file.sidecar { try await engine.checkImportSize(file.url) }
        // Planning may have read this XMP before another editor saved it.
        // A card can give a same-size rewrite the same timestamps.
        let digest = try await file.sidecar ? stamp.originalDigest(file.url) : self.digest(file.url, stamp: stamp)
        if file.earlier != nil || file.onSecond || file.admission != .first {
            guard file.checked == digest else { throw Failure("The original changed during import.") }
            if !file.sidecar { leftOut[file.url] = file.earlier }
        }
        return try await withThrowingTaskGroup(of: (item: Original?, failure: String?).self) { group in
            var primary: Original?
            var failures = [String]()
            var backup = file.onSecond ? nil : second
            func startBackup() {
                guard let drive = backup else { return }
                backup = nil
                group.addTask { try await drive.transferFile(file, stamp, digest, second: true) }
            }
            if file.earlier == nil {
                // One reader on the card. Start the second copy while the
                // first drive flushes and reads back its own file.
                let result = try await transferFile(file, stamp, digest, second: false, afterWrite: startBackup)
                if file.admission == .first { primary = result.item }
                if let failure = result.failure { failures.append(failure) }
            }
            // An existing first copy or an early failure skips the write.
            startBackup()
            for try await result in group {
                if file.admission == .second { primary = result.item }
                if let failure = result.failure { failures.append(failure) }
            }
            if case .verified(let stem) = file.admission {
                let url = stem.appendingPathExtension(file.url.pathExtension)
                guard let copy = held[url], copy.hash == digest else { throw Failure("The checked copy changed or disappeared.") }
                primary = Original(source: file.url, url: url, digest: digest, stamp: copy.stamp)
            }
            // After both copies, so that a lost original is back by now.
            let photo = file.wanted ? nil : await readable(digest, besides: stamp)
            if photo != nil { primary = nil }
            if let item = primary, !queued.insert(item.stamp.identity).inserted { primary = nil }
            return (primary, failures, photo)
        }
    }

    private func transferFile(_ file: File, _ stamp: FileStamp, _ digest: String, second: Bool,
                              afterWrite: () -> Void = {}) async throws -> (item: Original?, failure: String?) {
        try Task.checkCancellation()
        do {
            let name = second ? file.backupName ?? file.name : file.name
            let item = try await transfer(file.url, source: stamp, digest: digest, name: name, exact: file.exact, companions: file.companions, afterWrite: afterWrite)
            return (item, nil)
        } catch is CancellationError { throw CancellationError() }
        catch {
            let label = second ? "Second copy" : "Destination"
            return (nil, "\(file.url.path) · \(label) \(destination?.path ?? "") · \(error.localizedDescription)")
        }
    }

    package func transfer(_ url: URL, flush: @Sendable (Int32) throws -> Void = Imaging.flush) async throws -> Original? {
        guard let stamp = try await FileStamp.read(url) else { throw Failure("The original is unavailable.") }
        return try await transfer(url, source: stamp, digest: stamp.originalDigest(url), name: url.lastPathComponent, exact: false, flush: flush)
    }

    private func transfer(_ url: URL, source: FileStamp, digest: String, name: String, exact: Bool, companions: [String] = [],
                          flush: @Sendable (Int32) throws -> Void = Imaging.flush, afterWrite: () -> Void = {}) async throws -> Original? {
        if let unavailable { throw Failure(unavailable) }
        if let expected = known[PathKey(url.path)] {
            if digest != expected {
                guard let photo = originals[expected]?.first(where: { $0.id == PathKey(url.path) }),
                      try await source.identity(url, of: photo, digest: digest).verified else {
                    throw Failure("The original at this path has changed. Existing edits were preserved.")
                }
            }
            if destination == nil { return nil }
        }
        let target = destination?.appending(component: name) ?? url
        var recovered = false
        if let destination {
            let device = try checkFolder(destination)
            try await indexCandidates(Int(source.size))
            let targetStamp = try FileStamp(target)
            if exact, let stamp = targetStamp,
               verified[digest]?.contains(where: { $0.url == target && $0.stamp == stamp }) != true {
                verified[try await self.digest(target, stamp: stamp), default: []].append((target, stamp))
            }
            // A prior lookup may have hashed this file for another same-size original.
            // Stale matches cannot justify skipping a transfer.
            let matches = try verified[digest]?.compactMap { match -> (url: URL, stamp: FileStamp)? in
                guard match.stamp.identity.device == device, match.stamp.identity != source.identity,
                      !exact || match.stamp.identity == targetStamp?.identity,
                      let current = try match.stamp.refreshed(match.url, digest: digest) else { return nil }
                var relation = FileManager.URLRelationship.other
                try FileManager.default.getRelationship(&relation, ofDirectoryAt: destination, toItemAt: match.url)
                return relation == .contains ? (match.url, current) : nil
            } ?? []
            if let match = matches.first(where: { known[PathKey($0.url.path)] == digest })
                ?? matches.first(where: { $0.stamp.identity == targetStamp?.identity }) ?? matches.first {
                // A failed directory flush can leave a complete file behind.
                let file = try FolderDiscovery.openLocal(match.url)
                defer { try? file.close() }
                let folder = try FolderDiscovery.openLocal(match.url.deletingLastPathComponent(), directory: true)
                defer { try? folder.close() }
                try flush(file.fileDescriptor)
                try flush(folder.fileDescriptor)
                guard let checked = try match.stamp.refreshed(match.url, digest: digest, file: file) else {
                    throw Failure("The destination changed during import.")
                }
                guard try await source.recheckOriginal(url, digest: digest) != nil else { throw Failure("The original changed during import.") }
                if checked != match.stamp {
                    hashes[checked] = digest
                    if let index = verified[digest]?.firstIndex(where: { $0.url == match.url }) {
                        verified[digest]?[index].stamp = checked
                    }
                }
                receipts[match.url] = (checked, digest)
                // Recover only a copy outside the project at the exact destination.
                if known[PathKey(match.url.path)] == digest || checked.identity != targetStamp?.identity { return nil }
                guard try checked.refreshed(target, digest: digest, file: file) != nil else {
                    throw Failure("The destination changed during import.")
                }
                if known[PathKey(target.path)] == digest { return nil }
                guard known[PathKey(match.url.path)] == nil else { throw Failure("Another photo in this project already uses this destination.") }
                receipts[target] = (checked, digest)
                recovered = true
            }
            if let saved = known[PathKey(target.path)], saved != digest || targetStamp != nil {
                throw Failure("Another photo in this project already uses this destination.")
            }
        }
        if destination != nil, !recovered {
            let stamp = try await Imaging.copyVerified(url, to: target, expected: digest, in: directory?.handle, flush: flush, afterWrite: afterWrite, beforePublish: {
                guard try await source.recheckOriginal(url, digest: digest) != nil else { throw Failure("The original changed during import.") }
                // Each drive has its own receipts. A JPEG cannot vouch for a
                // competing RAW with the same stem, even on a successful retry.
                for ext in companions {
                    let original = target.deletingPathExtension().appendingPathExtension(ext)
                    let copy = receipts[original] ?? receipts.first(where: { $0.key.path.caseInsensitiveCompare(original.path) == .orderedSame })?.value
                    guard let checked = copy, try checked.stamp.refreshed(original, digest: checked.hash) != nil else {
                        throw Failure("The matching original was not verified.")
                    }
                }
            })
            receipts[target] = (stamp, digest)
            if target.pathExtension.lowercased() == "xmp" { newSidecars.insert(url) }
            else { newPhotos.insert(url) }
            verified[digest, default: []].append((target, stamp))
        } else if destination == nil {
            guard try await source.recheckOriginal(url, digest: digest) != nil else { throw Failure("The original changed during import.") }
        }
        guard let stamp = try (receipts[target]?.stamp ?? source).refreshed(target, digest: digest) else {
            throw Failure("The destination changed during import.")
        }
        if destination != nil {
            receipts[target] = (stamp, digest)
            if known[PathKey(target.path)] == digest { return nil }
        }
        return Original(source: url, url: target, digest: digest, stamp: stamp)
    }

    // Open the copies already checked. A slow card must not delay a ready
    // photo, nor a faster reader publish ahead of its neighbour.
    package func forOpening(_ items: ArraySlice<Original>,
                            visit: @MainActor @Sendable (Int, Original) async throws -> Bool) async rethrows {
        guard let first = items.first else { return }
        var start = items.startIndex
        if start == 0 {
            guard try await visit(0, first) else { return }
            start += 1
        }
        guard start < items.endIndex else { return }
        let remaining = items[start...]
        guard destination != nil,
              remaining.contains(where: { Imaging.raw.contains($0.url.pathExtension.lowercased()) }),
              remaining.allSatisfy({ item in
                  let ext = item.url.pathExtension.lowercased()
                  return item.stamp.identity.device == first.stamp.identity.device && item.stamp.size <= 128 << 20 &&
                      (Imaging.raw.contains(ext) || ext == "jpg" || ext == "jpeg")
              }), Imaging.internalDrive(first.url) else {
            for i in remaining.indices {
                guard try await visit(i, items[i]) else { return }
            }
            return
        }
        // Only one read may race the first edit.
        let adaptive = engine.memory < 24 << 30
        if start == 1 {
            // Keep the usual serial path through the first edit. Taking
            // a read-ahead slot here would stall a single reader too.
            let second = if adaptive { items[1] } else { await prepare(items[1], using: engine) }
            guard try await visit(1, second) else { return }
            start += 1
        }
        guard start < items.endIndex else { return }
        let width = min(adaptive ? 2 : 4, items.endIndex - start)
        let readers = [engine] + (1..<width).map { _ in Imaging(sharingContextWith: engine) }
        try await withThrowingTaskGroup(of: (Int, Original).self) { group in
            // Refill each reader only after its result has been published.
            var next = start, ready = [Int: Original]()
            for i in start..<items.endIndex {
                // During edits return to the usual single reader. Nothing
                // from the read-ahead window can be in flight when next == i.
                if adaptive && next == i && !PhotoBudget.idle {
                    guard try await visit(i, items[i]) else { return }
                    next += 1
                    continue
                }
                // Drain both slots together on a smaller Mac. Rolling the
                // second reader forward would mark both reads as spare.
                let end = adaptive && next > i ? next : min(i + width, items.endIndex)
                while next < end {
                    let slot = next, reader = readers[slot % width]
                    let spare = adaptive && slot != i
                    if spare && !PhotoBudget.idle { break }
                    group.addTask {
                        await PhotoBudget.$spare.withValue(spare) {
                            (slot, await self.prepare(items[slot], using: reader))
                        }
                    }
                    next += 1
                }
                while ready[i] == nil, let (slot, item) = try await group.next() { ready[slot] = item }
                guard let item = ready.removeValue(forKey: i), try await visit(i, item) else {
                    group.cancelAll()
                    return
                }
            }
        }
    }

    private nonisolated func prepare(_ item: Original, using reader: Imaging) async -> Original {
        // A JPEG beside a RAW can be larger than the 64 MP RAW allowance.
        let ext = item.url.pathExtension.lowercased()
        let pixels = Imaging.raw.contains(ext) && !Imaging.checksSensor(ext) ? 64e6 : max(64e6, await Imaging.headerPixels(item.url) ?? 0)
        let bytes = UInt64(min(12e9, pixels * 32 + Double(item.stamp.size)))
        let release = await PhotoBudget.start(.importing, bytes: bytes, memory: engine.memory)
        defer { release() }
        var copy = item
        do {
            try PhotoBudget.checkReader()
            copy.prepared = .success(try await release.hold {
                try await reader.read(item.url, digest: item.digest, photographer: photographer, camera: cameraFirst)
            })
        } catch is CancellationError where PhotoBudget.spare && !Task.isCancelled {
            // The second reader yielded. Open in order on the first reader.
            return item
        } catch { copy.prepared = .failure(error) }
        return copy
    }

    package func open(_ item: Original, viewer: Imaging? = nil, publish: @MainActor @Sendable (Photo, _ unread: Bool) async throws -> Bool) async throws -> Photo? {
        try Task.checkCancellation()
        let opened = if let prepared = item.prepared { try prepared.get() }
                    else { try await engine.read(item.url, digest: item.digest, photographer: photographer, camera: cameraFirst) }
        guard let current = try await item.stamp.recheckOriginal(item.url, digest: item.digest) else {
            throw Failure("The file changed during import.")
        }
        // The other drive and verified earlier copies keep their own receipts.
        if receipts[item.url] != nil { receipts[item.url] = (current, item.digest) }
        try Task.checkCancellation()
        let photo = opened.photo
        let added = try await publish(photo, opened.camera)
        if added, let frame = opened.reduced {
            viewer?.engine.reductions.offer(frame, for: photo, stamp: current)
        }
        known[photo.id] = photo.digest
        return added ? photo : nil
    }
}
