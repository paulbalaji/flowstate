import Foundation
import ImageIO
import GrainZig

package struct LightroomCopy {
    package let raw: Data
    package let sidecar: Data?

    init(_ photo: Photo, data: Data) throws {
        let document = try XMLDocument(xmlString: """
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="flowstate">
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about=""/></rdf:RDF>
            </x:xmpmeta>
            """)
        guard let root = document.rootElement(), let rdf = root.children?.first as? XMLElement else { throw Self.unreadable }
        let written = try Self.addMetadata(photo, data, to: rdf)
        guard photo.format == "DNG" else {
            raw = data
            sidecar = Data(root.xmlString(options: [.nodeCompactEmptyElement]).utf8)
            return
        }
        // ImageIO would write the DNG again. Only the directory of its metadata changes here.
        sidecar = nil
        guard let image = CGImageSourceCreateWithData(data as CFData, Imaging.referenceOptions(photo.url)),
              let orientation = Photo.orientation(image), let shown = UInt16(exactly: orientation) else { throw Self.unreadable }
        let copy = try data.withUnsafeBytes { bytes in
            let original = bytes.bindMemory(to: UInt8.self).baseAddress
            var size = 0
            guard let packet = sg_dng_packet(original, bytes.count, &size) else { throw Self.unreadable }
            if size > 0 { try Self.merge(Data(bytes: packet, count: size), into: rdf, except: written) }
            var xml = Data("<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n".utf8)
            xml += Data(root.xmlString(options: [.nodeCompactEmptyElement]).utf8) + Data("\n<?xpacket end=\"w\"?>".utf8)
            let copy = xml.withUnsafeBytes {
                sg_dng_embed(original, bytes.count, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, shown, &size)
            }
            guard let copy else { throw Self.unreadable }
            return Data(bytesNoCopy: copy, count: size, deallocator: .custom { pointer, count in
                sg_bytes_free(pointer.assumingMemoryBound(to: UInt8.self), count)
            })
        }
        // Blanking the old metadata must never reach into the picture.
        guard Imaging.dngDigest(photo.url, copy) == photo.dngDigest else { throw Self.unreadable }
        raw = copy
    }

    private static let unreadable = Failure("The metadata in this DNG can’t be updated safely.")

    /// Returns the names it wrote, each with its namespace.
    private static func addMetadata(_ photo: Photo, _ original: Data, to rdf: XMLElement) throws -> Set<String> {
        let metadata = XMLElement(name: "rdf:Description")
        metadata.setAttributesWith(["rdf:about": ""])
        let spaces = [
            "xmp": "http://ns.adobe.com/xap/1.0/",
            "photoshop": "http://ns.adobe.com/photoshop/1.0/",
            "exif": "http://ns.adobe.com/exif/1.0/", writer: space
        ]
        for (name, uri) in spaces {
            let namespace = XMLNode(kind: .namespace)
            namespace.name = name
            namespace.stringValue = uri
            metadata.addNamespace(namespace)
        }
        rdf.addChild(metadata)
        var written = Set<String>()
        func add(_ key: String, _ values: [String]) throws {
            guard let value = values.first else { return }
            let parts = key.split(separator: ":")
            written.insert(spaces[String(parts[0])]! + String(parts[1]))
            let property = XMLElement(name: key)
            property.stringValue = value
            metadata.addChild(property)
        }
        try add("\(writer):Original", [photo.format == "DNG" ? photo.dngDigest : photo.digest].compactMap(\.self))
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

    private static let settingsSpace = "http://ns.adobe.com/camera-raw-settings/1.0/"
    private static let writer = "flowstate"
    private static let space = "https://flowstate.rocks/ns/1.0/"

    /// What flowstate itself wrote: the photo it belongs to and a corrected capture time.
    private struct Own { let original, time: String? }
    private struct Beside { let own: Own? }

    /// Nil for XMP from any other app.
    private static func own(_ xmp: Data) -> Own? {
        guard let document = try? XMLDocument(data: xmp, options: [.nodeLoadExternalEntitiesNever]),
              document.rootElement()?.attribute(forName: "x:xmptk")?.stringValue == writer else { return nil }
        // Our metadata is the second description. What another app left in a DNG comes after it.
        func value(_ name: String, _ space: String) -> String? {
            (try? document.nodes(forXPath: "/*/*/*[2]/*[local-name()='\(name)']"))?.first { $0.uri == space }?.stringValue
        }
        return Own(original: value("Original", space), time: value("DateTimeOriginal", "http://ns.adobe.com/exif/1.0/"))
    }

    private static func packet(inside dng: Data) -> Data? {
        dng.withUnsafeBytes { bytes in
            var size = 0
            guard let packet = sg_dng_packet(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &size), size > 0 else { return nil }
            return Data(bytes: packet, count: size)
        }
    }

    // Lightroom writes these flags even on untouched DNGs. Other settings can be edits even when false.
    private static func isEdit(_ field: XMLNode) -> Bool {
        field.uri == settingsSpace && !(field.stringValue == "False" && (field.localName == "HasCrop" || field.localName == "HasSettings"))
    }

    /// Whether replacing this file would take edits with it. Every other RAW keeps them in an XMP file, which stays.
    static func holdsEdits(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "dng", let dng = try? Data(contentsOf: url),
              let xmp = packet(inside: dng), let (ours, nodes) = try? descriptions(in: xmp) else { return false }
        return ours || nodes.contains { node in
            ((node.attributes ?? []) + (node.children ?? [])).contains(where: isEdit)
        }
    }

    /// Only a file that is there takes a name. A name the drive can't have is an error, or the search for a free one never ends.
    private static func exists(_ name: String, in directory: Int32) throws -> Bool {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }

    private static func settings(beside raw: URL) -> Own? {
        let folder = open(raw.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        return (try? settings(for: raw.lastPathComponent, in: folder))?.own
    }

    /// The XMP file that Lightroom would pair with a RAW of this name. Nil if there is none.
    private static func settings(for raw: String, in directory: Int32) throws -> Beside? {
        for ext in ["xmp", "XMP"] {
            let name = (raw as NSString).deletingPathExtension + "." + ext
            guard try exists(name, in: directory) else { continue }
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return Beside(own: nil) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            return Beside(own: (try? file.read(upToCount: 8 << 20)).flatMap(own))
        }
        return nil
    }

    /// The corrected capture time in a copy that flowstate wrote of this photo. Times from other apps could be in another zone, so they don't count.
    package static func correctedTime(_ photo: Photo, _ data: Data) -> String? {
        let dng = photo.format == "DNG"
        let found = dng ? packet(inside: data).flatMap(own) : settings(beside: photo.url)
        guard let found, let original = found.original, original == (dng ? photo.dngDigest : photo.digest),
              let text = found.time, text.utf8.count >= 19 else { return nil }
        var time = text.prefix(10).replacingOccurrences(of: "-", with: ":") + " " + text.dropFirst(11).prefix(8)
        return time.withUTF8 { sg_capture_valid($0.baseAddress, $0.count) } ? time : nil
    }

    /// The previous file can stay under a numbered name, so that must not have settings either.
    static func hasSettings(_ name: String, in directory: Int32) throws -> Bool { try settings(for: name, in: directory) != nil }

    /// Why a RAW without edits can't have this name. Lightroom would give it the settings in the XMP file that is there,
    /// so only the photo's own may be. An XMP file is never replaced or removed, as it can hold the only copy of its edits.
    static func obstacle(_ name: String, for photo: Photo, in directory: Int32) throws -> String? {
        guard (name as NSString).pathExtension.lowercased() != "dng", let found = try settings(for: name, in: directory) else { return nil }
        guard let own = found.own else { return "An XMP file from another app already has this name." }
        return own.original == photo.digest ? nil : "An XMP file with another photo’s edits already has this name."
    }

    private static func descriptions(in data: Data) throws -> (Bool, [XMLElement]) {
        var previous = data
        while previous.last == 0 { previous.removeLast() }
        guard let xml = String(data: previous, encoding: .utf8), !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let existing = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]),
              let root = existing.rootElement() else { throw unreadable }
        let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        let graph = root.localName == "RDF" ? root : root.elements(forLocalName: "RDF", uri: rdf).first
        guard let descriptions = graph?.elements(forLocalName: "Description", uri: rdf), !descriptions.isEmpty else { throw unreadable }
        return (root.attribute(forName: "x:xmptk")?.stringValue == writer, descriptions)
    }

    private static func merge(_ data: Data, into rdf: XMLElement, except written: Set<String>) throws {
        let (_, descriptions) = try descriptions(in: data)
        for node in descriptions {
            for field in (node.attributes ?? []) + (node.children ?? []) {
                if written.contains((field.uri ?? "") + (field.localName ?? "")) { field.detach() }
            }
            guard node.childCount > 0 || node.attributes?.contains(where: { $0.localName != "about" }) == true else { continue }
            node.attribute(forLocalName: "about", uri: rdf.uri)?.stringValue = ""
            node.detach()
            rdf.addChild(node)
        }
    }

    static let ownFolder = "Choose a different folder for copies with corrected times."
    static let taken = "A photo or XMP file already has this name."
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

    static func occupied(_ name: String, in directory: Int32) throws -> Bool {
        let stem = (name as NSString).deletingPathExtension
        return try extensions.contains { try exists(stem + "." + $0, in: directory) }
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
        guard try !Self.occupied(raw, in: directory) else { throw Failure(Self.taken) }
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
