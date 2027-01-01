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
    private(set) var shots = ImportedPhotos.Listing()
    var known: [URL: ImportedPhotos.Copy] { shots.known }
    private(set) var tiles = [URL]()
    private(set) var knownPhotos = PhotoCount.zero

    private func show(_ originals: [URL], _ listing: ImportedPhotos.Listing) {
        files = originals
        shots = listing
        let partners = Set(shots.jpeg.values)
        tiles = partners.isEmpty ? files : files.filter { !partners.contains($0) }
        knownPhotos = shots.count(Set(known.keys))
        knownOffline = tiles.count { shots.offline($0) }
    }
    private(set) var knownOffline = 0
    private(set) var knownSelected = false
    private(set) var places = ""
    /// What else is in the folder, such as 12 videos and 1 other file.
    private(set) var others: String?
    /// Nothing says whether an earlier import made a second copy. With a tick, Import adds only the copies that are missing.
    /// It can't tell for a photo whose drive is away, so that one waits for a click.
    var secondCopy = false {
        didSet { if secondCopy != oldValue { selectKnown(secondCopy, offline: false) } }
    }

    /// How far a scan is: the files it has found, then what it says about them.
    private(set) var found = 0
    private(set) var progress: String?
    private(set) var previews = ImportPreviews()
    private(set) var estimate = ImportEstimate()
    private var picture: (URL, FileStamp, Imaging.Preview)?

    // Start alongside the first date, even if Import has not drawn its tiles yet.
    func prepareGrid(_ url: URL) async {
        let source = previews
        let preview = await source.leading(url)
        if source === previews, !Task.isCancelled { picture = preview }
    }

    func camera(for photo: Photo) -> Imaging.Preview? {
        guard let (url, stamp, preview) = picture, url == photo.url,
              stamp == photo.pendingStamp, !photo.hasEdits else { return nil }
        return preview
    }

    var listing: ObjectIdentifier { ObjectIdentifier(previews) }

    // Check all / none stays constant time even on a full card. Only materialise
    // a filtered array when the import starts, in the scanner's stable order.
    private var included = true
    private var sizes = [URL: Int64]()
    private var totalBytes: Int64?
    private var exceptionBytes: Int64 = 0
    private var exceptionPairs = 0

    var selectedBytes: Int64? { totalBytes.map { included ? $0 - exceptionBytes : exceptionBytes } }

    func measure() async {
        guard totalBytes == nil, !files.isEmpty, let bytes = await Self.measure(files), !Task.isCancelled else { return }
        sizes = bytes
        for (raw, jpeg) in shots.jpeg { sizes[raw, default: 0] += bytes[jpeg, default: 0] }
        totalBytes = bytes.values.reduce(0, +)
        exceptionBytes = exceptions.reduce(0) { $0 + sizes[$1, default: 0] }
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

    var selectedCount: Int { included ? tiles.count - exceptions.count : exceptions.count }
    var selectionCount: PhotoCount { PhotoCount(files: selectedCount + selectedPairs, pairs: selectedPairs) }
    var selectedPairs: Int { included ? shots.jpeg.count - exceptionPairs : exceptionPairs }
    var selectedFiles: [URL] {
        let exceptions = exceptions, included = included
        if exceptions.isEmpty { return included ? files : [] }
        let selected = tiles.filter { included != exceptions.contains($0) }
        if shots.jpeg.isEmpty { return selected }
        return selected.flatMap { file in shots.jpeg[file].map { [file, $0] } ?? [file] }
    }

    func firstSelected(_ count: Int) -> [URL] {
        selectedCount == 0 ? [] : Array(tiles.lazy.filter { self.isSelected($0) }.prefix(count))
    }

    func isSelected(_ url: URL) -> Bool { included != exceptions.contains(url) }

    /// The photo clicked last. With Shift, everything from there to the next click gets the same tick.
    private var anchor: URL?
    var current: URL? { anchor ?? tiles.first }
    private(set) var interval: ClosedRange<Int>?

    func click(_ url: URL, range: Bool) {
        if range, let anchor, let from = tiles.firstIndex(of: anchor), let to = tiles.firstIndex(of: url) {
            let span = min(from, to)...max(from, to)
            interval = span
            select(tiles[span], isSelected(anchor))
        } else {
            interval = nil
            select([url], !isSelected(url))
        }
        anchor = url
    }

    private func select(_ urls: some Sequence<URL>, _ enabled: Bool) {
        var changed = exceptions, bytes = exceptionBytes, pairs = exceptionPairs
        for url in urls where isSelected(url) != enabled {
            let inserted = changed.insert(url).inserted
            if !inserted { changed.remove(url) }
            bytes += (inserted ? 1 : -1) * sizes[url, default: 0]
            if shots.jpeg[url] != nil { pairs += inserted ? 1 : -1 }
        }
        (exceptions, exceptionBytes, exceptionPairs) = (changed, bytes, pairs)
    }

    func selectKnown(_ enabled: Bool, offline: Bool = true) {
        interval = nil
        let some = tiles.filter { known[$0] != nil && (offline || !shots.offline($0)) }
        guard !some.isEmpty else { return }
        select(some, enabled)
        knownSelected = enabled
    }

    func selectAll(_ enabled: Bool) {
        included = enabled
        knownSelected = enabled
        exceptions.removeAll()
        anchor = nil
        interval = nil
        exceptionBytes = 0
        exceptionPairs = 0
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
        show([], .init())
        others = nil
        progress = nil
        found = 0
        totalBytes = nil
        sizes = [:]
        error = nil
        previews = ImportPreviews()
        estimate = ImportEstimate()
        picture = nil
        selectAll(true)
        self.folderCount = folderCount
    }

    // A tracked-folder review is a fixed list of files. Never expand a path
    // into new descendants if it has become a directory since the scan.
    func review(_ additions: [URL], folderCount: Int) {
        reset(folderCount: folderCount)
        var seen = Set<URL>()
        let originals = additions.filter { seen.insert($0).inserted }
        show(originals, .init(review: originals))
    }

    func scan(_ roots: [URL], folderCount: Int, in lib: Library) {
        reset(folderCount: folderCount)
        guard roots.allSatisfy(\.isFileURL) else {
            error = "Choose local files or folders."
            return
        }
        scanning = true
        let listing = listing, photos = lib.photos, estimate = estimate
        // Use Add's receipts without waiting for the whole project to finish checking.
        let audit = OriginalAudit(cache: lib.project.previews, project: lib.project.file,
                                  receipts: lib.monitor?.receipts ?? [:])
        task = Task { [weak self] in
            do {
                let (found, others) = try await Self.discover(roots) { count in
                    Task { @MainActor in if let self, self.listing == listing { self.found = count } }
                }
                let shots = try await ImportedPhotos.find(found, in: photos, audit: audit, estimate: estimate) { checked, total in
                    guard !Task.isCancelled else { return }
                    self?.progress = "Comparing \(checked.formatted()) of \(total.formatted()) with the project…"
                }
                try Task.checkCancellation()
                self?.show(found, shots)
                self?.others = Self.label(others)
                self?.places = ImportedPhotos.places(shots.known.values)
                self?.selectKnown(false)
                if let self, secondCopy { selectKnown(true, offline: false) }
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
            self?.scanning = false
        }
    }

    // File discovery never writes a project or builds developed previews.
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

extension WorkspaceAppearance {
    var importInset: CGFloat { self == .shell ? 9 : 0 }

    @MainActor func reviewGrid(_ size: CGSize, photos: Int, style: UInt8, importing: Bool) -> WorkspaceLayout.Grid {
        // Import has a panel on either side. Try only has the presets on the left.
        let border = 2 * (frame.edge + (importing ? importInset : 0))
        let width = border + frame.divider * (importing ? 2 : 1)
        return WorkspaceLayout.Grid(reviewing: photos, size: size, style: style, frame: CGSize(width: width, height: border))
    }
}

struct ImportGrid: View {
    @Environment(\.workspaceAppearance) private var appearance
    let selection: ImportSelection
    let project: String
    /// The source may be on a drive that still has to wake up.
    let checking: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !selection.tiles.isEmpty {
                HStack(spacing: 6) {
                    Text("\(selection.selectedCount.formatted()) of \(selection.tiles.count.formatted()) selected")
                        .font(.figures(Style.body)).lineLimit(1)
                    if selection.folderCount > 1 {
                        ViewThatFits {
                            Text("·  \(selection.folderCount) folders").captionInk()
                            EmptyView()
                        }
                    }
                    Spacer(minLength: 0)
                    let all = selection.selectedCount == selection.tiles.count
                    Button(all ? "Select none" : "Select all") { selection.selectAll(!all) }
                        .accessibilityLabel(all ? "Deselect all photos" : "Select all photos")
                        .help(all ? "Deselect all photos" : "Select all photos")
                }
                .buttonStyle(StudioButtonStyle()).padding(.horizontal, Style.edge).frame(height: 36).modifier(PanelSurface(kind: .bar))
            }
            if !selection.known.isEmpty {
                let known = selection.knownPhotos, selected = selection.knownSelected, offline = selection.knownOffline
                let text = known.short + (known.photos == 1 ? " is" : " are") + " already in " + selection.places
                    + (offline == 0 ? "" : offline == known.photos ? " · Offline" : " · \(offline.formatted()) Offline")
                    + (selection.secondCopy && offline < known.photos ? ". Import only adds the copies that are missing." : "")
                HStack(spacing: 6) {
                    Text(text).font(.figures(Style.body)).captionInk().lineLimit(1).help(text)
                    Spacer(minLength: 0)
                    Button(selected ? "Deselect them" : "Select them") { selection.selectKnown(!selected) }
                        .accessibilityLabel(selected ? "Deselect photos already in the project" : "Select photos already in the project")
                }
                .buttonStyle(StudioButtonStyle()).padding(.horizontal, Style.edge).frame(height: 36).modifier(PanelSurface(kind: .bar))
            }
            if let others = selection.others {
                Text("Import leaves out \(others)").font(.figures(Style.body)).captionInk().lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Style.edge).frame(height: 28).modifier(PanelSurface(kind: .bar))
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
                } else if selection.tiles.isEmpty {
                    Text(selection.folderCount == 0 ? "Choose a folder on the left or drop one here" : "No photos in this folder")
                        .captionInk().padding()
                } else {
                    ImportPhotos(selection: selection, project: project).id(selection.listing)
                        .padding(appearance.importInset)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 12))
    }
}

