import Grain
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class ImportSelection {
    private(set) var files = [URL]()
    private(set) var scanning = false
    private(set) var error: String?
    private(set) var folderCount = 0
    /// Photos that the project already has. They are marked and start without a tick.
    private(set) var known = [URL: ImportedPhotos.Copy]()
    private(set) var knownSelected = false
    private(set) var places = ""
    /// What else is in the folder, such as 12 videos and 1 other file.
    private(set) var others: String?
    /// Nothing says whether an earlier import made a second copy. With a tick, Import adds only the copies that are missing.
    var secondCopy = false {
        didSet { if secondCopy != oldValue { selectKnown(secondCopy) } }
    }

    /// How far a scan is: the files it has found, then what it says about them.
    private(set) var found = 0
    private(set) var progress: String?
    private(set) var previews = ImportPreviews()
    private var picture: (URL, FileStamp, Imaging.Preview)?

    // Start alongside the first date, even if Import has not drawn its tiles yet.
    func prepareGrid(_ url: URL) async {
        let source = previews
        let preview = await source.leading(url)
        if source === previews, !Task.isCancelled { picture = preview }
    }

    func camera(for photo: Photo) -> Imaging.Preview? {
        guard let (url, stamp, preview) = picture, url == photo.url,
              stamp == photo.pendingStamp, photo.edits == photo.initialEdits else { return nil }
        return preview
    }

    var listing: ObjectIdentifier { ObjectIdentifier(previews) }

    // Check all / none stays constant time even on a full card. Only materialise
    // a filtered array when the import starts, in the scanner's stable order.
    private var included = true
    private var sizes = [URL: Int64]()
    private var totalBytes: Int64?
    private var exceptionBytes: Int64 = 0

    var selectedBytes: Int64? { totalBytes.map { included ? $0 - exceptionBytes : exceptionBytes } }

    func measure() async {
        guard totalBytes == nil, !files.isEmpty, let bytes = await Self.measure(files), !Task.isCancelled else { return }
        sizes = bytes
        totalBytes = bytes.values.reduce(0, +)
        exceptionBytes = exceptions.reduce(0) { $0 + bytes[$1, default: 0] }
    }

    @concurrent private static func measure(_ files: [URL]) async -> [URL: Int64]? {
        var sizes = [URL: Int64]()
        for file in files {
            guard !Task.isCancelled, let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
            sizes[file] = Int64(size)
        }
        return sizes
    }
    private var exceptions = Set<URL>()
    @ObservationIgnored private var task: Task<Void, Never>?

    var selectedCount: Int { included ? files.count - exceptions.count : exceptions.count }
    var selectedFiles: [URL] {
        if exceptions.isEmpty { return included ? files : [] }
        return files.filter { isSelected($0) }
    }

    func isSelected(_ url: URL) -> Bool { included != exceptions.contains(url) }

    /// The photo clicked last. With Shift, everything from there to the next click gets the same tick.
    @ObservationIgnored private var anchor: URL?

    func click(_ url: URL, range: Bool) {
        if range, let anchor, let from = files.firstIndex(of: anchor), let to = files.firstIndex(of: url) {
            select(files[min(from, to)...max(from, to)], isSelected(anchor))
        } else { select([url], !isSelected(url)) }
        anchor = url
    }

    private func select(_ urls: some Sequence<URL>, _ enabled: Bool) {
        var changed = exceptions, bytes = exceptionBytes
        for url in urls where isSelected(url) != enabled {
            if changed.insert(url).inserted { bytes += sizes[url, default: 0] }
            else { changed.remove(url); bytes -= sizes[url, default: 0] }
        }
        (exceptions, exceptionBytes) = (changed, bytes)
    }

    func selectKnown(_ enabled: Bool) {
        select(known.keys, enabled)
        knownSelected = enabled
    }

    func selectAll(_ enabled: Bool) {
        included = enabled
        knownSelected = enabled
        exceptions.removeAll()
        anchor = nil
        exceptionBytes = 0
    }

    func cancel() {
        task?.cancel()
        task = nil
        if scanning { error = "Scan stopped." }
        scanning = false
    }

    deinit { task?.cancel() }

    func reset(folderCount: Int = 0) {
        cancel()
        files = []
        known = [:]
        others = nil
        progress = nil
        found = 0
        totalBytes = nil
        sizes = [:]
        error = nil
        previews = ImportPreviews()
        picture = nil
        selectAll(true)
        self.folderCount = folderCount
    }

    // A tracked-folder review is a fixed list of files. Never expand a path
    // into new descendants if it has become a directory since the scan.
    func review(_ additions: [URL], folderCount: Int) {
        reset(folderCount: folderCount)
        var seen = Set<URL>()
        files = additions.filter { seen.insert($0).inserted }
    }

    func scan(_ roots: [URL], folderCount: Int, in lib: Library) {
        reset(folderCount: folderCount)
        guard roots.allSatisfy(\.isFileURL) else {
            error = "Choose local files or folders."
            return
        }
        scanning = true
        let listing = listing, photos = lib.photos
        // Apart from the audit under way, which can take minutes.
        let audit = OriginalAudit(cache: lib.catalogue.previews, project: lib.catalogue.file)
        task = Task { [weak self] in
            do {
                let (found, others) = try await Self.discover(roots) { count in
                    Task { @MainActor in if let self, self.listing == listing { self.found = count } }
                }
                let known = try await ImportedPhotos.find(found, in: photos, audit: audit) { checked, total in
                    guard !Task.isCancelled else { return }
                    self?.progress = "Comparing \(checked.formatted()) of \(total.formatted()) with the project…"
                }
                try Task.checkCancellation()
                self?.files = found
                self?.others = Self.label(others)
                self?.known = known
                self?.places = ImportedPhotos.places(known.values)
                if let self { selectKnown(secondCopy) }
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.scanning = false
        }
    }

    // File discovery never writes a catalogue or builds developed previews.
    private nonisolated static func discover(_ roots: [URL], found: @escaping @Sendable (Int) -> Void) async throws -> (photos: [URL], others: [URL]) {
        try Task.checkCancellation()
        return try await Imaging(previews: .temporaryDirectory).contents(of: roots, found: found)
    }

    private static func label(_ others: [URL]) -> String? {
        let videos = others.count { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .movie) == true }, rest = others.count - videos
        var parts = [String]()
        if videos > 0 { parts.append(videos == 1 ? "1 video" : "\(videos.formatted()) videos") }
        if rest > 0 {
            let kind: String = (videos > 0 ? "other " : "") + (rest == 1 ? "file" : "files")
            parts.append("\(rest.formatted()) \(kind)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }
}

// A single decoder bounds simultaneous reads from a card. A new scan gets a
// new cache, since two cards can mount at exactly the same path.
actor ImportPreviews {
    private let images = NSCache<NSURL, CGImage>()
    private var first: (URL, FileStamp, Imaging.Preview)?

    func leading(_ url: URL) -> (URL, FileStamp, Imaging.Preview)? {
        if first?.0 != url { _ = thumbnail(url, leading: true) }
        return first?.0 == url ? first : nil
    }

    init() {
        images.countLimit = 128
        images.totalCostLimit = 32 * 1024 * 1024
    }

    func thumbnail(_ url: URL, leading: Bool = false) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let image = images.object(forKey: url as NSURL) { return image }
        let stamp = leading ? try? FileStamp(url) : nil
        guard let image = Self.picture(url, create: CardImport.volume(containing: url) == nil) else { return nil }
        if let stamp, (try? FileStamp(url)) == stamp {
            let preview = Imaging.Preview(image, source: .camera)
            first = (url, stamp, preview)
        }
        images.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return image
    }

    // A camera thumbnail can be visible before Add has read the entire RAW.
    // Never use it as the verified picture or to stand in for an edit.
    @concurrent static func pending(_ photo: Photo, viewer: Imaging) async -> Imaging.Preview? {
        guard let stamp = photo.pendingStamp, photo.isRaw, photo.edits == photo.initialEdits else { return nil }
        let release = await viewer.startPhoto(photo, .grid)
        defer { release() }
        guard !Task.isCancelled, (try? FileStamp(photo.url)) == stamp,
              let image = picture(photo.url, create: false),
              (try? FileStamp(photo.url)) == stamp else { return nil }
        return Imaging.Preview(image, source: .camera)
    }

    private static func picture(_ url: URL, create: Bool) -> CGImage? {
        autoreleasepool {
            // A damaged card can claim any size. ImageIO on macOS 15 crashes from 141 TB.
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1 << 40,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: create,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 320,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary), !Task.isCancelled else { return nil }
            return image
        }
    }
}

struct ImportGrid: View {
    let selection: ImportSelection
    /// The source may be on a drive that still has to wake up.
    let checking: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !selection.files.isEmpty {
                HStack(spacing: 6) {
                    Text("\(selection.selectedCount) of \(selection.files.count) selected")
                        .font(.figures(Style.body)).lineLimit(1)
                    if selection.folderCount > 1 {
                        ViewThatFits {
                            Text("·  \(selection.folderCount) folders").foregroundStyle(Color.quietInk)
                            EmptyView()
                        }
                    }
                    Spacer(minLength: 0)
                    let all = selection.selectedCount == selection.files.count
                    Button(all ? "Select none" : "Select all") { selection.selectAll(!all) }
                        .accessibilityLabel(all ? "Deselect all photos" : "Select all photos")
                        .help(all ? "Deselect all photos" : "Select all photos")
                }
                .buttonStyle(StudioButtonStyle()).padding(.horizontal, Style.edge).frame(height: 36).background(Color.panel)
            }
            if !selection.known.isEmpty {
                let count = selection.known.count, selected = selection.knownSelected
                let text: String = "\(count) \(count == 1 ? "photo is" : "photos are") already in \(selection.places)"
                    + (selection.secondCopy ? ". Import only adds the copies that are missing." : "")
                HStack(spacing: 6) {
                    Text(text).font(.figures(Style.body)).foregroundStyle(Color.quietInk).lineLimit(1).help(text)
                    Spacer(minLength: 0)
                    Button(selected ? "Deselect them" : "Select them") { selection.selectKnown(!selected) }
                        .accessibilityLabel(selected ? "Deselect photos already in the project" : "Select photos already in the project")
                }
                .buttonStyle(StudioButtonStyle()).padding(.horizontal, Style.edge).frame(height: 36).background(Color.panel)
            }
            if let others = selection.others {
                Text("Import leaves out \(others)").font(.figures(Style.body)).foregroundStyle(Color.quietInk).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Style.edge).frame(height: 28).background(Color.panel)
            }
            Group {
                if checking || selection.scanning {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(checking ? "Checking source…" : selection.progress ??
                             (selection.found == 0 ? "Scanning photos…" : "Scanning photos… \(selection.found.formatted()) found")).font(.figures(Style.body))
                        if !checking { Button("Stop") { selection.cancel() }.buttonStyle(StudioButtonStyle()) }
                    }
                } else if let error = selection.error {
                    Text(error).lineLimit(4).help(error).padding()
                } else if selection.files.isEmpty {
                    Text(selection.folderCount == 0 ? "Choose a folder on the left or drop one here" : "No photos in this folder")
                        .foregroundStyle(Color.quietInk).padding()
                } else {
                    ImportPhotos(selection: selection).id(selection.listing)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 12)).background(Color.well)
    }
}

