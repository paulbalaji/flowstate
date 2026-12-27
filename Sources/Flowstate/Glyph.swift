import SwiftUI

/// Symbols the system set lacks or draws for another purpose. All share a
/// 14 by 12 box and one stroke, so a row of them sits level.
struct Glyph: View {
    enum Name { case grid, photo, compare, compareStacked, fullView, secondWindow, leftPanel, rightPanel, pick, reject, adjust, crop, mask, heal }
    let name: Name
    /// Width in points. Height and stroke follow.
    var size: CGFloat = 16
    /// Read aloud by VoiceOver. Leave it out where the button or cell around the symbol says it.
    var label: String?

    init(_ name: Name, size: CGFloat = 16, label: String? = nil) {
        self.name = name
        self.size = size
        self.label = label
    }

    var body: some View {
        Canvas { context, bounds in
            let unit = bounds.width / 14
            context.scaleBy(x: unit, y: unit)
            let line = StrokeStyle(lineWidth: size < 13 ? 1.5 : 1.1, lineJoin: .miter)
            let ink = GraphicsContext.Shading.foreground
            func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> Path {
                Path(CGRect(x: x, y: y, width: width, height: height))
            }
            func stroke(_ points: [CGPoint]) {
                var path = Path()
                path.addLines(points)
                context.stroke(path, with: ink, style: line)
            }
            let frame = box(1, 1.5, 12, 9)
            switch name {
            case .grid:
                // Frames of three by two, like the photos they stand for.
                for x in [1.0, 7.6] { for y in [1.5, 6.6] { context.fill(box(x, y, 5.4, 3.9), with: ink) } }
            case .photo: context.stroke(frame, with: ink, style: line)
            case .compare:
                // Two prints side by side, before and after.
                context.stroke(box(1, 1.5, 4.9, 9), with: ink, style: line)
                context.fill(box(7.6, 1, 5.9, 10), with: ink)
            case .compareStacked:
                context.stroke(box(2.5, 0.6, 9, 4.6), with: ink, style: line)
                context.fill(box(2, 6.6, 10, 5.4), with: ink)
            case .fullView:
                let inset = 3.2
                for (x, y, dx, dy) in [(1.0, 1.5, 1.0, 1.0), (13, 1.5, -1, 1), (1, 10.5, 1, -1), (13, 10.5, -1, -1)] {
                    stroke([CGPoint(x: x + dx * inset, y: y), CGPoint(x: x, y: y), CGPoint(x: x, y: y + dy * inset)])
                }
            case .secondWindow:
                stroke([CGPoint(x: 3.5, y: 8), CGPoint(x: 1, y: 8), CGPoint(x: 1, y: 1.5), CGPoint(x: 9.5, y: 1.5), CGPoint(x: 9.5, y: 3)])
                context.fill(box(5, 4.5, 8.5, 6.5), with: ink)
            case .leftPanel, .rightPanel:
                context.stroke(frame, with: ink, style: line)
                context.fill(box(name == .leftPanel ? 1 : 9.5, 1.5, 3.5, 9), with: ink)
            case .pick:
                stroke([CGPoint(x: 3, y: 0.5), CGPoint(x: 3, y: 11.5)])
                var flag = Path()
                flag.addLines([CGPoint(x: 3, y: 1), CGPoint(x: 12, y: 1), CGPoint(x: 9.6, y: 4), CGPoint(x: 12, y: 7), CGPoint(x: 3, y: 7)])
                flag.closeSubpath()
                context.fill(flag, with: ink)
            case .reject:
                let cross = StrokeStyle(lineWidth: 2.2)
                for (from, to) in [(CGPoint(x: 3, y: 2), CGPoint(x: 11, y: 10)), (CGPoint(x: 11, y: 2), CGPoint(x: 3, y: 10))] {
                    var path = Path()
                    path.addLines([from, to])
                    context.stroke(path, with: ink, style: cross)
                }
            case .adjust:
                // Two sliders that have been moved. On a tool it means edit, under a photo it means edited.
                for (y, x) in [(3.0, 9.6), (9, 4.4)] {
                    stroke([CGPoint(x: 0.5, y: y), CGPoint(x: x - 2.4, y: y)])
                    stroke([CGPoint(x: x + 2.4, y: y), CGPoint(x: 13.5, y: y)])
                    context.fill(box(x - 1.2, y - 2.8, 2.4, 5.6), with: ink)
                }
            case .mask:
                context.stroke(Path(ellipseIn: CGRect(x: 2, y: 1, width: 10, height: 10)), with: ink,
                               style: StrokeStyle(lineWidth: line.lineWidth, dash: [2.5, 1.45]))
            case .heal:
                // A plaster on the slant, its pad filled.
                let slant = CGAffineTransform(translationX: 7, y: 6).rotated(by: -.pi / 4)
                context.stroke(Path(roundedRect: CGRect(x: -6.6, y: -2.6, width: 13.2, height: 5.2), cornerRadius: 2.6).applying(slant),
                               with: ink, style: line)
                context.fill(box(-1.9, -2.6, 3.8, 5.2).applying(slant), with: ink)
            case .crop:
                stroke([CGPoint(x: 3.5, y: 0), CGPoint(x: 3.5, y: 9), CGPoint(x: 13.5, y: 9)])
                stroke([CGPoint(x: 0.5, y: 3), CGPoint(x: 10.5, y: 3), CGPoint(x: 10.5, y: 12)])
            }
        }
        .frame(width: size, height: size * 12 / 14)
        .accessibilityElement().accessibilityAddTraits(.isImage)
        .accessibilityLabel(label ?? "").accessibilityHidden(label == nil)
    }
}
