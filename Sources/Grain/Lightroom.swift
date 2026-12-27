import Foundation
import ImageIO
import GrainZig

/// What Lightroom shows differently, for the summary after an export.
package struct LightroomNotes: Sendable, Equatable {
    /// Edits that have no place in Lightroom's settings.
    package internal(set) var left = [String]()
    /// Edits that arrive, but not as they were.
    package internal(set) var changed = [String]()

    /// One line for each thing, with the files it happened to.
    package static func summary(_ files: [(name: String, notes: LightroomNotes)]) -> [String] {
        func lines(_ title: String, _ part: KeyPath<LightroomNotes, [String]>) -> [String] {
            var order = [String](), names = [String: [String]]()
            for file in files {
                for text in file.notes[keyPath: part] {
                    if names[text] == nil { order.append(text) }
                    names[text, default: []].append(file.name)
                }
            }
            return order.map { text in
                let found = names[text] ?? []
                let more = found.count > 3 ? " and \(found.count - 3) more" : ""
                return "\(title) · \(text) · " + found.prefix(3).joined(separator: ", ") + more
            }
        }
        return lines("Left out", \.left) + lines("Changed", \.changed)
    }
}

extension Edits {
    /// `width` and `height` as the sensor lies, `orientation` from the original's EXIF.
    package func lightroomSettings(camera: String = "", width: Int, height: Int, orientation: Int) throws -> (xmp: Data, notes: LightroomNotes) {
        final class Report { var notes = LightroomNotes() }
        let report = Report()
        if let repairs, repairs.count > 0 { report.notes.left.append("Heal") }
        if !lens { report.notes.changed.append("Lens corrections aren’t switched off") }
        let xmp = try withEngineSettings(edge: 0, everything: true) { develop in
            var raw = sg_raw_settings()
            raw.exposure_ev = exposure
            raw.develop = develop
            if let white {
                raw.custom_white = true
                raw.temperature = white.temperature
                raw.tint = white.tint
            }
            var size = 0
            guard width > 0, height > 0, let turn = UInt16(exactly: orientation),
                  let bytes = sg_lightroom_xmp(&raw, camera, width, height, turn, Unmanaged.passUnretained(report).toOpaque(), { context, changed, text in
                      let report = Unmanaged<Report>.fromOpaque(context!).takeUnretainedValue()
                      if changed { report.notes.changed.append(String(cString: text!)) } else { report.notes.left.append(String(cString: text!)) }
                  }, &size) else {
                throw Failure("Could not write these edits for Lightroom.")
            }
            defer { sg_bytes_free(bytes, size) }
            return Data(bytes: bytes, count: size)
        }
        return (xmp, report.notes)
    }
}