/// The card can hold thousands of photos. Keep only visible buttons and read their
/// pictures in screen order, without laying out the grid again as each one arrives.
private struct ImportPhotos: NSViewRepresentable {
    let selection: ImportSelection
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> Scroll {
        let scroll = Scroll()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = Sheet()
        return scroll
    }

    func updateNSView(_ scroll: Scroll, context: Context) {
        // Observe ticks even on the first update, before AppKit has sized the clip.
        scroll.setAccessibilityValue("\(selection.selectedCount) of \(selection.files.count) selected")
        if scroll.symbols.increased != Contrast.shared.increased { scroll.symbols = Symbols() }
        scroll.selection = enabled ? selection : nil
        scroll.refresh()
    }

    static func dismantleNSView(_ scroll: Scroll, coordinator: ()) {
        scroll.reading?.cancel()
    }

    final class Sheet: NSView {
        override var isFlipped: Bool { true }
    }

    // Configuring SF Symbols for every tile costs more than the rest of a scroll.
    @MainActor struct Symbols {
        let increased = Contrast.shared.increased
        let tick = icon("checkmark.square", .active)
        let box = icon("square", .restInk)
        let photo = icon("photo", .quietInk)
        let warning = icon("exclamationmark.triangle", .quietInk)

        private static func icon(_ name: String, _ colour: Color) -> NSImage? {
            let style = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                .applying(.init(paletteColors: [NSColor(colour)]))
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(style)
        }
    }

