import Foundation
import GrainZig

extension Edits {
    package func lightroomSettings(camera: String = "", width: Int, height: Int, orientation: Int) throws -> Data {
        try withEngineSettings(edge: 0, includeDormant: true) { develop in
            var raw = sg_raw_settings()
            raw.exposure_ev = exposure
            raw.develop = develop
            if let white {
                raw.custom_white = true
                raw.temperature = white.temperature
                raw.tint = white.tint
            }
            var size = 0
            guard let rotation = UInt32(exactly: orientation),
                  let bytes = sg_lightroom_xmp(&raw, camera, Int64(width), Int64(height), rotation, &size) else {
                throw Failure("Cannot transfer the crop, orientation or Develop settings to Lightroom.")
            }
            defer { sg_bytes_free(bytes, size) }
            return Data(bytes: bytes, count: size)
        }
    }
}

// ImageIO can re-encode a DNG. Only use it to read the camera orientation.
// The copy gets a new metadata directory, with the original image data intact.
struct LightroomCopy {
    let raw: Data
    let sidecar: Data?
    let differences: [String]

    init(_ source: Photo, data: Data, orientation: Int) throws {
        var photo = source
        if photo.pendingBalance { photo.resolveBalance(try EngineFrame(data).asShotWhite) }
        let settings = try photo.edits.lightroomSettings(camera: photo.camera, width: photo.width,
                                                        height: photo.height, orientation: orientation)
        let document = try XMLDocument(data: settings)
        guard let rdf = document.rootElement()?.children?.first as? XMLElement,
              let edits = rdf.children?.first as? XMLElement,
              let rotation = edits.attribute(forName: "tiff:Orientation")?.stringValue.flatMap(UInt16.init) else {
            throw Failure("Could not write Lightroom settings.")
        }

        var warnings = Self.differences(photo)
        let replaced = try Self.addMetadata(photo, to: rdf)
        if photo.format == "DNG" {
            let invalid = Self.invalid
            raw = try data.withUnsafeBytes { bytes in
                let original = bytes.bindMemory(to: UInt8.self).baseAddress
                var size = 0
                guard let packet = sg_dng_packet(original, bytes.count, &size) else { throw invalid }
                if size > 0 {
                    let old = Data(bytes: packet, count: size)
                    if try Self.merge(old, into: rdf, replacing: replaced) {
                        warnings.append("Previous DNG edits replaced on the copy")
                    }
                }
                let xml = document.xmlData(options: [.nodeCompactEmptyElement])
                let copy = xml.withUnsafeBytes {
                    sg_dng_embed(original, bytes.count, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, rotation, &size)
                }
                guard let copy else { throw invalid }
                return Data(bytesNoCopy: copy, count: size, deallocator: .custom { ptr, n in
                    sg_bytes_free(ptr.assumingMemoryBound(to: UInt8.self), n)
                })
            }
            sidecar = nil
        } else {
            raw = data
            sidecar = document.xmlData(options: [.nodeCompactEmptyElement])
        }
        differences = warnings
    }

    private static func differences(_ photo: Photo) -> [String] {
        var warnings = [String]()
        if let finish = photo.edits.finishing, finish.grain > 0, finish.grainType != .standard {
            warnings.append("Grain type replaced with standard grain")
        }
        if !photo.edits.lens { warnings.append("Lens corrections off cannot be transferred") }
        if let note = photo.classicNote {
            if !note.skipped.isEmpty { warnings.append("Left out on import: " + note.skipped.joined(separator: ", ")) }
            if !note.adapted.isEmpty { warnings.append("Adapted on import: " + note.adapted.joined(separator: ", ")) }
        }
        if let curves = photo.edits.curves,
           [curves.composite, curves.red, curves.green, curves.blue].contains(where: { curve in
               curve.points.contains { ($0.x * 255).rounded() != $0.x * 255 || ($0.y * 255).rounded() != $0.y * 255 }
           }) { warnings.append("Curve points rounded to Lightroom values") }
        if photo.flag != .none { warnings.append("Lightroom may not read the flag") }
        if photo.snapshots?.isEmpty == false { warnings.append("Snapshots left out") }
        if !photo.albums.isEmpty { warnings.append("Collection membership left out") }

        return warnings
    }

