import SwiftUI
import Grain

struct FrameView: View {
    let engine: Imaging
    let photo: Photo
    let edge: Int
    var originalRevision = 0
    var before = false
    var clipping = false
    /// Set while the Crop tool is open. The photo then comes whole.
    var crop: CropSession?
    var sampling: ((CGPoint) -> Void)?
    @ViewState private var rendered: (request: Request, image: CGImage, outdated: Bool, revision: Int)?
    @ViewState private var failure: (request: Request, revision: Int, reason: String)?
    @ViewState private var loading: Request?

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
        guard !ready, photo.isRaw, edge == 2048, request.edits.exposure != 0 else { return .frame(request) }
        var base = request
        base.edits.exposure = 0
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
        let image = ready ?? retained ?? (edge == 640 ? nil : engine.cachedPreview(photo, edge: 640, original: before))
        let failed = failure?.request == request ? failure : nil
        let retry = photo.retryFailedThumbnail(edge: edge, failedAt: failed?.revision, revision: originalRevision)
        let error = retry ? nil : failed?.reason
        let task = retry || outdated ? Work.retry(request, originalRevision) : work(request, ready: ready != nil)

        // Attach the render task to a stable parent, not the changing children.
        ZStack {
            if let crop, !before, error == nil, let (picture, drawn) = whole(ready, retained, request) {
                CropCanvas(session: crop, photo: photo, image: picture, drawn: drawn, turns: request.edits.turns)
            } else if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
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
            } else if error == nil {
                Color.clear
                    .overlay { if loading == request { ProgressView().controlSize(.small) } }
                    .task(id: request) {
                        do {
                            try await Task.sleep(for: .milliseconds(180))
                            loading = request
                        } catch { /* The frame arrived or the request changed. */ }
                    }
            }
            if error == nil, rendered?.request.sameSource(as: request) == true, rendered?.outdated == true {
                Label("Preview out of date", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: Style.small)).foregroundStyle(Color.warning).photoPlate()
                    .help("Silvergrain can’t read the original, so this preview may differ from your export. Reconnect the original to update it.")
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
                    if edge == 512, photo.isRaw, request.edits.exposure != 0, retained != nil {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    result = try await engine.load(photo, edge: edge, original: before)
                }
                try Task.checkCancellation()
                failure = nil
                rendered = (request, result.image, result.outdated, originalRevision)
            } catch {
                if !Task.isCancelled { failure = (request, originalRevision, error.localizedDescription) }
            }
        }
    }
}
