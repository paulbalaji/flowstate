import AppKit
import SwiftUI

/// Every visual value in the app. Greys are equal red, green and blue, since
/// photographers judge colour beside them. Views name a role, never a number.
struct Style: Sendable {
    // Surfaces, from the frame around the workspace to the controls.
    let window, panel, sheet, field, control, hover, pressed, selected: Color
    // Lines. A rule separates groups, an edge bounds a control.
    let rule, edge: Color
    // Text. Labels and quiet values keep at least 4.5 to 1 on every surface.
    let ink, label, quiet, disabled: Color
    // Meaning only: edited, active, focused or selected.
    let accent, onAccent: Color
    let warning = Color(red: 0.93, green: 0.74, blue: 0.30)
    let danger = Color(red: 1.0, green: 0.48, blue: 0.44)

    // Slider parts.
    let rail, railHover, handle, handleRest, neutralMark: Color
    let railHeight: CGFloat
    let cap: Cap

    // Shape and space, in points.
    let radius, sheetRadius, sheetGap: CGFloat
    let headerHeight: CGFloat
    let cellRadius: CGFloat

    let sections: Sections
    let tabs: Tabs
    /// Default for View > Background Colour, where the user has not chosen one.
    let canvasShade: Int
    let name: String

    enum Cap: Sendable { case grain, pointer, fader }
    enum Sections: Sendable { case open, strips, sheets }
    enum Tabs: Sendable { case underline, fill, segment }

    // Five sizes for text. Ten is only for captions under thumbnails.
    static let caption: CGFloat = 10, small: CGFloat = 11, body: CGFloat = 12, heading: CGFloat = 13, title: CGFloat = 16

    // Prototype switch. Remove it with the two unused sets once one is chosen.
    static let current: Style = switch ProcessInfo.processInfo.environment["SILVERGRAIN_STYLE"] {
    case "B": .silver
    case "C": .studio
    default: .darkroom
    }

    static let darkroom = Style(
        window: grey(10), panel: grey(22), sheet: grey(22), field: grey(12), control: grey(38), hover: grey(48),
        pressed: grey(30), selected: grey(50), rule: grey(40, 90), edge: grey(56, 120),
        ink: grey(236), label: grey(176, 215), quiet: grey(146, 200), disabled: grey(92, 130),
        accent: Color(red: 0.93, green: 0.42, blue: 0.24), onAccent: .black,
        rail: grey(66, 110), railHover: grey(88, 130), handle: grey(236), handleRest: grey(142, 200), neutralMark: grey(104, 150),
        railHeight: 2, cap: .grain, radius: 3, sheetRadius: 0, sheetGap: 0, headerHeight: 28, cellRadius: 0,
        sections: .open, tabs: .underline, canvasShade: 4, name: "Darkroom")

    static let silver = Style(
        window: grey(20), panel: grey(36), sheet: grey(44), field: grey(26), control: grey(64), hover: grey(76),
        pressed: grey(52), selected: grey(82), rule: grey(28, 110), edge: grey(20, 130),
        ink: grey(242), label: grey(190, 222), quiet: grey(164, 208), disabled: grey(112, 146),
        accent: grey(222, 255), onAccent: grey(20),
        rail: grey(92, 130), railHover: grey(112, 150), handle: grey(232), handleRest: grey(146, 206), neutralMark: grey(128, 170),
        railHeight: 2, cap: .pointer, radius: 2, sheetRadius: 0, sheetGap: 0, headerHeight: 27, cellRadius: 0,
        sections: .strips, tabs: .fill, canvasShade: 3, name: "Silver")

    static let studio = Style(
        window: grey(30), panel: grey(30), sheet: grey(50), field: grey(34), control: grey(72), hover: grey(84),
        pressed: grey(60), selected: grey(78), rule: grey(66, 120), edge: grey(84, 140),
        ink: grey(244), label: grey(196, 226), quiet: grey(170, 212), disabled: grey(118, 152),
        accent: Color(red: 0.51, green: 0.71, blue: 0.82), onAccent: grey(16),
        rail: grey(90, 130), railHover: grey(110, 150), handle: grey(240), handleRest: grey(156, 210), neutralMark: grey(130, 170),
        railHeight: 3, cap: .fader, radius: 5, sheetRadius: 6, sheetGap: 6, headerHeight: 28, cellRadius: 4,
        sections: .sheets, tabs: .segment, canvasShade: 3, name: "Studio")

    /// The second value replaces the first when Increase Contrast is on.
    private static func grey(_ level: Double, _ increased: Double? = nil) -> Color {
        guard let increased else { return Color(white: level / 255) }
        return Color(nsColor: NSColor(name: nil) { appearance in
            let strong = appearance.bestMatch(from: [.darkAqua, .accessibilityHighContrastDarkAqua]) == .accessibilityHighContrastDarkAqua
            return NSColor(srgbRed: (strong ? increased : level) / 255, green: (strong ? increased : level) / 255,
                           blue: (strong ? increased : level) / 255, alpha: 1)
        })
    }
}

