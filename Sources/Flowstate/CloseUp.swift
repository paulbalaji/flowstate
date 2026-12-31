import Grain
import SwiftUI

/// Use the same integer viewport as 100%, including at the edges of a crop.
struct CloseUpArea: Equatable {
    let pixels: CGRect
    let region: CGRect

    init(size: CGSize, point: CGPoint, side: CGFloat) {
        pixels = WorkspaceLayout.viewport(photo: size, backing: CGSize(width: side, height: side), centre: point, zoom: 1)
        region = pixels.applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
    }
}

struct CloseUp: View {
    let lib: Library
    let photo: Photo
    let area: CloseUpArea?
    let height: CGFloat
    @Environment(\.displayScale) private var scale
    @Environment(\.workspaceAppearance) private var appearance

    private struct Request: Equatable {
        let source: Photo.RenderID
        let edits: Edits
        let revision: Int
        let pixels: CGRect
    }

    @ViewState private var ahead: (Request, CGImage)?
    @ViewState private var result: (Request, CGImage?)?

    var body: some View {
        VStack(spacing: 0) {
            Button { lib.send(.closeUp) } label: {
                HStack(spacing: 0) {
                    SectionTitle("Close-up")
                    Spacer(minLength: 0)
                    Text("100%").font(.system(size: Style.small))
                }.frame(height: Style.headerHeight).contentShape(Rectangle())
            }.buttonStyle(BareButtonStyle()).help("Show Navigator (N or Esc)")
            Group {
                if let issue = lib.issue(for: photo) {
                    Text(issue.badgeTitle)
                } else if let area, !lib.drafting, !photo.needsDetails {
                    patch(Request(source: photo.renderID, edits: photo.edits,
                                  revision: lib.revision(for: photo), pixels: area.pixels))
                } else {
                    Text("Loading…")
                }
            }
            .font(.system(size: Style.small))
            .frame(width: height, height: height)
            .modifier(PanelSurface(appearance: appearance, dark: .well, kind: .stage))
            .onTapGesture(count: 2) { lib.closeUpPoint = nil }
            .accessibilityAction(named: "Reset close-up") { lib.closeUpPoint = nil }
        }.padding(.horizontal, Style.edge)
    }

    private func patch(_ request: Request) -> some View {
        // Draw a matching read-ahead immediately. Never show the previous photo
        // while the task for the current selection gets its first turn.
        let cached = ahead?.0 == request ? ahead?.1 : nil
        let ready = result?.0 == request ? result : nil
        return ZStack {
            if let image = cached ?? ready?.1 {
                Image(image, scale: scale, label: Text("Close-up, \(photo.name)")).interpolation(.none)
            } else {
                Text(ready == nil ? "Loading…" : OriginalIssue.unreadable.badgeTitle)
            }
        }.task(id: request) {
            let image: CGImage?
            if let cached {
                image = cached
            } else {
                image = try? await lib.viewer.detailImage(photo, rect: request.pixels)
            }
            guard !Task.isCancelled else { return }
            result = (request, image)
            ahead = nil
            guard image != nil else { return }
            while !PhotoBudget.idle {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard let next = lib.nextCloseUp, let size = Imaging.outputSize(next, native: next.uprightSize) else { return }
            var spot = lib.closeUpPoint
            if spot == nil, next.focusFrame != nil { spot = await next.focusArea() }
            let area = CloseUpArea(size: size, point: spot ?? CGPoint(x: 0.5, y: 0.5), side: (height * scale).rounded())
            let key = Request(source: next.renderID, edits: next.edits, revision: lib.revision(for: next), pixels: area.pixels)
            if !Task.isCancelled, let patch = try? await lib.viewer.nextDetail(next, rect: area.pixels), !Task.isCancelled {
                ahead = (key, patch)
            }
        }
    }
}
