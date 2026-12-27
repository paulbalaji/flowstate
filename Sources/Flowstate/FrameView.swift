import SwiftUI
import Grain
import GrainZig

// Explain when the original is unavailable or the RAW photo is still loading.
struct EngineNote: View {
    let lib: Library

    var body: some View {
        if lib.develop, lib.originalOffline, let photo = lib.active {
            let path = photo.url.pathComponents
            let drive = path.count > 2 && path[1] == "Volumes" ? path[2] : "the drive"
            Label("Original offline. Reconnect \(drive) to edit.", systemImage: "externaldrive.badge.xmark")
                .font(.system(size: Style.small)).foregroundStyle(Color.active)
                .padding(.horizontal, 3).photoPlate().padding(8)
        } else if !lib.before, let photo = lib.active, let current = lib.engineState, current.request == lib.engineRequest {
            let name = photo.edits.profile.title
            Group {
                switch current.state {
                case nil:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(name)
                    }.help("Loading \(name). Colours will change when it is ready.")
                case .offline:
                    Label(current.savedProfile ? "Original offline. Showing a saved preview" : "Original offline. \(name) isn’t shown", systemImage: "exclamationmark.triangle")
                        .help("Reconnect the original to edit with \(name).")
                case .failed(let reason):
                    if photo.rendering?.earlier == nil {
                        Label(reason, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                    }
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
    var stepping = false
    var openingIn: Library?
    /// A word on the photo itself, not on the space around it.
    var plate: String?
    var scrubbing = false
    var preview: Edits?
    var cropEditor: Library?
    var masks: MaskSession?
    var sampling: ((CGPoint) -> Void)?
    var zoom = 0
    var centre: Binding<CGPoint> = .constant(CGPoint(x: 0.5, y: 0.5))
    var toggleZoom: (() -> Void)?
    static var profileBadge: some View {
        Image(systemName: "camera.filters").font(.system(size: 9)).foregroundStyle(Color.warning).photoPlate(3)
    }

    private struct Source: Hashable {
        let engine: ObjectIdentifier
        let path: Photo.ID
        let digest: String
        let before: Bool
        let profile: Profile
        let loupeEdits: Edits?
        let revision: Int
    }

    var body: some View {
        let source = Source(engine: ObjectIdentifier(engine), path: photo.id, digest: photo.digest, before: before,
                            profile: before ? .colour : photo.edits.profile,
                            loupeEdits: openingIn?.develop == false ? photo.edits : nil, revision: originalRevision)
        if edge == 640 {
            Thumbnail(engine: engine, photo: photo, originalRevision: originalRevision, photoOpacity: photoOpacity)
        } else {
            var picture: Photo {
                var copy = photo
                if let preview { copy.edits = preview }
                else if before { copy.edits = copy.initialEdits }
                return copy
            }
            DevelopPhoto(engine: engine, photo: picture, revision: originalRevision, clipping: clipping,
                         cropEditor: before ? nil : cropEditor, masks: before ? nil : masks, sampling: sampling, main: edge == 2048, scrubbing: scrubbing, previewing: preview != nil,
                         zoom: zoom, centre: centre, toggleZoom: toggleZoom, stepping: stepping, openingIn: openingIn, plate: plate)
                .id(source)
        }
    }
}

private struct DevelopPhoto: View {
    let engine: Imaging
    let photo: Photo
    let revision: Int
    let clipping: Bool
    let cropEditor: Library?
    let masks: MaskSession?
    let sampling: ((CGPoint) -> Void)?
    let main: Bool
    let scrubbing: Bool
    let previewing: Bool
    let zoom: Int
    let centre: Binding<CGPoint>
    let toggleZoom: (() -> Void)?
    let stepping: Bool
    let openingIn: Library?
    let plate: String?
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var start: CGPoint?
    @ViewState private var native: CGSize?
    @ViewState private var sharp: CGRect?
    // Only picking tools need to observe every displayed edit. The
    // placeholder leaves once and does not invalidate the view per frame.
    @Observable final class Display {
        var edits: Edits?
    }
    @ViewState private var display = Display()
    @ViewState private var shown = false
    @ViewState private var opening: (image: CGImage, size: CGSize)?
    @ViewState private var drafts: AsyncStream<Photo>.Continuation?
    @ViewState private var size: CGSize?
    @ViewState private var source = Imaging.Preview.Source.rendered
    @ViewState private var failure: String?
    @ViewState private var loading = false
    @ViewState private var provisional: Imaging.Preview?

    // A camera JPEG can be smaller than the original. Keep the same centre
    // and magnification while the full-size tile replaces it.
    private func fullSize(_ image: CGImage) -> CGSize {
        let turned = (image.width > image.height) != (photo.width > photo.height)
        return turned ? CGSize(width: photo.height, height: photo.width) : CGSize(width: photo.width, height: photo.height)
    }

    private func loupeImage(_ image: CGImage, dimensions: CGSize, pixels: CGRect) -> some View {
        let crop = pixels.applying(CGAffineTransform(scaleX: CGFloat(image.width) / dimensions.width,
                                                     y: CGFloat(image.height) / dimensions.height))
        let shown = zoom == 0 ? image : image.cropping(to: crop) ?? image
        return Image(decorative: shown, scale: 1).resizable().scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var developing: Bool { main && openingIn?.develop == true }

    var body: some View {
        let broken = photo.rendering?.earlier == nil ? engine.engineFailure(photo) : nil
        let culling = openingIn?.develop == false && !previewing && !clipping
        let waiting = culling && !shown && broken == nil && failure == nil
        let fit = waiting ? engine.loupePreview(photo, native: false) : nil
        let pending = provisional
        let preview = !waiting ? nil : zoom == 0 ? fit ?? pending
            : engine.loupePreview(photo, native: true) ?? (fit?.source == .camera ? nil : fit)
        let quick = preview?.image
        ZStack {
            // Hold the saved picture above the canvas until the exact Fit is visible.
            if broken == nil, failure == nil, !shown, zoom == 0, quick == nil {
                if let thumbnail = opening?.image ?? engine.cachedPreview(photo, edge: 640) {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit().accessibilityHidden(true)
                        .allowsHitTesting(false)
                        .zIndex(opening == nil ? 0 : 1)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                } else {
                    Color.clear.overlay { if loading && !previewing { ProgressView().controlSize(.small) } }
                        .task {
                            do {
                                try await Task.sleep(for: .milliseconds(developing ? 1000 : 180))
                                loading = true
                            } catch { }
                        }
                }
            }
            if broken == nil {
                GeometryReader { area in
                    let dimensions = native ?? opening?.size ?? size ?? quick.map { fullSize($0) } ?? CGSize(width: 1, height: 1)
                    let factor = zoom == 0 ? min(area.size.width / dimensions.width, area.size.height / dimensions.height)
                                           : CGFloat(zoom) / scale
                    let visible = CGSize(width: min(area.size.width, dimensions.width * factor),
                                         height: min(area.size.height, dimensions.height * factor))
                    let pixels = WorkspaceLayout.viewport(photo: dimensions,
                        backing: CGSize(width: (visible.width * scale).rounded(), height: (visible.height * scale).rounded()),
                        centre: centre.wrappedValue, zoom: zoom)
                    canvas(dimensions, pixels, quick: quick)
                        .frame(width: visible.width, height: visible.height)
                        .background(alignment: .topLeading) {
                            if zoom > 0, let opening, !shown, failure == nil {
                                Image(decorative: opening.image, scale: 1).resizable()
                                    .frame(width: dimensions.width * factor, height: dimensions.height * factor)
                                    .offset(x: -pixels.minX * factor, y: -pixels.minY * factor)
                                    .frame(width: visible.width, height: visible.height, alignment: .topLeading)
                                    .clipped()
                            }
                        }
                        .overlay(alignment: .topLeading) { if let plate { Text(plate).photoPlate().padding(4) } }
                        .frame(width: area.size.width, height: area.size.height)
                        .overlay(alignment: .bottomLeading) {
                            if preview?.source == .camera {
                                Text("Camera preview").font(.system(size: Style.small)).photoPlate().padding(6)
                                    .allowsHitTesting(false)
                            } else if zoom > 0, failure == nil, native == nil || sharp != pixels || display.edits != photo.edits {
                                Text(size != nil && native == nil ? "Preview only" : "Loading \(zoom * 100)%…")
                                    .font(.system(size: Style.small)).photoPlate().padding(6)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            if waiting, let library = openingIn {
                Color.clear.allowsHitTesting(false)
                    .task(id: zoom != 0) {
                        if let image = await library.prepareLoupe(photo, native: false), !Task.isCancelled {
                            provisional = image
                        }
                        if zoom != 0, !Task.isCancelled,
                           let image = await library.prepareLoupe(photo, native: true), !Task.isCancelled {
                            provisional = image
                        }
                    }
            }
            if main, openingIn?.compare == false, openingIn?.before == false, !shown, !previewing, broken == nil, failure == nil,
               developing || (!photo.isRaw && !stepping && quick == nil) {
                Color.clear.allowsHitTesting(false)
                    .onChange(of: photo.edits) { drafts?.yield(photo) }
                    .task {
                        guard !engine.hasEngineFrame(photo) else { return }
                        // Finish one frame even if a faster slider sends more
                        // changes. Keep only the newest waiting value.
                        let (changes, input) = AsyncStream.makeStream(of: Photo.self, bufferingPolicy: .bufferingNewest(1))
                        drafts = input
                        input.yield(photo)
                        for await request in changes {
                            let preview = try? await engine.openingPreview(request)
                            guard !Task.isCancelled else { return }
                            // Keep the saved picture until the first drawable
                            // presents, even if preparation has just finished.
                            if preview == nil, engine.hasEngineFrame(request) { return }
                            opening = preview
                        }
                    }
                    .onDisappear { drafts = nil; opening = nil }
            }
            if let reason = broken ?? failure {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.warning).photoPlate().help(reason)
            } else if shown && source == .offline {
                Label(photo.isRaw ? "Offline · Camera preview" : "Offline · Saved preview", systemImage: "externaldrive.badge.xmark")
                    .font(.system(size: Style.small)).photoPlate()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(4)
                    .allowsHitTesting(false)
            } else if shown && source == .outdated {
                let reason = engine.engineFailure(photo)
                Label(reason.map { "Preview out of date. " + $0 } ?? "Preview out of date", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: Style.small)).foregroundStyle(Color.warning).photoPlate()
                    .help(reason ?? "Reconnect the original to try updating this preview.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(4)
            }
        }
    }

    private func canvas(_ dimensions: CGSize, _ pixels: CGRect, quick: CGImage?) -> some View {
        Group {
            if stepping && !shown {
                Color.clear
            } else {
                surface(pixels, dimensions)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(photo.name).accessibilityAddTraits(.isImage)
        .opacity(failure == nil ? 1 : 0)
        .modifier(FirstOpening(library: openingIn, id: photo.id))
        .overlay {
            if let quick {
                loupeImage(quick, dimensions: dimensions, pixels: pixels).allowsHitTesting(false)
                    .task(id: ObjectIdentifier(quick)) {
                        if zoom != 0, engine.loupePreview(photo, native: true)?.image === quick {
                            openingIn?.focusVisible(photo)
                        }
                    }
            }
        }
        .overlay {
            if let size = size ?? quick.map({ fullSize($0) }), failure == nil {
                if let masks {
                    GeometryReader { area in
                        let factor = area.size.width / pixels.width
                        MaskCanvas(session: masks)
                            .frame(width: dimensions.width * factor, height: dimensions.height * factor)
                            .offset(x: -pixels.minX * factor, y: -pixels.minY * factor)
                    }
                    .clipped().contentShape(Rectangle())
                } else if let cropEditor, display.edits == photo.edits, cropEditor.cropEdits.framing == nil {
                    CropGuide(lib: cropEditor, image: size, id: photo.id)
                } else if let sampling, display.edits == photo.edits {
                    GeometryReader { geo in
                        Color.clear.contentShape(Rectangle()).onTapGesture { pt in
                            sampling(point(pt, geo.size, pixels, dimensions))
                        }.pointer(.crosshair)
                    }
                } else if let toggleZoom, cropEditor == nil, sampling == nil {
                    GeometryReader { geo in
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { pt in
                                centre.wrappedValue = point(pt, geo.size, pixels, dimensions)
                                toggleZoom()
                            }
                            .simultaneousGesture(DragGesture(minimumDistance: 3)
                                .onChanged { drag in
                                    guard zoom > 0 else { return }
                                    let initial = start ?? CGPoint(x: pixels.midX, y: pixels.midY)
                                    if start == nil { start = initial }
                                    let delta = scale / CGFloat(zoom)
                                    centre.wrappedValue = CGPoint(
                                        x: min(1, max(0, (initial.x - drag.translation.width * delta) / dimensions.width)),
                                        y: min(1, max(0, (initial.y - drag.translation.height * delta) / dimensions.height)))
                                }
                                .onEnded { _ in start = nil })
                            .pointer(zoom == 0 ? .pointingHand : .openHand, dragging: start == nil ? nil : .closedHand)
                    }
                }
            }
        }
    }

    private func surface(_ pixels: CGRect, _ dimensions: CGSize) -> some View {
        PhotoCanvas(engine: engine, picture: photo, revision: revision, clipping: clipping, main: main,
                    developing: developing, scrubbing: scrubbing, previewing: previewing, covered: opening != nil, viewport: pixels, canvas: dimensions,
                    zoom: native == nil && opening == nil ? 0 : zoom,
                    live: masks?.brush.frame, prepared: { preview, full in
            if size != preview { size = preview }
            if native != full { native = full }
        }) { result in
            switch result {
            case .success(let result):
                let (frame, area) = result
                if sharp != area { sharp = area }
                display.edits = photo.edits
                if !shown, zoom == 0 || area != nil || frame.nativeSize == nil || openingIn?.develop != false {
                    let fade = opening != nil && zoom == 0 && !reduceMotion && !scrubbing
                    withAnimation(fade ? .linear(duration: 0.12) : nil) { shown = true }
                    provisional = nil
                    if zoom != 0, openingIn?.current == photo.id { engine.discardFocus() }
                }
                if source != frame.source { source = frame.source }
                if failure != nil { failure = nil }
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    private func point(_ pt: CGPoint, _ size: CGSize, _ pixels: CGRect, _ photo: CGSize) -> CGPoint {
        CGPoint(x: (pixels.minX + pt.x * pixels.width / size.width) / photo.width,
                y: (pixels.minY + pt.y * pixels.height / size.height) / photo.height)
    }
}

private struct Thumbnail: View {
    let engine: Imaging
    let photo: Photo
    let originalRevision: Int
    let photoOpacity: Double
    private let edge = 640
    @ViewState private var rendered: (request: Request, preview: Imaging.Preview, revision: Int)?
    @ViewState private var failure: (request: Request, reason: String)?
    @ViewState private var loading: Request?

    private struct Work: Equatable {
        let request: Request
        let retry: Int?
    }

    private struct Request: Equatable {
        let path: Photo.ID
        let digest: String
        let originalRevision: Int
        let edits: Edits

        func sameSource(as other: Request) -> Bool {
            path == other.path && digest == other.digest && edits == other.edits
        }
    }

    var body: some View {
        let request = Request(path: photo.id, digest: photo.digest,
                              originalRevision: photo.retryPreviewOnReconnect(edge: edge) ? originalRevision : 0,
                              edits: photo.edits)
        let outdated = rendered?.request == request && rendered?.preview.outdated == true && rendered?.revision != originalRevision
        let ready = outdated ? nil : rendered?.request == request ? rendered?.preview
            : engine.cachedPreview(photo, edge: edge).map { Imaging.Preview($0) }
        // A refreshed original may keep its last matching edit during an audit.
        let current = ready ?? (rendered?.request.sameSource(as: request) == true ? rendered?.preview : nil)
        let failed = failure?.request == request ? failure : nil
        // Let upgraded photos ask for their earlier preview even if the new
        // decoder has already refused the original. Keep the refusal visible.
        let broken = photo.rendering?.earlier == nil ? engine.engineFailure(photo) : nil
        let error = broken ?? failed?.reason
        let image = error != nil && photo.isRaw ? nil : current?.image
        let task = Work(request: request, retry: outdated ? originalRevision : nil)

        #if TIMING
        let input = WindowTiming.input
        let _ = WindowTiming.thumbnail(image, photo: photo.id.value)
        #endif
        // Attach the render task to a stable parent, not the changing children.
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().opacity(photoOpacity)
            } else if error == nil || photo.isRaw {
                Color.clear
                    .overlay { if error == nil, loading == request { ProgressView().controlSize(.small) } }
                    .task(id: request) {
                        do {
                            try await Task.sleep(for: .milliseconds(180))
                            loading = request
                        } catch { /* The frame arrived or the request changed. */ }
                    }
            }
            if error == nil, current?.source == .camera {
                FrameView.profileBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .help("Camera preview. Open in Develop to see \(photo.edits.profile.title).")
            }
            if error == nil, current?.outdated == true {
                let reason = engine.engineFailure(photo)
                Label(reason.map { "Preview out of date. " + $0 } ?? "Preview out of date", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: Style.small)).foregroundStyle(Color.warning).photoPlate()
                    .help(reason ?? "Reconnect the original to try updating this preview.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(4)
            }
            if let error {
                Label("Preview unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.warning).photoPlate().help(error)
            }
        }
        .task(id: task, priority: .medium) {
            guard error == nil, outdated || rendered?.request != request else { return }
            loading = nil
            #if TIMING
            let requested = CACurrentMediaTime()
            defer {
                if ready == nil { WindowTiming.waited(.thumbnail, requested, CACurrentMediaTime()) }
            }
            #endif
            do {
                let result: Imaging.Preview
                if let ready { result = ready }
                else {
                    result = try await engine.thumbnail(photo)
                }
                try Task.checkCancellation()
                #if TIMING
                if ready == nil { WindowTiming.rendered(result.image, input: input, requested: requested) }
                #endif
                failure = nil
                rendered = (request, result, originalRevision)
                // Leave embedded thumbnails alone while browsing. Once edited
                // or opened in Develop, share the settled picture when idle.
                if result.source == .rendered, photo.edits != photo.initialEdits || engine.hasEngineFrame(photo), engine.needsFit(photo) {
                    try await Task.sleep(for: .milliseconds(600))
                    if let image = try await engine.settledThumbnail(photo) {
                        try Task.checkCancellation()
                        rendered = (request, Imaging.Preview(image), originalRevision)
                    }
                }
            } catch {
                if !Task.isCancelled { failure = (request, error.localizedDescription) }
            }
        }
    }
}

// Apply the rise to the picture alone, from the first available pixels.
// A different identity drops even an in-flight animation immediately.
private struct FirstOpening: ViewModifier {
    let library: Library?
    let id: Photo.ID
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

// Use the same crop planner as export. Only the overlay moves during a pan,
// so the main preview can keep its uncropped pixels.
private struct CropGuide: View {
    let lib: Library
    let image: CGSize
    let id: Photo.ID
    @GestureState private var dragging = false
    @ViewState private var origin: CGPoint?

    var body: some View {
        GeometryReader { area in
            let rect = bounds(in: area.size)
            let movable = max(area.size.width - rect.width, area.size.height - rect.height) > 0.5
            Canvas { context, size in
                var mask = Path(CGRect(origin: .zero, size: size))
                mask.addRect(rect)
                context.fill(mask, with: .color(.black.opacity(0.62)), style: FillStyle(eoFill: true))
                var grid = Path()
                for fraction in [1.0 / 3, 2.0 / 3] {
                    let x = rect.minX + fraction * rect.width
                    let y = rect.minY + fraction * rect.height
                    grid.move(to: CGPoint(x: x, y: rect.minY))
                    grid.addLine(to: CGPoint(x: x, y: rect.maxY))
                    grid.move(to: CGPoint(x: rect.minX, y: y))
                    grid.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
                context.stroke(grid, with: .color(.black.opacity(0.4)), lineWidth: 1.5)
                context.stroke(grid, with: .color(.active.opacity(0.7)), lineWidth: 0.65)
                context.stroke(Path(rect.insetBy(dx: 0.5, dy: 0.5)), with: .color(.active), lineWidth: 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { event in
                    guard lib.cropTool, lib.current == id, lib.cropEdits.crop != .original else { return }
                    let start = origin ?? CGPoint(x: lib.cropEdits.centerX, y: lib.cropEdits.centerY)
                    if origin == nil { origin = start }
                    var edits = lib.cropEdits
                    edits.centerX = sg_crop_position(start.x, event.translation.width, area.size.width - rect.width)
                    edits.centerY = sg_crop_position(start.y, event.translation.height, area.size.height - rect.height)
                    lib.cropEdits = edits
                })
            .onChange(of: dragging) { _, active in if !active { origin = nil } }
            .pointer(movable ? .openHand : nil, dragging: movable && dragging ? .closedHand : nil)
            .help("Choose an aspect, then drag to position the crop. Return applies it. Escape cancels.")
        }
    }

    private func bounds(in size: CGSize) -> CGRect {
        let edits = lib.cropEdits
        var extent = sg_render_rect(x: 0, y: 0, width: Double(image.width), height: Double(image.height))
        var crop = sg_render_rect()
        guard let ratio = edits.crop.ratio,
              sg_render_crop(&extent, ratio, edits.centerX, edits.centerY, &crop) == 0 else {
            return CGRect(origin: .zero, size: size)
        }
        // Core Image uses a bottom-left origin. SwiftUI measures from the top.
        let x = size.width / extent.width, y = size.height / extent.height
        return CGRect(x: crop.x * x, y: (extent.height - crop.height - crop.y) * y,
                      width: crop.width * x, height: crop.height * y)
    }
}
