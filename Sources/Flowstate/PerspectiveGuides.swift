import Grain
import SwiftUI

extension Library {
    func applyPerspective(_ correction: Perspective, to photo: Photo) {
        var updated = photo.edits
        var finishing = updated.finishing ?? FinishingEdits()
        finishing.perspective = correction
        updated.finishing = finishing
        if updated != photo.edits { commit(photo, updated) }
    }

    func confirmGuides(_ correction: Perspective) {
        guard sheet == .perspective, let photo = sheetSource else { return }
        sheet = nil
        applyPerspective(correction, to: photo)
    }
}

struct PerspectiveGuides: View {
    let lib: Library
    /// The photo under the lines. Only its masks may change before Apply.
    @ViewState var drawn: Photo
    @ViewState private var image: CGImage?
    @ViewState private var failure = ""
    @ViewState private var lines: [Perspective.Guide] = []
    @GestureState private var drawing: Perspective.Guide?

    private var correction: Perspective? {
        guard let image else { return nil }
        return Perspective.guided(lines, aspect: Double(image.width) / Double(image.height))
    }

    var body: some View {
        let result = correction
        var edits = drawn.edits
        edits.masks = lib.active?.edits.masks
        let changed = lib.active?.id != drawn.id || lib.active?.edits != edits
            || lib.draft != nil || lib.selected != lib.sheetTargets
        return VStack(alignment: .leading, spacing: Style.margin) {
            Text("Guides").font(.system(size: Style.title, weight: .medium))
            Text("Draw along two to four edges. Choose up to two verticals and two horizontals.")
            Color.well.overlay {
                if let image {
                    Image(image, scale: 1, label: Text(drawn.name)).resizable().aspectRatio(contentMode: .fit)
                        .overlay { GeometryReader { proxy in guides(size: proxy.size) } }
                } else if failure.isEmpty {
                    ProgressView().controlSize(.small)
                } else {
                    Text(failure)
                }
            }
            HStack {
                Button("Undo Last") { lines.removeLast() }.disabled(lines.isEmpty)
                if changed {
                    Text("Selection or edits changed. Reopen Guides.")
                } else if lines.count >= 2 && result == nil {
                    Text("Try longer edges further apart.")
                }
                Spacer()
                Button("Cancel", action: lib.cancelPresentation)
                Button("Apply") {
                    guard let result, !changed else { return }
                    lib.confirmGuides(result)
                }
                .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .disabled(result == nil || changed || drawing != nil)
            }
        }
        .font(.system(size: Style.body)).buttonStyle(StudioButtonStyle())
        .padding(Style.margin).frame(maxWidth: 1200, maxHeight: 900).dialogueSurface().padding(16)
        .task {
            lines = drawn.edits.finishing?.perspective?.guides ?? []
            do { image = try await lib.viewer.perspectiveImage(drawn, edge: 2048) }
            catch { failure = error.localizedDescription }
        }
    }

    private func guides(size: CGSize) -> some View {
        func line(_ drag: DragGesture.Value) -> Perspective.Guide {
            func unit(_ distance: CGFloat, _ side: CGFloat) -> Double { min(1, max(0, distance / side)) }
            return Perspective.Guide(x: unit(drag.startLocation.x, size.width), y: unit(drag.startLocation.y, size.height),
                                     endX: unit(drag.location.x, size.width), endY: unit(drag.location.y, size.height))
        }
        return Canvas { context, size in
            var visible = lines
            if let drawing { visible.append(drawing) }
            for guide in visible {
                let start = CGPoint(x: guide.x * size.width, y: guide.y * size.height)
                let end = CGPoint(x: guide.endX * size.width, y: guide.endY * size.height)
                var path = Path()
                path.move(to: start)
                path.addLine(to: end)
                context.stroke(path, with: .color(.black.opacity(0.8)), lineWidth: 3)
                context.stroke(path, with: .color(.white), lineWidth: 1.5)
                for point in [start, end] {
                    context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)),
                                 with: .color(.yellow))
                }
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3)
            .updating($drawing) { drag, current, _ in if lines.count < 4 { current = line(drag) } }
            .onEnded { drag in if lines.count < 4 { lines.append(line(drag)) } })
    }
}
