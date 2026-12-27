import CryptoKit
import Foundation
import GrainZig
import ImageIO

package enum ExportConflict: String, CaseIterable, Codable, Sendable {
    case skip = "Skip", number = "Add a number", replace = "Replace after asking"
}

package enum ExportFormat: String, CaseIterable, Codable, Sendable {
    case jpeg = "JPEG", tiff = "TIFF", raw = "Original RAW", both = "JPEG + RAW"

    package var includesJPEG: Bool { self == .jpeg || self == .both }
    package var includesOriginal: Bool { self == .raw || self == .both }
}

package enum ExportSpace: String, CaseIterable, Codable, Sendable {
    case proPhoto = "ProPhoto RGB", displayP3 = "Display P3", sRGB = "sRGB"

    var space: CGColorSpace? {
        switch self {
        case .proPhoto: Imaging.proPhotoSpace()
        case .displayP3: CGColorSpace(name: CGColorSpace.displayP3)
        case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)
        }
    }
}

package struct Delivery: Sendable {
    fileprivate struct Output: Sendable {
        var source: Photo
        var name: String
        let kind: Kind
        var replacing: (@Sendable (URL, FileStamp, Int32, (URL) throws -> Bool) throws -> String)?
        var previous: (stamp: FileStamp, digest: String)?
        var skip: String?
        var problem: String?
    }
    fileprivate enum Kind { case jpeg, tiff, original }

    fileprivate var outputs = [Output]()
    fileprivate var missingRaw: String?
    package var photoIDs: [Photo.ID] { outputs.map(\.source.id) }
    package var filenames: [String] { outputs.map(\.name) }
}

// Only the rendering branch can create a handoff. Recheck the output after
// the entire batch, since another app may replace an early file meanwhile.
package struct RenderedJPEG: Sendable {
    private let url: URL
    private let stamp: FileStamp

    fileprivate init(_ output: URL, stamp: FileStamp) {
        url = output
        self.stamp = stamp
    }

    package func verifiedURL() throws -> URL {
        guard !stamp.placeholder, try FileStamp(url) == stamp,
              url.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL else {
            throw Failure("The exported file \(url.lastPathComponent) changed. Post-processing stopped.")
        }
        return url
    }
}

extension Imaging {
    // Once the old file has moved, finish or restore it even on cancellation.
    package static func publishOrRestore(_ staged: URL, to destination: URL, backup: URL,
                                         verify: () throws -> Void) throws {
        do {
            try verify()
            try publishExclusive(staged.path, to: destination.path)
        } catch {
            do { try publishExclusive(backup.path, to: destination.path) }
            catch {
                throw Failure("Could not restore the previous file. Check \(backup.lastPathComponent) and \(staged.lastPathComponent).")
            }
            throw error
        }
    }
}

private func replace(_ url: URL, confirmed: FileStamp, with temporary: URL, stamp: FileStamp, fd: Int32,
                     reserved: Set<String>, original: (URL) throws -> Bool, trash: (URL) throws -> Void) throws -> String {
    let stem = url.deletingPathExtension().lastPathComponent
    var number = 2
    let previous = try FolderDiscovery.openLocal(url)
    defer { try? previous.close() }
    let oldFD = previous.fileDescriptor
    func checkConfirmed() throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              try FileStamp(url) == confirmed else { throw Failure("File changed since confirmation.") }
    }
    func moveAside(_ source: URL) throws -> URL {
        while true {
            let name = try numbered(stem, number) + "." + url.pathExtension
            number += 1
            if reserved.contains(name.lowercased()) { continue }
            let destination = url.deletingLastPathComponent().appending(path: name)
            if try original(destination) { continue }
            if source == url { try checkConfirmed() }
            do { try Imaging.publishExclusive(source.path, to: destination.path) }
            catch POSIXError.EEXIST { continue }
            return destination
        }
    }

    // A crash between moves leaves two complete, numbered photos.
    let staged = try moveAside(temporary)
    var backup = staged
    do {
        guard let ready = try FileStamp(staged), stamp.matchesMovedFile(ready, descriptor: fd) else {
            throw Failure("File changed during export.")
        }
        try checkConfirmed()
        if renamex_np(staged.path, url.path, UInt32(RENAME_SWAP)) != 0 {
            guard errno == ENOTSUP || errno == EOPNOTSUPP else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            backup = try moveAside(url)
            try Imaging.publishOrRestore(staged, to: url, backup: backup) {
                guard let old = try FileStamp(backup), confirmed.matchesMovedFile(old, descriptor: oldFD),
                      try FileStamp(staged) == ready else { throw Failure("File changed during replacement.") }
            }
        }
    } catch {
        // If another writer prevented restoration, keep both numbered files.
        let restored = (try? FileStamp(url)).map { confirmed.matchesMovedFile($0, descriptor: oldFD) } == true
        if backup == staged || restored, let pending = try? FileStamp(staged), stamp.matchesMovedFile(pending, descriptor: fd) {
            unlink(staged.path)
        }
        throw error
    }
    let name = backup.lastPathComponent
    guard let old = try FileStamp(backup), confirmed.matchesMovedFile(old, descriptor: oldFD),
          let published = try FileStamp(url), stamp.matchesMovedFile(published, descriptor: fd) else {
        throw Failure("File changed during replacement. Check \(name).")
    }
    do {
        try trash(backup)
        return "Previous file is in the Trash."
    } catch { return "Previous file kept as \(name)." }
}

