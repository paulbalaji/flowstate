import SwiftUI

/// Drawing only, shared by the live slider and its check.
///
/// Every handle has the same outline and the same gap to the track, so a row of sliders reads as
/// one set. A mark under the track is the default, and an untouched handle points at it. An edit
/// makes the handle lighter and fills the track from the default up to the gap.
struct SliderRail: View {
    let position: Double
    /// Nothing for a size control, which has no default to return to.
    let neutral: Double?
    let edited: Bool
    var colors = [Color]()
    var look = ControlLook()
    @Environment(\.displayScale) private var scale

    /// Room outside the row for the focus ring.
    private static let bleed = 5.0

    /// Edges land on whole pixels at rest and while dragging, so one point stays one sharp line.
    private func snapped(_ x: Double) -> Double {
        scale < 2 ? x.rounded(.down) + 0.5 : (x * scale).rounded() / scale
    }

    /// A flat top with soft corners to take hold of, rounded shoulders, and one sharp point for the value.
    private func handle(_ x: Double, _ middle: Double, half: Double) -> Path {
        let top = middle - 6, corner = 2.5, shoulder = middle - 1.5, foot = middle + 6
        var path = Path()
        path.move(to: CGPoint(x: x - half, y: top + corner))
        path.addQuadCurve(to: CGPoint(x: x - half + corner, y: top), control: CGPoint(x: x - half, y: top))
        path.addLine(to: CGPoint(x: x + half - corner, y: top))
        path.addQuadCurve(to: CGPoint(x: x + half, y: top + corner), control: CGPoint(x: x + half, y: top))
        path.addLine(to: CGPoint(x: x + half, y: shoulder))
        path.addQuadCurve(to: CGPoint(x: x + 0.5, y: foot), control: CGPoint(x: x + half - 0.3, y: middle + 2))
        path.addLine(to: CGPoint(x: x - 0.5, y: foot))
        path.addQuadCurve(to: CGPoint(x: x - half, y: shoulder), control: CGPoint(x: x - half + 0.3, y: middle + 2))
        path.closeSubpath()
        return path
    }

    var body: some View {
        let live = edited && look.enabled, near = (look.hovering || look.pressed) && look.enabled
        let rail = !look.enabled ? Color.control : near ? .railHover : .rail
        let ink = !look.enabled ? Color.disabledInk : live ? .activeFill : .quietInk
        let fill = Color.activeFill, ring = Color.active, ground = Color.panel, mark = look.enabled ? Color.quietInk : .disabledInk
        Canvas { context, bounds in
            context.translateBy(x: Self.bleed, y: Self.bleed)
            let size = CGSize(width: bounds.width - 2 * Self.bleed, height: bounds.height - 2 * Self.bleed)
            let middle = (size.height / 2).rounded(), x = snapped(position)
            let track = Path(CGRect(x: 0, y: middle - 1, width: size.width, height: 2))
            if colors.isEmpty {
                context.fill(track, with: .color(rail))
            } else {
                context.opacity = look.enabled ? 1 : 0.35
                context.fill(track, with: .linearGradient(Gradient(colors: colors), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                context.opacity = 1
            }
            if let neutral {
                let origin = snapped(neutral), thick = scale < 2 ? 2.0 : 1.5
                // Under two visible points would look like dirt beside the handle. Measured from the widest
                // handle, under the pointer and with its focus ring, so the fill never comes and goes with either.
                let widest = (scale < 2 ? 5.5 : 5) + 3.5
                if live, colors.isEmpty, abs(x - origin) >= widest + 2 {
                    context.fill(Path(CGRect(x: min(origin, x) - 0.5, y: middle - thick, width: abs(x - origin) + 1, height: 2 * thick)), with: .color(fill))
                }
                // Clear of the point, so the two never read as one long line.
                context.fill(Path(CGRect(x: origin - 0.5, y: middle + 7, width: 1, height: 2)), with: .color(mark))
            }
            // Under the pointer it grows. Only an edit makes it lighter. The half point at 1x keeps the sides on whole pixels.
            let shape = handle(x, middle, half: (scale < 2 ? 4.5 : 4) + (near ? 1 : 0))
            func outline(_ width: Double, _ colour: Color) {
                context.stroke(shape, with: .color(colour), style: StrokeStyle(lineWidth: 2 * width, lineJoin: .round))
            }
            if look.focused, look.enabled {
                outline(3.5, ring)
                outline(2, ground)
            } else {
                outline(1, ground)
            }
            context.fill(shape, with: .color(ink))
        }
        .padding(-Self.bleed)
    }
}
