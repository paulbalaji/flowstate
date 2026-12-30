import Foundation

/// Which photos on a card the project already has. The marks, the ticks and the counts in Import all come from here.
/// It says where a photo is, not that the card is no longer needed.
package enum ImportedPhotos {
    /// Camera files whose size changes with the picture. An edited TIFF or PNG can match another one in size, time and
    /// camera, so Import only leaves it out once it has read both.
    private static let telling = Set(Imaging.raw + ["jpg", "jpeg", "heic"])

    /// Where the project already has a photo.
    package struct Copy: Sendable, Equatable {
        package let url: URL
        /// The folder as the photographer knows it, without the one that Import makes for each name. Nil for the file itself.
        package let folder: String?

        init(at url: URL) {
            self.url = url
            folder = url.deletingLastPathComponent().lastPathComponent
        }

        init(_ photo: Photo, of file: URL) {
            url = photo.url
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
    /// file that was imported.
    @concurrent package static func find(_ files: [URL], in photos: [Photo], audit: OriginalAudit,
                                         onCard: @Sendable (URL) -> Bool = { CardImport.removable(containing: $0) != nil },
                                         progress: @MainActor @Sendable (Int, Int) -> Void) async throws -> [URL: Copy] {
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
        func original(of file: URL) async -> Photo? {
            let candidates = named(file).filter { intact[$0.url] != nil && !leaves($0.url) }
            if let same = candidates.first(where: { $0.url.path == file.path }) { return same }
            guard telling.contains(file.pathExtension.lowercased()), let stamp = try? FileStamp(file), !stamp.placeholder else { return nil }
            let same = candidates.filter { intact[$0.url]?.size == stamp.size }
            if ["jpg", "jpeg"].contains(file.pathExtension.lowercased()), same.contains(where: { $0.capture.isEmpty }),
               let hash = try? await stamp.originalDigest(file), let known = same.first(where: { $0.digest == hash }) { return known }
            if same.contains(where: { !$0.capture.isEmpty }), let properties = autoreleasepool(invoking: { Photo.properties(at: file) }) {
                let shot = Imaging.details(file, properties: properties, digest: "", photographer: "", correctable: false, width: 0, height: 0)
                let named = names[file.lastPathComponent.lowercased()] ?? []
                if let known = same.first(where: {
                    !$0.capture.isEmpty && $0.capture == shot.capture && $0.camera == shot.camera && ($0.exif == nil || $0.exif?.serial == shot.exif?.serial)
                        && named.contains($0)
                }) { return known }
            }
            return try? stamp.matchingOriginal(file, among: candidates.filter(\.canRecogniseRewrite))
        }
        var found = [URL: Copy]()
        for (i, family) in families.enumerated() {
            try Task.checkCancellation()
            if i % 10 == 0 { await progress(i, families.count) }
            var originals = [Photo]()
            for file in family.photos {
                guard let copy = await original(of: file) else { break }
                originals.append(copy)
            }
            guard originals.count == family.photos.count, sidecars(family.sidecars, beside: originals.map(\.url)) != nil else { continue }
            for (file, original) in zip(family.photos, originals) { found[file] = Copy(original, of: file) }
        }
        return found
    }
}
