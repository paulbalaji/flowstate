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

    /// The photos on a card that the project already has, together with everything that belongs to them, in whichever
    /// folder. Names, sizes and file headers tell which photo is which, and the audit whether the original is still the
    /// file that was imported. While its drive is away, name, second, camera and serial number have to do.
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
        let intact = await audit.intact(families.flatMap { $0.photos.flatMap(named) }), absent = CardImport.Absent()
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
            let same = candidates.filter { intact[$0.url]?.size == stamp.size }
            if ["jpg", "jpeg"].contains(file.pathExtension.lowercased()), same.contains(where: { $0.capture.isEmpty }),
               let hash = try? await stamp.originalDigest(file), let known = same.first(where: { $0.digest == hash }) { return known }
            let dated = (same + there.filter { absent.contains($0.url) }).filter { !$0.capture.isEmpty }
            if !dated.isEmpty, let shot = await estimate.header(file) {
                let named = names[file.lastPathComponent.lowercased()] ?? []
                if let known = dated.first(where: {
                    $0.capture == shot.time && $0.camera == shot.camera && ($0.exif == nil || $0.exif?.serial == shot.serial)
                        && named.contains($0)
                }) { return known }
            }
            return try? stamp.matchingOriginal(file, among: candidates.filter(\.canRecogniseRewrite))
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
            // Nobody can look beside an original whose drive is away.
            guard originals.values.contains(where: \.offline) || sidecars(family.sidecars, beside: originals.values.map(\.url)) != nil else { continue }
            listing.known.merge(originals) { first, _ in first }
        }
        return listing
    }
}
