import AppKit
import Grain
import SwiftUI

/// The whole look in one place. Every grey has equal red, green and blue, since
/// photographers judge colour beside it. Colour appears only where it carries
/// information: colour sliders and wheels, histogram, curve channels, clipping,
/// and rejected, changed or missing photos.
///
/// One state looks the same everywhere:
///   edited     white value and handle, a white fill from the default, a mark under the default
///   selected   a lighter grey behind the row, key or photo
///   current    the lightest mount, only for the photo being worked on
///   chosen     words turn white, symbols also get the lighter grey
///   focused    a white ring with a dark gap around the control
///   hover      one step lighter, never white
enum Style {
    // Ten is only for captions under thumbnails.
    static let caption: CGFloat = 10, small: CGFloat = 11, body: CGFloat = 12, heading: CGFloat = 13, title: CGFloat = 16
    /// Things to press have soft corners. Photographs, plots and panels stay square, like prints.
    static let radius: CGFloat = 3
    static let headerHeight: CGFloat = 28
    /// One line runs down the right column. Names end at it. Headings, tracks and values start from it.
    static let axis = CGFloat(SliderScale.row.label_width + SliderScale.row.gap)
    /// View > Background Colour until the user picks one.
    static let canvasShade = 2
}

/// Follows Increase Contrast in System Settings while the app runs.
@MainActor @Observable final class Contrast {
    static let shared = Contrast()
    private(set) var increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let now = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                if Contrast.shared.increased != now { Contrast.shared.increased = now }
            }
        }
    }
}

/// The second value replaces the first when Increase Contrast is on.
@MainActor extension Color {
    private static func grey(_ level: Double, _ increased: Double) -> Color {
        Color(white: (Contrast.shared.increased ? increased : level) / 255)
    }

    // Surfaces.
    static var well: Color { grey(10, 0) }              // Around the workspace, behind plots and inside fields.
    static var panel: Color { grey(22, 12) }            // Side panels, toolbars and dialogues.
    static var control: Color { grey(38, 46) }          // Something to press, at rest.
    static var controlHover: Color { grey(48, 66) }     // Under the pointer.
    static var controlPressed: Color { grey(30, 30) }   // While pressed.
    static var selected: Color { grey(58, 84) }         // Selected row, chosen symbol, selected photo.
    static var mount: Color { grey(100, 112) }          // Current photo.
    // Lines.
    static var rule: Color { grey(40, 110) }            // Edge of a scrolling area, or a real change of subject.
    static var controlEdge: Color { grey(64, 160) }     // Outline of a field or checkbox.
    static var rail: Color { grey(62, 130) }            // Slider track.
    // Text and handles.
    static var disabledInk: Color { grey(88, 130) }
    static var quietInk: Color { grey(144, 205) }       // Untouched sliders, captions, choices not taken.
    static var labelInk: Color { grey(174, 225) }       // Names beside values.
    static var ink: Color { grey(224, 255) }            // Text.
    static let active = Color.white                     // Edited or chosen.

    // Meaning. Each one comes with its own symbol or word, never colour alone.
    static let warning = Color(red: 0.93, green: 0.74, blue: 0.30)
    static let danger = Color(red: 1.0, green: 0.48, blue: 0.44)
}

// MARK: Shared pieces

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.rule).frame(height: 1) }
}

/// Words and symbols over a photograph sit on a flat plate instead of a shadow.
private struct PhotoPlate: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let inset: CGFloat
    func body(content: Content) -> some View {
        content.padding(inset).background(Color.black.opacity(opaque ? 1 : 0.72))
    }
}

extension View {
    func photoPlate(_ inset: CGFloat = 4) -> some View { modifier(PhotoPlate(inset: inset)) }

    func chip(_ fill: Color) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: Style.radius))
    }

    /// White ring, dark gap. Nothing else in the app looks like this.
    func focusRing(_ shown: Bool) -> some View {
        overlay {
            if shown {
                RoundedRectangle(cornerRadius: Style.radius + 3).strokeBorder(Color.well, lineWidth: 3).padding(-3)
                RoundedRectangle(cornerRadius: Style.radius + 3).strokeBorder(Color.active, lineWidth: 1.5).padding(-3.5)
            }
        }
    }
}

/// How each piece looks in one state, shared by the live controls and their checks.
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
        let fill: Color = !look.enabled ? .clear
            : primary ? (look.pressed ? .labelInk : look.hovering ? .active : .ink)
            : look.pressed ? .controlPressed : look.hovering ? .controlHover : look.active ? .selected : .control
        label
            .foregroundStyle(!look.enabled ? Color.disabledInk : primary ? .well : look.active ? .active : .ink)
            .frame(height: height).chip(fill)
            .focusRing(look.focused && look.enabled)
            .contentShape(Rectangle())
    }
}

/// Symbols and short words in the toolbar and panels. A chosen word turns white.
/// A chosen symbol also gets a lighter key, since its strokes are too thin to carry the change.
struct ToolLook<Label: View>: View {
    let look: ControlLook
    var word = false
    var width: CGFloat? = 28
    var height: CGFloat = 24
    @ViewBuilder let label: Label

    var body: some View {
        label
            .foregroundStyle(!look.enabled ? Color.disabledInk : look.active ? .active : look.hovering ? .ink : word ? .quietInk : .labelInk)
            .frame(width: width, height: height)
            .chip(!look.enabled ? .clear : look.pressed ? .controlPressed : look.active && !word ? .selected
                  : look.hovering ? .control : .clear)
            .focusRing(look.focused && look.enabled)
            .contentShape(Rectangle())
    }
}

struct ToolButtonStyle: ButtonStyle {
    var active = false
    var word = false
    var width: CGFloat? = 28
    var height: CGFloat = 24
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        ToolLook(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, enabled: enabled, active: active),
                 word: word, width: width, height: height) { configuration.label }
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
                    .buttonStyle(ToolButtonStyle(active: selection == item, word: true, width: nil, height: 22))
            }
        }.padding(.horizontal, -6)
    }
}

/// A group in the left column. Space and a heading are enough to separate it.
struct SidebarSection<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 1) { content }
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
