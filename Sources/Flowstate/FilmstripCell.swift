import Grain
import SwiftUI

extension OriginalIssue {
    var badgeTitle: String {
        switch self {
        case .unfinished: "Import unfinished"
        case .offline: "Offline"
        case .changed: "Changed"
        case .unreadable: "Unreadable"
        }
    }

    var badgeSymbol: String {
        switch self {
        case .unfinished: "clock.fill"
        case .offline: "questionmark.square.fill"
        case .changed: "exclamationmark.triangle.fill"
        case .unreadable: "exclamationmark.octagon.fill"
        }
    }

    var badgeHelp: String {
        switch self {
        case .unfinished: "Your edits are saved. Reconnect the drive to finish adding this photo."
        case .offline: "The original is missing. Check the drive or folder."
        case .changed: "The file at this path differs from the imported original."
        case .unreadable: "Check file permissions and drive access."
        }
    }
}

extension Photo {
    func frameDescription(issue: OriginalIssue?, export: ExportMark?) -> String {
        let mark = flag == .pick ? "Picked" : flag == .reject ? "Rejected" : ""
        let crop = edits.framing != nil ? "Imported crop" : edits.crop != .original ? "Cropped" : ""
        return [name, issue?.badgeTitle ?? "", export?.title ?? "", virtualCopy == nil ? "" : "Virtual copy", copyName ?? "", mark,
                rating > 0 ? "\(min(5, rating)) of 5 stars" : "", crop, developed ? "Developed" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Whether Develop changed anything besides the crop, which has its own mark.
    var developed: Bool {
        let edit = edits
        if edit.exposure != 0 || edit.contrast != 1 || edit.saturation != 1 ||
            (edit.vibrance ?? 0) != 0 { return true }
        if isRaw ? edit.white != nil : edit.warmth != 0 || (edit.tint ?? 0) != 0 { return true }
        if let basic = edit.basic, basic != BasicEdits() { return true }
        if let curves = edit.curves, curves != CurveEdits() { return true }
        if let finish = edit.finishing, finish != FinishingEdits() { return true }
        guard let colour = edit.colour else { return false }
        return colour.shadowTint != 0 || colour.mixer.values.contains { $0 != ColourControl() } ||
            colour.grayMixer?.values.contains { $0 != 0 } == true ||
            colour.primaries.values.contains { $0 != ColourControl() } ||
            colour.grading.values.contains { $0.saturation != 0 || $0.luminance != 0 }
    }
}

enum ExportMark {
    case waiting
    /// Failed, or cancelled before its turn.
    case unfinished

    var symbol: String { self == .waiting ? "square.and.arrow.up" : "square.and.arrow.up.trianglebadge.exclamationmark" }
    var title: String { self == .waiting ? "Waiting for export" : "Not exported" }
}

struct FilmstripCell: View {
    /// The space around the frame, which the mount of the current photo fills.
    static func inset(_ side: CGFloat) -> CGFloat { max(3, (side * 0.06).rounded()) }
    let engine: Imaging
    let photo: Photo
    let issue: OriginalIssue?
    let number: Int
    let current: Bool
    let selected: Bool
    let side: CGFloat
    let originalRevision: Int
    var export: ExportMark?
    @ViewState private var hovering = false

    private var photoOpacity: Double {
        if export == .waiting { return 0.32 }
        if current || hovering { return 1 }
        return photo.flag == .reject ? 0.4 : 1
    }

    var body: some View {
        // The margin under each frame carries its number, flag, rating and edits, as on a contact sheet.
        // Nothing but a problem with the original sits on the photo.
        let margin = min(18, max(12, (side * 0.21).rounded()))
        let text = (margin * 0.6).rounded()
        let inset = Self.inset(side)
        let rating = min(5, max(0, photo.rating))
        let imported = photo.edits.framing != nil
        let cropped = imported || photo.edits.crop != .original
        let adjusted = photo.developed
        let details = photo.frameDescription(issue: issue, export: export)

        VStack(spacing: 0) {
            FrameView(engine: engine, photo: photo, edge: 640, originalRevision: originalRevision, photoOpacity: photoOpacity)
                .labelStyle(.iconOnly)
                .overlay(alignment: .bottomLeading) {
                    if photo.virtualCopy != nil {
                        // A turned corner, as Lightroom users know it.
                        Path { fold in
                            fold.addLines([.zero, CGPoint(x: 10, y: 10), CGPoint(x: 0, y: 10)])
                            fold.closeSubpath()
                        }.fill(Color.active).frame(width: 10, height: 10)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let issue {
                        Image(systemName: issue.badgeSymbol).font(.system(size: text)).foregroundStyle(Color.warning).photoPlate(2)
                    }
                }
                // A rejected photo is dim too, so waiting says so in the middle. What got no file keeps a mark.
                .overlay(alignment: export == .unfinished ? .topLeading : .center) {
                    if let export {
                        Image(systemName: export.symbol).font(.system(size: text)).photoPlate(3)
                            .foregroundStyle(export == .unfinished ? Color.warning : .ink)
                    }
                }
                .padding(.horizontal, inset).padding(.top, inset)
                .frame(width: side, height: side - margin).clipped()
            // Flag, rating and edits say more than the number, so in a tiny frame that goes first.
            ViewThatFits(in: .horizontal) {
                caption(text, number: true, rating: rating, cropped: cropped, adjusted: adjusted)
                caption(text, number: true, rating: rating, cropped: cropped, adjusted: adjusted, gap: 2)
                caption(text, number: false, rating: rating, cropped: cropped, adjusted: adjusted)
                caption(text, number: false, rating: rating, cropped: false, adjusted: false)
            }
            .padding(.horizontal, inset).frame(width: side, height: margin)
        }
        .foregroundStyle(current || selected ? Color.active : .restInk)
        .background(current ? Color.mount : selected ? .selected : .clear)
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Frame \(number), \(details)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(current || selected ? .isSelected : [])
        .help(issue.map { details + "\n" + $0.badgeHelp } ?? details)
    }

    private func caption(_ size: CGFloat, number shown: Bool, rating: Int, cropped: Bool, adjusted: Bool, gap: CGFloat = 4) -> some View {
        HStack(spacing: gap) {
            // The number only finds the frame. The rating is a judgement, so it reads first.
            if shown { Text(verbatim: String(number)).font(.figures(size)).foregroundStyle(current ? Color.active : selected ? .ink : .quietInk) }
            if photo.flag != .none { FlagMark(flag: photo.flag, size: size - 1, mounted: current || selected) }
            Spacer(minLength: gap - 1)
            if cropped { Glyph(.crop, size: size) }
            if adjusted { Glyph(.adjust, size: size) }
            if rating > 0 {
                HStack(spacing: 1) {
                    Text(verbatim: String(rating)).font(.figures(size))
                    Text("★").font(.system(size: size - 2))
                }
            }
        }.font(.system(size: size)).lineLimit(1)
    }
}

/// Picks and rejects differ in shape first. Red only repeats it.
struct FlagMark: View {
    let flag: Flag
    var size: CGFloat = 12
    var mounted = false

    var body: some View {
        if flag == .reject { Glyph(.reject, size: size, label: "Rejected").foregroundStyle(mounted ? Color.mountedDanger : .danger) }
        else if flag == .pick { Glyph(.pick, size: size, label: "Picked") }
    }
}
