import CoreImage
import Grain
import GrainZig
import SwiftUI

enum WorkspaceAppearance: String, CaseIterable {
    case dark = "Dark", islands = "Islands", shell = "Shell", glow = "Glow"

    struct Frame {
        let edge, gap: CGFloat
        let radius: CGFloat
        let photoInset: CGSize
        private static let seam = WorkspaceLayout(size: .zero, leftVisible: true, rightVisible: true).gap
        // The native viewport starts inside the column. The visible stage
        // starts further in by the part of the gap the layout hasn't taken.
        var side: CGFloat { max(0, gap - Self.seam) }
        var zoomInset: CGFloat { photoInset.width - side }
        /// Space between adjacent panels. Dark keeps its single hairline.
        let divider: CGFloat
        let background: Color
    }

    @MainActor private var backing: Color {
        switch self {
        case .dark: .well
        case .islands: Color(white: 64 / 255)
        case .shell: Color(white: 36 / 255)
        case .glow: Color(red: 17 / 255, green: 17 / 255, blue: 19 / 255)
        }
    }

    @MainActor var caption: Color { self == .shell || self == .glow ? .restInk : .quietInk }

    @MainActor var selectedKey: Color { self == .shell ? .mount : .selected }

    @MainActor var sliderLabel: Color {
        if self == .dark { return .restInk }
        if (self == .shell || self == .glow) && !Contrast.shared.increased { return Color(white: 196 / 255) }
        return .ink
    }

    @MainActor var frame: Frame {
        switch self {
        case .dark: Frame(edge: 0, gap: 0, radius: 0, photoInset: CGSize(width: 14, height: 14),
                          divider: 1, background: backing)
        case .islands:
            Frame(edge: 8, gap: 8, radius: Style.inside(Style.windowRadius, by: 8), photoInset: CGSize(width: 14, height: 6),
                  divider: 8, background: backing)
        case .shell:
            Frame(edge: 6, gap: 6, radius: Style.inside(Style.windowRadius, by: 6), photoInset: CGSize(width: 14, height: 8),
                  divider: 6, background: backing)
        case .glow:
            Frame(edge: 0, gap: 0, radius: Style.inside(Style.windowRadius, by: Style.groupGap), photoInset: CGSize(width: 14, height: 14),
                  divider: 0, background: backing)
        }
    }
}

private struct WorkspaceAppearanceKey: EnvironmentKey {
    static let defaultValue = WorkspaceAppearance.dark
}

extension EnvironmentValues {
    var workspaceAppearance: WorkspaceAppearance {
        get { self[WorkspaceAppearanceKey.self] }
        set { self[WorkspaceAppearanceKey.self] = newValue }
    }
}

/// What Settings and View → Appearance say, for everything inside.
struct ChosenAppearance: ViewModifier {
    static let setting = "workspaceAppearance"
    @AppStorage(setting) private var choice = WorkspaceAppearance.dark

    func body(content: Content) -> some View { content.environment(\.workspaceAppearance, choice) }
}

/// Quiet words and symbols on a panel, or `other` in its place. The lighter panels of Shell and Glow need a lighter grey than quietInk,
/// which stays for what lies on a well, a photo or the canvas.
private struct CaptionInk: ViewModifier {
    let other: Color?
    @Environment(\.workspaceAppearance) private var appearance
    func body(content: Content) -> some View { content.foregroundStyle(other ?? appearance.caption) }
}

extension View {
    func captionInk(_ other: Color? = nil) -> some View { modifier(CaptionInk(other: other)) }
}

struct AppearancePicker: View {
    @Binding var choice: WorkspaceAppearance

    var body: some View {
        Picker("Appearance", selection: $choice) {
            ForEach(WorkspaceAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }
}

struct AppearanceSettings: View {
    @Binding var choice: WorkspaceAppearance

    var body: some View {
        AppearancePicker(choice: $choice).pickerStyle(.radioGroup)
            .padding(Style.margin)
            .modifier(PanelSurface(appearance: choice, dark: .clear, kind: .floating))
            .padding(choice.frame.edge)
            .preferredColorScheme(.dark)
    }
}

/// Export can be showing a different proof from Library. At 100% the photo
/// supplies its bounds in window coordinates, including the part outside the canvas.
struct PanelSource: PreferenceKey {
    var stage: Anchor<CGRect>?
    var zoom: Anchor<CGRect>?
    var proof: Photo?

    static var defaultValue: Self { Self() }
    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        value.stage = next.stage ?? value.stage
        value.zoom = next.zoom ?? value.zoom
        value.proof = next.proof ?? value.proof
    }
}

/// One still for the whole window. Panning moves it without rendering another preview.
struct WorkspaceLight: View {
    let projects: Projects
    let appearance: WorkspaceAppearance
    let source: PanelSource
    let still: WorkspaceStill
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var light: (picture: Picture, image: CGImage)?

