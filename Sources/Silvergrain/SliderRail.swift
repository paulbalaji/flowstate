import SwiftUI

/// Drawing only, shared by the live slider and its check.
///
/// An untouched slider is a small dim handle on its track: the handle is the
/// default, so nothing marks it twice. Once moved, the handle turns white and
/// grows, the track fills from the default, and a mark under the track shows
/// where the default was. The mark sits below the handle, so even the smallest
/// change cannot cover it.
struct SliderRail: View {
    let position: Double
    let neutral: Double
    let edited: Bool
    var colors = [Color]()
    /// A size control has no default to return to.
    var bright = false
    var look = ControlLook()

    var body: some View {
        let rail = !look.enabled ? Color.control : look.hovering || look.pressed ? Color.disabledInk : .rail
        let rest = look.hovering || look.pressed ? Color.ink : .quietInk
        let off = Color.rail, well = Color.panel, mark = Color.labelInk
        Canvas { context, size in
            let middle = (size.height / 2).rounded()
            let x = (position * 2).rounded() / 2
            let origin = neutral <= 6 ? 0 : neutral >= size.width - 6 ? size.width : (neutral * 2).rounded() / 2
            let live = edited && look.enabled
            let track = Path(CGRect(x: 0, y: middle - 1, width: size.width, height: 2))

            if colors.isEmpty {
                context.fill(track, with: .color(rail))
                if live {
                    context.fill(Path(CGRect(x: min(origin, x), y: middle - 1.5, width: abs(x - origin), height: 3)), with: .color(.active))
                }
            } else {
                context.opacity = look.enabled ? 1 : 0.35
                context.fill(track, with: .linearGradient(Gradient(colors: colors), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                context.opacity = 1
            }
            // At either end the end itself is the default.
            if live, neutral > 6, neutral < size.width - 6 {
                context.fill(Path(CGRect(x: origin - 0.5, y: middle + 6, width: 1, height: 2.5)), with: .color(mark))
            }

            let radius = (edited || bright ? 5 : 4) + (look.pressed ? 0.5 : 0)
            func handle(_ grow: Double) -> Path {
                Path(ellipseIn: CGRect(x: x - radius - grow, y: middle - radius - grow, width: 2 * (radius + grow), height: 2 * (radius + grow)))
            }
            // A gap keeps the handle clear of a coloured track. A filled one joins it.
            if !live || !colors.isEmpty { context.fill(handle(1.5), with: .color(well)) }
            if look.focused, look.enabled {
                context.fill(handle(3.5), with: .color(.active))
                context.fill(handle(2), with: .color(well))
            }
            context.fill(handle(0), with: .color(!look.enabled ? off : edited || bright ? .active : rest))
        }
    }
}
