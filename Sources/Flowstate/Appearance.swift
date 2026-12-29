import CoreImage
import Grain
import SwiftUI

enum WorkspaceAppearance: String, CaseIterable {
    case dark = "Dark", islands = "Islands", shell = "Shell", glow = "Glow"

    struct Frame {
        let edge, gap, radius: CGFloat
        let photoInset: CGSize
        let surface, outline: Double
        /// Space between adjacent panels. Dark keeps its single hairline.
        let divider: CGFloat
        let background: Color
    }

    @MainActor private var backing: Color {
        switch self {
        case .dark: .well
        case .islands: Color(white: 0.18)
        case .shell: Color(white: 0.06)
        case .glow: Color(red: 0.06, green: 0.065, blue: 0.083)
        }
    }

    @MainActor var frame: Frame {
        switch self {
        case .dark: Frame(edge: 0, gap: 0, radius: 0, photoInset: CGSize(width: 14, height: 14),
                          surface: 1, outline: 0, divider: 1, background: backing)
        case .islands, .shell, .glow:
            Frame(edge: 6, gap: 6, radius: self == .shell ? 18 : 13, photoInset: CGSize(width: 14, height: 8),
                  surface: 0.94, outline: 0.16, divider: 6, background: backing)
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

/// One still for the whole window. A pan or slider drag never changes it.
struct WorkspaceLight: View {
    let projects: Projects
    let appearance: WorkspaceAppearance
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var light: CGImage?

    var body: some View {
        appearance.frame.background.overlay {
            if !solid, contrast != .increased, appearance == .shell || appearance == .glow {
                let lib = projects.library
                let shell = appearance == .shell
                let usePhoto = !shell || (lib?.develop == true && lib?.workspace.zoom != 0)
                let id = usePhoto ? lib?.current : nil
                Color.clear.overlay {
                    if let image = light {
                        Image(decorative: image, scale: 1).resizable().interpolation(.low)
                            .opacity(shell ? 0.09 : 0.68)
                    }
                }
                .padding(.horizontal, shell ? 0 : appearance.frame.edge)
                .padding(.bottom, shell ? 0 : appearance.frame.edge)
                .task(id: id) {
                    guard let id else {
                        light = Self.landscape.flatMap { Self.sample($0, neutral: shell) }
                        return
                    }
                    light = nil
                    guard let lib, let photo = lib.active, photo.id == id else { return }
                    let thumbnail: Imaging.Preview?
                    if let cached = lib.viewer.cachedThumbnail(photo) { thumbnail = cached }
                    else { thumbnail = try? await lib.viewer.thumbnail(photo) }
                    if !Task.isCancelled { light = thumbnail.flatMap { Self.sample($0.image, neutral: shell) } }
                }
            }
        }
        .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }

    private static let landscape: CGImage? = {
        guard let url = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64
              ] as CFDictionary) else { return nil }
        return image
    }()

    private static let renderer = CIContext(options: [.cacheIntermediates: false])

    /// Soften the sample once, before SwiftUI stretches it across the window.
    private static func sample(_ image: CGImage, neutral: Bool) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        guard let small = context.makeImage() else { return nil }
        let light = CIImage(cgImage: small).transformed(by: CGAffineTransform(scaleX: 32, y: 32))
        let soft = light.clampedToExtent().applyingGaussianBlur(sigma: 24)
        // Shell sits directly behind Temp and Tint. Keep the change in brightness only.
        let result = neutral ? soft.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]) : soft
        return renderer.createCGImage(result, from: light.extent)
    }
}

struct PanelSurface: ViewModifier {
    let appearance: WorkspaceAppearance
    var overPhoto = false
    var dark: Color = .panel
    var neutral = false
    var edge: Edge?
    var floating = false
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let frame = appearance.frame
        let shell = appearance == .shell && !floating
        let shape = RoundedRectangle(cornerRadius: shell && !neutral ? 0 : frame.radius, style: .continuous)
        let strong = contrast == .increased
        content
            .background {
                if appearance == .dark || neutral { dark }
                else if shell { Color.clear }
                else if appearance == .glow && !strong { frame.background }
                else {
                    Color.panel.opacity(overPhoto && !solid && !strong && appearance == .islands ? frame.surface : 1)
                }
            }
            .clipShape(shape)
            .contentShape(shape)
            .overlay {
                if appearance != .dark && (!shell || neutral) {
                    shape.strokeBorder(.white.opacity(strong || shell ? 0.65 : frame.outline), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if appearance == .glow, let edge {
                    let vertical = edge == .leading || edge == .trailing
                    Color.white.opacity(0.42)
                        .frame(width: vertical ? 2 : nil, height: vertical ? nil : 2)
                        .padding(vertical ? .vertical : .horizontal, frame.radius)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: facing(edge))
                        .allowsHitTesting(false)
                }
            }
    }

    private func facing(_ edge: Edge) -> Alignment {
        switch edge {
        case .leading: .trailing
        case .trailing: .leading
        case .top: .bottom
        case .bottom: .top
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
                if range { Color.white.frame(height: 3).padding(.horizontal, appearance.mountRadius) }
            }
            .contentShape(Rectangle())
    }
}
