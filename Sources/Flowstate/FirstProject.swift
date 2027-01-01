import Grain
import GrainZig
import ImageIO
import SwiftUI

/// Without a project the window already is the workspace: a panel, a photo and, on the very first start, the four appearances where the
/// filmstrip will be. What a click changes is the window itself.
struct FirstProject: View {
    let projects: Projects, tabbing: Bool
    @Environment(\.workspaceAppearance) private var appearance
    @ViewState private var mounted: URL?

    var body: some View {
        let frame = appearance.frame
        GeometryReader { area in
            let layout = WorkspaceLayout(size: area.size, leftVisible: false, rightVisible: true)
            VStack(spacing: frame.gap) {
                HStack(spacing: frame.divider) {
                    start.padding(Style.margin).frame(width: layout.right).frame(maxHeight: .infinity).modifier(PanelSurface())
                    FirstPhoto(dropping: projects.dropping)
                }.background(appearance == .dark ? Color.well : .clear)
                if projects.firstOpen {
                    if appearance == .dark { Hairline() }
                    AppearanceStrip(layout: layout, tabbing: tabbing).modifier(PanelSurface())
                }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) {
            mounted = $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) {
            if mounted == $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { mounted = nil }
        }
        .task(id: mounted) {
            guard let mounted, let card = await CardImport.mountedCard(mounted),
                  !Task.isCancelled, !projects.busy, NSApp.modalWindow == nil else { return }
            projects.choose(create: true, importing: [card.appending(component: "DCIM", directoryHint: .isDirectory)])
        }
    }

    private var start: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                LogoMark(height: 24)
                Wordmark(height: 22)
            }.foregroundStyle(Color.active).padding(.bottom, 24)
            Button { projects.choose(create: true) } label: {
                Text("New Project…").font(.system(size: Style.heading, weight: .semibold)).frame(maxWidth: .infinity)
            }.buttonStyle(StudioButtonStyle(primary: true, primaryFill: appearance.primaryFill, height: 32)).help("New project (⌥⌘N)")
            Button { projects.choose(create: false) } label: { Text("Open Project…").frame(maxWidth: .infinity) }
                .buttonStyle(StudioButtonStyle()).help("Open a project you already have (⌘O)")
            Text("Create a project or drop photos, a folder or a card here.").multilineTextAlignment(.center).padding(.top, 6)
        }.frame(maxWidth: 200).disabled(projects.locked != nil)
    }
}

/// The photo that comes with the app, read away from the main thread at the size it is drawn.
struct FirstPhoto: View {
    let dropping: Bool
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.displayScale) private var scale
    @ViewState private var photo: CGImage?

    var body: some View {
        let frame = appearance.frame, inset = frame.photoInset
        GeometryReader { area in
            let width = Int((min(area.size.width - 2 * inset.width, (area.size.height - 2 * inset.height) * 1.5) * scale).rounded(.up))
            // Not a Group, which starts no task while it is empty.
            ZStack {
                if let photo {
                    Image(photo, scale: 1, label: Text("Sunrise over Howe Ridge")).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                }
            }
            .padding(.horizontal, inset.width).padding(.vertical, inset.height)
            .frame(width: area.size.width, height: area.size.height)
            .task(id: width) {
                if let read = await Self.read(width), !Task.isCancelled { photo = read }
            }
        }
        .modifier(PanelSurface(dark: Self.backdrop, kind: .stage))
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: frame.radius, style: .continuous).strokeBorder(Color.active, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
    }

    /// What surrounds a photo in Develop until someone picks another grey.
    static var backdrop: Color {
        var develop = sg_workspace_init()
        develop.develop = true
        return Color(white: sg_canvas_white(develop, -1))
    }

    @concurrent static func read(_ longest: Int) async -> CGImage? {
        guard let file = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg"),
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(longest, 1)
        ] as CFDictionary)
    }
}

/// Which appearance the window has. Wall gets the keys.
private struct AppearanceStrip: View {
    let layout: WorkspaceLayout, tabbing: Bool
    @AppStorage(ChosenAppearance.setting) private var choice = WorkspaceAppearance.dark
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @ViewState private var pictures = WorkspacePicture.Images()
    @ViewState private var hovered: WorkspaceAppearance?