extension Color {
    private static var style: Style { .current }
    static var windowSurface: Color { style.window }
    static var panel: Color { style.panel }
    static var sheet: Color { style.sheet }
    static var field: Color { style.field }
    static var control: Color { style.control }
    static var controlHover: Color { style.hover }
    static var controlPressed: Color { style.pressed }
    static var selected: Color { style.selected }
    static var rule: Color { style.rule }
    static var controlEdge: Color { style.edge }
    static var ink: Color { style.ink }
    static var labelInk: Color { style.label }
    static var quietInk: Color { style.quiet }
    static var disabledInk: Color { style.disabled }
    static var handleRest: Color { style.handleRest }
    static var signal: Color { style.accent }
    static var warning: Color { style.warning }
    static var danger: Color { style.danger }
    static let stage = Color(white: 0.074)
    /// Notices and values that differ from the original.
    static var selectionInk: Color { style.ink }
}

// MARK: Shared pieces

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.rule).frame(height: 1) }
}

struct VerticalHairline: View {
    var height: CGFloat = 14
    var body: some View { Rectangle().fill(Color.controlEdge).frame(width: 1, height: height) }
}

/// Words and symbols over a photograph sit on a flat plate instead of a shadow.
private struct PhotoPlate: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let inset: CGFloat
    func body(content: Content) -> some View {
        content.padding(inset)
            .background(Color.black.opacity(opaque ? 1 : 0.72), in: RoundedRectangle(cornerRadius: Style.current.radius))
    }
}

extension View {
    func photoPlate(_ inset: CGFloat = 4) -> some View { modifier(PhotoPlate(inset: inset)) }

    /// A selected or hovered row, tab or tool.
    func chip(_ fill: Color) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: Style.current.radius))
    }

    func controlOutline(_ color: Color = .controlEdge, width: CGFloat = 1) -> some View {
        overlay(RoundedRectangle(cornerRadius: Style.current.radius).strokeBorder(color, lineWidth: width).allowsHitTesting(false))
    }
}

/// How each piece looks in one state, shared by the live controls and the state sheet.
struct ControlLook: Equatable {
    var hovering = false, pressed = false, focused = false, enabled = true, active = false
}

/// Push buttons. One button in a dialogue may be primary.
struct FlatButtonBody<Label: View>: View {
    let look: ControlLook
    var primary = false
    var height: CGFloat = 24
    @ViewBuilder let label: Label

    var body: some View {
        let style = Style.current
        let fill: Color = !look.enabled ? .clear
            : primary ? (look.pressed ? style.label : look.hovering ? .white : style.ink)
            : look.pressed ? style.pressed : look.hovering ? style.hover : look.active ? style.selected : style.control
        label
            .foregroundStyle(!look.enabled ? style.disabled : primary ? style.window : style.ink)
            .frame(height: height).chip(fill)
            .controlOutline(!look.enabled ? style.rule : look.active && !primary ? style.accent : .clear)
            .overlay {
                if look.focused, look.enabled {
                    // Outside the button, so a pale button in the silver set shows its focus too.
                    RoundedRectangle(cornerRadius: style.radius + 3).strokeBorder(style.accent, lineWidth: 2).padding(-4)
                }
            }
            .contentShape(Rectangle())
    }
}

/// Icons and short words in the toolbar, tool strip and panels.
struct ToolLook<Label: View>: View {
    let look: ControlLook
    var width: CGFloat? = 28
    var height: CGFloat = 24
    @ViewBuilder let label: Label

    var body: some View {
        let style = Style.current
        label
            .foregroundStyle(!look.enabled ? style.disabled : look.active || look.hovering ? style.ink : style.label)
            .frame(width: width, height: height)
            .chip(look.pressed ? style.pressed : look.active && style.tabs != .underline ? style.selected
                  : look.hovering && look.enabled ? style.hover.opacity(0.6) : .clear)
            .overlay(alignment: .bottom) {
                if look.active, style.tabs == .underline {
                    Rectangle().fill(style.accent).frame(height: 2).padding(.horizontal, 5)
                }
            }
            .controlOutline(look.focused ? style.accent : .clear, width: 2)
            .contentShape(Rectangle())
    }
}

struct ToolButtonStyle: ButtonStyle {
    var active = false
    var width: CGFloat? = 28
    var height: CGFloat = 24
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        ToolLook(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, enabled: enabled, active: active),
                 width: width, height: height) { configuration.label }
            .onHover { hovering = $0 }
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Word tabs inside a panel, such as Hue, Saturation, Luminance and All.
struct TabRow<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    let title: (T) -> String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                if item != items.first { Spacer(minLength: 0) }
                Button { selection = item } label: { Text(title(item)).fixedSize().padding(.horizontal, 6) }
                    .buttonStyle(ToolButtonStyle(active: selection == item, width: nil, height: 22))
            }
        }
        .padding(Style.current.tabs == .segment ? 2 : 0)
        .chip(Style.current.tabs == .segment ? .field : .clear)
    }
}

/// A group in the left column. Sheets float, the other styles use one rule.
struct SidebarSection<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let style = Style.current
        VStack(alignment: .leading, spacing: 3) { content }
            .padding(.vertical, style.sections == .sheets ? 8 : 10).padding(.horizontal, style.sections == .sheets ? 8 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style.sections == .sheets ? style.sheet : .clear, in: RoundedRectangle(cornerRadius: style.sheetRadius))
            .overlay(alignment: .bottom) { if style.sections != .sheets { Hairline() } }
            .padding(.horizontal, style.sections == .sheets ? 6 : 0)
    }
}
