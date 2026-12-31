import AppKit
import Grain
import GrainZig
import SwiftUI

/// The whole look in one place. The photo leads and every tool stays readable but second to it,
/// so nothing here is white or close to it. Every grey has equal red, green and blue, since
/// photographers judge colour beside it. Colour appears only where it carries information:
/// colour sliders and wheels, histogram, curve channels, clipping, and rejected, changed or
/// missing photos.
///
/// One state looks the same everywhere:
///   edited     light value and handle, a fill from the default, and the handle has left its mark
///   selected   a lighter grey behind the row, key or photo
///   current    the lightest mount, only for the photo being worked on
///   chosen     words turn light, keys also get the lighter grey behind them
///   focused    a light ring with a dark gap around the control
///   hover      one step lighter behind, larger for a handle, never the light of an edit
enum Style {
    static let small: CGFloat = 11, body: CGFloat = 12, heading: CGFloat = 13, title: CGFloat = 16
    // A smaller shape inside a curve shares its centre, down to the control radius.
    static let windowRadius: CGFloat = 22
    static let plateRadius = windowRadius - margin
    static let radius = plateRadius - 5
    static func inside(_ outer: CGFloat, by gap: CGFloat) -> CGFloat { max(radius, outer - gap) }
    // One grid for both side panels. Text, numbers and buttons keep `edge` from both sides, a row
    // under a heading starts `indent` further in, and a highlight reaches `bleed` past the text.
    static let edge: CGFloat = 10, indent: CGFloat = 14, bleed: CGFloat = 6
    /// Around everything in a dialogue.
    static let margin: CGFloat = 14
    static let headerHeight: CGFloat = 28, row: CGFloat = 22, groupGap: CGFloat = 8
    /// One line runs down the right column. Names end at it. Headings, tracks and values start from it.
    static let axis = CGFloat(SliderScale.row.label_width + SliderScale.row.gap)
    /// View > Background Colour until the user picks one.
    static let canvasShade = Int(sg_canvas_shade(-1))
}

// SF stylistic sets 1 and 2 straighten 6 and 9 and open 4. Set 6
// distinguishes I, l and 0 in file names and equipment identifiers.
extension Font {
    static func figures(_ size: CGFloat, weight: NSFont.Weight = .regular) -> Font { Font(NSFont.figures(size, weight: weight)) }

    static func fileName(_ size: CGFloat, weight: NSFont.Weight = .regular) -> Font {
        Font(NSFont.fileName(size, weight: weight))
    }
}

extension NSFont {
    static func fileName(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        lettering(.systemFont(ofSize: size, weight: weight), [kStylisticAltSixOnSelector])
    }

    static func figures(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        lettering(.monospacedDigitSystemFont(ofSize: size, weight: weight),
                  [kStylisticAltOneOnSelector, kStylisticAltTwoOnSelector])
    }

    fileprivate static func lettering(_ base: NSFont, _ selectors: [Int]) -> NSFont {
        let features = selectors.map {
            [NSFontDescriptor.FeatureKey.typeIdentifier: kStylisticAlternativesType, .selectorIdentifier: $0]
        }
        let descriptor = base.fontDescriptor.addingAttributes([.featureSettings: features])
        return NSFont(descriptor: descriptor, size: base.pointSize) ?? base
    }
}

/// Follows Increase Contrast in System Settings while the app runs.
@MainActor @Observable final class Contrast {
    static let shared = Contrast()
    var increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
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
    static var controlPressed: Color { grey(30, 30) }   // While pressed. Also a button that cannot be used now.
    static var selected: Color { grey(50, 72) }         // Selected row, chosen symbol, selected photo.
    static var mount: Color { grey(78, 100) }           // Current photo.
    // Lines.
    static var rule: Color { grey(40, 110) }            // Edge of a scrolling area, or a real change of subject.
    static var controlEdge: Color { grey(99, 160) }     // Outline of a field or checkbox.
    static var rail: Color { grey(100, 130) }           // Slider track.
    static var railHover: Color { grey(116, 160) }
    // Text, symbols and handles.
    static var disabledInk: Color { grey(84, 120) }     // Cannot be used now.
    static var quietInk: Color { grey(140, 190) }       // Labels, captions and default values.
    static var restInk: Color { grey(160, 210) }        // Can be used, but is untouched or not chosen.
    static var ink: Color { grey(188, 230) }            // Headings and facts about the photo.
    static var active: Color { grey(208, 245) }         // Edited or chosen. The lightest grey, only for thin shapes.
    static var activeFill: Color { grey(184, 225) }     // The same for areas, which glare sooner than text.

    // Meaning. Each one comes with its own symbol or word, never colour alone.
    static var warning: Color {
        Contrast.shared.increased ? Color(red: 0.84, green: 0.70, blue: 0.39) : Color(red: 0.80, green: 0.64, blue: 0.27)
    }
    // A flag on a photo. Whichever stands out more, or red for a rejected photo.
    static let flagLight = Color(white: 245 / 255), flagDark = Color(white: 16 / 255)
    static let danger = Color(red: 0.86, green: 0.43, blue: 0.39)
    /// The same red on a button, which is lighter than the panel.
    static var mountedDanger: Color {
        Contrast.shared.increased ? Color(red: 1, green: 0.67, blue: 0.63) : Color(red: 0.90, green: 0.51, blue: 0.47)
    }
}

// MARK: Shared pieces

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.rule).frame(height: 1) }
}

/// A sentence whose numbers carry the weight, such as 4 photos exported. It stays one text, so VoiceOver reads it as before.
struct Figures: View {
    private var words: AttributedString

