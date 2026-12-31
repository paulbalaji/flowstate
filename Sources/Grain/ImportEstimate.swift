import Foundation

/// One listing of the card. Selecting photos only sums the matches made when the folders were chosen.
/// These matches are never accepted as receipts. Before writing, ImportBatch checks contents and space together.
package actor ImportEstimate {
    private let read: @Sendable (URL) -> Header?
    package init() { read = Self.readHeader }
    init(read: @escaping @Sendable (URL) -> Header?) { self.read = read }

    struct Header: Equatable, Sendable {
        let time: String, camera: String, serial: String?, fraction: String?
        init(_ photo: Photo) {
            (time, camera, serial, fraction) = (photo.capture, photo.camera, photo.exif?.serial, photo.exif?.subsecond)
        }

        /// Whether it says when and with what the photo was taken.
        var identified: Bool { !time.isEmpty && !camera.isEmpty }

        /// Another second, camera or serial number. New metadata in a DNG can change the fraction of the second.
        func contradicts(_ other: Header) -> Bool {
            [(time, other.time), (camera, other.camera), (serial ?? "", other.serial ?? "")].contains { !$0.isEmpty && !$1.isEmpty && $0 != $1 }
        }

        /// Whether two files hold the same photo. Unknown if nothing contradicts, but one side leaves out the second, the
        /// camera or its serial number, or only one has the fraction of the second. Every caller has to say what that means to it.
        enum Answer { case same, different, unknown }

        func compared(to other: Header) -> Answer {
            if contradicts(other) || fraction != nil && other.fraction != nil && fraction != other.fraction { return .different }
            let known = [self, other].allSatisfy { $0.identified && $0.serial?.isEmpty == false }
            return known && fraction == other.fraction ? .same : .unknown
        }
    }

    private enum Match { case absent, same, different, unknown }
    private struct Copy {
        let inside: Bool
        let matches: [Match]
    }

    private struct Shot {
        let files: [URL], sizes: [Int64], photos: Int
        let paired: Bool
        var first = [Copy](), second = [Copy]()

        func count(_ indices: [Int], among copies: [Copy], into space: inout CardImport.Space) {
            var best: Copy?, uncertain = false
            for copy in copies {
                if indices.allSatisfy({ copy.matches[$0] == .same }) { return }
                if indices.contains(where: { copy.matches[$0] == .unknown }) { uncertain = true }
                // Only a compatible partial shot in the chosen folder can be completed in place.
                if copy.inside, indices.allSatisfy({ copy.matches[$0] == .same || copy.matches[$0] == .absent }),
                   indices.contains(where: { $0 < photos && copy.matches[$0] == .same }) { best = copy }
            }
            let before = space.count
            for i in indices where best?.matches[i] != .same {
                let photo = i < photos && (!paired || space.count == before)
                if i < photos && !photo { space.pairs += 1 }
                space.include(photo: photo, size: sizes[i], uncertain: uncertain)
            }
        }
    }

    private var headers = [URL: Header?](), whole = [FileStamp: String]()
    private var mounts = 0
    private var folders = [URL](), shots = [Shot]()

    func header(_ url: URL) -> Header? {
        if let value = headers[url] { return value }
        let value = read(url)
        headers[url] = .some(value)
        return value
    }

    /// Read a whole file from the card once per listing, however often the photographer looks at it.
    func contents(_ url: URL, _ stamp: FileStamp) async throws -> String {
        if let known = whole[stamp] { return known }
        let hash = try await stamp.originalDigest(url)
        whole[stamp] = hash
        return hash
    }

    static func readHeader(_ url: URL) -> Header? {
        autoreleasepool {
            guard let properties = Photo.properties(at: url) else { return nil }
            return Header(Imaging.details(url, properties: properties, digest: "", photographer: "", correctable: false, width: 0, height: 0))
        }
    }

    /// `known` is the original that the listing found for this file.
    private func compare(_ source: URL, size: Int64, to target: URL, known: URL?, digests: inout [FileStamp: String]) async -> Match {
        guard let stamp = try? FileStamp(target) else { return .absent }
        guard !stamp.placeholder, stamp.size == size else { return .different }
        if source.pathExtension.lowercased() == "xmp" {
            return FileManager.default.contentsEqual(atPath: source.path, andPath: target.path) ? .same : .different
        }
        // Where the headers left something out, the listing has compared contents.
        if known?.path == target.path { return .same }
        guard let a = header(source), !a.time.isEmpty, let b = header(target), !b.time.isEmpty else {
            // Size alone cannot distinguish undated photos. Read a matching candidate
            // once while preparing the folders, never on a change of tick.
            guard let original = try? FileStamp(source), !original.placeholder else { return .unknown }
            if digests[original] == nil { digests[original] = try? await original.originalDigest(source) }
            if digests[stamp] == nil { digests[stamp] = try? await stamp.originalDigest(target) }
            guard let left = digests[original], let right = digests[stamp] else { return .unknown }
            return left == right ? .same : .different
        }
        switch a.compared(to: b) {
        case .same: return .same
        case .different: return .different
        // Copy reads both files to find out. An estimate that did would take as long.
        case .unknown: return .unknown
        }
    }

    /// Index earlier shoots and numbered names once. An unlisted second copy may be beside a different shoot.
    private func prepare(_ files: [URL], first: URL, second: URL?, targets: [URL], known: [URL: ImportedPhotos.Copy],
                         library: [Photo], engine: Imaging) async throws -> [Shot] {
        var failures = [String](), result = [Shot](), drives = CardImport.Drives()
        let groups = try ImportBatch.families(files, failures: &failures)
        let stems = Set(groups.map { $0[0].deletingPathExtension().lastPathComponent.lowercased() })
        var locations = [String: [URL: Bool]]()
        func index(_ file: URL, backup: Bool) {
            let base = file.deletingPathExtension()
            for name in Imaging.unnumbered(base.lastPathComponent.lowercased()) where stems.contains(name) {
                locations[name, default: [:]][base] = backup
            }
        }
        for (i, folder) in targets.enumerated() {
            for url in (try? await engine.files(in: [folder])) ?? [] { index(url, backup: i == 1) }
        }
        var info = stat()
        let device = stat(first.path, &info) == 0 ? info.st_dev : nil
        let selectedAgain = Set(known.values.map(\.url))
        var onCard = [URL: Bool]()
        for photo in library where photo.virtualCopy == nil && !photo.needsDetails {
            try Task.checkCancellation()
            let url = photo.url, folder = url.deletingLastPathComponent()
            guard Imaging.unnumbered(url.deletingPathExtension().lastPathComponent.lowercased()).contains(where: stems.contains),
                  let stamp = try? FileStamp(url) else { continue }
            if onCard[folder] == nil { onCard[folder] = CardImport.removable(containing: folder) != nil }
            if onCard[folder] == true { continue }
            if selectedAgain.contains(url) { headers[url] = Header(photo) }
            if let second {
                let place = drives.place(folder, beside: device == stamp.identity.device, second: second)
                guard place != .unknown else { continue }
                index(url, backup: place == .second)
                for mirror in CardImport.Drives.mirrors(url, in: place == .first ? second : first) { index(mirror, backup: place == .first) }
            } else if !selectedAgain.contains(url) {
                index(url, backup: false)
            }
        }
        var digests = [FileStamp: String]()
        for files in groups {
            try Task.checkCancellation()
            let sizes = files.map { (try? FileStamp($0))?.size ?? 0 }
            let originals = files.filter { $0.pathExtension.lowercased() != "xmp" }
            var shot = Shot(files: files, sizes: sizes, photos: originals.count, paired: ImportedPhotos.pair(originals) != nil)
            let stem = files[0].deletingPathExtension().lastPathComponent.lowercased()
            for (base, backup) in locations[stem] ?? [:] {
                var matches = [Match]()
                for (file, size) in zip(files, sizes) {
                    let target = base.appendingPathExtension(file.pathExtension)
                    matches.append(await compare(file, size: size, to: target, known: known[file]?.url, digests: &digests))
                }
                let copy = Copy(inside: base.deletingLastPathComponent().path == targets[backup ? 1 : 0].path, matches: matches)
                if backup { shot.second.append(copy) } else { shot.first.append(copy) }
            }
            result.append(shot)
        }
        return result
    }

    package func space(_ files: [URL], selected: [URL], first: URL, second: URL?, photographer: String?,
                       known: [URL: ImportedPhotos.Copy], library: [Photo], engine: Imaging, mounts: Int = 0) async -> [URL: CardImport.Space] {
        guard !files.isEmpty else { return [:] }
        do {
            let targets = try [first, second].compactMap { $0 }.map { try CardImport.destination(in: $0, photographer: photographer) }
            // A different drive can return at the same path, even with the same filenames.
            if self.mounts != mounts {
                self.mounts = mounts
                folders = []
                headers.removeAll()
            }
            if targets != folders {
                let ready = try await prepare(files, first: first, second: second, targets: targets, known: known, library: library, engine: engine)
                try Task.checkCancellation()
                (folders, shots) = (targets, ready)
            }
            let included = selected == files ? nil : Set(selected)
            var a = CardImport.Space(), b = CardImport.Space()
            for shot in shots {
                var indices = (0..<shot.photos).filter { included?.contains(shot.files[$0]) ?? true }
                guard !indices.isEmpty else { continue }
                indices += shot.photos..<shot.files.count
                shot.count(indices, among: shot.first, into: &a)
                if second != nil { shot.count(indices, among: shot.second, into: &b) }
            }
            var amounts = [first: a.checking(first)]
            if let second { amounts[second] = b.checking(second) }
            return amounts
        } catch { return [:] }
    }
}