    private struct Sample: Equatable {
        let picture: Picture?
        let size: CGSize
        let stage: CGRect
    }

    private enum Picture: Equatable {
        case card([URL], ObjectIdentifier)
        case library(Photo.ID)
    }

    var body: some View {
        appearance.frame.background.overlay {
            if !solid, contrast != .increased, appearance == .shell || appearance == .glow {
                let lib = projects.showsWall ? nil : projects.library
                let shell = appearance == .shell
                let card = lib?.page == .importing ? lib?.importDraft?.selection : nil
                let proof = source.proof ?? (lib?.page == .export || lib?.page == .importing ? nil : lib?.active)
                // In Import, Glow mixes the light of the first photos that are selected. No photo is large there.
                let picture = card.flatMap { selection in
                    let photos = shell ? selection.current.map { [$0] } ?? [] : selection.firstSelected(8)
                    return photos.isEmpty ? nil : Picture.card(photos, selection.listing)
                } ?? proof.map { Picture.library($0.id) }
                GeometryReader { area in
                    let window = CGRect(origin: .zero, size: area.size)
                    let stage = shell ? window : source.stage.map { area[$0] } ?? window
                    let sample = Sample(picture: picture, size: area.size, stage: stage)
                    ZStack(alignment: .topLeading) {
                        if let light, light.picture == picture {
                            let rect = source.zoom.map { area[$0] } ?? window
                            Image(decorative: light.image, scale: 1).resizable()
                                .frame(width: rect.width, height: rect.height)
                                .offset(x: rect.minX, y: rect.minY)
                        } else {
                            LinearGradient(colors: [Color(white: shell ? 0.19 : 0.14), appearance.frame.background],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                    }
                    .task(id: sample) {
                        guard !Task.isCancelled else { return }
                        if light?.picture != picture || picture == nil { light = nil; still.sample = nil }
                        guard let picture else { return }
                        let result = await Self.load(size: sample.size, stage: stage, shell: shell) {
                            if case .card(let urls, _) = picture, let card {
                                var images = [CGImage]()
                                for url in urls {
                                    if let image = await card.previews.thumbnail(url, leading: url == card.files.first) { images.append(image) }
                                    try Task.checkCancellation()
                                }
                                return images
                            }
                            guard let lib, let proof else { return [] }
                            if let cached = lib.viewer.cachedThumbnail(proof) { return [cached.image] }
                            return [try await lib.viewer.thumbnail(proof).image]
                        }
                        guard !Task.isCancelled else { return }
                        light = result.map { (picture, $0.panel) }
                        still.sample = result.map { (proof?.id, appearance, $0.edge, $0.floating) }
                    }
                }
                .clipped()
            }
        }
        .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }

    typealias Light = (panel: CGImage, edge: CGImage, floating: CGImage)

    // A failed preview does not change the task's key. Give it one more chance, then leave the gradient.
    static func load(size: CGSize, stage: CGRect, shell: Bool, thumbnails: () async throws -> [CGImage]) async -> Light? {
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return nil }
            if let images = try? await thumbnails(), !images.isEmpty, !Task.isCancelled,
               let light = await sample(images, size: size, stage: stage, shell: shell) { return light }
        }
        return nil
    }

    private nonisolated static let renderer = CIContext(options: [.cacheIntermediates: false])

