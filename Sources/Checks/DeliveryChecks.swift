import Foundation
import Grain
import ImageIO

extension Checks {
    static func deliveryCredit(_ source: Photo, engine: Imaging, folder: URL) async throws {
        var photo = source
        photo.photographer = "François"
        photo.copyright = "© North Press"
        photo.editKeywords("Coast, Water, coast", replacing: [])
        let catalogue = try Catalogue(at: folder.appending(path: "Credits"))
        try catalogue.save([photo])
        guard let saved = try catalogue.load().first else { throw Failure("Lost credited photo.") }
        try expect(saved.matches("press François water") && saved.keywords == ["Coast", "Water"],
                   "catalogue preserves searchable credit, copyright and keywords")
        var settings = ExportOptions()
        settings.includeCredit = true
        settings.maxJPEGBytes = 200_000
        settings.longEdge = 777
        settings.conflict = .number
        settings.prefix = "Proof"
        let presets = try ExportPreset.change([], name: "Proofs", settings: settings)
        let renamed = try ExportPreset.change(presets, original: "Proofs", name: "Web")
        let reloaded = try JSONDecoder().decode([ExportPreset].self, from: JSONEncoder().encode(renamed))
        try expect(reloaded.first?.settings == settings, "rename and reload keep size, naming and privacy choices")
        settings.includeCredit = false
        let privateSet = try ExportPreset.change(reloaded, original: "Web", name: "Web", settings: settings)
        try expect(privateSet.first?.settings == settings, "update a saved preset to omit attribution")
        do {
            _ = try ExportPreset.change(privateSet, name: "web", settings: presets[0].settings)
            throw Failure("Overwrote a saved preset.")
        } catch let failure as Failure where failure.errorDescription == "An export preset already has that name." {
            try expect(try ExportPreset.change(privateSet, original: "Web").isEmpty, "delete just the chosen preset")
        }
        for format in [ExportFormat.jpeg, .tiff] {
            for include in [false, true] {
                var options = ExportOptions()
                options.format = format
                options.includeCredit = include
                options.prefix = include ? "credited" : "private"
                options.maxJPEGBytes = 200_000
                let report = try await engine.deliver(options.plan([saved])[0], folder: folder, options: options)
                guard let file = report.written.first,
                      let image = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any] else {
                    throw Failure("Missing \(format) export. \(report.failed)")
                }
                let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
                let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
                let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                let tags = CGImageSourceCopyMetadataAtIndex(image, 0, nil)
                let packet = tags.flatMap { CGImageMetadataCreateXMPData($0, nil) }
                    .map { String(decoding: $0 as Data, as: UTF8.self) } ?? ""
                try expect(iptc?[kCGImagePropertyIPTCCredit] as? String == (include ? photo.photographer : nil)
                           && iptc?[kCGImagePropertyIPTCCopyrightNotice] as? String == (include ? photo.copyright : nil)
                           && iptc?[kCGImagePropertyIPTCKeywords] as? [String] == (include ? photo.keywords : nil)
                           && properties[kCGImagePropertyGPSDictionary] == nil && exif?[kCGImagePropertyExifBodySerialNumber] == nil
                           && tiff?[kCGImagePropertyTIFFModel] == nil && !packet.contains("camera-raw-settings")
                           && !packet.contains("SerialNumber") && !packet.contains("GPSLatitude"),
                           "\(format) includes only requested catalogue fields (credit enabled \(include))")
            }
        }
    }
}