    final class Scroll: NSScrollView {
        var symbols = Symbols()
        var selection: ImportSelection?
        var reading: Task<Void, Never>?
        private var tiles = [Int: Tile]()
        private var range = 0..<0

        override func reflectScrolledClipView(_ clip: NSClipView) {
            super.reflectScrolledClipView(clip)
            refresh()
        }

        func refresh() {
            guard let documentView else { return }
            let rect = contentView.bounds
            guard let selection, rect.width > 0, rect.height > 0 else {
                reading?.cancel()
                range = 0..<0
                return
            }
            let gap: CGFloat = 4, inset: CGFloat = 5
            let span = max(1, rect.width - 2 * inset + gap)
            let columns = max(1, Int(span / (120 + gap)))
            let width = span / CGFloat(columns) - gap
            let height = ceil(max(1, width - 12) / 1.5) + 41
            let files = selection.files, rows = (files.count + columns - 1) / columns
            let size = CGSize(width: rect.width, height: CGFloat(rows) * (height + gap) + 2 * inset - gap)
            if documentView.frame.size != size {
                documentView.setFrameSize(size)
            }
            let first = max(0, Int((rect.minY - inset + gap) / (height + gap)))
            let end = min(files.count, max(0, Int(ceil((rect.maxY - inset) / (height + gap)))) * columns)
            let visible = min(first * columns, end)..<end
            for (index, tile) in tiles where !visible.contains(index) {
                tile.removeFromSuperview()
                tiles[index] = nil
            }
            for index in visible {
                let tile: Tile
                if let existing = tiles[index] { tile = existing }
                else {
                    tile = Tile(url: files[index], selection: selection, symbols: symbols)
                    tiles[index] = tile
                    documentView.addSubview(tile)
                }
                tile.frame = CGRect(x: inset + CGFloat(index % columns) * (width + gap),
                                    y: inset + CGFloat(index / columns) * (height + gap), width: width, height: height)
                if tile.symbols.increased != symbols.increased { tile.symbols = symbols; tile.needsDisplay = true }
                tile.checked = selection.isSelected(tile.url)
            }
            guard range != visible else { return }
            range = visible
            reading?.cancel()
            let pending = visible.compactMap { tiles[$0] }.filter { $0.image == nil && !$0.failed }
            let previews = selection.previews
            reading = Task {
                for tile in pending {
                    guard !Task.isCancelled else { return }
                    let image = await previews.thumbnail(tile.url, leading: tile.url == files.first)
                    guard !Task.isCancelled else { return }
                    tile.show(image)
                }
            }
        }
    }

