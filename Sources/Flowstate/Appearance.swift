import SwiftUI

enum WorkspaceAppearance: String, CaseIterable {
    case dark = "Dark", islands = "Islands"

    struct Frame {
        let edge, gap, radius: CGFloat
        let photoInset: CGSize
        let surface, outline: Double
        let continuousBackground: Bool
    }

    var frame: Frame {
        switch self {
        case .dark: Frame(edge: 0, gap: 0, radius: 0, photoInset: CGSize(width: 14, height: 14),
                          surface: 1, outline: 0, continuousBackground: false)
        case .islands: Frame(edge: 6, gap: 6, radius: 13, photoInset: CGSize(width: 14, height: 8),
                             surface: 0.90, outline: 0.16, continuousBackground: true)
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

struct PanelSurface: ViewModifier {
    let appearance: WorkspaceAppearance
    var overPhoto = false
    var dark: Color = .panel
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let frame = appearance.frame
        let shape = RoundedRectangle(cornerRadius: frame.radius, style: .continuous)
        let strong = contrast == .increased
        let opacity = overPhoto && !solid && !strong ? frame.surface : 1
        content
            .background(appearance == .dark ? dark : Color.panel.opacity(opacity))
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
