import Foundation

/// Which photos no longer need their card. The marks and ticks in Import, the message that the card can go and the
/// count of what is left all ask this, because someone may format the card on the strength of it.
/// With any doubt a photo still needs the card. Copying it once too often does no harm.
package struct CardSafety: Sendable {
    package private(set) var safe: Set<URL>
    private var families = [Int: (photos: [URL], open: Int)]()
    private var owners = [URL: Int]()

    /// `safe` is what `imported` found. A photo that is copied again has to prove itself again.
    package init(_ safe: Set<URL>, plan: ImportBatch.Plan) {
        self.safe = safe.subtracting(plan.items.map(\.url))
        // An XMP file that nobody could look for never arrives.
        let unknown = plan.failures.isEmpty ? 0 : 1
        for file in plan.items {
            families[file.family, default: ([], unknown)].open += 1
            if !file.sidecar { families[file.family]?.photos.append(file.url) }
            owners[file.url] = file.family
        }
    }

    /// The file is in every chosen destination. A photo waits for the rest of its family, such as an XMP file.
    package mutating func copied(_ file: ImportBatch.File) {
        families[file.family]?.open -= 1
        if let family = families[file.family], family.open == 0 { safe.formUnion(family.photos) }
    }

    /// The copies of these files changed or disappeared.
    package mutating func lost(_ files: Set<URL>) {
        for file in files { if let owner = owners[file], let family = families[owner] { safe.subtract(family.photos) } }
    }

    package func left(of photos: [URL]) -> Int { photos.count { !safe.contains($0) } }

    /// Where the project already has a photo.
    package struct Copy: Sendable, Equatable {
        package let url: URL
        /// The folder as the photographer knows it, without the one that Import makes for each name. Nil for the file itself.
        package let folder: String?

        init(_ photo: Photo, of file: URL) {
            url = photo.url
            let place = photo.url.deletingLastPathComponent(), credit = photo.photographer.trimmingCharacters(in: .whitespacesAndNewlines)
            folder = url.path == file.path ? nil
                : (!credit.isEmpty && place.lastPathComponent == credit ? place.deletingLastPathComponent() : place).lastPathComponent
        }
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
    /// file that was imported.
    @concurrent package static func imported(_ files: [URL], in photos: [Photo], audit: OriginalAudit,
                                             onCard: @Sendable (URL) -> Bool = { CardImport.removable(containing: $0) != nil },
                                             progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> [URL: Copy] {
        var names = [String: [Photo]]()
        for photo in photos where photo.virtualCopy == nil && !photo.needsDetails {
            // Copy numbers a photo if its name is taken.
            for stem in Imaging.unnumbered((photo.name as NSString).deletingPathExtension) {
                names[(stem + "." + photo.url.pathExtension).lowercased(), default: []].append(photo)
            }
        }
        func named(_ file: URL) -> [Photo] { names[file.lastPathComponent.lowercased()] ?? [] }
        var failures = [String]()
        let families = try ImportBatch.families(files, failures: &failures).map { family in
            (photos: family.filter { $0.pathExtension.lowercased() != "xmp" }, sidecars: family.filter { $0.pathExtension.lowercased() == "xmp" })
        }.filter { $0.photos.allSatisfy { !named($0).isEmpty } }
        guard failures.isEmpty, !families.isEmpty else { return [:] }
        let intact = await audit.intact(families.flatMap { $0.photos.flatMap(named) })
        var folders = [URL: Bool]()
        func leaves(_ file: URL) -> Bool {
            let folder = file.deletingLastPathComponent()
            if let known = folders[folder] { return known }
            let result = onCard(folder)
            folders[folder] = result
            return result
        }
        /// An original that is still on a card is no copy.
        func original(of file: URL) -> Photo? {
            let candidates = named(file).filter { intact[$0.url] != nil && !leaves($0.url) }
            if let same = candidates.first(where: { $0.url.path == file.path }) { return same }
            guard let stamp = try? FileStamp(file), !stamp.placeholder else { return nil }
            let same = candidates.filter { !$0.capture.isEmpty && (try? FileStamp($0.url))?.size == stamp.size }
            guard !same.isEmpty, let properties = autoreleasepool(invoking: { Photo.properties(at: file) }) else { return nil }
            let shot = Imaging.details(file, properties: properties, digest: "", photographer: "", correctable: false, width: 0, height: 0)
            return same.first { $0.capture == shot.capture && $0.camera == shot.camera && ($0.exif == nil || $0.exif?.serial == shot.exif?.serial) }
        }
        var found = [URL: Copy]()
        for (i, family) in families.enumerated() {
            try Task.checkCancellation()
            if i % 10 == 0 { await progress(i, families.count) }
            let originals = family.photos.compactMap(original)
            guard originals.count == family.photos.count, sidecars(family.sidecars, beside: originals.map(\.url)) != nil else { continue }
            for (file, original) in zip(family.photos, originals) { found[file] = Copy(original, of: file) }
        }
        return found
    }
}
