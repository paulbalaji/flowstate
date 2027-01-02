import Foundation

/// Count the files in the action, pairing only when both originals take part.
/// Each virtual copy is a separate version even when it shares a path.
package struct PhotoCount: Equatable, Sendable {
    package var files, pairs: Int
    package var photos: Int { files - pairs }

    package init(files: Int, pairs: Int) {
        self.files = files
        self.pairs = pairs
    }

    package init(urls: [URL]) {
        self.init(files: urls.count, pairs: ImportedPhotos.Listing(review: urls).jpeg.count)
    }

    package init(_ items: some Collection<Photo>) {
        let canPair = items.count > 1 && items.contains { $0.virtualCopy == nil && $0.isRaw }
        self.init(files: items.count, pairs: canPair ? Self.listing(items).jpeg.count : 0)
    }

    package static func listing(_ items: some Collection<Photo>) -> ImportedPhotos.Listing {
        ImportedPhotos.Listing(review: items.compactMap { $0.virtualCopy == nil ? $0.url : nil })
    }

    package static func fileLabel(_ files: Int) -> String { files == 1 ? "1 file" : "\(files.formatted()) files" }

    package static let zero = PhotoCount(files: 0, pairs: 0)
}

/// Which photos on a card the project already has. The marks, the ticks and the counts in Import all come from here.
/// It says where a photo is, not that the card is no longer needed.
package enum ImportedPhotos {
    /// Camera files whose size changes with the picture. An edited TIFF or PNG can match another one in size, time and
    /// camera, so Import only leaves it out once it has read both.
    private static let telling = Set(Imaging.raw + ["jpg", "jpeg", "heic"])

    static func foldedStem(_ stem: some StringProtocol) -> String {
        stem.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    /// Keep the parent path byte-exact. Only the camera's filename can differ in case.
    package static func family(_ url: URL) -> PathKey {
        let path = url.deletingPathExtension().path
        guard let slash = path.lastIndex(of: "/") else { return PathKey(path) }
        return PathKey(String(path[...slash]) + foldedStem(path[path.index(after: slash)...]))
    }

    /// Only an unambiguous RAW and JPEG share a tick. Other files with that stem stay independent.
    package static func pair(_ files: [URL]) -> (raw: URL, jpeg: URL)? {
        guard files.count == 2,
              let raw = files.first(where: { Imaging.raw.contains($0.pathExtension.lowercased()) }),
              let jpeg = files.first(where: { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }) else { return nil }
        return (raw, jpeg)
    }

    package struct Listing: Sendable {
        package fileprivate(set) var known = [URL: Copy]()
        package fileprivate(set) var jpeg = [URL: URL]()
        /// Add needs only the missing partner. Copy still checks both destinations.
        package fileprivate(set) var partial = Set<URL>()

        package init() {}

        package func count(_ files: Set<URL>) -> PhotoCount {
            PhotoCount(files: files.count, pairs: jpeg.count { files.contains($0.key) && files.contains($0.value) })
        }

        /// The project has this photo, or the other half of its pair, on a drive that isn't connected.
        package func offline(_ file: URL) -> Bool {
            known[file]?.offline == true || jpeg[file].flatMap { known[$0] }?.offline == true
        }

        package func partner(of photo: Photo) -> Photo.ID? {
            guard photo.virtualCopy == nil else { return nil }
            let other = photo.isRaw ? jpeg[photo.url] : jpeg.first { $0.value == photo.url }?.key
            return other.map { PathKey($0.path) }
        }

        /// Import can suggest a pair by name. Export requires matching camera and capture metadata.
        package init(export photos: [Photo]) {
            self = PhotoCount.listing(photos)
            guard !jpeg.isEmpty else { return }
            let identified = Dictionary(photos.lazy.filter { $0.virtualCopy == nil && !$0.camera.isEmpty && !$0.capture.isEmpty }
                .map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            jpeg = jpeg.filter {
                guard let raw = identified[$0.key], let sibling = identified[$0.value] else { return false }
                return raw.camera == sibling.camera && raw.capture == sibling.capture
            }
        }

        /// A tracked review is already a fixed list. Do not read the folders again.
        package init(review files: [URL]) {
            for group in Dictionary(grouping: files, by: ImportedPhotos.family).values {
                if let pair = ImportedPhotos.pair(group) { jpeg[pair.raw] = pair.jpeg }
            }
        }
    }

    /// Where the project already has a photo.
    package struct Copy: Sendable, Equatable {
        package let url: URL
        /// The folder as the photographer knows it, without the one that Import makes for each name. Nil for the file itself.
        package let folder: String?
        /// Its drive isn't connected.
        package let offline: Bool

        init(at url: URL) {
            self.url = url
            folder = url.deletingLastPathComponent().lastPathComponent
            offline = false
        }

        init(_ photo: Photo, of file: URL, offline: Bool = false) {
            url = photo.url
            self.offline = offline
            let place = photo.url.deletingLastPathComponent(), credit = photo.photographer.trimmingCharacters(in: .whitespacesAndNewlines)
            folder = url.path == file.path ? nil
                : (!credit.isEmpty && place.lastPathComponent == credit ? place.deletingLastPathComponent() : place).lastPathComponent
        }
    }

    /// The folders in a few words, such as DROP 1 and DROP 2.
    package static func places(_ copies: some Collection<Copy>) -> String {
        let folders = Set(copies.map { $0.folder == nil ? "" : $0.url.deletingLastPathComponent().path })
        guard folders.count > 1 else { return copies.first?.folder ?? "the project" }
        let names = Set(copies.map { $0.folder ?? "the project" }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return names.count == 1 ? names[0] : names.count == 2 ? names[0] + " and " + names[1] : "\(names.count) folders"
    }

    /// The XMP files beside the originals that match the ones on the card. Nil if one is missing or different.
    static func sidecars(_ files: [URL], beside originals: [URL]) -> [URL: URL]? {
        var found = [URL: URL]()
        for file in files {
            guard let copy = originals.lazy.map({ $0.deletingPathExtension().appendingPathExtension(file.pathExtension) })
                .first(where: { FileManager.default.contentsEqual(atPath: file.path, andPath: $0.path) }) else { return nil }
            found[file] = copy
        }
        return found
    }

    /// Whether a card file with the name, size and second of an unchanged original is the same photo, without a wait for
    /// the whole card. Compare the first megabyte, 64 KB at the end and two places of 64 KB between. The first has the
    /// camera’s notes and picture, or image data, which differ even within a burst. The others find a file that was cut
    /// off or holds zeros. A smaller damage can go unnoticed, but then the good one is in the project.
    /// Scripts/test_import_places.py checks this on real photos.
    private static func samePlaces(_ file: URL, _ original: URL) async -> Bool? {
        func places(_ url: URL) async -> [Data]? {
            try? await PhotoBudget.reading(url) {
                let file = try FileHandle(forReadingFrom: url), start = 1 << 20, piece = 64 << 10
                defer { try? file.close() }
                var found = [try file.read(upToCount: start) ?? Data()]
                let size = Int(try file.seekToEnd())
                for i in 1...3 where size > start {
                    try file.seek(toOffset: UInt64(max(start, (size - piece) * i / 3)))
                    found.append(try file.read(upToCount: piece) ?? Data())
                }
                return found
            }
        }
        // They are usually on two drives.
        async let card = places(file), project = places(original)
        guard let a = await card, let b = await project, !a[0].isEmpty else { return nil }
        return a == b
    }

    /// The photos on a card that the project already has, together with everything that belongs to them, in whichever
    /// folder. The audit tells whether an original is still the file that was imported.
    ///
    /// A photo that’s left out can go with the card, so “already in” needs evidence. Name, size, second with its fraction,
    /// camera and serial number are enough if the card and the project have every one of them. No camera has to write a
    /// fraction, but then neither side has one. If anything else is unknown, the contents have to match. Many cameras
    /// leave out the serial number, and two of them can count alike.
    @concurrent package static func find(_ files: [URL], in photos: [Photo], audit: OriginalAudit, estimate: ImportEstimate = ImportEstimate(),
                                         onCard: @Sendable (URL) -> Bool = { CardImport.removable(containing: $0) != nil },
                                         progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> Listing {
        var names = [String: [Photo]]()
        for photo in photos where photo.virtualCopy == nil && !photo.needsDetails {
            // Copy numbers a photo if its name is taken.
            for stem in Imaging.unnumbered((photo.name as NSString).deletingPathExtension) {
                names[(stem + "." + photo.url.pathExtension).lowercased(), default: []].append(photo)
            }
        }
        func named(_ file: URL) -> [Photo] {
            let stem = file.deletingPathExtension().lastPathComponent
            return Imaging.unnumbered(stem).flatMap { name in
                let matches = names[(name + "." + file.pathExtension).lowercased()] ?? []
                return name == stem ? matches : matches.filter { $0.canRecogniseRewrite }
            }
        }
        var failures = [String]()
        var listing = Listing()
        let families = try ImportBatch.families(files, failures: &failures).map { family in
            (photos: family.filter { $0.pathExtension.lowercased() != "xmp" }, sidecars: family.filter { $0.pathExtension.lowercased() == "xmp" })
        }.filter { family in
            if let pair = pair(family.photos) {
                listing.jpeg[pair.raw] = pair.jpeg
                return family.photos.contains { !named($0).isEmpty }
            }
            return family.photos.allSatisfy { !named($0).isEmpty }
        }
        guard failures.isEmpty, !families.isEmpty else { return listing }
        let checked = await audit.checked(families.flatMap { $0.photos.flatMap(named) }), absent = CardImport.Absent()
        let intact = checked.compactMapValues { $0.intact == true ? $0.stamp : nil }, sizes = await audit.sizes()
        await estimate.listed(checked)
        var folders = [URL: Bool]()
        func leaves(_ file: URL) -> Bool {
            let folder = file.deletingLastPathComponent()
            if let known = folders[folder] { return known }
            let result = onCard(folder)
            folders[folder] = result
            return result
        }
        /// An original that is still on a card is no copy.
        func original(of file: URL) async -> Photo? {
            let there = named(file)
            let candidates = there.filter { intact[$0.url] != nil && !leaves($0.url) }
            if let same = candidates.first(where: { $0.url.path == file.path }) { return same }
            guard telling.contains(file.pathExtension.lowercased()), let stamp = try? FileStamp(file), !stamp.placeholder else { return nil }
            let away = there.filter { absent.contains($0.url) }, exact = names[file.lastPathComponent.lowercased()] ?? []
            let same = candidates.filter { intact[$0.url]?.size == stamp.size } + away.filter { (sizes[$0.digest] ?? stamp.size) == stamp.size }
            var rewritten = candidates
            if !same.isEmpty || away.contains(where: \.canRecogniseRewrite) {
                let shot = await estimate.header(file)
                var unsure = [Photo]()
                for photo in same where exact.contains(photo) {
                    switch shot?.compared(to: ImportEstimate.Header(photo)) ?? .unknown {
                    case .same where intact[photo.url] != nil || sizes[photo.digest] != nil: return photo
                    case .same, .unknown: unsure.append(photo)
                    case .different: break
                    }
                }
                rewritten += away.filter { shot?.contradicts(ImportEstimate.Header($0)) != true }
                // Without a second or a camera, four places can’t tell one photo from the next. Such files are rare.
                let near = unsure.filter { intact[$0.url] != nil && shot?.identified == true && ImportEstimate.Header($0).identified }
                for photo in near {
                    guard let same = await samePlaces(file, photo.url) else { continue }
                    await estimate.compared(file, stamp, with: photo.url, same: same)
                    if same { return photo }
                }
                if near.count < unsure.count, let hash = try? await estimate.contents(file, stamp) {
                    for photo in unsure {
                        await estimate.compared(file, stamp, with: photo.url, same: photo.digest == hash)
                        if photo.digest == hash { return photo }
                    }
                }
            }
            return try? stamp.matchingOriginal(file, among: rewritten.filter(\.canRecogniseRewrite))
        }
        for (i, family) in families.enumerated() {
            try Task.checkCancellation()
            if i % 10 == 0 { await progress(i, families.count) }
            var originals = [URL: Copy]()
            for file in family.photos {
                if let copy = await original(of: file) { originals[file] = Copy(copy, of: file, offline: intact[copy.url] == nil) }
            }
            if originals.count != family.photos.count {
                if pair(family.photos) != nil { listing.partial.formUnion(originals.keys) }
                continue
            }
            // Nobody can look beside an original whose drive is away, so an XMP on the card may be new.
            guard family.sidecars.isEmpty || !originals.values.contains(where: \.offline)
                    && sidecars(family.sidecars, beside: originals.values.map(\.url)) != nil else { continue }
            listing.known.merge(originals) { first, _ in first }
        }
        return listing
    }
}