private extension FileStamp {
    // A name change can give even the same open file a different number.
    func matchesMovedFile(_ moved: FileStamp, descriptor: Int32) -> Bool {
        var info = stat()
        return moved.size == size && moved.seconds == seconds && moved.nanos == nanos &&
            fstat(descriptor, &info) == 0 && info.st_nlink == 1 &&
            moved.identity == Identity(device: info.st_dev, inode: info.st_ino)
    }
}

package struct DeliveryReport: Sendable {
    package fileprivate(set) var renderedJPEG: RenderedJPEG?
    package fileprivate(set) var written = [URL]()
    package fileprivate(set) var replaced = [URL: String]()
    package fileprivate(set) var skipped = [String]()
    package fileprivate(set) var lightroomNotes = [String]()
    package fileprivate(set) var recordFailures = [String]()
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
    package fileprivate(set) var fingerprints = [URL: Data]()

    fileprivate mutating func finish(_ input: Data, picture: Data?, at url: URL, output: Delivery.Output, options: ExportOptions,
                                        journal: Catalogue.Journal?) async throws {
        guard !input.isEmpty else { throw Failure("The exported file is empty.") }
        var digest = Data(SHA256.hash(data: input))
        if output.kind == .original && digest.map({ String(format: "%02x", $0) }).joined() != output.source.digest {
            throw Failure.changedOriginal
        }
        let folder = url.deletingLastPathComponent()
        let transfer: LightroomCopy?
        if output.kind == .original && options.writesLightroomEdits {
            guard output.replacing == nil, folder.resolvingSymlinksInPath().path.lowercased() !=
                    output.source.url.resolvingSymlinksInPath().deletingLastPathComponent().path.lowercased() else {
                throw Failure("Choose a different folder for Lightroom copies.")
            }
            guard let source = CGImageSourceCreateWithData(input as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                throw Failure("Could not read the original orientation.")
            }
            transfer = try LightroomCopy(output.source, data: input, orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1)
            if let transfer, transfer.sidecar == nil { digest = Data(SHA256.hash(data: transfer.raw)) }
        } else { transfer = nil }
        let data = transfer?.raw ?? input
        let expected = digest.map { String(format: "%02x", $0) }.joined()
        try Task.checkCancellation()
        let temporary = url.deletingLastPathComponent().appending(path: ".\(UUID())")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        defer {
            var current = stat()
            if fstat(fd, &info) == 0, lstat(temporary.path, &current) == 0,
               current.st_ino == info.st_ino, current.st_dev == info.st_dev {
                unlink(temporary.path)
            }
            try? file.close()
        }
        try file.write(contentsOf: data)
        try Imaging.flush(fd)
        try file.seek(toOffset: 0)
        // Allocating the first cluster can change the file number on a card.
        guard try Imaging.digest(file) == expected, fstat(fd, &info) == 0, let stamp = try FileStamp(temporary),
              stamp.identity == .init(device: info.st_dev, inode: info.st_ino) else {
            throw Failure("File changed during export.")
        }
        if let previous = output.previous {
            guard try FileStamp(url) == previous.stamp,
                  try previous.stamp.verifiedDigest(url) == previous.digest else { throw Failure("File changed since confirmation.") }
        }
        let xmp = url.deletingPathExtension().appendingPathExtension("xmp")
        let staged = folder.appending(path: ".\(UUID().uuidString)")
        let sidecar = transfer?.sidecar
        if let sidecar { try sidecar.write(to: staged, options: .withoutOverwriting) }
        defer { if sidecar != nil { unlink(staged.path) } }
        @Sendable func publish(original: (URL) throws -> Bool) throws -> (FileStamp, String?) {
            try Task.checkCancellation()
            guard try FileStamp(temporary) == stamp else { throw Failure("File changed during export.") }
            guard try !original(url) else { throw Failure("Original photo protected.") }
            if transfer != nil {
                guard try !original(xmp), !LightroomCopy.occupied(url) else {
                    throw Failure("A photo or Lightroom file already has this name.")
                }
            }
            let previous = try output.replacing?(temporary, stamp, fd, original)
            if previous == nil { try Imaging.publishExclusive(temporary.path, to: url.path) }
            guard let published = try FileStamp(url), stamp.matchesMovedFile(published, descriptor: fd) else {
                throw Failure("File changed after export." + (previous.map { " " + $0 } ?? ""))
            }
            if let sidecar {
                do {
                    guard try Data(contentsOf: staged) == sidecar, try FileStamp(url) == published else {
                        throw Failure("Files changed during export.")
                    }
                    try Imaging.publishExclusive(staged.path, to: xmp.path)
                } catch {
                    // Never delete a file that another writer has substituted.
                    guard (try? FileStamp(url)) == published, unlink(url.path) == 0 else {
                        throw Failure("Could not save the Lightroom edits. Check \(output.name).")
                    }
                    throw error
                }
            }
            return (published, previous)
        }
        let result: (FileStamp, String?)
        if let journal {
            let receipt = try await journal.finish(output.source, options: options, digest: digest,
                filename: url.lastPathComponent, bytes: data.count, picture: picture, publish: publish)
            result = receipt.publication
            if let warning = receipt.warning { recordFailures.append(warning) }
        } else {
            result = try publish { _ in false }
        }
        replaced[url] = result.1
        if output.kind == .jpeg { renderedJPEG = RenderedJPEG(url, stamp: result.0) }
        fingerprints[url] = digest
        written.append(url)
        if let transfer, !transfer.differences.isEmpty {
            lightroomNotes.append(output.name + " · " + transfer.differences.joined(separator: ". "))
        }
    }
}