    final class Tile: NSView {
        let url: URL
        private let selection: ImportSelection
        private let already: String?
        var image: NSImage?
        var failed = false
        var checked = false {
            didSet {
                guard oldValue != checked else { return }
                needsDisplay = true
            }
        }

        var symbols: Symbols

        init(url: URL, selection: ImportSelection, symbols: Symbols) {
            self.symbols = symbols
            self.url = url
            self.selection = selection
            let copy = selection.known[url]
            already = copy.map { $0.folder.map { "Already in " + $0 } ?? "In project" }
            super.init(frame: .zero)
            wantsLayer = true
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(url.lastPathComponent)
            setAccessibilityValue(already)
            let place = copy.flatMap { $0.folder == nil ? nil : "\nAlready in \($0.url.path)" } ?? ""
            toolTip = url.path + place
        }

        required init?(coder: NSCoder) { nil }

        func show(_ preview: CGImage?) {
            if let preview { image = NSImage(cgImage: preview, size: .zero) }
            else { failed = true; toolTip = "Preview unavailable · " + (toolTip ?? url.path) }
            needsDisplay = true
        }

        override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && (enclosingScrollView as? Scroll)?.selection != nil }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 49 { selection.click(url, range: event.modifierFlags.contains(.shift)) }
            else { super.keyDown(with: event) }
        }

        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { bounds.fill() }

        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) {
                selection.click(url, range: event.modifierFlags.contains(.shift))
            }
        }

        override func isAccessibilitySelected() -> Bool { checked }

        override func accessibilityPerformPress() -> Bool {
            selection.click(url, range: false)
            return true
        }

        private static let nameFont = NSFont.fileName(Style.body)

        override func draw(_ dirtyRect: NSRect) {
            if checked { NSColor(Color.selected).setFill(); bounds.fill() }
            let ink = NSColor(checked ? Color.active : Color.restInk)
            func symbol(_ icon: NSImage?, at point: CGPoint) {
                guard let icon else { return }
                icon.draw(at: CGPoint(x: point.x - icon.size.width / 2, y: point.y - icon.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
            }
            let photo = CGRect(x: 6, y: 36, width: bounds.width - 12, height: bounds.height - 41)
            if let image {
                let scale = min(photo.width / image.size.width, photo.height / image.size.height)
                let w = image.size.width * scale, h = image.size.height * scale
                image.draw(in: CGRect(x: photo.midX - w / 2, y: photo.midY - h / 2, width: w, height: h),
                           from: .zero, operation: .sourceOver, fraction: checked ? 1 : 0.45)
            } else {
                symbol(failed ? symbols.warning : symbols.photo, at: CGPoint(x: photo.midX, y: photo.midY))
            }
            symbol(checked ? symbols.tick : symbols.box, at: CGPoint(x: 14, y: 18))
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            func line(_ text: String, y: CGFloat, font: NSFont) {
                (text as NSString).draw(in: CGRect(x: 27, y: y, width: bounds.width - 33, height: 16),
                                        withAttributes: [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph])
            }
            line(url.lastPathComponent, y: already == nil ? 10 : 17, font: Self.nameFont)
            if let already { line(already, y: 3, font: .systemFont(ofSize: Style.small)) }
        }
    }
}
