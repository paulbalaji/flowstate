import Grain
import SwiftUI

/// The main photo uses the same crop, colour space and sizing as delivery. Offscreen tiles do no work.
struct ExportPicture: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    let photos: [Photo]
    let selection: ImportedPhotos.Listing
    @Binding var current: Photo.ID?
    let options: ExportOptions
    var paired = [Photo.ID: Photo]()
    let names: [Photo.ID: String]
    var skippedRaw = Set<Photo.ID>()
    let remove: (() -> Void)?
    let undo: (() -> Void)?
    var outcomes: [Photo.ID: ExportOutcome]?
    var finished = false
    /// Gets every picture at the size it will be exported.
    var drawn: ((CGImage, Photo, Int) async -> Void)?

    private func outcome(_ photo: Photo) -> ExportOutcome? {
        guard let outcomes else {
            if let issue = lib.issue(for: photo) { return .unavailable(issue) }
            return nil
        }
        return outcomes[photo.id] ?? (finished ? .cancelled : .waiting)
    }

    private func output(_ source: String, _ name: String) -> some View {
        Text(source + " → " + name).lineLimit(1).truncationMode(.middle).help(source + " → " + name)
    }

    private struct Request: Equatable {
        let id: Photo.ID, digest: String, edits: Edits, format: ExportFormat, space: ExportSpace, edge: Int
    }
    @ViewState private var image: CGImage?
    @ViewState private var problem: String?

    var body: some View {
        if let photo = photos.first(where: { $0.id == current }) ?? photos.first {
            let original = options.format == .raw
            // The pair may have been chosen before Add verified its source.
            let source = paired[photo.id].flatMap { pair in photos.first { $0.id == pair.id } } ?? photo
            // JPEG + RAW shows the same JPEG when pairing leaves the source unchanged.
            let request = Request(id: source.id, digest: source.digest, edits: source.edits,
                                  format: options.format.includesJPEG ? .jpeg : options.format,
                                  space: options.format == .tiff ? options.space : .sRGB, edge: options.longEdge)
            VStack(spacing: 0) {
                HStack {
                    Text(PhotoCount(files: photos.count, pairs: selection.jpeg.count).label).fontWeight(.medium)
                    if photos.contains(where: { !lib.hidden(behind: $0.id).isEmpty }) {
                        Text("Top photo only for closed stacks").captionInk()
                    }
                    Text(photo.name).lineLimit(1).truncationMode(.middle).captionInk()
                    Spacer(minLength: 0)
                    if photos.count == 1, let result = outcome(photo) { ExportStatus(result: result, text: result.words) }
                    if let undo { Button("Undo", action: undo) }
                    if let remove, photos.count > 1 { Button("Remove from export", action: remove) }
                }.padding(.horizontal, Style.edge).frame(height: 36 - appearance.frame.edge).modifier(PanelSurface(kind: .bar))
                Color.well.overlay {
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit().padding(.horizontal, 8).padding(.vertical, 10 - appearance.frame.edge / 2)
                    } else if let problem {
                        Text(problem).multilineTextAlignment(.center).padding()
                    } else { ProgressView().controlSize(.small) }
                }
                .task(id: request) {
                    image = nil
                    problem = nil
                    do {
                        let picture = try await lib.viewer.exportPreview(source, options: options)
                        guard !Task.isCancelled else { return }
                        image = picture
                        await drawn?(picture, source, request.edge)
                    } catch { if !Task.isCancelled { problem = error.localizedDescription } }
                }
                HStack {
                    if let name = names[photo.id], options.format.includesJPEG, let partner = selection.partner(of: photo), let other = names[partner] {
                        // Different capture details keep both edits. Otherwise one JPEG comes
                        // from the camera JPEG, or from the RAW if only it has edits.
                        if name == other {
                            let bothEdited = skippedRaw.contains(photo.isRaw ? photo.id : partner)
                            output(bothEdited ? "JPEG (RAW edits skipped)" : source.isRaw ? "RAW" : "JPEG", name)
                        } else {
                            output("RAW", photo.isRaw ? name : other)
                            output("JPEG", photo.isRaw ? other : name)
                        }
                    } else if let name = names[photo.id] {
                        Text(name).lineLimit(1).truncationMode(.middle).help(name)
                    }
                    if original { Text("Original RAW · Copies keep the original pixels") }
                    else if let image {
                        Text("\(image.width) × \(image.height) px  ·  " + (options.format == .tiff ? options.space.rawValue : "sRGB"))
                    }
                    Spacer(minLength: 0)
                    if let index = photos.firstIndex(where: { $0.id == photo.id }) { Text("\(index + 1) of \(photos.count)") }
                }.padding(.horizontal, Style.edge).frame(height: 28).font(.figures(Style.body)).captionInk()
                if photos.count > 1 {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 0) {
                                ForEach(photos) { item in
                                    ExportTile(photo: item, viewer: lib.viewer, selected: item.id == photo.id,
                                               result: outcome(item)) { current = item.id }
                                }
                            }
                        }
                        .onChange(of: photo.id, initial: true) { proxy.scrollTo(photo.id, anchor: .center) }
                    }.frame(height: 86)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .preference(key: PanelSource.self, value: PanelSource(proof: source))
        } else { Text("Select photos in Library").frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}

