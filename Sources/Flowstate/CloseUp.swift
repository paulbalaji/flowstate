import Grain
import SwiftUI

/// Use the same integer viewport as 100%, including at the edges of a crop.
struct CloseUpSpot: Equatable, Sendable {
    var point = CGPoint(x: 0.5, y: 0.5)
    let side: CGFloat

    func pixels(in size: CGSize) -> CGRect {
        WorkspaceLayout.viewport(photo: size, backing: CGSize(width: side, height: side), centre: point, zoom: 1)
    }

    func region(in size: CGSize) -> CGRect {
        pixels(in: size).applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
    }
}

struct CloseUp: View {
    let lib: Library
    let photo: Photo
    let spot: CloseUpSpot?
    let height: CGFloat
    @Environment(\.displayScale) private var scale
    @Environment(\.workspaceAppearance) private var appearance

    private struct Request: Equatable {
        let source: Photo.RenderID
        let edits: Edits
        let revision: Int
        let spot: CloseUpSpot
        let scrubbing: Bool

        func sameSpot(as other: Request) -> Bool {
            source == other.source && spot == other.spot
        }
    }

    @ViewState private var settling = false
    @ViewState private var ahead: (Request, CGImage)?
    @ViewState private var result: (Request, CGImage?)?
    @ViewState private var retry = false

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
                } else if let spot, !photo.needsDetails {
                    patch(Request(source: photo.renderID, edits: photo.edits,
                                  revision: lib.revision(for: photo), spot: spot, scrubbing: lib.drafting))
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
        // A new original check restarts the task. Keep the verified pixels
        // for this digest and spot until the refresh or held edit arrives.
        let ready = result.map { key, image in
            if key == request { return true }
            guard image != nil, key.sameSpot(as: request) else { return false }
            return request.scrubbing || settling || key.edits == request.edits
        } ?? false
        return ZStack {
            if let image = cached ?? (ready ? result?.1 : nil) {
                Image(image, scale: scale, label: Text("Close-up, \(photo.name)")).interpolation(.none)
            } else if ready {
                Button {
                    result = nil
                    retry.toggle()
                } label: {
                    VStack {
                        Text("Couldn’t show this spot.").multilineTextAlignment(.center)
                        Text("Try Again").underline()
                    }
                }.buttonStyle(BareButtonStyle())
            } else {
                Text("Loading…")
            }
        }.task(id: request, priority: request.scrubbing ? .utility : .userInitiated) {
            do {
                if request.scrubbing {
                    settling = true
                    if let live = try? await lib.viewer.dragDetailImage(photo, revision: request.revision, rect: request.spot.pixels) {
                        try Task.checkCancellation()
                        result = (request, live)
                        return
                    }
                    // A slider that needs the whole picture can wait for a pause.
                    try await Task.sleep(for: .milliseconds(150))
                }
                let image: CGImage
                if let cached {
                    image = cached
                } else {
                    // A first Fit may still be opening. Wait for its decoded dimensions.
                    let frame = try await lib.viewer.canvas(photo, revision: request.revision, scrubbing: request.scrubbing)
                    guard let size = frame.nativeSize else { throw Failure("Preview only") }
                    let rect = request.spot.pixels(in: size)
                    guard let patch = try await lib.viewer.detailImage(photo, rect: rect) else { throw Failure("Preview only") }
                    image = patch
                }
                try Task.checkCancellation()
                result = (request, image)
            } catch {
                guard !Task.isCancelled, !request.scrubbing else { return }
                settling = false
                result = (request, nil)
                return
            }
            guard !request.scrubbing else { return }
            settling = false
            ahead = nil
            if photo.isRaw {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                if let size = await lib.viewer.nativeSize(photo) {
                    // Prepare only the local filters. Whole-photo edits wait for a pause.
                    await lib.viewer.prepareDetailDrag(photo, rect: request.spot.pixels(in: size), scene: false)
                }
            }
            while !PhotoBudget.idle {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard let next = lib.nextCloseUp else { return }
            var spot = CloseUpSpot(side: request.spot.side)
            if let point = lib.closeUpPoint { spot.point = point }
            else if next.focusFrame != nil, let point = await next.focusArea() { spot.point = point }
            let key = Request(source: next.renderID, edits: next.edits, revision: lib.revision(for: next), spot: spot, scrubbing: false)
            if !Task.isCancelled, let patch = try? await lib.viewer.nextDetail(next, rect: key.spot.pixels), !Task.isCancelled {
                ahead = (key, patch)
            }
        }.id(retry)
    }
}