    var body: some View {
        let plain = solid || contrast == .increased
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Appearance").font(.system(size: Style.heading, weight: .semibold)).foregroundStyle(Color.ink).accessibilityAddTraits(.isHeader)
                Text("Change it later in View → Appearance.")
                Spacer(minLength: 0)
            }.frame(height: layout.statusHeight).padding(.horizontal, 5)
            HStack(spacing: 4) {
                ForEach(WorkspaceAppearance.allCases, id: \.self) { tile($0, plain: plain) }
            }
            .focusable().focusEffectDisabled().focused($focused)
            .accessibilityElement(children: .contain).accessibilityLabel("Appearance")
        }
        .padding(.horizontal, 11).padding(.bottom, 6)
        .task { pictures = await WorkspacePicture.Images.load() }
    }

    private func tile(_ look: WorkspaceAppearance, plain: Bool) -> some View {
        let chosen = look == choice, plate = RoundedRectangle(cornerRadius: Style.plateRadius)
        // Without its light the picture shows none either, so the words say why.
        let words = look == .glow && plain ? "Light off for readability" : look.words
        return Button { choice = look } label: {
            HStack(spacing: 8) {
                WorkspacePicture(look: look, images: pictures, plain: plain, strong: contrast == .increased)
                    .frame(width: layout.stripCell.height * WorkspacePicture.size.width / WorkspacePicture.size.height, height: layout.stripCell.height)
                VStack(alignment: .leading, spacing: 0) {
                    Text(look.rawValue).font(.system(size: Style.heading, weight: .semibold)).foregroundStyle(chosen ? Color.active : .ink)
                    Text(words).captionInk(chosen ? .ink : nil).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(5).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(chosen ? choice.rowFill : hovered == look ? .control : .clear, in: plate)
            .overlay {
                if chosen { plate.strokeBorder(Color.active, lineWidth: 1.5) }
                else if contrast == .increased { plate.strokeBorder(Color.rule) }
            }
            .focusRing(tabbing && focused && chosen)
            .contentShape(Rectangle()).accessibilityElement(children: .ignore)
        }
        .buttonStyle(.plain).focusable(false)
        .onHover { if $0 { hovered = look } else if hovered == look { hovered = nil } }
        .frame(height: layout.stripCell.height + 10)
        .accessibilityRepresentation { SpokenRadio(title: look.rawValue, detail: words, on: chosen) { choice = look } }
    }
}

private extension WorkspaceAppearance {
    var words: String {
        switch self {
        case .dark: "Panels meet edge to edge"
        case .islands: "Separate panels on grey"
        case .shell: "One frame holds all panels"
        case .glow: "Panels lit by the photo"
        }
    }
}

/// SwiftUI can't say that something is a radio button, only draw one. VoiceOver gets this one, which is never on screen.
private struct SpokenRadio: NSViewRepresentable {
    final class Button: NSButton {
        var pick: () -> Void = {}
        @objc func press() { pick() }
    }

    let title: String, detail: String, on: Bool
    let pick: () -> Void

    func makeNSView(context: Context) -> Button {
        let button = Button(radioButtonWithTitle: title, target: nil, action: #selector(Button.press))
        button.target = button
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.pick = pick
        button.state = on ? .on : .off
        button.setAccessibilityHelp(detail)
    }
}

/// The workspace in one appearance, as a window of 240 × 150 points made smaller. Edge, gap, corners and the space around the photo are the
/// real ones, and so is the light.
private struct WorkspacePicture: View {
    struct Images {
        var photo: CGImage?, lights = [WorkspaceAppearance: CGImage]()

        @MainActor static func load() async -> Self {
            guard let photo = await FirstPhoto.read(512) else { return Self() }
            var found = Self(photo: photo)
            for look in [WorkspaceAppearance.shell, .glow] {
                found.lights[look] = await WorkspaceLight.sample([photo], size: size, stage: Places(look).stage, shell: look == .shell)?.panel
            }
            return found
        }
    }

    private struct Places {
        let bar, side, stage, strip: CGRect

        @MainActor init(_ look: WorkspaceAppearance) {
            let frame = look.frame, top: CGFloat = 16, width: CGFloat = 52, height: CGFloat = 22
            let low = size.height - frame.edge - height, bottom = low - (look == .dark ? 1 : frame.gap), y = top + frame.edge
            let x = frame.edge + width + frame.divider
            bar = CGRect(x: 0, y: 0, width: size.width, height: top)
            side = CGRect(x: frame.edge, y: y, width: width, height: bottom - y)
            stage = CGRect(x: x, y: y, width: size.width - frame.edge - x, height: bottom - y)
            strip = CGRect(x: frame.edge, y: low, width: size.width - 2 * frame.edge, height: height)
        }
    }

    static let size = CGSize(width: 240, height: 150)
    let look: WorkspaceAppearance, images: Images
    /// Without light, for Reduce Transparency and Increase Contrast. The second one also draws lines around the panels.
    let plain: Bool, strong: Bool

    var body: some View {
        let frame = look.frame, places = Places(look), lit = look == .shell || look == .glow
        // Read here, as a Canvas doesn't notice when Increase Contrast changes them.
        let panel = Color.panel, rail = Color.rail, handle = Color.ink, backdrop = FirstPhoto.backdrop
        Canvas { context, drawn in
            context.scaleBy(x: drawn.width / Self.size.width, y: drawn.height / Self.size.height)
            func shape(_ place: CGRect, _ radius: CGFloat) -> Path { Path(roundedRect: place, cornerRadius: radius, style: .continuous) }
            func lip(_ place: CGRect, _ radius: CGFloat, _ opacity: Double) {
                context.stroke(shape(place.insetBy(dx: 0.5, dy: 0.5), max(0, radius - 0.5)), with: .color(.white.opacity(opacity)))
            }
            let window = CGRect(origin: .zero, size: Self.size), corner = lit ? 0 : frame.radius
            context.fill(Path(window), with: .color(frame.background))
            if !plain, let light = images.lights[look] { context.draw(Image(decorative: light, scale: 1), in: window) }
            for (place, radius) in [(places.bar, 0), (places.side, corner), (places.strip, corner)] where !lit || strong {
                context.fill(shape(place, radius), with: .color(panel))
                if strong, look != .dark { lip(place, radius, 1) }
            }
            context.fill(shape(places.stage, frame.radius), with: .color(backdrop))
            if look == .shell { lip(places.stage, frame.radius, strong ? 1 : 0.25) }
            for (row, at) in [18.0, 12, 26, 16, 22].enumerated() {
                let y = places.side.minY + 12 + CGFloat(row) * 13
                context.fill(Path(CGRect(x: places.side.minX + 8, y: y, width: places.side.width - 16, height: 2)), with: .color(rail))
                context.fill(Path(CGRect(x: places.side.minX + at, y: y - 3, width: 5, height: 8)), with: .color(handle))
            }
            guard let photo = images.photo else { return }
            let picture = Image(decorative: photo, scale: 1), ratio = CGFloat(photo.width) / CGFloat(photo.height)
            let room = places.stage.insetBy(dx: frame.photoInset.width, dy: frame.photoInset.height)
            let width = min(room.width, room.height * ratio), height = width / ratio
            context.draw(picture, in: CGRect(x: room.midX - width / 2, y: room.midY - height / 2, width: width, height: height))
            for i in 0..<3 { context.draw(picture, in: CGRect(x: places.strip.minX + 8 + CGFloat(i) * 25, y: places.strip.minY + 4, width: 21, height: 14)) }
        }
        .clipShape(RoundedRectangle(cornerRadius: Style.radius))
        .overlay { RoundedRectangle(cornerRadius: Style.radius + 1).stroke(Color.rule).padding(-0.5) }
        .accessibilityHidden(true)
    }
}

/// Without a project the whole window takes photos, a folder, a card or a project.
struct FirstDrop: ViewModifier {
    let projects: Projects

    func body(content: Content) -> some View {
        if projects.library == nil && projects.list.records.isEmpty {
            content.dropDestination(for: URL.self) { urls, _ in
                guard !projects.busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                if urls.count == 1, urls[0].pathExtension.lowercased() == "flowstate" {
                    if projects.firstOpen { ChosenAppearance.settle() }
                    projects.open(urls[0])
                } else { projects.choose(create: true, importing: urls) }
                return true
            } isTargeted: { projects.dropping = $0 }
        } else { content }
    }
}

extension Projects {
    static var projectFolder: URL {
        let base = ProcessInfo.processInfo.environment["FLOWSTATE_HOME"] == nil ? FileManager.default.homeDirectoryForCurrentUser : home
        let pictures = base.appending(path: "Pictures", directoryHint: .isDirectory)
        let folder = pictures.appending(path: "flowstate", directoryHint: .isDirectory)
        // Don't follow a link into a folder that needs permission.
        for url in [pictures, folder] {
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR { return base }
        }
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { return base }
        return FileManager.default.isWritableFile(atPath: folder.path) ? folder : base
    }

    static func suggestion(_ urls: [URL]) -> String {
        if let first = urls.first {
            let folder = first.hasDirectoryPath ? first : first.deletingLastPathComponent()
            let name = folder.lastPathComponent
            if !name.isEmpty, !name.hasPrefix("."), name != "/", name != "DCIM",
               urls.allSatisfy({ $0 == folder || $0.deletingLastPathComponent() == folder }) { return name }
        }
        return Date.now.formatted(.dateTime.month(.wide).year())
    }
}