    /// Pan by moving the finished still. Neither the zoom origin nor the current
    /// adjustment is part of its key.
    @concurrent private static func sample(_ images: [CGImage], size: CGSize, stage: CGRect, shell: Bool) async -> Light? {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard let first = images.first, width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        for (i, image) in images.enumerated() {
            context.setAlpha(1 / CGFloat(i + 1))
            context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        }
        guard let small = context.makeImage() else { return nil }
        let light = CIImage(cgImage: small).transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let soft = light.clampedToExtent().applyingGaussianBlur(sigma: shell ? 29 : 6)
        guard let blurred = renderer.createCGImage(soft, from: light.extent),
              let output = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = output.data else { return nil }
        let still = data.assumingMemoryBound(to: UInt8.self)
        if shell {
            output.interpolationQuality = .high
            output.draw(blurred, in: CGRect(x: 0, y: 0, width: width, height: height))
            sg_shell_light(still, UInt(width * height))
        } else {
            // Each panel is lit by the part of the photo nearest to it, so the photo lies where Fit shows it. Several fill the stage.
            let grid = CGRect(x: 0, y: 0, width: 160, height: 100), room = stage.insetBy(dx: Style.margin, dy: Style.margin)
            let photo = images.count > 1 ? room.size : CGSize(width: first.width, height: first.height)
            let fit = min(room.width / photo.width, room.height / photo.height)
            let shown = CGRect(x: stage.midX, y: size.height - stage.midY, width: 0, height: 0)
                .insetBy(dx: -photo.width * fit / 2, dy: -photo.height * fit / 2)
                .applying(CGAffineTransform(scaleX: grid.width / size.width, y: grid.height / size.height))
            // Its edge runs on outwards before it is placed. Between two cells the edge would be half transparent, and so the panel.
            let cast = CIImage(cgImage: small).clampedToExtent().transformed(by: CGAffineTransform(translationX: shown.minX, y: shown.minY)
                .scaledBy(x: shown.width / CGFloat(small.width), y: shown.height / CGFloat(small.height))).applyingGaussianBlur(sigma: 10.9)
            var picture = [Float](repeating: 0, count: 160 * 100 * 4)
            renderer.render(cast, toBitmap: &picture, rowBytes: 160 * 16, bounds: grid, format: .RGBAf, colorSpace: space)
            sg_glow_light(still, UInt(width), UInt(height), picture, 160, 100,
                          Float(stage.minX), Float(stage.minY), Float(stage.maxX), Float(stage.maxY))
        }
        // The current mount borrows the same soft picture. A scroll only moves it.
        guard let panel = output.makeImage(), let pixels = context.data else { return nil }
        context.setAlpha(1)
        context.draw(blurred, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        sg_photo_rim(pixels.assumingMemoryBound(to: UInt8.self), UInt(context.width * context.height), shell)
        guard let edge = context.makeImage() else { return nil }
        if shell { return (panel, edge, panel) }
        // One continuous gradient, even on the smallest folded panel.
        guard let tint = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        tint.interpolationQuality = .high
        tint.draw(edge, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        guard let floating = tint.makeImage() else { return nil }
        return (panel, edge, floating)
    }
}

struct FrameLip: View {
    let shape: RoundedRectangle
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let strong = contrast == .increased
        shape.strokeBorder(.white.opacity(strong ? 1 : 0.25), lineWidth: strong ? 1 : 1 / scale)
            .allowsHitTesting(false)
    }
}

struct PanelSurface: ViewModifier {
    @Environment(\.workspaceAppearance) private var choice
    var appearance: WorkspaceAppearance? = nil
    var dark: Color = .panel
    enum Kind { case panel, stage, floating, masks, drop, bar }
    var kind: Kind = .panel
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let appearance = appearance ?? choice
        let floating = kind == .floating || kind == .masks || kind == .drop
        let neutral = kind == .stage
        let joined = kind == .panel && (appearance == .shell || appearance == .glow)
        let radius = kind == .masks ? appearance.maskRadius :
            floating ? appearance.floatingRadius : joined || kind == .bar ? 0 : appearance.frame.radius
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let strong = contrast == .increased
        content
            .background {
                if appearance == .dark || neutral { dark }
                else if kind == .drop && appearance == .islands && !strong { Color(white: 36 / 255) }
                else if strong || appearance == .islands { Color.panel }
                else if solid { appearance.frame.background }
                else if floating || kind == .bar { FloatingLight(appearance: appearance) }
                if neutral && (appearance == .shell || appearance == .glow) {
                    Color.clear.anchorPreference(key: PanelSource.self, value: .bounds) { PanelSource(stage: $0) }
                }
            }
            .clipShape(shape)
            .contentShape(shape)
            .overlay {
                if appearance != .dark && (strong || neutral && appearance == .shell || floating && appearance != .islands) {
                    FrameLip(shape: shape)
                } else if appearance == .islands && floating {
                    shape.strokeBorder(.white.opacity(0.22), lineWidth: 1 / scale)
                        .mask(alignment: .top) { Rectangle().frame(height: 1 / scale) }.allowsHitTesting(false)
                } else if appearance == .dark && floating {
                    shape.strokeBorder(Color.controlEdge).allowsHitTesting(false)
                }
            }
    }
}

/// Always opaque over the photo. The window's finished still moves with the panel.
private struct FloatingLight: View {
    let appearance: WorkspaceAppearance
    @Environment(WorkspaceStill.self) private var still: WorkspaceStill?

