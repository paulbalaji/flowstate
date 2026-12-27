import SwiftUI
import Grain

// Says when the stage does not show the photo's Adobe profile yet, or cannot.
struct EngineNote: View {
    let lib: Library

    var body: some View {
        if !lib.before, let photo = lib.active, let current = lib.engineState, current.request == lib.engineRequest {
            let name = photo.edits.profile.title
            Group {
                switch current.state {
                case nil:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(name)
                    }.help("Loading \(name). Colours will change when it is ready.")
                case .offline:
                    let saved = lib.viewer.showsProfile(photo)
                    Label(saved ? "Original offline. Showing a saved preview" : "Original offline. \(name) isn’t shown", systemImage: "exclamationmark.triangle")
                        .help("Reconnect the original to edit with \(name).")
                case .failed(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                case .ready: EmptyView()
                }
            }
            .font(.system(size: Style.small)).foregroundStyle(Color.active)
            .padding(.horizontal, 3).photoPlate().padding(8)
        }
    }
}

struct FrameView: View {
    let engine: Imaging
    let photo: Photo
    let edge: Int
    var originalRevision = 0
    var photoOpacity = 1.0
    var before = false
    var clipping = false
    var openingIn: Library?
    /// Set while the Crop tool is open. The photo then comes whole.
    var crop: CropSession?
    var sampling: ((CGPoint) -> Void)?
    @ViewState private var rendered: (request: Request, image: CGImage, outdated: Bool, revision: Int, profiled: Bool)?
    @ViewState private var failure: (request: Request, revision: Int, reason: String)?
    @ViewState private var loading: Request?

    static var profileBadge: some View {
        Image(systemName: "camera.filters").font(.system(size: 9)).foregroundStyle(Color.warning).photoPlate(3)
    }

    private struct Request: Equatable {
        let path, digest: String
        let edge: Int
        let originalRevision: Int
        let before: Bool
        var edits: Edits

        func sameSource(as other: Request) -> Bool {
            path == other.path && digest == other.digest && before == other.before && edge == other.edge
        }
    }

    // A RAW exposure decode may take longer than the interval between
    // pointer events. Keep that task alive until it publishes a frame.
    // Its completion starts only the latest pending exposure. All other
    // changes (including switching photographs) still cancel immediately.
    private enum Work: Equatable {
        case frame(Request)
        case retry(Request, Int)
        case exposure(Request, completed: Request?, failed: Request?)
    }

    private func work(_ request: Request, ready: Bool) -> Work {
        // Temp and Tint also act on the RAW with an Adobe profile.
        let adobe = request.edits.profile.usesEngine
        guard !ready, photo.isRaw, edge == 2048, adobe || request.edits.exposure != 0 else { return .frame(request) }
        var base = request
        base.edits.exposure = 0
        if adobe { base.edits.white = nil }
        return .exposure(base, completed: rendered?.request, failed: failure?.request)
    }

    /// A picture without a crop, and the quarter turns in it. The one from before the tool opened won't do.
    private func whole(_ ready: CGImage?, _ retained: CGImage?, _ request: Request) -> (CGImage, Int)? {
        if let ready { return (ready, request.edits.turns) }
        guard let retained, let edits = rendered?.request.edits, !edits.cropped else { return nil }
        return (retained, edits.turns)
    }

