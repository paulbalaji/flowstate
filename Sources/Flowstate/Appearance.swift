import SwiftUI

enum WorkspaceAppearance: String, CaseIterable {
    case dark = "Dark", islands = "Islands"

    struct Frame {
        let edge, gap, radius: CGFloat
        let photoInset: CGSize
        let surface, outline: Double
        /// Space between adjacent panels. Dark keeps its single hairline.
        let divider: CGFloat
        let background: Color
    }

    @MainActor var frame: Frame {
        switch self {
        case .dark: Frame(edge: 0, gap: 0, radius: 0, photoInset: CGSize(width: 14, height: 14),
                          surface: 1, outline: 0, divider: 1, background: .well)
        case .islands: Frame(edge: 6, gap: 6, radius: 13, photoInset: CGSize(width: 14, height: 8),
                             surface: 0.94, outline: 0.16, divider: 6, background: Color(white: 0.18))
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
            .modifier(PanelSurface(appearance: choice, dark: .clear))
            .padding(choice.frame.edge)
            .preferredColorScheme(.dark)
    }
}

struct PanelSurface: ViewModifier {
    let appearance: WorkspaceAppearance
    var overPhoto = false
    var dark: Color = .panel
    var neutral = false
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let frame = appearance.frame
        let shape = RoundedRectangle(cornerRadius: frame.radius, style: .continuous)
        let strong = contrast == .increased
        let opacity = overPhoto && !solid && !strong ? frame.surface : 1
        content
            .background(appearance == .dark || neutral ? dark : Color.panel.opacity(opacity))
            .clipShape(shape)
            .contentShape(shape)
            .overlay {
                if appearance != .dark {
                    shape.strokeBorder(.white.opacity(strong ? 0.6 : frame.outline), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct FloatingSurface: ViewModifier {
    var dialogue = false
    @Environment(\.workspaceAppearance) private var appearance

    func body(content: Content) -> some View {
        content.modifier(PanelSurface(appearance: appearance))
            .overlay {
                if dialogue && appearance == .dark {
                    Rectangle().strokeBorder(Color.controlEdge).allowsHitTesting(false)
                }
            }
    }
}

extension WorkspaceAppearance {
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