    /// `quiet` numbers keep the colour of the words, for a place beside a photo.
    init(_ sentence: String, heavy numbers: [Range<String.Index>], size: CGFloat = Style.body, quiet: Bool = false) {
        words = AttributedString(sentence)
        for number in numbers {
            guard let place = Range(number, in: words) else { continue }
            words[place].font = .figures(size, weight: .semibold)
            if !quiet { words[place].foregroundColor = .active }
        }
    }

    /// Starts with its number, such as 43% keepers.
    init(_ phrase: String, size: CGFloat = Style.body) {
        self.init(phrase, heavy: [phrase.startIndex..<(phrase.firstIndex(of: " ") ?? phrase.endIndex)], size: size)
    }

    var body: some View { Text(words) }
}

/// One photo, or a share of many when stretched into a bar. The number beside it says the same, so VoiceOver skips it.
struct PhotoCell: View {
    /// Picked or exported, left out, failed, or the outline around all photos.
    enum Kind { case filled, quiet, failed, outline }
    let kind: Kind

    var body: some View {
        switch kind {
        case .filled: Rectangle().fill(Color.activeFill)
        case .quiet: Rectangle().fill(Color.quietInk)
        case .failed: Rectangle().fill(Color.warning)
        case .outline: Rectangle().strokeBorder(Color.quietInk)
        }
    }
}

/// Words and symbols over a photograph sit on a flat plate instead of a shadow.
private struct PhotoPlate: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let inset: CGFloat
    let fill: Color?
    func body(content: Content) -> some View {
        content.padding(inset).background(fill ?? Color.black.opacity(opaque ? 1 : 0.76))
    }
}

extension View {
    func photoPlate(_ inset: CGFloat = 4, fill: Color? = nil) -> some View { modifier(PhotoPlate(inset: inset, fill: fill)) }

    /// A neutral recess under a picture or a plot, including the axis labels.
    func photoWell(bleed: CGFloat = 0) -> some View { background(Color.well.padding(-bleed)) }

    func chip(_ fill: Color) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: Style.radius))
    }

    /// Light ring, dark gap. Nothing else in the app looks like this.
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
    @Environment(\.workspaceAppearance) private var appearance
    let look: ControlLook
    var primary = false
    var primaryFill: Color = .activeFill
    var height: CGFloat = 24
    @ViewBuilder let label: Label

    var body: some View {
        // The box stays when the button cannot be used, so a pair keeps its balance.
        let fill: Color = if !look.enabled { .controlPressed }
            else if primary { look.pressed ? .quietInk : look.hovering ? .active : primaryFill }
            else if look.pressed { .controlPressed }
            else if appearance == .shell { look.hovering || look.active ? .mount : .selected }
            else { look.hovering ? .controlHover : look.active ? .selected : .control }
        label
            .foregroundStyle(!look.enabled ? Color.disabledInk : primary ? .well : look.active ? .active : .ink)
            .frame(height: height).chip(fill)
            .focusRing(look.focused && look.enabled)
            .contentShape(Rectangle())
    }
}

/// Symbols and short words in the toolbar and panels. A chosen word turns light.
/// Symbols and adjoining choices get a lighter key as well.
struct ToolLook<Label: View>: View {
    @Environment(\.workspaceAppearance) private var appearance
    let look: ControlLook
    var word = false
    var width: CGFloat? = 28
    var height: CGFloat = 24
    @ViewBuilder let label: Label

    var body: some View {
        label
            .foregroundStyle(!look.enabled ? Color.disabledInk : look.active ? .active : look.hovering ? .ink : .restInk)
            .frame(width: width, height: height)
            .chip(!look.enabled ? .clear : look.pressed ? .controlPressed : look.active && !word ? appearance.selectedKey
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
    /// Room around a small key that also takes the click.
    var reach: CGFloat = 0
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @ViewState private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        ToolLook(look: ControlLook(hovering: hovering, pressed: configuration.isPressed, focused: focused, enabled: enabled, active: active),
                 word: word, width: width, height: height) { configuration.label }
            .padding(reach).contentShape(Rectangle())
            .onHover { hovering = $0 }
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// No look of its own, only focus and disabled states. For rows and values that draw themselves.
struct BareButtonStyle: ButtonStyle {
    /// Rows in a list that takes the keys itself have no focus of their own, but they'd inherit the list's ring.
    var ring = true
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.ink : .disabledInk)
            .opacity(configuration.isPressed ? 0.95 : 1)
            .contentShape(Rectangle()).focusRing(ring && focused && enabled)
    }
}

/// Word tabs inside a panel, such as Hue, Saturation, Luminance and All.
struct TabRow<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    var keyed = false
    let title: (T) -> String

    var body: some View {
        // Two words start from the shared line. More need the full width.
        let short = items.count < 3
        HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                if item != items.first, !short { Spacer(minLength: 0) }
                Button { selection = item } label: { Text(title(item)).fixedSize().padding(.horizontal, 6) }
                    .buttonStyle(ToolButtonStyle(active: selection == item, word: !keyed, width: nil, height: 22))
            }
            if short { Spacer(minLength: 0) }
        }.padding(.leading, short ? Style.axis - 6 : -6).padding(.trailing, -6)
    }
}

/// Says why there is nothing here and what to do next.
struct EmptyMessage<Actions: View>: View {
    let title: String
    var detail = ""
    /// The title starts with a number.
    var counted = false
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if counted { Figures(title, size: 40).font(.system(size: Style.heading)) }
                else { Text(title).font(.system(size: Style.title, weight: .medium)) }
            }.foregroundStyle(Color.ink).lineLimit(1).truncationMode(.middle).help(title)
            if !detail.isEmpty { Text(detail).font(.system(size: Style.body)).captionInk().multilineTextAlignment(.center) }
            HStack(spacing: 6) { actions }.buttonStyle(StudioButtonStyle()).padding(.top, 10)
        }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
