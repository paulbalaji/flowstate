import AppKit
import Grain
import SwiftUI

enum Style {
    // Ten is only for captions under thumbnails.
    static let caption: CGFloat = 10, small: CGFloat = 11, body: CGFloat = 12, heading: CGFloat = 13, title: CGFloat = 16
    /// Things to press have soft corners. Photographs, plots and panels stay square, like prints.
    static let radius: CGFloat = 3
    // One grid for both side panels. Text, numbers and buttons keep `edge` from both sides, a row
    // under a heading starts `indent` further in, and a highlight reaches `bleed` past the text.
    static let edge: CGFloat = 10, indent: CGFloat = 14, bleed: CGFloat = 6
    /// Around everything in a dialogue.
    static let margin: CGFloat = 14
    static let headerHeight: CGFloat = 28, row: CGFloat = 22, groupGap: CGFloat = 8
    /// One line runs down the right column. Names end at it. Headings, tracks and values start from it.
    static let axis = CGFloat(SliderScale.row.label_width + SliderScale.row.gap)
}

// SF stylistic sets 1 and 2 straighten 6 and 9 and open 4. Set 6
// distinguishes I, l and 0 in file names and equipment identifiers.
extension Font {
    static func figures(_ size: CGFloat) -> Font { Font(NSFont.figures(size)) }

    static func fileName(_ size: CGFloat, weight: NSFont.Weight = .regular) -> Font {
        Font(NSFont.lettering(.systemFont(ofSize: size, weight: weight), [kStylisticAltSixOnSelector]))
    }
}

extension NSFont {
    static func figures(_ size: CGFloat) -> NSFont {
        lettering(.monospacedDigitSystemFont(ofSize: size, weight: .regular),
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

    static var control: Color { grey(38, 46) }          // Something to press, at rest.
    static var rule: Color { grey(40, 110) }            // Edge of a scrolling area, or a real change of subject.
    static var quietInk: Color { grey(140, 190) }       // Labels, captions and default values.
    static var ink: Color { grey(188, 230) }            // Headings and facts about the photo.
    static var active: Color { grey(208, 245) }         // Edited or chosen. The lightest grey, only for thin shapes.
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.rule).frame(height: 1) }
}
