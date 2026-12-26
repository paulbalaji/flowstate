import Grain
import SwiftUI

extension OriginalIssue {
    var badgeTitle: String {
        switch self {
        case .offline: "Offline"
        case .changed: "Changed"
        case .unreadable: "Unreadable"
        }
    }

    var badgeSymbol: String {
        switch self {
        case .offline: "questionmark.square.fill"
        case .changed: "exclamationmark.triangle.fill"
        case .unreadable: "exclamationmark.octagon.fill"
        }
    }

    var badgeHelp: String {
        switch self {
        case .offline: "The original is missing. Check the drive or folder."
        case .changed: "The file at this path differs from the imported original."
        case .unreadable: "Check file permissions and drive access."
        }
    }
}

struct FilmstripCell: View {
    let engine: Imaging
    let photo: Photo
    let issue: OriginalIssue?
    let number: Int
    let current: Bool
    let selected: Bool
    let side: CGFloat
    let originalRevision: Int

    private var developed: Bool {
        let edit = photo.edits
        if edit.exposure != 0 || edit.contrast != 1 || edit.saturation != 1 || edit.warmth != 0 ||
            (edit.tint ?? 0) != 0 || (edit.vibrance ?? 0) != 0 || (!edit.lens && photo.correctable) { return true }
        if let basic = edit.basic, basic != BasicEdits() { return true }
        if let curves = edit.curves, curves != CurveEdits() { return true }
        if let finish = edit.finishing, finish != FinishingEdits() { return true }
        guard let colour = edit.colour else { return false }
        return colour.shadowTint != 0 || colour.mixer.values.contains { $0 != ColourControl() } ||
            colour.grayMixer?.values.contains { $0 != 0 } == true ||
            colour.primaries.values.contains { $0 != ColourControl() } ||
            colour.grading.values.contains { $0.saturation != 0 || $0.luminance != 0 }
    }

    var body: some View {
        let style = Style.current
        // The silver set keeps the slide mount of a light table. The others stay dark.
        let mount = style.cap == .pointer
        let tile = mount ? Color(white: (current ? 172 : selected ? 104 : 58) / 255) : current || selected ? style.selected
            : style.sections == .open ? style.window : style.sheet
        let text = mount && current ? Color(white: 0.08) : current || selected ? style.ink : style.quiet
        let badge = min(15, max(10, (side * 0.185).rounded()))
        let rating = min(5, max(0, photo.rating))
        let imported = photo.edits.framing != nil
        let cropped = imported || photo.edits.crop != .original
        let adjusted = developed
        let flag = photo.flag == .pick ? "Picked" : photo.flag == .reject ? "Rejected" : ""
        let crop = imported ? "Imported crop" : cropped ? "Cropped" : ""
        let details = [photo.name, issue?.badgeTitle ?? "", photo.virtualCopy == nil ? "" : "Virtual copy", flag,
                       rating > 0 ? "\(rating) of 5 stars" : "", crop, adjusted ? "Developed" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")

        ZStack {
            tile
            FrameView(engine: engine, photo: photo, edge: 640, originalRevision: originalRevision)
                .labelStyle(.iconOnly)
                // Keeps the edge of a dark photograph distinct from its mount.
                .overlay { Rectangle().strokeBorder(.black.opacity(0.6), lineWidth: 0.5) }
                .overlay(alignment: .bottomLeading) {
                    if photo.virtualCopy != nil {
                        Path { fold in
                            fold.addLines([.zero, CGPoint(x: badge, y: badge), CGPoint(x: 0, y: badge)])
                            fold.closeSubpath()
                        }
                        .fill(Color.ink)
                        .frame(width: badge, height: badge).background(.black.opacity(0.86))
                    }
                }
                .padding(.horizontal, (side * 0.075).rounded())
                .padding(.vertical, badge - 1)
                .clipped()
        }
        .frame(width: side, height: side)
        .overlay(alignment: .top) {
            HStack(alignment: .top, spacing: 0) {
                // Badges matter more than the number when a tiny frame can't hold both.
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: String(number)).font(.system(size: (0.7 * badge).rounded(), weight: .semibold))
                        .monospacedDigit().foregroundStyle(text)
                        .lineLimit(1).padding(.horizontal, 2)
                        .background(tile).padding(1)
                    Color.clear.frame(width: 0, height: 0)
                }.layoutPriority(1)
                Spacer(minLength: 0)
                if let issue {
                    Image(systemName: issue.badgeSymbol).font(.system(size: (0.8 * badge).rounded()))
                        .foregroundStyle(Color.warning).frame(width: badge + 2, height: badge + 2)
                        .background(mount ? .black.opacity(0.86) : .clear).padding(1)
                }
                if photo.flag != .none {
                    Image(systemName: photo.flag == .pick ? "flag.fill" : "flag.slash.fill")
                        .font(.system(size: (0.7 * badge).rounded(), weight: .semibold))
                        .foregroundStyle(mount && current ? Color(white: 0.08) : photo.flag == .reject ? .danger : .ink)
                        .frame(width: badge + 2, height: badge + 2).padding(1)
                }
            }
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 1) {
                if rating > 0 {
                    ViewThatFits(in: .horizontal) {
                        Text(String(repeating: "★", count: rating)).padding(.horizontal, 2).background(tile)
                        Text("\(rating)★").padding(.horizontal, 2).background(tile)
                    }
                    .font(.system(size: (0.56 * badge).rounded(), weight: .medium))
                    .foregroundStyle(mount && current ? Color(white: 0.08) : current || selected ? Color.ink : .quietInk)
                    .lineLimit(1).layoutPriority(1)
                }
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    if cropped { mark("crop", size: badge) }
                    if adjusted { mark("plusminus", size: badge) }
                }.offset(x: -3, y: -badge + 6)
            }.padding(2)
        }
        .clipShape(RoundedRectangle(cornerRadius: style.cellRadius))
        .overlay {
            if !mount, current || selected {
                RoundedRectangle(cornerRadius: style.cellRadius).strokeBorder(current ? style.accent : style.label, lineWidth: current ? 2 : 1)
            }
        }
        .padding(.horizontal, style.sections == .sheets ? 1 : 0)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Frame \(number), \(details)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(current || selected ? .isSelected : [])
        .help(issue.map { details + "\n" + $0.badgeHelp } ?? details)
    }

    private func mark(_ symbol: String, size: CGFloat) -> some View {
        Canvas { context, bounds in
            let ink = Color.ink
            let inner = CGRect(origin: .zero, size: bounds).insetBy(dx: 1, dy: 1)
            if symbol == "crop" {
                context.stroke(Path(inner.insetBy(dx: 1, dy: 1)), with: .color(ink),
                               style: StrokeStyle(lineWidth: 1, dash: [2, 1]))
            } else {
                var half = Path()
                half.addLines([CGPoint(x: inner.maxX, y: inner.minY), CGPoint(x: inner.maxX, y: inner.maxY),
                               CGPoint(x: inner.minX, y: inner.maxY)])
                half.closeSubpath()
                context.fill(half, with: .color(ink))
                let length = (inner.width * 0.4).rounded()
                let start = inner.minX + 1
                context.fill(Path(CGRect(x: start, y: start + length / 2 - 0.5, width: length, height: 1)), with: .color(ink))
                context.fill(Path(CGRect(x: start + length / 2 - 0.5, y: start, width: 1, height: length)), with: .color(ink))
                context.fill(Path(CGRect(x: inner.maxX - length - 1, y: inner.maxY - 3, width: length, height: 1)), with: .color(.black))
            }
        }
        .frame(width: size, height: size).background(.black.opacity(0.86))
    }
}
