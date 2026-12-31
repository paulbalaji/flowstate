import Grain
import SwiftUI

extension Library {
    var canPanorama: Bool { canStack && selected.count > 1 }

    func beginPanorama() {
        guard canPanorama else { return }
        sheet = .panorama
    }
}

struct PanoramaSheet: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    let shots: [Photo]
    @ViewState private var panorama: Panorama?
    @ViewState private var image: CGImage?
    @ViewState private var failure = ""

    private var detail: String {
        guard let panorama else { return PhotoCount(files: shots.count, pairs: 0).label }
        let width = Int(panorama.size.width), height = Int(panorama.size.height)
        return "\(PhotoCount(files: shots.count, pairs: 0).label) · \(width.formatted()) × \(height.formatted())"
            + (shots.contains { $0.hasEdits } ? " · Starts without their edits" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Style.margin) {
            Text("Merge to Panorama").font(.system(size: Style.title, weight: .medium))
            Color.well.overlay {
                if let image {
                    Image(image, scale: 1, label: Text("Preview of the panorama")).resizable().aspectRatio(contentMode: .fit)
                } else if failure.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    Text(failure).multilineTextAlignment(.center).padding(Style.margin)
                }
            }
            HStack {
                Text(detail).font(.figures(Style.body)).foregroundStyle(appearance.caption)
                Spacer()
                Button("Cancel", action: lib.cancelPresentation).keyboardShortcut(.cancelAction)
                Button("Merge") { if let panorama { lib.merge(panorama) } }
                    .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(panorama == nil || lib.job != nil).help(lib.projectWait ?? "")
            }
        }
        .font(.system(size: Style.body)).buttonStyle(StudioButtonStyle())
        .padding(Style.margin).frame(maxWidth: 1200, maxHeight: 640).dialogueSurface().padding(16)
        .task {
            do {
                let found = try await lib.viewer.panorama(shots)
                image = try await found.picture(edge: 2400)
                panorama = found
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
