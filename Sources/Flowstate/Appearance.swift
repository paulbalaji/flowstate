import CoreImage
import Grain
import SwiftUI

enum WorkspaceAppearance: String, CaseIterable {
    case dark = "Dark", islands = "Islands", shell = "Shell", glow = "Glow"

    struct Frame {
        let edge, gap, radius: CGFloat
        let photoInset: CGSize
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

    @MainActor var sliderLabel: Color {
        if self == .dark { return .restInk }
        if self == .shell && !Contrast.shared.increased { return Color(white: 196 / 255) }
        return .ink
    }

    @MainActor var frame: Frame {
        switch self {
        case .dark: Frame(edge: 0, gap: 0, radius: 0, photoInset: CGSize(width: 14, height: 14),
                          divider: 1, background: backing)
        case .islands:
            Frame(edge: 8, gap: 8, radius: 13, photoInset: CGSize(width: 14, height: 6),
                  divider: 8, background: backing)
        case .shell:
            Frame(edge: 6, gap: 6, radius: 18, photoInset: CGSize(width: 14, height: 8),
                  divider: 6, background: backing)
        case .glow:
            Frame(edge: 0, gap: 0, radius: 14, photoInset: CGSize(width: 14, height: 14),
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
            .modifier(PanelSurface(appearance: choice, dark: .clear, floating: true))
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
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var light: CGImage?

    private enum Picture: Equatable {
        case card(URL, ObjectIdentifier)
        case library(Photo.ID)
    }

    var body: some View {
        appearance.frame.background.overlay {
            if !solid, contrast != .increased, appearance == .shell || appearance == .glow {
                let lib = projects.showsWall ? nil : projects.library
                let shell = appearance == .shell
                let card = lib?.page == .importing ? lib?.importDraft?.selection : nil
                let proof = source.proof ?? (lib?.page == .export || lib?.page == .importing ? nil : lib?.active)
                let picture = card.flatMap { selection in
                    selection.current.map { Picture.card($0, selection.listing) }
                } ?? proof.map { Picture.library($0.id) }
                GeometryReader { area in
                    if let light {
                        let window = CGRect(origin: .zero, size: area.size)
                        let rect = source.zoom.map { area[$0] } ?? window
                        let stage = source.stage.map { area[$0] } ?? window
                        Color.clear.overlay(alignment: .topLeading) {
                            Image(decorative: light, scale: 1).resizable()
                                .frame(width: rect.width, height: rect.height)
                                .offset(x: rect.minX, y: rect.minY)
                                .opacity(shell ? 0.16 : 0.35)
                        }
                        .mask {
                            // One falloff across the whole window, including the corners
                            // where the toolbar and filmstrip meet the side panels.
                            falloff(stage.minX, stage.maxX, window.width, horizontal: true)
                                .mask { falloff(stage.minY, stage.maxY, window.height, horizontal: false) }
                        }
                    } else {
                        LinearGradient(colors: [Color(white: shell ? 0.19 : 0.14), appearance.frame.background],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                }
                .clipped()
                .task(id: picture) {
                    light = nil
                    let image: CGImage?
                    if case .card(let url, _) = picture, let card {
                        image = await card.previews.thumbnail(url, leading: url == card.files.first)
                    } else if let lib, let proof {
                        if let cached = lib.viewer.cachedThumbnail(proof) { image = cached.image }
                        else { image = try? await lib.viewer.thumbnail(proof).image }
                    } else { return }
                    if !Task.isCancelled { light = image.flatMap { Self.sample($0, neutral: shell) } }
                }
            }
        }
        .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }

    private func falloff(_ start: CGFloat, _ end: CGFloat, _ length: CGFloat, horizontal: Bool) -> some View {
        let span = max(length, 1)
        let a = start / span, b = end / span, reach = 150 / span
        return LinearGradient(stops: [
            .init(color: .clear, location: a - reach),
            .init(color: .white.opacity(0.88), location: a - reach / 3),
            .init(color: .white, location: a),
            .init(color: .white, location: b),
            .init(color: .white.opacity(0.88), location: b + reach / 3),
            .init(color: .clear, location: b + reach)
        ], startPoint: horizontal ? .leading : .top, endPoint: horizontal ? .trailing : .bottom)
    }

    private static let renderer = CIContext(options: [.cacheIntermediates: false])

    /// Soften the sample once, before SwiftUI stretches it across the window.
    private static func sample(_ image: CGImage, neutral: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        guard let small = context.makeImage() else { return nil }
        let light = CIImage(cgImage: small).transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        // At a 2640 px window these correspond to 120 px of blur and 24 px.
        let soft = light.clampedToExtent().applyingGaussianBlur(sigma: neutral ? 29 : 6)
        let wash = soft.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: neutral ? 0 : 0.2])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": neutral ? 0.60 : 0.55])
        // Bound the still once in linear light, before any panel sees it.
        // Shell keeps the picture's shadows. Glow stays near neutral even under controls.
        let channel = CIVector(x: 0.053, y: 0.022, z: 0, w: 0)
        let result = neutral
            ? wash.applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0.018, y: 0.018, z: 0.018, w: 0),
                "inputMaxComponents": CIVector(x: 0.25, y: 0.25, z: 0.25, w: 1)])
            : wash.applyingFilter("CIColorPolynomial", parameters: [
                "inputRedCoefficients": channel, "inputGreenCoefficients": channel, "inputBlueCoefficients": channel])
        return renderer.createCGImage(result, from: light.extent)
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
    let appearance: WorkspaceAppearance
    var dark: Color = .panel
    var neutral = false
    var floating = false
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let joined = !floating && !neutral && (appearance == .shell || appearance == .glow)
        let shape = RoundedRectangle(cornerRadius: joined ? 0 : appearance.frame.radius, style: .continuous)
        let strong = contrast == .increased
        content
            .background {
                if appearance == .dark || neutral { dark }
                else if !joined || strong { Color.panel }
                else if solid { appearance.frame.background }
                if neutral && (appearance == .shell || appearance == .glow) {
                    Color.clear.anchorPreference(key: PanelSource.self, value: .bounds) { PanelSource(stage: $0) }
                }
            }
            .clipShape(shape)
            .contentShape(shape)
            .overlay {
                if appearance != .dark && (strong || neutral && appearance == .shell) {
                    FrameLip(shape: shape)
                }
            }
    }
}

struct FloatingSurface: ViewModifier {
    var dialogue = false
    @Environment(\.workspaceAppearance) private var appearance

