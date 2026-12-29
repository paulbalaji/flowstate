import Grain
import SwiftUI

/// The main photo uses the same crop, colour space and sizing as delivery. Offscreen tiles do no work.
struct ExportPicture: View {
    let lib: Library
    let photos: [Photo]
    @Binding var current: Photo.ID?
    let options: ExportOptions
    var paired = [Photo.ID: Photo]()
    let names: [Photo.ID: String]
    let remove: (() -> Void)?
    let undo: (() -> Void)?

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
                    Text(photoCountLabel(photos.count)).fontWeight(.medium)
                    if photos.contains(where: { lib.hidden(behind: $0.id) > 0 }) {
                        Text("Top photo only for closed stacks").foregroundStyle(Color.quietInk)
                    }
                    Text(photo.name).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.quietInk)
                    Spacer(minLength: 0)
                    if let undo { Button("Undo", action: undo) }
                    if let remove, photos.count > 1 { Button("Remove from export", action: remove) }
                }.padding(.horizontal, Style.edge).frame(height: 36).background(Color.panel)
                Color.well.overlay {
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit().padding(10)
                    } else if let problem {
                        Text(problem).multilineTextAlignment(.center).padding()
                    } else { ProgressView().controlSize(.small) }
                }
                .task(id: request) {
                    image = nil
                    problem = nil
                    do {
                        let picture = try await lib.viewer.exportPreview(source, options: options)
                        if !Task.isCancelled { image = picture }
                    } catch { if !Task.isCancelled { problem = error.localizedDescription } }
                }
                HStack {
                    if let name = names[photo.id], name != photo.name {
                        Text(name).lineLimit(1).truncationMode(.middle)
                    }
                    if original { Text("Original RAW · Copies keep the original pixels") }
                    else if let image {
                        Text("\(image.width) × \(image.height) px  ·  " + (options.format == .tiff ? options.space.rawValue : "sRGB"))
                    }
                    Spacer(minLength: 0)
                    if let index = photos.firstIndex(where: { $0.id == photo.id }) { Text("\(index + 1) of \(photos.count)") }
                }.padding(.horizontal, Style.edge).frame(height: 28).font(.figures(Style.body)).foregroundStyle(Color.quietInk)
                if photos.count > 1 {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 0) {
                                ForEach(photos) { item in
                                    ExportTile(photo: item, viewer: lib.viewer, selected: item.id == photo.id) { current = item.id }
                                }
                            }
                        }
                        .onChange(of: photo.id, initial: true) { proxy.scrollTo(photo.id, anchor: .center) }
                    }.frame(height: 86)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else { Text("Select photos in Library").frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}

private struct ExportTile: View {
    let photo: Photo
    let viewer: Imaging
    let selected: Bool
    let choose: () -> Void
    @ViewState private var image: CGImage?

    var body: some View {
        Button(action: choose) {
            Rectangle().fill(selected ? Color.mount : Color.selected).frame(width: 114, height: 78)
                .overlay {
                    if let image { Image(decorative: image, scale: 1).resizable().scaledToFit().padding(5) }
                }
        }
        .buttonStyle(BareButtonStyle()).accessibilityLabel(photo.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .padding(4) // Leave room for the keyboard focus ring inside the scroll view.
        .task(id: photo.edits, priority: .utility) {
            if !selected { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            let result = try? await viewer.thumbnail(photo)
            if !Task.isCancelled { image = result?.image }
        }
        .onDisappear { image = nil }
    }
}