    private static func addMetadata(_ photo: Photo, to rdf: XMLElement) throws -> Set<String> {
        let metadata = XMLElement(name: "rdf:Description")
        metadata.setAttributesWith(["rdf:about": ""])
        let spaces = [
            "xmp": "http://ns.adobe.com/xap/1.0/", "dc": "http://purl.org/dc/elements/1.1/",
            "xmpDM": "http://ns.adobe.com/xmp/1.0/DynamicMedia/", "photoshop": "http://ns.adobe.com/photoshop/1.0/",
            "exif": "http://ns.adobe.com/exif/1.0/"
        ]
        for (name, uri) in spaces {
            let namespace = XMLNode(kind: .namespace)
            namespace.name = name
            namespace.stringValue = uri
            metadata.addNamespace(namespace)
        }
        rdf.addChild(metadata)
        var replaced: Set<String> = ["http://ns.adobe.com/tiff/1.0/Orientation", spaces["xmpDM"]! + "good"]
        func add(_ key: String, _ values: [String], list: String? = nil) throws {
            guard !values.isEmpty else { return }
            let parts = key.split(separator: ":")
            replaced.insert(spaces[String(parts[0])]! + String(parts[1]))
            let property = XMLElement(name: key)
            metadata.addChild(property)
            let sequence = list.map { XMLElement(name: "rdf:" + $0) }
            if let sequence { property.addChild(sequence) }
            for value in values {
                guard value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff ||
                    [9, 10, 13].contains($0.value) }) else { throw Failure("Invalid character in photo metadata.") }
                let item = sequence == nil ? property : XMLElement(name: "rdf:li")
                if list == "Alt" {
                    item.setAttributesWith(["xml:lang": "x-default"])
                }
                item.stringValue = value
                sequence?.addChild(item)
            }
        }
        try add("xmp:Rating", [String(photo.rating)])
        try add("xmpDM:pick", [photo.flag == .none ? "0" : photo.flag == .pick ? "1" : "-1"])
        if photo.flag != .none { try add("xmpDM:good", [photo.flag == .pick ? "True" : "False"]) }
        if let label = photo.colourLabel { try add("xmp:Label", [label]) }
        if !photo.photographer.isEmpty {
            try add("photoshop:Credit", [photo.photographer])
            try add("dc:creator", [photo.photographer], list: "Seq")
        }
        if let copyright = photo.copyright { try add("dc:rights", [copyright], list: "Alt") }
        try add("dc:subject", photo.keywords, list: "Bag")
        if let corrected = photo.correctedCapture {
            let time = corrected.prefix(10).replacingOccurrences(of: ":", with: "-") + "T" + corrected.suffix(8)
            for key in ["exif:DateTimeOriginal", "photoshop:DateCreated", "xmp:CreateDate"] { try add(key, [time]) }
        }
        return replaced
    }

    private static let invalid = Failure("Cannot safely update metadata in the DNG copy.")

    // Preserve camera metadata, even on a DNG with existing edits. Use the
    // namespace URI since a camera can choose different prefixes.
    private static func merge(_ data: Data, into rdf: XMLElement, replacing replaced: Set<String>) throws -> Bool {
        var previous = data
        while previous.last == 0 { previous.removeLast() }
        guard let xml = String(data: previous, encoding: .utf8), !xml.contains("<!DOCTYPE"),
              !xml.contains("<!ENTITY") else { throw invalid }
        let existing = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        guard let root = existing.rootElement() else { throw invalid }
        let graph = root.localName == "RDF" ? root : root.elements(forLocalName: "RDF", uri: rdf.uri).first
        guard let descriptions = graph?.elements(forLocalName: "Description", uri: rdf.uri),
              !descriptions.isEmpty else { throw invalid }
        var discarded = false
        for node in descriptions {
            for field in (node.attributes ?? []) + (node.children ?? []) {
                if field.uri == "http://ns.adobe.com/camera-raw-settings/1.0/" {
                    discarded = true
                    field.detach()
                } else if replaced.contains((field.uri ?? "") + (field.localName ?? "")) {
                    field.detach()
                }
            }
            guard node.childCount > 0 || node.attributes?.contains(where: { $0.localName != "about" }) == true else { continue }
            node.attribute(forLocalName: "about", uri: rdf.uri)?.stringValue = ""
            node.detach()
            rdf.addChild(node)
        }
        return discarded
    }

    static let extensions = Set(Imaging.raw + ["xmp", "acr"])

    // Recheck after staging, including another RAW with the same stem.
    static func occupied(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension()
        return extensions.contains { ext in
            var info = stat()
            return lstat(stem.appendingPathExtension(ext).path, &info) == 0 || errno != ENOENT
        }
    }
}
