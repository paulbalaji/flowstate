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
    fileprivate private(set) var previews = ImportPreviews()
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
        let audit = OriginalAudit(cache: lib.catalogue.previews, project: lib.catalogue.projectURL)
        task = Task { [weak self] in
            do {
                let (found, others) = try await Self.discover(roots) { count in
                    Task { @MainActor in if let self, self.listing == listing { self.found = count } }
                }
                let known = try await ImportedPhotos.find(found, in: photos, audit: audit) { checked, total in
                    guard !Task.isCancelled else { return }
                    self?.progress = "Comparing \(checked.formatted()) of \(total.formatted()) with the catalogue…"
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

    init() {
        images.countLimit = 128
        images.totalCostLimit = 32 * 1024 * 1024
    }

    func thumbnail(_ url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let image = images.object(forKey: url as NSURL) { return image }
        return autoreleasepool {
            // A damaged card can claim any size. ImageIO on macOS 15 crashes from 141 TB.
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1 << 40,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: CardImport.volume(containing: url) == nil,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 320,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary), !Task.isCancelled else { return nil }
            images.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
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
                    Button(all ? "None" : "All") { selection.selectAll(!all) }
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
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 4)], spacing: 4) {
                            ForEach(selection.files, id: \.self) { url in
                                ImportTile(url: url, selection: selection)
                            }
                        }.padding(5)
                    }.id(ObjectIdentifier(selection.previews))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 12)).background(Color.well)
    }
}

private struct ImportTile: View {
    let url: URL
    let selection: ImportSelection
    @ViewState private var image: CGImage?
    @ViewState private var failed = false

    var body: some View {
        let checked = selection.isSelected(url), copy = selection.known[url]
        // Put together here, because Swift takes too long to check it inside the view.
        let already: String? = copy.map { "Already in " + ($0.folder ?? "the catalogue") }
        let place: String = copy.flatMap { $0.folder == nil ? nil : "\nAlready in \($0.url.path)" } ?? ""
        Button { selection.click(url, range: NSApp.currentEvent?.modifierFlags.contains(.shift) == true) } label: {
            VStack(spacing: 0) {
                Color.clear.aspectRatio(1.5, contentMode: .fit)
                    .overlay {
                        if let image {
                            Image(decorative: image, scale: 1).resizable().scaledToFit()
                                .opacity(checked ? 1 : 0.45)
                        } else {
                            Image(systemName: failed ? "exclamationmark.triangle" : "photo")
                                .foregroundStyle(Color.quietInk)
                        }
                    }
                // The tick belongs to the name, so it never covers the photo.
                HStack(spacing: 5) {
                    Image(systemName: checked ? "checkmark.square" : "square").font(.system(size: 13))
                    VStack(alignment: .leading, spacing: 0) {
                        ViewThatFits(in: .vertical) {
                            if already == nil { Text(url.lastPathComponent).fixedSize(horizontal: false, vertical: true) }
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        }.font(.fileName(Style.body))
                        if let already { Text(already).font(.system(size: Style.small)).lineLimit(1).truncationMode(.middle) }
                    }.frame(maxHeight: 30)
                    Spacer(minLength: 0)
                }.foregroundStyle(checked ? Color.active : .restInk).frame(height: 36)
            }
            .padding(.horizontal, 6).padding(.top, 5)
            .background(checked ? Color.selected : .clear).contentShape(Rectangle())
        }
        .buttonStyle(BareButtonStyle()).accessibilityLabel(url.lastPathComponent)
        .accessibilityAddTraits(checked ? .isSelected : []).accessibilityValue(already ?? "")
        .help((failed ? "Preview unavailable · " : "") + url.path + place)
        .task(id: url) {
            let preview = await selection.previews.thumbnail(url)
            guard !Task.isCancelled else { return }
            image = preview
            failed = preview == nil
        }
        .onDisappear { image = nil }
    }
}