    var body: some View {
        let request = Request(path: photo.id, digest: photo.digest, edge: edge,
                              originalRevision: photo.retryPreviewOnReconnect(edge: edge, original: before) ? originalRevision : 0,
                              before: before, edits: before ? Edits() : photo.edits)
        let outdated = rendered?.request == request && rendered?.outdated == true && rendered?.revision != originalRevision
        let ready = outdated ? nil : rendered?.request == request ? rendered?.image
            : engine.cachedPreview(photo, edge: edge, original: before)
        // Keep the last complete edit until its replacement arrives. Across
        // selections, use only the new photograph's matching filmstrip pixels.
        let retained = rendered?.request.sameSource(as: request) == true ? rendered?.image : nil
        let current = ready ?? retained ?? (edge == 640 ? nil : engine.cachedPreview(photo, edge: 640, original: before))
        let failed = failure?.request == request ? failure : nil
        let retry = photo.retryFailedThumbnail(edge: edge, failedAt: failed?.revision, revision: originalRevision)
        // A photo whose Adobe profile failed has no picture. Never go back to the
        // temporary one, whichever edit or retry comes next.
        let broken = before ? nil : engine.engineFailure(photo)
        let error = broken ?? (retry ? nil : failed?.reason)
        let image = error != nil && request.edits.profile.usesEngine ? nil : current
        let task = retry || outdated ? Work.retry(request, originalRevision) : work(request, ready: ready != nil)

        // Attach the render task to a stable parent, not the changing children.
        ZStack {
            if let crop, !before, error == nil, let (picture, drawn) = whole(ready, retained, request) {
                CropCanvas(session: crop, photo: photo, image: picture, drawn: drawn, turns: request.edits.turns)
            } else if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().opacity(photoOpacity)
                    .modifier(FirstOpening(library: openingIn, id: photo.id))
                    .overlay { if clipping { ClippingOverlay(image: image) } }
                    .overlay {
                        if let sampling, ready != nil, error == nil {
                            GeometryReader { geo in
                                Color.clear.contentShape(Rectangle()).onTapGesture { pt in
                                    sampling(CGPoint(x: pt.x / geo.size.width, y: pt.y / geo.size.height))
                                }
                                .pointer(.crosshair)
                            }
                        }
                    }
            } else if error == nil || request.edits.profile.usesEngine {
                Color.clear
                    .overlay { if error == nil, loading == request { ProgressView().controlSize(.small) } }
                    .task(id: request) {
                        do {
                            try await Task.sleep(for: .milliseconds(180))
                            loading = request
                        } catch { /* The frame arrived or the request changed. */ }
                    }
            }
            if edge == 640, error == nil, rendered?.request == request, rendered?.profiled == false {
                Self.profileBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .help("Open this photo in Develop to see \(photo.edits.profile.title).")
            }
            if error == nil, rendered?.request.sameSource(as: request) == true, rendered?.outdated == true {
                Label("Preview out of date", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: Style.small)).foregroundStyle(Color.warning).photoPlate()
                    .help("flowstate can’t read the original, so this preview may differ from your export. Reconnect the original to update it.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(4)
            }
            if let error {
                Label("Preview unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.warning).photoPlate().help(error)
            }
        }
        .task(id: task, priority: edge == 2048 ? .userInitiated : .medium) {
            guard error == nil, outdated || rendered?.request != request else { return }
            loading = nil
            do {
                let result: Imaging.Preview
                if let ready { result = (ready, false) }
                else {
                    // Keep Navigator from starting a second RAW decode during a drag.
                    if edge == 512, photo.isRaw, request.edits.exposure != 0 || request.edits.profile.usesEngine, retained != nil {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    result = try await engine.load(photo, edge: edge, original: before)
                }
                try Task.checkCancellation()
                failure = nil
                rendered = (request, result.image, result.outdated, originalRevision, before || engine.showsProfile(photo))
                // A picture from the cache never went through `load`.
                if ready != nil { await engine.shareProxy(photo) }
            } catch {
                if !Task.isCancelled { failure = (request, originalRevision, error.localizedDescription) }
            }
        }
    }
}

// Apply the rise to the picture alone, from the first available pixels.
// A different identity drops even an in-flight animation immediately.
private struct FirstOpening: ViewModifier {
    let library: Library?
    let id: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var shown = false

    @ViewBuilder func body(content: Content) -> some View {
        if let library {
            content.colorMultiply(Color(white: shown || reduceMotion || library.opening != id ? 1 : 0.06))
                .id(id)
                .onAppear {
                    guard library.opening == id else { return }
                    library.opening = nil
                    withAnimation(reduceMotion ? nil : .linear(duration: 0.2)) { shown = true }
                }
        } else { content }
    }
}