enum ExportOutcome: Equatable {
    case waiting, exported, failed(String), skipped(String), cancelled, unavailable(OriginalIssue)
    /// One file of JPEG + RAW, what became of the other and why.
    case partial(Delivery.Kind, String, why: String?)

    init(_ report: DeliveryReport) {
        if let failure = report.failed.first { self = .failed(failure) }
        else if let kind = report.exported.first {
            if let stopped = report.missing.first { self = .partial(kind, "\(stopped.kind.rawValue) cancelled", why: nil) }
            else if let skip = report.skippedFiles.first { self = .partial(kind, "\(skip.kind.rawValue) skipped", why: skip.details) }
            else { self = report.withoutRaw == nil ? .exported : .partial(kind, "no RAW", why: nil) }
        } else if report.missing.isEmpty, let skip = report.skipped.first { self = .skipped(skip) }
        else { self = .cancelled }
    }

    /// Short enough for a thumbnail.
    var title: String {
        switch self {
        case .unavailable(let issue): issue.badgeTitle
        case .waiting: "Waiting"
        case .exported: "Exported"
        case .partial(let kind, _, _): kind.rawValue + " only"
        case .failed: "Failed"
        case .skipped: "Skipped"
        case .cancelled: "Cancelled"
        }
    }

    /// The whole state without the reason, where there is room for it.
    var words: String {
        if case .partial(let kind, let other, _) = self { "\(kind.rawValue) exported, \(other)" } else { title }
    }

    var description: String {
        switch self {
        case .partial(_, _, let why): [words, why].compactMap(\.self).joined(separator: " · ")
        case .unavailable(let issue): title + " · " + issue.badgeHelp
        case .failed(let why), .skipped(let why): title + " · " + why
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .waiting: "clock"
        case .exported: "checkmark.circle"
        case .partial: "circle.lefthalf.filled"
        case .skipped: "forward.end.fill"
        default: "exclamationmark.triangle"
        }
    }
}

private struct ExportStatus: View {
    let result: ExportOutcome
    let text: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: result.symbol).font(.system(size: 14)).frame(width: 16)
            if case .skipped = result {
                Text(text).fontWeight(.semibold).foregroundStyle(Color.active)
            } else {
                Text(text)
            }
        }
        .font(.system(size: Style.body)).lineLimit(1).minimumScaleFactor(0.85) // “JPEG only” has little room beside the eye.
        .accessibilityElement(children: .ignore).accessibilityLabel("Export status, " + result.description)
        .help(result.description)
    }
}

private struct ExportTile: View {
    @Environment(\.workspaceAppearance) private var appearance
    let photo: Photo
    let viewer: Imaging
    let selected: Bool
    let result: ExportOutcome?
    let choose: () -> Void
    @ViewState private var problem: String?

    private var description: String {
        [selected ? "On screen" : nil, result?.description, problem].compactMap { $0 }.joined(separator: ", ")
    }

    @ViewState private var image: CGImage?

    private var picture: some View {
        Color.clear.frame(width: 110, height: 54).overlay {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: appearance.thumbnailRadius)).padding(5) }
            else if problem != nil { Image(systemName: "exclamationmark.triangle") }
        }
    }

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 0) {
                picture.overlay {
                    if let result, case .skipped = result {
                        Color.black.opacity(0.5)
                        Image(systemName: result.symbol).font(.system(size: 23)).foregroundStyle(.white)
                    }
                }
                HStack(spacing: 1) {
                    if let result { ExportStatus(result: result, text: result.title) }
                    Spacer(minLength: 0)
                    if selected { Image(systemName: "eye").frame(width: 18) }
                }
                .padding(.horizontal, 6).padding(.bottom, 4).frame(width: 110, height: 24)
            }
            .modifier(PhotoMount(current: selected))
        }
        .buttonStyle(BareButtonStyle()).accessibilityLabel(photo.name)
        .accessibilityValue(description)
        .help(description.isEmpty ? photo.name : photo.name + "\n" + description)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .padding(4) // Leave room for the keyboard focus ring inside the scroll view.
        .task(id: photo.edits, priority: .utility) {
            if !selected { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            problem = nil
            do {
                let preview = try await viewer.thumbnail(photo)
                if !Task.isCancelled { image = preview.image }
            } catch {
                if !Task.isCancelled { problem = "Preview unavailable · " + error.localizedDescription }
            }
        }
        .onDisappear { image = nil }
    }
}
