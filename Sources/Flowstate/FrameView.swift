import SwiftUI
import Grain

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
            let name = current.cleaning ? "Noise" : photo.edits.profile.title
            Group {
                switch current.state {
                case nil:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(name)
                    }.help(current.cleaning ? "Cleaning the original’s noise. The photo changes when it is ready." : "Loading \(name). Colours will change when it is ready.")
                case .offline:
                    // The photo itself says how far off Noise is.
                    if !current.cleaning {
                        Label(current.savedProfile ? "Original offline. Showing a saved preview" : "Original offline. \(name) isn’t shown", systemImage: "exclamationmark.triangle")
                            .help("Reconnect the original to edit with \(name).")
                    }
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
    var camera: Imaging.Preview?
    var trial: PresetTrial?
    /// The one just applied. Its pictures stand in until the grid has saved its own.
    var tried: PresetTrial?
    var photoOpacity = 1.0
    /// Set where the photo carries marks. The flag and the warning then keep to their corners.
    var marks: PhotoMarks?
    var issue: OriginalIssue?
    var before = false
    var clipping = false
    var stepping = false
    var openingIn: Library?
    /// A word on the photo itself, not on the space around it.
    var plate: String?
    var scrubbing = false
    var preview: Edits?
    var crop: CropSession?
    var masks: MaskSession?
    /// Set while the Heal tool is open.
    var heal: Library?
    var sampling: ((CGPoint) -> Void)?
    var navigator: Binding<CGRect>?
    var closeUp: CloseUpSpot?
    var visibleRegion: Binding<CGRect>?
    var zoom = 0
    var centre: Binding<CGPoint> = .constant(CGPoint(x: 0.5, y: 0.5))
    var toggleZoom: (() -> Void)?
    static var profileBadge: some View {
        Image(systemName: "camera.filters").font(.system(size: 9)).foregroundStyle(Color.warning).photoPlate(3)
    }

    // Another photo gets a new view, an edit doesn't: a new one is empty until its first frame.
    // Loupe in the Library starts with a saved preview, Develop with the original.
    private struct Source: Hashable {
        let engine: ObjectIdentifier
        let picture: Photo.RenderID
        let before: Bool
        let loupe: Bool
    }

    var body: some View {
        let source = Source(engine: ObjectIdentifier(engine), picture: photo.renderID, before: before,
                            loupe: openingIn?.develop == false)
        if edge == 640 {
            Thumbnail(engine: engine, camera: camera, photo: photo, originalRevision: originalRevision, photoOpacity: photoOpacity, marks: marks, issue: issue, trial: trial, tried: tried)
        } else {
            var picture: Photo {
                var copy = photo
                if let preview { copy.edits = preview }
                else if before { copy.edits = copy.initialEdits }
                return copy
            }
            DevelopPhoto(engine: engine, photo: picture, revision: originalRevision, clipping: clipping,
                         crop: before ? nil : crop, masks: before ? nil : masks, heal: before ? nil : heal, sampling: sampling, main: edge == 2048, scrubbing: scrubbing, previewing: preview != nil,
                         navigator: navigator, closeUp: closeUp, visibleRegion: visibleRegion,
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
    let crop: CropSession?
    let masks: MaskSession?
    let heal: Library?
    let sampling: ((CGPoint) -> Void)?
    let main: Bool
    let scrubbing: Bool
    let previewing: Bool
    let navigator: Binding<CGRect>?
    let closeUp: CloseUpSpot?
    let visibleRegion: Binding<CGRect>?
    let zoom: Int
    let centre: Binding<CGPoint>
    let toggleZoom: (() -> Void)?
    let stepping: Bool
    let openingIn: Library?
    let plate: String?
    @Environment(\.displayScale) private var scale
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var start: CGPoint?
    @ViewState private var native: CGSize?
    @ViewState private var sharp: CGRect?
    // Only picking tools need to observe every displayed edit. The
    // placeholder leaves once and does not invalidate the view per frame.
    @Observable final class Display {
        var edits: Edits?
        // Only the Crop tool reads this. It can open on the frame already on screen.
        var frame: (picture: CanvasFrame, edits: Edits)?
    }
    /// The photo without a crop, and the quarter turns in it. The one from before the tool opened won't do.
    @ViewState private var whole: (image: CGImage, turns: Int)?
    @ViewState private var display = Display()
    @ViewState private var shown = false
    @ViewState private var savedOpening: (edits: Edits, preview: (image: CGImage, size: CGSize))?
    @ViewState private var drafts: AsyncStream<Photo>.Continuation?
    @ViewState private var size: CGSize?
    @ViewState private var source = Imaging.Preview.Source.rendered
    @ViewState private var failure: String?
    @ViewState private var loading = false
    @ViewState private var placeholder: CGImage?
    @ViewState private var provisional: Imaging.Preview?

    // Only a preview of this photo's current edits may cover its canvas.
    // A hidden window can finish rendering without ever presenting a drawable.
    private var opening: (image: CGImage, size: CGSize)? {
        guard let savedOpening, savedOpening.edits == photo.edits else { return nil }
        return savedOpening.preview
    }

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
            if broken == nil, failure == nil, !shown, zoom == 0, whole == nil, quick == nil, opening == nil {
                // The next slider sample has no matching thumbnail. A covered window
                // can wait indefinitely for Metal to present its first drawable.
                if let thumbnail = engine.cachedPreview(photo, edge: 640) ?? placeholder {
                    Image(thumbnail, scale: 1, label: Text(photo.name)).resizable().scaledToFit().accessibilityHidden(true)
                        .allowsHitTesting(false)
                        .onAppear { placeholder = thumbnail }
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                } else {
                    Color.clear.overlay { if loading && !previewing { ProgressView().controlSize(.small) } }
                        .task(id: display.frame != nil) {
                            do {
                                try await Task.sleep(for: .milliseconds(developing ? 1000 : 180))
                                // No saved preview either. Use the finished pixels once, until presentation.
                                placeholder = try? display.frame?.picture.image()
                                loading = true
                            } catch { }
                        }
                }
            }
            if broken == nil {
                GeometryReader { area in
                    let known = native ?? opening?.size ?? size ?? quick.map { fullSize($0) }
                    // Until the first picture, go by the original. In a square that picture would be squeezed.
                    let dimensions = known ?? Imaging.outputSize(photo, native: photo.uprightSize) ?? CGSize(width: 1, height: 1)
                    let factor = zoom == 0 ? min(area.size.width / dimensions.width, area.size.height / dimensions.height)
                                           : CGFloat(zoom) / scale
                    let visible = CGSize(width: min(area.size.width, dimensions.width * factor),
                                         height: min(area.size.height, dimensions.height * factor))
                    let pixels = WorkspaceLayout.viewport(photo: dimensions,
                        backing: CGSize(width: (visible.width * scale).rounded(), height: (visible.height * scale).rounded()),
                        centre: centre.wrappedValue, zoom: zoom)
                    canvas(dimensions, pixels, known: known, quick: quick)
                        .frame(width: visible.width, height: visible.height)
                        .background(alignment: .topLeading) {
                            if let visibleRegion, zoom > 0 {
                                if appearance == .shell {
                                    let bounds = CGRect(x: -pixels.minX * factor, y: -pixels.minY * factor,
                                                        width: dimensions.width * factor, height: dimensions.height * factor)
                                    Color.clear.anchorPreference(key: PanelSource.self, value: .rect(bounds)) { PanelSource(zoom: $0) }
                                }
                                Color.clear.allowsHitTesting(false)
                                    .onChange(of: pixels.applying(CGAffineTransform(scaleX: 1 / dimensions.width, y: 1 / dimensions.height)),
                                              initial: true) { _, region in visibleRegion.wrappedValue = region }
                            }
                            if zoom > 0, let opening, !shown, failure == nil {
                                Image(decorative: opening.image, scale: 1).resizable()
                                    .frame(width: dimensions.width * factor, height: dimensions.height * factor)
                                    .offset(x: -pixels.minX * factor, y: -pixels.minY * factor)
                                    .frame(width: visible.width, height: visible.height, alignment: .topLeading)
                                    .clipped()
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: appearance != .dark && zoom > 0 && visible == area.size && openingIn?.workspace.full != true
                                                   ? Style.inside(appearance.frame.radius, by: appearance.frame.zoomInset) : 0))
                        .overlay(alignment: .topLeading) {
                            if let navigator { NavigatorOutline(region: navigator, size: visible) }
                            if let closeUp, let native {
                                NavigatorOutline(region: .constant(closeUp.region(in: native)), size: visible)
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
            if let crop, let whole, broken == nil, failure == nil {
                CropCanvas(session: crop, photo: photo, image: whole.image, drawn: whole.turns, turns: photo.edits.turns)
            }
            if waiting, let library = openingIn {
                Color.clear.allowsHitTesting(false)
                    .task(id: zoom != 0) {
                        if zoom == 0 {
                            if let fit = await library.prepareLoupe(photo, native: false), !Task.isCancelled { provisional = fit }
                        } else {
                            async let full = library.prepareLoupe(photo, native: true)
                            if let fit = await engine.savedLoupe(photo), !Task.isCancelled { provisional = fit }
                            if let image = await full, !Task.isCancelled { provisional = image }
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
                            savedOpening = preview.map { (request.edits, $0) }
                        }
                    }
                    .onDisappear { drafts = nil; savedOpening = nil }
            }
            if let reason = broken ?? failure {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.warning).photoPlate().help(reason)
            } else if shown && source == .offline {
                Label(photo.isRaw ? "Offline · Camera preview" : "Offline · Saved preview", systemImage: "externaldrive.badge.xmark")
                    .font(.system(size: Style.small)).photoPlate()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(4)
                    .allowsHitTesting(false)
            } else if shown && (source == .approximateNoise || source == .earlierNoise) {
                Label(source == .approximateNoise ? "Offline · Noise is approximate" : "Offline · Showing the earlier Noise", systemImage: "externaldrive.badge.xmark")
                    .font(.system(size: Style.small)).photoPlate().help("Reconnect the original to see Noise.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(4)
            } else if shown && source == .outdated {
                let reason = engine.engineFailure(photo)
                Label(reason.map { "Preview out of date. " + $0 } ?? "Preview out of date", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: Style.small)).foregroundStyle(Color.warning).photoPlate()
                    .help(reason ?? "Reconnect the original to try updating this preview.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(4)
            }
        }
    }

    private func canvas(_ dimensions: CGSize, _ pixels: CGRect, known: CGSize?, quick: CGImage?) -> some View {
        Group {
            if stepping && !shown {
                Color.clear
            } else {
                surface(pixels, known)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(photo.name).accessibilityAddTraits(.isImage)
        .opacity(failure == nil && !(crop != nil && whole != nil) ? 1 : 0)
        .onChange(of: crop == nil ? nil : display.frame.map { ObjectIdentifier($0.picture) }, initial: true) { takeWhole() }
        .modifier(FirstOpening(library: openingIn, id: photo.id))
        .overlay {
            if let quick {
                loupeImage(quick, dimensions: dimensions, pixels: pixels).allowsHitTesting(false)
                    .task(id: ObjectIdentifier(quick)) {
                        if zoom != 0, engine.loupePreview(photo, native: true)?.image === quick {
                            openingIn?.focusVisible(photo)
                        }
                    }
            } else if let opening, !shown, zoom == 0, whole == nil, failure == nil {
                // Until Metal presents, keep the saved picture above the surface but below mask coverage and pins.
                Image(decorative: opening.image, scale: 1).resizable().scaledToFit()
                    .allowsHitTesting(false)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .overlay {
            // Masks and Heal need the picture. A click only needs its place.
            if size != nil || quick != nil || masks == nil && heal == nil, crop == nil, failure == nil {
                if let masks {
                    GeometryReader { area in
                        let factor = area.size.width / pixels.width
                        let visible = CGRect(x: pixels.minX * factor, y: pixels.minY * factor,
                                             width: area.size.width, height: area.size.height)
                        MaskCanvas(session: masks, visible: visible)
                            .frame(width: dimensions.width * factor, height: dimensions.height * factor)
                            .offset(x: -visible.minX, y: -visible.minY)
                    }
                    .clipped().contentShape(Rectangle())
                } else if let heal {
                    HealCanvas(lib: heal, photo: photo, region: CGRect(
                        x: pixels.minX / dimensions.width, y: pixels.minY / dimensions.height,
                        width: pixels.width / dimensions.width, height: pixels.height / dimensions.height)) { centre.wrappedValue = $0 }
                        .id(photo.id)
                } else if let sampling, display.edits == photo.edits {
                    GeometryReader { geo in
                        Color.clear.contentShape(Rectangle()).onTapGesture { pt in
                            sampling(point(pt, geo.size, pixels, dimensions))
                        }.pointer(.crosshair)
                    }
                } else if let openingIn, openingIn.inspecting {
                    GeometryReader { geo in
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture { pt in
                                if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount == 2 {
                                    openingIn.closeUpPoint = nil
                                } else {
                                    openingIn.closeUpPoint = point(pt, geo.size, pixels, dimensions)
                                }
                            }
                            .pointer(.crosshair)
                    }
                } else if let toggleZoom, sampling == nil {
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

    private func takeWhole() {
        guard crop != nil else { whole = nil; return }
        guard let frame = display.frame, !frame.edits.cropped else { return }
        do { whole = (try frame.picture.image(), frame.edits.turns) } catch { failure = error.localizedDescription }
    }

    private func surface(_ pixels: CGRect, _ known: CGSize?) -> some View {
        PhotoCanvas(engine: engine, picture: photo, revision: revision, clipping: clipping, main: main,
                    developing: developing, scrubbing: scrubbing, previewing: previewing, covered: opening != nil,
                    hidden: crop != nil && whole != nil, viewport: pixels, canvas: known,
                    zoom: native == nil && opening == nil ? 0 : zoom,
                    live: masks?.brush.frame,
                    canPan: main && openingIn != nil && zoom == 1 && !previewing,
                    editing: openingIn?.holdingDrag == true || masks?.sliding == true,
                    library: openingIn,
                    prepared: { picture, full in
            let frame = picture.frame, photo = picture.request.picture
            let preview = CGSize(width: frame.width, height: frame.height)
            if size != preview { size = preview }
            if native != full { native = full }
            display.frame = (frame, photo.edits)
            if main, frame.source == .earlierNoise { openingIn?.losesOriginal(photo) }
            if failure != nil { failure = nil }
        }) { result in
            switch result {
            case .success(let result):
                let (picture, area) = result
                let frame = picture.frame, photo = picture.request.picture
                if sharp != area { sharp = area }
                display.edits = photo.edits
                if !shown, zoom == 0 || area != nil || frame.nativeSize == nil || openingIn?.develop != false {
                    let fade = opening != nil && zoom == 0 && !reduceMotion && !picture.request.scrubbing
                    withAnimation(fade ? .linear(duration: 0.12) : nil) { shown = true }
                    placeholder = nil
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
    let camera: Imaging.Preview?
    let photo: Photo
    let originalRevision: Int
    let photoOpacity: Double
    let marks: PhotoMarks?
    let issue: OriginalIssue?
    let trial: PresetTrial?
    let tried: PresetTrial?
    @Environment(\.workspaceAppearance) private var appearance
    private let edge = 640
    private static let settleDelay = Duration.milliseconds(600)
    @ViewState private var rendered: (request: Request, preview: Imaging.Preview, revision: Int)?
    @ViewState private var draft: (request: Request, preview: Imaging.Preview)?
    /// Give each file stamp one retry on the next check, including a missing stamp.
    @ViewState private var failure: (request: Request, reason: String, revision: Int, stamp: FileStamp?, retried: Bool)?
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
            : trial?.picture(photo) ?? engine.cachedThumbnail(photo)
        // A refreshed original may keep its last matching edit during an audit.
        // In Try the last picture stays until the next preset is drawn.
        let current = ready ?? (rendered?.request.sameSource(as: request) == true || trial != nil && rendered?.request.path == photo.id
                                ? rendered?.preview : tried?.picture(photo))
        let failed = failure?.request == request ? failure : nil
        let returned = failed.map { $0.revision != originalRevision } ?? false
        // Let upgraded photos ask for their earlier preview even if the new
        // decoder has already refused the original. Keep the refusal visible.
        let broken = photo.rendering?.earlier == nil ? engine.engineFailure(photo) : nil
        let error = broken ?? failed?.reason
        let quick = (trial != nil || photo.needsDetails) && ready == nil && draft?.request == request ? draft?.preview : nil, shown = quick ?? current ?? camera
        let image = error != nil && photo.isRaw ? nil : shown?.image
        // Its old look is not what the preset does.
        let waiting = trial != nil && ready == nil && quick == nil && error == nil && loading == request
        let task = Work(request: request, retry: outdated || returned ? originalRevision : nil)

        #if TIMING
        let input = WindowTiming.input
        let _ = WindowTiming.thumbnail(image, photo: photo.id.value)
        #endif
        // Attach the render task to a stable parent, not the changing children.
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: appearance.thumbnailRadius))
                    .opacity(waiting ? 0.4 * photoOpacity : photoOpacity)
            }
            // One timer for both, so that a picture from before the preset doesn’t start it again.
            if quick == nil || error != nil, image == nil ? error == nil || photo.isRaw : trial != nil && ready == nil && error == nil {
                progress(request, shown: error == nil)
            }
            if let marks {
                PhotoFlag(photo: photo.id, flag: photo.flag, marks: marks, tones: image == nil ? nil : shown?.tones,
                          opacity: waiting ? 0.4 * photoOpacity : photoOpacity, dims: trial == nil, missing: image == nil && error != nil)
                warning(marks, current: error == nil ? shown : nil, quick: trial != nil && quick != nil && error == nil)
            }
            if marks == nil, error == nil, shown?.source == .camera {
                FrameView.profileBadge
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .help("Camera preview. Open in Develop to see \(photo.edits.profile.title).")
            }
            if marks == nil, error == nil, current?.outdated == true {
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
            guard broken == nil, failed == nil || returned, outdated || rendered?.request != request else { return }
            // Bytes can arrive between a failed read and its error handler.
            let stamp = failed != nil && ready == nil ? try? await photo.askStamp() : nil
            guard !Task.isCancelled else { return }
            if let failed, failed.retried, ready == nil, stamp == nil || stamp == failed.stamp { return }
            loading = nil
            #if TIMING
            let requested = CACurrentMediaTime()
            defer {
                if ready == nil { WindowTiming.waited(.thumbnail, requested, CACurrentMediaTime()) }
            }
            #endif
            do {
                let result: Imaging.Preview
                let settle = ContinuousClock.now + Self.settleDelay
                // A copy that finds its picture in memory needs the saved file too. The grid notes that.
                if let ready { result = trial == nil && (photo.isRaw || photo.hasEdits) ? (try? await engine.thumbnail(photo, revision: originalRevision)) ?? ready : ready }
                else if let trial { result = try await draw(trial, request: request) }
                else {
                    if camera == nil, photo.needsDetails, let camera = await ImportPreviews.pending(photo, viewer: engine) {
                        try Task.checkCancellation()
                        draft = (request, camera)
                    }
                    defer { if draft?.request == request { draft = nil } }
                    result = try await engine.thumbnail(photo, revision: originalRevision, settle: settle)
                }
                try Task.checkCancellation()
                #if TIMING
                if ready == nil { WindowTiming.rendered(result.image, input: input, requested: requested) }
                #endif
                failure = nil
                rendered = (request, result, originalRevision)
                try? await trial?.prepare(photo)
                // Leave embedded thumbnails alone while browsing. Once edited
                // or opened in Develop, share the settled picture when idle.
                if trial == nil, !result.settled, result.source == .rendered, photo.hasEdits || engine.hasEngineFrame(photo), engine.needsFit(photo) {
                    try await Task.sleep(until: settle)
                    if let settled = try await engine.settledThumbnail(photo, revision: originalRevision, after: result) {
                        try Task.checkCancellation()
                        rendered = (request, settled, originalRevision)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    failure = (request, error.localizedDescription, originalRevision, stamp, failed != nil && failed?.stamp == stamp)
                    trial?.failed(photo.id, error.localizedDescription)
                }
            }
        }
    }

    @ViewBuilder private func warning(_ marks: PhotoMarks, current: Imaging.Preview?, quick: Bool) -> some View {
        let old = current?.outdated == true
        let preview = old ? "Preview out of date. " + (engine.engineFailure(photo) ?? "Reconnect the original to try updating this preview.")
            : current?.source == .camera ? "Camera preview. Open in Develop to see \(photo.edits.profile.title)." : nil
        if let issue {
            WarningMark(marks: marks, symbol: issue.badgeSymbol, title: issue.badgeTitle,
                        help: [issue.badgeTitle + " · " + issue.badgeHelp, preview].compactMap { $0 }.joined(separator: "\n"))
        } else if quick {
            WarningMark(marks: marks, symbol: "hourglass", title: "Quick preview", help: "Updating from the original RAW photo.", colour: .ink)
        } else if let preview {
            WarningMark(marks: marks, symbol: old ? "clock.arrow.circlepath" : "camera.filters", help: preview)
        }
    }

    private func progress(_ request: Request, shown: Bool) -> some View {
        Color.clear
            .overlay { if shown, loading == request { ProgressView().controlSize(.small).photoPlate(4) } }
            .task(id: request) {
                do {
                    try await Task.sleep(for: .milliseconds(180))
                    loading = request
                } catch { /* The frame arrived or the request changed. */ }
            }
    }

    private func draw(_ trial: PresetTrial, request: Request) async throws -> Imaging.Preview {
        defer { if draft?.request == request { draft = nil } }
        var result = try await engine.trialPreview(photo) { preview in
            if !Task.isCancelled { draft = (request, preview) }
        }
        // Without its original a photo keeps its own edits, and looks as it does in Grid.
        if result == nil, await trial.keepsEdits(photo) { result = try await engine.thumbnail(photo) }
        if result == nil {
            // Opening the original takes longer. Show the photo as it is until then.
            if draft == nil, rendered == nil, let i = trial.index[photo.id], let saved = try await engine.savedThumbnail(trial.items[i]) {
                try Task.checkCancellation()
                let own = trial.items[i]
                rendered = (Request(path: own.id, digest: own.digest, originalRevision: 0, edits: own.edits), saved, originalRevision)
            }
            result = try await trial.render(photo)
        }
        try Task.checkCancellation()
        guard let result else { throw CancellationError() }
        trial.remember(result, of: photo)
        return result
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

/// A pan moves only the outline, not the Navigator's photo.
private struct NavigatorOutline: View {
    @Binding var region: CGRect
    let size: CGSize

    var body: some View {
        let box = region.applying(CGAffineTransform(scaleX: size.width, y: size.height))
        Rectangle().strokeBorder(.black.opacity(0.7), lineWidth: 2)
            .overlay { Rectangle().strokeBorder(.white, lineWidth: 1) }
            .frame(width: box.width, height: box.height)
            .offset(x: box.minX, y: box.minY).allowsHitTesting(false)
    }
}
