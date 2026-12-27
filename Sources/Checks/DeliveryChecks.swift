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
