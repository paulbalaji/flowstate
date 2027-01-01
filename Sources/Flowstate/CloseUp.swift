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

        func matches(_ other: Request) -> Bool {
            sameSpot(as: other) && edits == other.edits
        }
    }

    @ViewState private var held: (key: Request, image: CGImage, final: Bool)?
    @ViewState private var ahead: (Request, CGImage)?
    @ViewState private var settled: (Request, CGImage?)?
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
        // Escape and a drag back to the starting value can use the settled
        // pixels even across a clean audit. Only a moving slider may lag.
        let saved = settled.flatMap { $0.0.matches(request) ? $0.1 : nil }
        let current = held.flatMap { $0.key.matches(request) ? $0 : nil }
        let previous = held.flatMap { $0.key.sameSpot(as: request) ? $0.image : nil }
            ?? settled.flatMap { $0.0.sameSpot(as: request) ? $0.1 : nil }
        let ready = cached ?? saved ?? (current?.final == true ? current?.image : nil)
        return ZStack {
            if let image = ready ?? current?.image ?? (request.scrubbing ? previous : nil) {
                Image(image, scale: scale, label: Text("Close-up, \(photo.name)")).interpolation(.none)
            } else if settled?.0 == request {
                Button {
                    settled = nil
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
                try Task.checkCancellation()
                if let ready {
                    if request.scrubbing {
                        if saved != nil { held = nil }
                        return
                    }
                    settled = (request, ready)
                } else {
                    // Mouse-up can overtake the final drag. Draw that step from
                    // the decoded RAW before asking the drive for full quality.
                    if current == nil, request.scrubbing || previous != nil,
                       let live = try? await lib.viewer.dragDetailImage(photo, rect: request.spot.pixels) {
                        try Task.checkCancellation()
                        held = (request, live, false)
                        if request.scrubbing { return }
                    }
                    if request.scrubbing { try await Task.sleep(for: .milliseconds(150)) }
                    // Reuse decoded dimensions. Only the first Fit or a picture
                    // rendered from a whole-photo mask may need to supply them.
                    var size = await lib.viewer.nativeSize(photo)
                    if size == nil {
                        size = try await lib.viewer.canvas(photo, revision: request.revision, scrubbing: request.scrubbing).nativeSize
                    }
                    guard let size, let image = try await lib.viewer.detailImage(photo, rect: request.spot.pixels(in: size)) else {
                        throw Failure("Preview only")
                    }
                    try Task.checkCancellation()
                    if request.scrubbing {
                        held = (request, image, true)
                        return
                    }
                    settled = (request, image)
                }
            } catch {
                guard !Task.isCancelled, !request.scrubbing else { return }
                held = nil
                settled = (request, nil)
                return
            }
            held = nil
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