extension Photo {
    package var isRaw: Bool { Imaging.raw.contains(url.pathExtension.lowercased()) }
    // Saved settings can be dormant on this photo. Only rendering changes affect pairing.
    var hasDeliveryEdits: Bool {
        let finish = edits.finishing ?? FinishingEdits()
        return edits.modifiedGroups.contains { group in
            switch group {
            case .parametricCurve: edits.curves?.hasParametricAdjustments == true
            case .grading: edits.colour?.hasGrading == true
            case .sharpening: finish.sharpen > 0
            case .luminanceNoise: finish.luminance > 0
            case .colorNoise: finish.chroma > 0
            case .lensVignette: finish.lensAmount != 0
            case .vignette: finish.amount != 0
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
        guard let orientation = originalOrientation else { return true }
        return (5...8).contains(orientation) ? sideways : upright
    }

    var originalOrientation: Int? {
        guard let stamp = try? FileStamp(url), !stamp.placeholder,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return properties[kCGImagePropertyOrientation] as? Int ?? 1
    }

    var isJPEG: Bool { ["JPG", "JPEG"].contains(format) }
}

extension ExportOptions {
    private struct Output: Decodable {
        let source: Int
        let jpeg, raw: Int?
        let name: String
    }

    package func filenames(_ selection: [Photo]) throws -> [String] {
        try plan(selection, namesOnly: true).flatMap(\.filenames)
    }

    package func plan(_ selection: [Photo], namesOnly: Bool = false) throws -> [Delivery] {
        let prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.contains("/"), !prefix.contains(":"), !prefix.utf8.contains(0) else {
            throw Failure("Choose a prefix without path separators.")
        }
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
        let batch = sg_delivery_batch(prefix: fields.put(prefix), first: Int64(startNumber),
                                      padded: padSequence, jpeg: format != .raw)
        var size = 0
        guard let result = sg_delivery_plan(fields.bytes, inputs, inputs.count, batch, &size) else {
            if size == 1 { throw Failure("Choose a positive start number that fits the whole sequence.") }
            throw Failure("Could not prepare the export.")
        }
        defer { sg_bytes_free(result, size) }
        let bytes = Data(bytesNoCopy: result, count: size, deallocator: .none)
        return try JSONDecoder().decode([Output].self, from: bytes).map { plan in
            let source = selection[plan.source]
            var item = Delivery()
            let raw = plan.raw.map { selection[$0] }
            if format.includesJPEG, let slot = plan.jpeg {
                var jpeg = selection[slot]
                if !namesOnly, slot != plan.raw, let raw, raw.hasDeliveryEdits, !jpeg.hasDeliveryEdits { jpeg = raw }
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
    package var folder: URL { location.folder }
    package let options: ExportOptions

    // Remember the destination and choices, never a selection or an authorisation to replace files.
    package struct Previous: Codable, Sendable {
        fileprivate let location: WriteLocation
        package let options: ExportOptions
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
        return remaining.isEmpty ? nil : DeliveryBatch(plans: remaining, location: location, options: options)
    }

    package var replacements: [String] {
        plans.flatMap { $0.outputs.compactMap { $0.replacing == nil ? nil : $0.name } }
    }
    package var count: Int { plans.count }
    package var photoIDs: [Photo.ID] { plans.flatMap(\.photoIDs) }
    package func workers(memory: UInt64) -> Int {
        // Stop after a confirmed replacement before touching the next file.
        guard replacements.isEmpty else { return 1 }
        let pixels = plans.flatMap(\.outputs).map {
            let size = $0.source.width.multipliedReportingOverflow(by: $0.source.height)
            return size.overflow ? Int.max : size.partialValue
        }.max() ?? 0
        return sg_delivery_workers(memory, pixels, Int(Imaging.bytesPerPixel))
    }
}

private func numbered(_ stem: String, _ number: Int) throws -> String {
    var bytes = [UInt8](repeating: 0, count: stem.utf8.count + 21)
    let count = sg_delivery_number(stem, number, &bytes, bytes.count)
    guard count > 0 else { throw Failure("Could not number the exported files.") }
    return String(decoding: bytes.prefix(count), as: UTF8.self)
}

extension Imaging {
    package func prepareExport(_ selection: [Photo], catalogue: [Photo],
                               repeating previous: DeliveryBatch.Previous) throws -> DeliveryBatch? {
        let location = previous.location
        let folder = URL(fileURLWithPath: location.folder.path, isDirectory: true)
        guard !location.disconnected, folder.resolvingSymlinksInPath().path == folder.path,
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return try prepareExport(selection, catalogue: catalogue, folder: folder, options: previous.options)
    }

    // Snapshot existing files before the single confirmation. Never extend
    // permission to another file which appears while a batch is running.
    package func prepareExport(_ selection: [Photo], catalogue: [Photo], folder: URL, options: ExportOptions,
                               trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws -> DeliveryBatch {
        let folder = folder.standardizedFileURL.resolvingSymlinksInPath()
        let location = WriteLocation(folder)
        var plans = try options.plan(selection)
        var protected = Set<String>(), originals = Set<FileStamp.Identity>()
        for photo in catalogue + selection {
            try Task.checkCancellation()
            let path = photo.url.standardizedFileURL.resolvingSymlinksInPath()
            if path.deletingLastPathComponent().path.lowercased() == folder.path.lowercased() {
                protected.insert(path.lastPathComponent.lowercased())
            }
            if options.conflict == .replace, let stamp = try? FileStamp(path) { originals.insert(stamp.identity) }
        }
        var stems = Set<String>()
        if options.writesLightroomEdits {
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            stems = Set((files + Array(protected)).compactMap { name in
                let file = name.lowercased() as NSString
                return LightroomCopy.extensions.contains(file.pathExtension) ? file.deletingPathExtension : nil
            })
        }
        var reserved = protected.union(plans.flatMap(\.filenames).map { $0.lowercased() })
        var planned = Set<String>()
        if options.writesLightroomEdits {
            planned = Set(plans.flatMap(\.filenames).map { ($0.lowercased() as NSString).deletingPathExtension })
        }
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
                    output.name = name
                    if !exists && code != ENOENT && !protected.contains(name.lowercased()) {
                        output.problem = location.exportFailure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
                        resolved.append(output)
                        continue
                    }
                    let linked = info.st_nlink != 1 || info.st_mode & S_IFMT != S_IFREG
                    let original = protected.contains(name.lowercased()) ||
                        (exists && originals.contains(.init(device: info.st_dev, inode: info.st_ino)))
                    if options.writesLightroomEdits && (stems.contains(base.lowercased()) ||
                        (suffix > 1 && planned.contains(base.lowercased()))) {
                        if options.conflict == .number { suffix += 1; continue retry }
                        output.skip = "A photo or Lightroom file already has this name."
                        resolved.append(output)
                        continue
                    }
                    let occupied = exists || (suffix > 1 && reserved.contains(name.lowercased()))
                    switch Int(sg_delivery_conflict(options.conflict == .number, options.conflict == .replace && !options.writesLightroomEdits,
                                                    occupied, original, !linked)) {
                    case SG_NUMBER: suffix += 1; continue retry
                    case SG_ORIGINAL: output.skip = "Original photo protected."
                    case SG_SKIP: output.skip = "Already exists."
                    case SG_LINK: output.skip = "Cannot replace links or folders."
                    case SG_REPLACE:
                        guard let stamp = try FileStamp(url), !stamp.placeholder,
                              stamp.identity == FileStamp.Identity(device: info.st_dev, inode: info.st_ino) else {
                            output.skip = "File changed or unavailable."
                            resolved.append(output)
                            continue
                        }
                        // A same-size rewrite can share both timestamps on a card.
                        // Hash outside the catalogue transaction on coarse clocks.
                        if stamp.nanos % 1_000_000 == 0 && stamp.changeNanos % 1_000_000 == 0 {
                            guard let digest = try? stamp.verifiedDigest(url) else {
                                try Task.checkCancellation()
                                output.problem = "Cannot verify the previous file."
                                resolved.append(output)
                                continue
                            }
                            output.previous = (stamp, digest)
                        }
                        output.replacing = { [reserved] temporary, finished, fd, original in
                            try replace(url, confirmed: stamp, with: temporary, stamp: finished, fd: fd, reserved: reserved, original: original, trash: trash)
                        }
                    default: break
                    }
                    resolved.append(output)
                }
                if options.writesLightroomEdits { planned.insert(base.lowercased()) }
                plans[i].outputs = resolved
                if suffix > 1 { for output in resolved { reserved.insert(output.name.lowercased()) } }
                break
            }
        }
        return DeliveryBatch(plans: plans, location: location, options: options)
    }

    package func deliver(_ item: Delivery, folder: URL, options: ExportOptions,
                         journal: Catalogue.Journal? = nil) async throws -> DeliveryReport {
        try Task.checkCancellation()
        return try await deliver(item, location: WriteLocation(folder), options: options, journal: journal)
    }

    private func deliver(_ item: Delivery, location: WriteLocation, options: ExportOptions,
                         journal: Catalogue.Journal?) async throws -> DeliveryReport {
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
            do {
                try Task.checkCancellation()
                if output.replacing == nil, FileManager.default.fileExists(atPath: destination.path) {
                    report.skipped.append("\(output.name) · Already exists.")
                    continue
                }
                let (data, picture) = try render(output, options: options)
                guard !location.disconnected else { throw POSIXError(.ENODEV) }
                try await report.finish(data, picture: picture, at: destination, output: output, options: options, journal: journal)
            } catch is CancellationError {
                report.missing.append(.init(output: output, reason: nil))
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                report.missing.append(.init(output: output, reason: "Original missing. Reconnect the drive or locate the original in Library."))
            } catch {
                report.missing.append(.init(output: output, reason: location.exportFailure(error)))
            }
        }
        return report
    }

    private func render(_ output: Delivery.Output, options: ExportOptions) throws -> (Data, Data?) {
        let photo = output.source
        let credit = options.includeCredit ? photo : nil
        if output.kind == .original { return (try Data(contentsOf: photo.url), nil) }
        return try autoreleasepool {
            if output.kind == .jpeg {
                let image = try exportFrame(photo, edge: options.longEdge, format: .RGBA8)
                return (try exportJPEG(image, options: options, credit: credit), Picture(image)?.signature)
            }
            guard let space = options.space.space else { throw Failure("\(options.space.rawValue) is unavailable on this Mac.") }
            let image = try exportFrame(photo, edge: options.longEdge, format: .RGBA16, outputSpace: space)
            try Task.checkCancellation()
            return (try exportTIFF(image, credit: credit), Picture(image)?.signature)
        }
    }
}

extension Imaging {
    // Each Imaging actor serialises its own decoder. Submit one more item
    // only when that actor has released the previous render.
    package nonisolated func export(_ batch: DeliveryBatch, journal: Catalogue.Journal? = nil,
                                    progress: @MainActor @Sendable (Int, [Photo.ID], Set<Photo.ID>) -> Void = { _, _, _ in }) async throws -> [DeliveryReport] {
        let options = batch.options
        let workers = batch.workers(memory: memory)
        return try await withThrowingTaskGroup(of: (Int, Imaging, DeliveryReport).self) { group in
            var results = [DeliveryReport](repeating: DeliveryReport(), count: batch.count)
            var queue = JobQueue(count: batch.count, workers: workers)
            func submit(_ worker: Imaging) {
                guard let i = queue.next() else { return }
                group.addTask(priority: .utility) {
                    let result = try await worker.deliver(batch.plans[i], location: batch.location, options: options, journal: journal)
                    return (i, worker, result)
                }
            }
            // Leave the viewer's actor free for navigation and Develop.
            for _ in 0..<min(workers, batch.count) { submit(Imaging(exportingWith: self)) }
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