/// A copy of one original with its edits. Lightroom reads them inside a DNG and
/// beside any other RAW.
package struct LightroomCopy {
    package let raw: Data
    let sidecar: Data?
    private(set) var notes: LightroomNotes

    package init(_ source: Photo, data: Data) throws {
        guard let image = CGImageSourceCreateWithData(data as CFData, Imaging.referenceOptions(source.url)), let orientation = Photo.orientation(image) else {
            throw Failure("Could not read which way up the original is.")
        }
        var photo = source
        if photo.pendingBalance { photo.resolveBalance(try EngineFrame(data).asShotWhite) }
        let edits = try photo.edits.lightroomSettings(camera: photo.camera, width: photo.width, height: photo.height, orientation: orientation)
        notes = edits.notes
        let document = try XMLDocument(data: edits.xmp)
        guard let root = document.rootElement(), let rdf = root.children?.first as? XMLElement,
              let settings = rdf.children?.first as? XMLElement,
              let shown = settings.attribute(forName: "tiff:Orientation")?.stringValue.flatMap(UInt16.init) else {
            throw Failure("Could not write these edits for Lightroom.")
        }
        // Names the writer, as the format asks. Our own reader looks for it.
        root.setAttributesWith(["x:xmptk": Self.writer])
        let written = try Self.addMetadata(photo, data, to: rdf)
        guard photo.format == "DNG" else {
            raw = data
            sidecar = Data(root.xmlString(options: [.nodeCompactEmptyElement]).utf8)
            return
        }
        // ImageIO would write the DNG again. Only the directory of its metadata changes here.
        sidecar = nil
        let (copy, replaced) = try data.withUnsafeBytes { bytes in
            let original = bytes.bindMemory(to: UInt8.self).baseAddress
            var size = 0
            guard let packet = sg_dng_packet(original, bytes.count, &size) else { throw Self.unreadable }
            let replaced = size > 0 ? try Self.merge(Data(bytes: packet, count: size), into: rdf, except: written) : false
            var xml = Data("<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n".utf8)
            xml += Data(root.xmlString(options: [.nodeCompactEmptyElement]).utf8) + Data("\n<?xpacket end=\"w\"?>".utf8)
            let copy = xml.withUnsafeBytes {
                sg_dng_embed(original, bytes.count, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, shown, &size)
            }
            guard let copy else { throw Self.unreadable }
            return (Data(bytesNoCopy: copy, count: size, deallocator: .custom { pointer, count in
                sg_bytes_free(pointer.assumingMemoryBound(to: UInt8.self), count)
            }), replaced)
        }
        raw = copy
        if replaced { notes.changed.append("Develop settings already in the DNG replaced") }
    }

    private static let unreadable = Failure("The metadata in this DNG can’t be updated safely.")

    /// Returns the names it wrote, each with its namespace.
    private static func addMetadata(_ photo: Photo, _ original: Data, to rdf: XMLElement) throws -> Set<String> {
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
        var written: Set<String> = ["http://ns.adobe.com/tiff/1.0/Orientation"]
        func add(_ key: String, _ values: [String], list: String? = nil) throws {
            guard !values.isEmpty else { return }
            let parts = key.split(separator: ":")
            written.insert(spaces[String(parts[0])]! + String(parts[1]))
            let property = XMLElement(name: key)
            metadata.addChild(property)
            let sequence = list.map { XMLElement(name: "rdf:" + $0) }
            if let sequence { property.addChild(sequence) }
            for value in values {
                guard value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff ||
                    [9, 10, 13].contains($0.value) }) else { throw Failure("Invalid character in the credit or keywords.") }
                let item = sequence == nil ? property : XMLElement(name: "rdf:li")
                if list == "Alt" { item.setAttributesWith(["xml:lang": "x-default"]) }
                item.stringValue = value
                sequence?.addChild(item)
            }
        }
        try add("xmp:Rating", [String(photo.rating)])
        try add("xmpDM:pick", [photo.flag == .none ? "0" : photo.flag == .pick ? "1" : "-1"])
        if !photo.photographer.isEmpty {
            try add("photoshop:Credit", [photo.photographer])
            try add("dc:creator", [photo.photographer], list: "Seq")
        }
        if let copyright = photo.copyright, !copyright.isEmpty { try add("dc:rights", [copyright], list: "Alt") }
        try add("dc:subject", photo.keywords, list: "Bag")
        // Only a correction. XMP says that a time without a zone has an unknown one, so it stays out unless the camera recorded it.
        if photo.correctedCapture != nil, let time = photo.deliveryTime(raw: original) {
            func date(_ key: CFString, _ fraction: CFString, _ zone: CFString) -> [String] {
                guard let text = time[key] else { return [] }
                return [text.prefix(10).replacingOccurrences(of: ":", with: "-") + "T" + text.suffix(8) +
                        (time[fraction].map { "." + $0 } ?? "") + (time[zone] ?? "")]
            }
            let taken = date(kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifOffsetTimeOriginal)
            for key in ["exif:DateTimeOriginal", "photoshop:DateCreated"] { try add(key, taken) }
            try add("xmp:CreateDate", date(kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifSubsecTimeDigitized, kCGImagePropertyExifOffsetTimeDigitized))
        }
        return written
    }

    private static let writer = "flowstate"

    /// The corrected capture time in a copy that flowstate wrote. Times from other apps could be in another zone, so they don't count.
    package static func correctedTime(_ url: URL, _ data: Data) -> String? {
        var xmp: Data?
        if url.pathExtension.lowercased() == "dng" {
            xmp = data.withUnsafeBytes { bytes in
                var size = 0
                guard let packet = sg_dng_packet(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size), size > 0 else { return nil }
                return Data(bytes: packet, count: size)
            }
        } else if let file = try? FileHandle(forReadingFrom: url.deletingPathExtension().appendingPathExtension("xmp")) {
            defer { try? file.close() }
            xmp = try? file.read(upToCount: 8 << 20)
        }
        guard let xmp, xmp.range(of: Data("x:xmptk=\"\(writer)\"".utf8)) != nil,
              let document = try? XMLDocument(data: xmp, options: [.nodeLoadExternalEntitiesNever]),
              // Our metadata is the second description. What another app left in a DNG comes after it.
              let text = try? document.nodes(forXPath: "/*/*/*[2]/*[local-name()='DateTimeOriginal']").first(where: { $0.uri == "http://ns.adobe.com/exif/1.0/" })?.stringValue,
              text.utf8.count >= 19 else { return nil }
        var time = text.prefix(10).replacingOccurrences(of: "-", with: ":") + " " + text.dropFirst(11).prefix(8)
        return time.withUTF8 { sg_capture_valid($0.baseAddress, $0.count) } ? time : nil
    }

    /// Keeps what the camera wrote. Compares namespaces, as a camera can choose other prefixes.
    private static func merge(_ data: Data, into rdf: XMLElement, except written: Set<String>) throws -> Bool {
        var previous = data
        while previous.last == 0 { previous.removeLast() }
        guard let xml = String(data: previous, encoding: .utf8), !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let existing = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]),
              let root = existing.rootElement() else { throw unreadable }
        let graph = root.localName == "RDF" ? root : root.elements(forLocalName: "RDF", uri: rdf.uri).first
        guard let descriptions = graph?.elements(forLocalName: "Description", uri: rdf.uri), !descriptions.isEmpty else { throw unreadable }
        // The first two in our own copy are the settings and metadata that this one writes afresh.
        let ours = root.attribute(forName: "x:xmptk")?.stringValue == writer
        var replaced = ours
        for node in descriptions.dropFirst(ours ? 2 : 0) {
            for field in (node.attributes ?? []) + (node.children ?? []) {
                let settings = field.uri == "http://ns.adobe.com/camera-raw-settings/1.0/"
                if settings { replaced = true }
                if settings || written.contains((field.uri ?? "") + (field.localName ?? "")) { field.detach() }
            }
            guard node.childCount > 0 || node.attributes?.contains(where: { $0.localName != "about" }) == true else { continue }
            node.attribute(forLocalName: "about", uri: rdf.uri)?.stringValue = ""
            node.detach()
            rdf.addChild(node)
        }
        return replaced
    }

    static let ownFolder = "Choose a different folder for Lightroom copies."
    static let taken = "A photo or Lightroom file already has this name."
    /// Lightroom pairs settings with a RAW by name, whatever the extension.
    private static let extensions = Set(Imaging.raw + ["xmp"])

    static func stems(_ names: [String]) -> Set<String> {
        Set(names.compactMap { name in
            let file = OriginalFiles.fold(name) as NSString
            return extensions.contains(file.pathExtension) ? file.deletingPathExtension : nil
        })
    }

    static func sameFolder(_ original: URL, _ folder: URL) -> Bool {
        var a = stat(), b = stat()
        let parent = original.resolvingSymlinksInPath().deletingLastPathComponent()
        if stat(parent.path, &a) == 0, stat(folder.path, &b) == 0 { return a.st_dev == b.st_dev && a.st_ino == b.st_ino }
        return OriginalFiles.fold(parent.path) == OriginalFiles.fold(folder.resolvingSymlinksInPath().path)
    }

    static func occupied(_ name: String, in directory: Int32) -> Bool {
        let stem = (name as NSString).deletingPathExtension
        return extensions.contains { ext in
            var info = stat()
            return fstatat(directory, stem + "." + ext, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
        }
    }

    package struct Settings {
        fileprivate let name: String
        fileprivate let data: Data
        fileprivate let directory: Int32

        /// Takes back the settings when their RAW could not be saved. Leaves a file that someone else has put there.
        package func withdraw() {
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            if (try? file.readToEnd()) == data { unlinkat(directory, name, 0) }
        }
    }

    /// Never replaces a file. Nil for a DNG, which carries its settings inside.
    package func publishSettings(for raw: String, in directory: Int32) throws -> Settings? {
        guard !Self.occupied(raw, in: directory) else { throw Failure(Self.taken) }
        guard let sidecar else { return nil }
        let settings = Settings(name: (raw as NSString).deletingPathExtension + ".xmp", data: sidecar, directory: directory)
        let temporary = ".flowstate-\(UUID().uuidString).partial"
        let fd = openat(directory, temporary, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        flock(fd, LOCK_EX | LOCK_NB)
        defer {
            unlinkat(directory, temporary, 0)
            try? file.close()
        }
        try file.write(contentsOf: sidecar)
        try Imaging.flush(fd)
        try file.seek(toOffset: 0)
        guard try file.readToEnd() == sidecar else { throw Failure("File changed during export.") }
        try Imaging.publishExclusive(temporary, to: settings.name, in: directory)
        return settings
    }
}
