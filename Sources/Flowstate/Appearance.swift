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
        case .shell: Color(white: 28 / 255)
        case .glow: Color(red: 17 / 255, green: 17 / 255, blue: 19 / 255)
        }
    }

    @MainActor var caption: Color { self == .shell ? .restInk : .quietInk }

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
enum PanelSource: PreferenceKey {
    case proof(Photo)
    case zoom(Anchor<CGRect>)

    static var defaultValue: PanelSource? { nil }
    static func reduce(value: inout PanelSource?, nextValue: () -> PanelSource?) {
        if let next = nextValue() { value = next }
    }
}

/// One still for the whole window. Panning moves it without rendering another preview.
struct WorkspaceLight: View {
    let projects: Projects
    let appearance: WorkspaceAppearance
    let source: PanelSource?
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
                let proof: Photo? = if case .proof(let photo) = source { photo }
                    else { lib?.page == .export || lib?.page == .importing ? nil : lib?.active }
                let picture = card.flatMap { selection in
                    selection.current.map { Picture.card($0, selection.listing) }
                } ?? proof.map { Picture.library($0.id) }
                GeometryReader { area in
                    if let light {
                        let rect = if case .zoom(let anchor) = source { area[anchor] }
                            else { CGRect(origin: .zero, size: area.size) }
                        Image(decorative: light, scale: 1).resizable()
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                            .opacity(shell ? 0.16 : 0.35)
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
        let wash = soft.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: neutral ? 0 : 1.2])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": neutral ? 0.4 : 0.55])
        // In linear light, bound Shell to sRGB 28…177 before compositing over 28.
        // In Glow cap the brightest edge, including a single saturated channel.
        let result = neutral
            ? wash.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: log2(0.44)])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0.012, y: 0.012, z: 0.012, w: 0)])
            : wash.applyingFilter("CIColorClamp", parameters: ["inputMaxComponents": CIVector(x: 0.39, y: 0.39, z: 0.39, w: 1)])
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
    var edge: Edge?
    var controlsAt: CGFloat?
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
                else if appearance == .glow, let edge { falloff(edge) }
            }
            .clipShape(shape)
            .contentShape(shape)
            .overlay {
                if appearance != .dark && (strong || neutral && appearance == .shell) {
                    FrameLip(shape: shape)
                }
            }
    }

    /// Reveal the window's still only at the inside edge. The controls further
    /// out sit on the same opaque neutral ground regardless of the photograph.
    private func falloff(_ edge: Edge) -> some View {
        GeometryReader { area in
            let depth: CGFloat = edge == .leading ? 60 : min(controlsAt ?? 32, 32)
            let x = min(1, depth / max(1, area.size.width))
            let y = min(1, depth / max(1, area.size.height))
            let ends: (UnitPoint, UnitPoint) = switch edge {
            case .leading: (.trailing, UnitPoint(x: 1 - x, y: 0.5))
            case .trailing: (.leading, UnitPoint(x: x, y: 0.5))
            case .top: (.bottom, UnitPoint(x: 0.5, y: 1 - y))
            case .bottom: (.top, UnitPoint(x: 0.5, y: y))
            }
            let base = appearance.frame.background
            // The inspector reserves its whole margin. Elsewhere fade faster
            // at first, so even a white sky leaves the first caption legible.
            LinearGradient(stops: [
                .init(color: base.opacity(0), location: 0),
                .init(color: base.opacity(controlsAt == nil ? 0.72 : 0.25), location: 0.25),
                .init(color: base, location: 1)
            ], startPoint: ends.0, endPoint: ends.1)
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