    func body(content: Content) -> some View {
        content.modifier(PanelSurface(appearance: appearance, floating: true))
            .overlay {
                if dialogue && appearance == .dark {
                    Rectangle().strokeBorder(Color.controlEdge).allowsHitTesting(false)
                }
            }
    }
}

extension WorkspaceAppearance {
    @MainActor var primaryFill: Color { self == .dark ? .activeFill : .white }
    var mountRadius: CGFloat { self == .dark ? 4 : 7 }

    func mount(selected: Bool) -> Color {
        let grey = (selected ? 56.0 : self == .dark ? 21 : 24) / 255
        let blue = self == .dark ? grey : (selected ? 60.0 : 26) / 255
        return Color(red: grey, green: grey, blue: blue)
    }
}

struct PhotoMount: ViewModifier {
    static let underline = Color(white: 187 / 255)
    let current: Bool
    var selected = true
    var range = false
    @Environment(\.workspaceAppearance) private var appearance
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: appearance.mountRadius)
        content
            .background(appearance.mount(selected: selected), in: shape)
            .overlay {
                if current || contrast == .increased {
                    shape.strokeBorder(.white, lineWidth: current ? 3 : 1)
                }
            }
            .overlay(alignment: .bottom) {
                if range { Self.underline.frame(height: 1).padding(.horizontal, appearance.mountRadius) }
            }
            .contentShape(Rectangle())
    }
}
