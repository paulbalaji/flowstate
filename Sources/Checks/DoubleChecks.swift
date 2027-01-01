import CryptoKit
import Foundation
@testable import Grain

extension Checks {
    /// A merged file gets its name once the app's own reader has opened it.
    static func mergedFileChecks(_ root: URL) async throws {
        let manager = FileManager.default, folder = root.appending(path: "Merged")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "One.dng")
        try syntheticDNG(model: "", at: url)
        let bytes = try Data(contentsOf: url), digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let photo = Photo(url: url, digest: digest, width: 6000, height: 4000, camera: "", lens: "", capture: "", settings: "", correctable: false)
        var refusal = ""
        do {
            _ = try await Imaging(previews: root.appending(path: "Merged previews")).saveMerged([photo], as: "One-Panorama", avoiding: []) { _, _, _, fd in
                try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: Data("no photo".utf8))
            }
        } catch { refusal = error.localizedDescription }
        try expect(refusal == "The new file can’t be opened. Nothing has changed." && manager.contentsOfDirectory(atPath: folder.path) == ["One.dng"],
                   "a merged file that the app couldn’t open never gets a name: \(refusal)")
        let large = CGSize(width: 11_648, height: 8_736)
        try expect(DoubleExposure.refusal(large, .double, memory: 48 << 30) == nil && DoubleExposure.refusal(CGSize(width: 9504, height: 6336), .sandwich, memory: 8 << 30) == nil
                   && DoubleExposure.refusal(large, .double, memory: 8 << 30)
                   == "This double exposure would have about 102 megapixels. This Mac can open about 66. Choose a smaller photo for the frame.",
                   "a double exposure that this Mac could not open is refused before the merge: \(DoubleExposure.refusal(large, .double, memory: 8 << 30) ?? "allowed")")
    }

    /// Which file Update may put another one in the place of, and when.
    static func doubleChecks(_ root: URL) async throws {
        let manager = FileManager.default, root = root.appending(path: "Double")
        func sum(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        func file(_ amount: Double) throws -> (data: Data, recipe: DoubleExposure.Recipe) {
            let recipe = DoubleExposure.Recipe(amount: amount, x: 0, y: 0, size: 1, sandwich: false, photos: [.init(sha256: "aa", name: "One.CR3", turns: 0), .init(sha256: "bb", name: "Two.NEF", turns: 1)])
            let record = Data("flowstate double exposure\0{\"recipe\":".utf8) + (try JSONEncoder().encode(recipe)) + Data("}".utf8)
            // A little endian TIFF with DNGPrivateData and nothing else
            func long(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
            return (Data("II*\0".utf8) + long(8) + Data([1, 0, 0x34, 0xc6, 1, 0]) + long(record.count) + long(26) + long(0) + record, recipe)
        }
        func photo(_ url: URL, _ data: Data = Data(), _ recipe: DoubleExposure.Recipe? = nil) -> Photo {
            var photo = Photo(url: url, digest: sum(data), width: 6000, height: 4000, camera: "", lens: "", capture: "", settings: "", correctable: false)
            photo.recipe = recipe
            return photo
        }
        let before = try file(0.7), after = try file(0.3), name = "One-Two.dng"
        try expect(MergedFile.recipe(before.data) == before.recipe && MergedFile.recipe(after.data) == after.recipe && MergedFile.recipe(Data("II*\0".utf8)) == nil, "a file says how it was made")

        var older = photo(root.appending(path: name), before.data, before.recipe), fresh = photo(root.appending(path: name), after.data, after.recipe)
        (older.rendering, older.edits.exposure, fresh.rendering) = (Rendering(version: 8), 1, Rendering())
        older.updateRendering(to: 10)
        let now = older.updated(from: fresh)
        try expect(older.rendering?.earlier?.version == 8 && now.rendering == older.rendering && now.edits.exposure == 1 && now.recipe == after.recipe,
                   "Update leaves a photo its rendering version and what it was before")

        /// Update in a folder of its own. `meanwhile` happens after the first look at the old file.
        func update(_ label: String, _ others: (URL) throws -> [Photo] = { _ in [] }, photo changed: (inout Photo) -> Void = { _ in }, trash: Bool = true,
                    meanwhile: (URL) throws -> Void = { _ in }) async throws -> (refusal: String?, url: URL, folder: [String]) {
            let folder = root.appending(path: label), url = folder.appending(path: name), bin = root.appending(path: label + " Trash")
            for place in [folder, bin] { try manager.createDirectory(at: place, withIntermediateDirectories: true) }
            try before.data.write(to: url)
            var old = photo(url, before.data, before.recipe)
            changed(&old)
            var refusal: String?
            do {
                let project = [old, old.copyVersion()] + (try others(folder)), previous = try await Replaceable(old, project: project)
                try meanwhile(url)
                let staged = folder.appending(path: ".flowstate-new.partial")
                try after.data.write(to: staged)
                defer { try? manager.removeItem(at: staged) }
                let handle = try FileHandle(forUpdating: staged)
                guard let stamp = try FileStamp(staged) else { throw Failure("No file") }
                _ = try await replace(previous, with: staged, stamp: stamp, file: handle, digest: sum(after.data), parent: DestinationDirectory(previous.url.deletingLastPathComponent())) {
                    guard trash else { throw Failure("No Trash") }
                    try manager.moveItem(at: $0, to: bin.appending(path: "old"))
                }
            } catch { refusal = error.localizedDescription }
            return (refusal, url, try manager.contentsOfDirectory(atPath: folder.path).sorted())
        }
        func allowed(_ label: String, _ others: (URL) throws -> [Photo] = { _ in [] }, photo changed: (inout Photo) -> Void = { _ in }) async throws {
            let (refusal, url, left) = try await update(label, others, photo: changed)
            try expect(refusal == nil && left == [name] && Data(contentsOf: url) == after.data && Data(contentsOf: root.appending(path: label + " Trash/old")) == before.data,
                       "Update writes again \(label): \(refusal ?? "\(left)")")
        }
        func refused(_ label: String, _ reason: String = "Original photo protected.", now: Data? = nil, _ others: (URL) throws -> [Photo] = { _ in [] },
                     photo changed: (inout Photo) -> Void = { _ in }, meanwhile: (URL) throws -> Void = { _ in }) async throws {
            let (refusal, url, left) = try await update(label, others, photo: changed, meanwhile: meanwhile)
            try expect(refusal == reason && left.filter { $0.hasPrefix("One") } == [name] && Data(contentsOf: url) == now ?? before.data, "Update leaves \(label) alone: \(refusal ?? "written")")
        }
        func link(_ place: String, to url: URL) throws -> URL {
            let link = root.appending(path: place)
            try manager.createSymbolicLink(at: link, withDestinationURL: url)
            return link
        }
        let changed = Failure.changedOriginal.localizedDescription

        try await allowed("a double exposure with a virtual copy") { [photo($0.appending(path: "One.CR3")), photo($0.appending(path: "one-two.CR3"))] }
        try await allowed("one beside photos on a drive that is away") { _ in [photo(URL(filePath: "/Volumes/Away/Shoot/\(name)")), photo(root.appending(path: "Nowhere/\(name)"))] }
        try await allowed("one that the project knows through a linked folder", photo: { old in
            if let folder = try? link("Linked own", to: old.url.deletingLastPathComponent()) { old = photo(folder.appending(path: name), before.data, before.recipe) }
        })
        try await refused("a photo that flowstate didn’t merge", changed, photo: { $0.recipe = nil })
        try await refused("one with another recipe", changed, photo: { $0.recipe = after.recipe })
        try await refused("one that another app has changed", changed, photo: { $0.digest = sum(after.data) })
        try await refused("one that is another photo through a linked folder") { [photo(try link("Linked other", to: $0).appending(path: name))] }
        try await refused("one that is another photo through a link") { [photo(try link("Linked file.dng", to: $0.appending(path: name)))] }
        try await refused("one with a second name") { _ in [] } meanwhile: { try manager.linkItem(at: $0, to: root.appending(path: "Second name.dng")) }
        try await refused("one that changes while it’s written", "File changed since confirmation.", now: before.data + Data([0])) { _ in [] } meanwhile: { try (before.data + Data([0])).write(to: $0) }
        // Linked from a folder that the project knows, after the first look.
        let late = root.appending(path: "Late/\(name)")
        try manager.createDirectory(at: late.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await refused("one that becomes another photo while it’s written") { _ in [photo(late)] } meanwhile: { try manager.createSymbolicLink(at: late, withDestinationURL: $0) }
        let kept = try await update("no Trash", trash: false)
        try expect(kept.refusal == nil && kept.folder == ["One-Two-2.dng", name] && Data(contentsOf: kept.url) == after.data
                   && Data(contentsOf: kept.url.deletingLastPathComponent().appending(path: "One-Two-2.dng")) == before.data, "without a Trash the old file stays beside the new one")

        // The frame can be another photo afterwards.
        let wide = CGSize(width: 6000, height: 4000), upright = CGSize(width: 4000, height: 6000)
        var edits = Edits()
        edits.exposure = 1
        edits.setCrop(CropShape.square.applied(to: CropFrame(photo: wide)).turned(to: 3))
        let stood = edits.fitted(from: wide, to: upright), crop = stood.cropFrame(photo: upright), old = edits.cropFrame(photo: wide)
        try expect(edits.fitted(from: wide, to: CGSize(width: 3000, height: 2000)) == edits, "a frame of the same shape leaves every edit as it was")
        try expect(abs(crop.ratio - 1) < 0.005 && crop.degrees == old.degrees && abs(crop.centre.x / 4000 - old.centre.x / 6000) < 0.01 && abs(crop.centre.y / 6000 - old.centre.y / 4000) < 0.01
                   && stood.exposure == 1, "a square crop stays square on an upright frame: \(crop)")
    }
}