    var body: some View {
        let shell = appearance == .shell
        (shell ? Color(white: 42 / 255) : appearance.frame.background).overlay {
            if let sample = still?.sample, sample.appearance == appearance {
                let panel = Image(decorative: sample.panel, scale: 1).resizable()
                panel.interpolation(.high).opacity(shell ? 1 : 0.16)
            }
        }
    }
}

extension WorkspaceAppearance {
    @MainActor var primaryFill: Color { self == .dark ? .activeFill : .white }
    var mountRadius: CGFloat { self == .dark ? Style.radius + 1 : Style.plateRadius }
    var thumbnailRadius: CGFloat { self == .dark ? 0 : Style.inside(mountRadius, by: 5) }
    @MainActor var panelGap: CGFloat { self == .dark ? Style.edge : frame.gap == 0 ? Style.groupGap : frame.gap }
    // The stage loses a gap at each side and one below it for the toolbar.
    // Fit is centred within that opening, even for a tall photo.
    @MainActor var maskGap: CGFloat {
        min(panelGap, frame.zoomInset, frame.photoInset.height - frame.gap / 2)
    }
    @MainActor var maskRadius: CGFloat {
        Style.inside(self == .dark ? Style.windowRadius : frame.radius, by: maskGap)
    }
    @MainActor var floatingRadius: CGFloat {
        Style.inside(self == .dark ? Style.windowRadius : frame.radius, by: panelGap)
    }
    @MainActor var rowFill: Color { self == .shell ? Color(white: 0.24) : .selected }
    @MainActor var rule: Color { self == .dark || Contrast.shared.increased ? .controlEdge : .white.opacity(0.22) }

    func mount(selected: Bool) -> Color {
        let grey = (selected ? 56.0 : self == .dark ? 21 : 24) / 255
        let blue = self == .dark ? grey : (selected ? 60.0 : 26) / 255
        return Color(red: grey, green: grey, blue: blue)
    }
}

@MainActor @Observable final class WorkspaceStill {
    var sample: (photo: Photo.ID?, appearance: WorkspaceAppearance, image: CGImage, panel: CGImage)?
}

struct PhotoRim: View {
    let photo: Photo.ID
    var width: CGFloat = 2
    @Environment(WorkspaceStill.self) private var light: WorkspaceStill?
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: appearance.mountRadius)
        ZStack {
            if contrast == .increased {
                shape.strokeBorder(.white, lineWidth: width)
            } else if !solid, let sample = light?.sample, sample.photo == photo, sample.appearance == appearance {
                let colour = Image(decorative: sample.image, scale: 1).resizable()
                if appearance == .glow {
                    colour.mask {
                        shape.strokeBorder(lineWidth: width + 1).opacity(0.12)
                        shape.strokeBorder(lineWidth: width)
                    }
                } else {
                    colour.mask(shape.strokeBorder(lineWidth: width)).opacity(0.94)
                    shape.strokeBorder(.white.opacity(0.90), lineWidth: 0.5)
                }
            } else {
                shape.strokeBorder(Color(white: 0.72), lineWidth: width)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct PhotoMount: ViewModifier {
    static let underline = Color(white: 187 / 255)
    let current: Photo.ID?
    var selected = true
    var range = false
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: appearance.mountRadius)
        content
            .background(appearance.mount(selected: selected), in: shape)
            .overlay {
                if let current { PhotoRim(photo: current) }
                else if contrast == .increased { shape.strokeBorder(.white, lineWidth: 1) }
            }
            .overlay(alignment: .bottom) {
                if range && current == nil { Self.underline.frame(height: 1).padding(.horizontal, appearance.mountRadius) }
            }
            .contentShape(Rectangle())
    }
}
