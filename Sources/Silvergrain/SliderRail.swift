import SwiftUI

/// Drawing only, shared by the live slider and the state sheet. The rail fills
/// from neutral to the handle, so a changed slider reads without its number.
struct SliderRail: View {
    let position: Double
    let neutral: Double
    let edited: Bool
    var colors = [Color]()
    /// A size control has no neutral, so its handle never looks unchanged.
    var bright = false
    var look = ControlLook()

    var body: some View {
        let style = Style.current
        Canvas { context, size in
            let middle = (size.height / 2).rounded()
            let height = colors.isEmpty ? style.railHeight : 3
            let track = Path(roundedRect: CGRect(x: 0, y: middle - height / 2, width: size.width, height: height), cornerRadius: height / 2)
            let x = (position * 2).rounded() / 2
            let origin = neutral <= 6 ? 0 : neutral >= size.width - 6 ? size.width : neutral

            if colors.isEmpty {
                context.fill(track, with: .color(look.enabled ? look.hovering || look.pressed ? style.railHover : style.rail : style.rail.opacity(0.55)))
            } else {
                context.opacity = look.enabled ? 1 : 0.35
                context.fill(track, with: .linearGradient(Gradient(colors: colors), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                context.opacity = 1
            }
            // Cut the rail away around the handle. This needs no outline and works on any surface.
            var cut = context
            cut.blendMode = .destinationOut
            cut.fill(cap(x, middle, grow: 2), with: .color(.black))
            // No stub of rail beyond a handle at either end.
            if x <= 7 { cut.fill(Path(CGRect(x: 0, y: 0, width: x, height: size.height)), with: .color(.black)) }
            if x >= size.width - 7 { cut.fill(Path(CGRect(x: x, y: 0, width: size.width - x, height: size.height)), with: .color(.black)) }
            // The change reaches the handle and the mark stays visible beside it, so small edits show too.
            if edited, look.enabled, colors.isEmpty {
                let change = CGRect(x: min(origin, x), y: middle - height / 2, width: abs(x - origin), height: height)
                context.fill(Path(change), with: .color(style.accent))
            }
            if neutral > 6, neutral < size.width - 6 {
                let mark = CGRect(x: (neutral * 2).rounded() / 2 - 0.5, y: middle - 4, width: 1, height: 8)
                context.fill(Path(mark), with: .color(!look.enabled ? style.rail : edited && colors.isEmpty ? style.accent : style.neutralMark))
            }
            if look.focused, look.enabled {
                cut.fill(cap(x, middle, grow: 3), with: .color(.black))
                context.stroke(cap(x, middle, grow: 2.5), with: .color(style.accent), lineWidth: 1.5)
            }
            let fill = !look.enabled ? style.disabled : look.pressed || look.hovering ? .white : edited || bright ? style.handle : style.handleRest
            context.fill(cap(x, middle, grow: look.pressed ? 0.5 : 0), with: .color(fill))
            // A lit centre marks a small edit, which this wide handle would otherwise cover.
            if edited, look.enabled, style.cap == .grain {
                context.fill(Path(ellipseIn: CGRect(x: x - 2, y: middle - 2, width: 4, height: 4)), with: .color(style.accent))
            }
        }
    }

    private func cap(_ x: Double, _ y: Double, grow: Double) -> Path {
        switch Style.current.cap {
        case .grain:
            return Path(ellipseIn: CGRect(x: x - 5, y: y - 5, width: 10, height: 10).insetBy(dx: -grow, dy: -grow))
        case .fader:
            return Path(roundedRect: CGRect(x: x - 2.5, y: y - 6, width: 5, height: 12).insetBy(dx: -grow, dy: -grow),
                        cornerRadius: 2 + grow / 2)
        case .pointer:
            // A flat version of the marker photographers already know.
            var path = Path()
            path.addLines([CGPoint(x: x, y: y - 6 - grow * 1.3), CGPoint(x: x + 4.5 + grow, y: y - 1 - grow * 0.3),
                           CGPoint(x: x + 4.5 + grow, y: y + 5 + grow), CGPoint(x: x - 4.5 - grow, y: y + 5 + grow),
                           CGPoint(x: x - 4.5 - grow, y: y - 1 - grow * 0.3)])
            path.closeSubpath()
            return path
        }
    }
}