/// The card can hold thousands of photos. Keep only visible buttons and read their
/// pictures in screen order, without laying out the grid again as each one arrives.
private struct ImportPhotos: NSViewRepresentable {
    let selection: ImportSelection
    let project: String
    @Environment(\.workspaceAppearance) private var appearance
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
        scroll.setAccessibilityValue("\(selection.selectedCount.formatted()) of \(selection.tiles.count.formatted()) selected")
        if scroll.symbols.increased != Contrast.shared.increased || scroll.symbols.appearance != appearance {
            scroll.symbols = Symbols(appearance: appearance)
        }
        scroll.project = project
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
        let appearance: WorkspaceAppearance
        let stack = icon("rectangle.stack", .restInk, size: 15)
        let photo = icon("photo", .quietInk)
        let warning = icon("exclamationmark.triangle", .quietInk)

        private static func icon(_ name: String, _ colour: Color, size: CGFloat = 13) -> NSImage? {
            let style = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
                .applying(.init(paletteColors: [NSColor(colour)]))
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(style)
        }
    }

    final class Scroll: NSScrollView {
        var symbols = Symbols(appearance: .dark)
        var project = ""
        var selection: ImportSelection?
        var reading: Task<Void, Never>?
        private var tiles = [Int: Tile]()
        private var range = 0..<0
        private var enlarged = false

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
            let files = selection.tiles
            let grid = symbols.appearance.reviewGrid(rect.size, photos: files.count, style: 2, importing: true)
            let gap = grid.gap, inset = grid.inset, columns = grid.columns
            let width = grid.cell, height = grid.height + 41
            let rows = (files.count + columns - 1) / columns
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
                    tile = Tile(url: files[index], selection: selection, project: project, symbols: symbols)
                    tiles[index] = tile
                    documentView.addSubview(tile)
                }
                tile.frame = CGRect(x: inset + CGFloat(index % columns) * (width + gap),
                                    y: inset + CGFloat(index / columns) * (height + gap), width: width, height: height)
                tile.update(symbols, current: tile.url == selection.current, checked: selection.isSelected(tile.url),
                            inRange: selection.interval?.contains(index) == true)
            }
            let large = width > 320
            guard range != visible || enlarged != large else { return }
            let grew = large && !enlarged
            range = visible
            enlarged = large
            reading?.cancel()
            let pending = visible.compactMap { tiles[$0] }.filter { (grew || $0.image == nil) && !$0.failed }
            let previews = selection.previews
            reading = Task {
                for tile in pending {
                    guard !Task.isCancelled else { return }
                    let image = await previews.thumbnail(tile.url, leading: tile.url == files.first, enlarged: large)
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
        private var current = false
        private var checked = false
        private var inRange = false
        private var symbols: Symbols

        func update(_ symbols: Symbols, current: Bool, checked: Bool, inRange: Bool) {
            guard self.current != current || self.checked != checked || self.inRange != inRange ||
                    self.symbols.appearance != symbols.appearance ||
                    self.symbols.increased != symbols.increased else { return }
            self.symbols = symbols
            self.current = current
            self.checked = checked
            self.inRange = inRange
            describe()
            needsDisplay = true
        }

        private var name: String {
            guard let jpeg = selection.shots.jpeg[url] else { return url.lastPathComponent }
            return url.lastPathComponent + " + " + jpeg.pathExtension.uppercased()
        }

        private func describe() {
            let value = [current ? "Current" : nil, checked ? "Selected" : "Left out", inRange ? "In range" : nil, already, failed ? "Preview unavailable" : nil]
            setAccessibilityValue(value.compactMap { $0 }.joined(separator: ", "))
            let path = selection.known[url].map { "\nAlready in " + $0.url.path } ?? ""
            toolTip = (checked ? "Leave out" : "Select") + (failed ? " · Preview unavailable" : "") + "\n" + url.path + (selection.shots.jpeg[url].map { "\n" + $0.path } ?? "") + path
        }

        init(url: URL, selection: ImportSelection, project: String, symbols: Symbols) {
            self.symbols = symbols
            self.url = url
            self.selection = selection
            already = selection.known[url] == nil ? nil : "In " + project + (selection.shots.offline(url) ? " · Offline" : "")
            super.init(frame: .zero)
            wantsLayer = true
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(name)
            describe()
        }

        required init?(coder: NSCoder) { nil }

        func show(_ preview: CGImage?) {
            if let preview { image = NSImage(cgImage: preview, size: .zero) }
            else { failed = true; describe() }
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

        private static let nameFont = NSFont.fileName(Style.small)

        override func draw(_ dirtyRect: NSRect) {
            let radius = symbols.appearance.mountRadius
            func path(_ rect: CGRect, _ radius: CGFloat) -> NSBezierPath {
                NSBezierPath(cgPath: RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath)
            }
            let mount = path(bounds, radius)
            NSColor(symbols.appearance.mount(selected: checked)).setFill()
            mount.fill()
            if current || symbols.increased {
                let width: CGFloat = current ? (checked ? 3 : 1.5) : 1
                let corner = radius - width / 2
                let outline = path(bounds.insetBy(dx: width / 2, dy: width / 2), corner)
                outline.lineWidth = width
                (checked || symbols.increased ? NSColor.white : NSColor(Color.quietInk)).setStroke()
                outline.stroke()
            }
            if inRange {
                NSColor(PhotoMount.underline).setFill()
                CGRect(x: radius, y: 0, width: bounds.width - 2 * radius, height: 1).fill()
            }
            let ink = NSColor(checked ? Color.active : Color.restInk)
            func symbol(_ icon: NSImage?, at point: CGPoint) {
                guard let icon else { return }
                icon.draw(at: CGPoint(x: point.x - icon.size.width / 2, y: point.y - icon.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
            }
            let photo = CGRect(x: 6, y: 36, width: bounds.width - 12, height: bounds.height - 41)
            if let image {
                let scale = min(photo.width / image.size.width, photo.height / image.size.height) * (checked ? 1 : 0.82)
                let w = image.size.width * scale, h = image.size.height * scale
                let bounds = CGRect(x: photo.midX - w / 2, y: photo.midY - h / 2, width: w, height: h)
                NSGraphicsContext.saveGraphicsState()
                if symbols.appearance != .dark { path(bounds, symbols.appearance.thumbnailRadius).addClip() }
                NSGraphicsContext.current?.imageInterpolation = .high
                image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: checked || symbols.increased ? 1 : 0.55)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                symbol(failed ? symbols.warning : symbols.photo, at: CGPoint(x: photo.midX, y: photo.midY))
            }
            let square = CGRect(x: 8, y: 8, width: 20, height: 20)
            NSColor.white.set()
            if checked {
                path(square, Style.radius).fill()
                let tick = NSBezierPath()
                tick.move(to: CGPoint(x: 12, y: 18))
                tick.line(to: CGPoint(x: 17, y: 13))
                tick.line(to: CGPoint(x: 24, y: 23))
                tick.lineWidth = 2.6
                tick.lineCapStyle = .round
                tick.lineJoinStyle = .round
                NSColor.black.setStroke()
                tick.stroke()
            } else {
                let box = path(square.insetBy(dx: 0.75, dy: 0.75), Style.radius - 0.75)
                NSColor(Color.restInk).setStroke()
                box.lineWidth = 1.5
                box.stroke()
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            let width = bounds.width - 38, y: CGFloat = already == nil ? 10 : 17
            if let already {
                symbol(symbols.stack, at: CGPoint(x: bounds.width - 17, y: 11))
                (already as NSString).draw(in: CGRect(x: 32, y: 3, width: width - 26, height: 16),
                    withAttributes: [.font: NSFont.systemFont(ofSize: Style.small), .foregroundColor: NSColor(checked ? Color.ink : .quietInk), .paragraphStyle: paragraph])
            }
            // Middle truncation can turn both 0001 and 0101 into “…01.jpg”.
            // Keep the frame number and extension together when shortening the stem.
            let title = name as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.nameFont, .foregroundColor: ink, .paragraphStyle: paragraph]
            let rect = CGRect(x: 32, y: y, width: width, height: 16)
            if title.size(withAttributes: attributes).width > width {
                let stem = url.deletingPathExtension().lastPathComponent
                let digits = stem.reversed().prefix { $0.isNumber }.count
                let prefix = String(stem.dropLast(digits))
                let suffix = String(name.dropFirst(prefix.count)) as NSString
                let space = ceil(suffix.size(withAttributes: attributes).width)
                if digits > 0, space + 20 < width {
                    let (end, start) = rect.divided(atDistance: space, from: .maxXEdge)
                    paragraph.lineBreakMode = .byTruncatingTail
                    (prefix as NSString).draw(in: start, withAttributes: attributes)
                    suffix.draw(in: end, withAttributes: attributes)
                    return
                }
            }
            title.draw(in: rect, withAttributes: attributes)
        }
    }
}
