import Foundation
import ImageIO
import GrainZig

package func fileList(_ names: [String]) -> String {
    let more = names.count > 3 ? " and \(names.count - 3) more" : ""
    return names.prefix(3).joined(separator: ", ") + more
}

/// What Lightroom shows differently, for the summary after an export.
package struct LightroomNotes: Sendable, Equatable {
    /// Edits that have no place in Lightroom's settings.
    package internal(set) var left = [String]()
    /// Edits that arrive, but not as they were.
    package internal(set) var changed = [String]()

    fileprivate(set) var limited = false

    package static func limitWarning(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        let photos = count == 1 ? "1 photo" : "\(count) photos"
        return "Limited masks on \(photos) aren’t included."
    }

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
                return "\(title) · \(text) · " + fileList(found)
            }
        }
        let limited = files.compactMap { $0.notes.limited ? $0.name : nil }
        let warning = limitWarning(limited.count).map { [$0 + " · " + fileList(limited)] } ?? []
        return warning + lines("Left out", \.left) + lines("Changed", \.changed)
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
            if let set = develop.pointee.masks { report.notes.limited = sg_masks_limited(set) }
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
    package let sidecar: Data?
    package private(set) var notes: LightroomNotes

    package init(_ source: Photo, data: Data) throws {
        guard let image = CGImageSourceCreateWithData(data as CFData, Imaging.referenceOptions(source.url)), let orientation = Photo.orientation(image) else {
            throw Failure("Could not read which way up the original is.")
        }
        var photo = source
        // Add shows this name. An empty credit means that it was cleared.
        let named = Self.namesArtist(image), kept = "The credit in the RAW itself stays"
        if photo.pendingBalance { photo.resolveBalance(try EngineFrame(data).asShotWhite) }
        let edits = try photo.edits.lightroomSettings(camera: photo.camera, width: photo.width, height: photo.height, orientation: orientation)
        notes = edits.notes
        if photo.format != "DNG", let beside = Self.settings(beside: photo.url), beside.original == photo.digest {
            notes.left.append("Edits in the XMP file next to the original")
        }
        let document = try XMLDocument(data: edits.xmp)
        guard let root = document.rootElement(), let rdf = root.children?.first as? XMLElement,
              let settings = rdf.children?.first as? XMLElement,
              let shown = settings.attribute(forName: "tiff:Orientation")?.stringValue.flatMap(UInt16.init) else {
            throw Failure("Could not write these edits for Lightroom.")
        }
        // What the copy has to match: the original as it lies now, turned the way the user turned it.
        photo.dngDigest = Imaging.dngDigest(photo.url, data, orientation: shown)
        // Names the writer, as the format asks. Our own reader looks for it.
        root.setAttributesWith(["x:xmptk": Self.writer])
        let written = try Self.addMetadata(photo, data, named: named, to: rdf)
        guard photo.format == "DNG" else {
            raw = data
            if named, photo.photographer.isEmpty { notes.changed.append(kept) }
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
        // Blanking the old metadata must never reach into the picture.
        guard Imaging.dngDigest(photo.url, copy) == photo.dngDigest else { throw Self.unreadable }
        raw = copy
        // The name can also be outside the XMP, where it can't be removed.
        if named, photo.photographer.isEmpty, CGImageSourceCreateWithData(copy as CFData, Imaging.referenceOptions(photo.url)).map(Self.namesArtist) == true {
            notes.changed.append(kept)
        }
        if replaced { notes.changed.append("Develop settings already in the DNG replaced") }
    }

    private static func namesArtist(_ image: CGImageSource) -> Bool {
        let tiff = (CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        return (tiff?[kCGImagePropertyTIFFArtist] as? String)?.contains { !$0.isWhitespace } == true
    }

    private static let unreadable = Failure("The metadata in this DNG can’t be updated safely.")

    /// Returns the names it wrote, each with its namespace.
    private static func addMetadata(_ photo: Photo, _ original: Data, named: Bool, to rdf: XMLElement) throws -> Set<String> {
        let metadata = XMLElement(name: "rdf:Description")
        metadata.setAttributesWith(["rdf:about": ""])
        let spaces = [
            "xmp": "http://ns.adobe.com/xap/1.0/", "dc": "http://purl.org/dc/elements/1.1/",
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
        var written: Set<String> = ["http://ns.adobe.com/tiff/1.0/Orientation"]
        /// `cleared` also takes away what another app wrote, along with the `other` names for the same thing.
        func add(_ key: String, _ values: [String], list: String? = nil, cleared: Bool = false, other: String? = nil) throws {
            guard !values.isEmpty || cleared else { return }
            let parts = key.split(separator: ":")
            written.insert(spaces[String(parts[0])]! + String(parts[1]))
            if let other { written.insert(other) }
            guard !values.isEmpty else { return }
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
        try add("\(writer):Original", [photo.format == "DNG" ? photo.dngDigest : photo.digest].compactMap(\.self))
        func text(_ value: String?) -> [String] { value.map { $0.isEmpty ? [] : [$0] } ?? [] }
        try add("photoshop:Credit", text(photo.photographer), cleared: named)
        try add("dc:creator", text(photo.photographer), list: "Seq", cleared: named, other: "http://ns.adobe.com/tiff/1.0/Artist")
        try add("dc:rights", text(photo.copyright), list: "Alt", cleared: photo.copyright != nil, other: "http://ns.adobe.com/tiff/1.0/Copyright")
        try add("dc:subject", photo.keywords, list: "Bag", cleared: photo.creditKeywords != nil, other: "http://ns.adobe.com/lightroom/1.0/hierarchicalSubject")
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

    /// Keeps what the camera wrote. Compares namespaces, as a camera can choose other prefixes.
    private static func merge(_ data: Data, into rdf: XMLElement, except written: Set<String>) throws -> Bool {
        let (ours, descriptions) = try descriptions(in: data)
        // The first two in our own copy are the settings and metadata that this one writes afresh.
        var replaced = ours
        for node in descriptions.dropFirst(ours ? 2 : 0) {
            for field in (node.attributes ?? []) + (node.children ?? []) {
                let settings = field.uri == settingsSpace
                if isEdit(field) { replaced = true }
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
