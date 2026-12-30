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
        case .unfinished: "Reconnect the drive to finish adding this photo."
        case .offline: "The original is missing. Check the drive or folder."
        case .changed: "The file at this path differs from the imported original."
        case .unreadable: "Check file permissions and drive access."
        }
    }
}

extension Photo {
    func frameDescription(issue: OriginalIssue?, export: ExportMark?, trying: Bool = false) -> String {
        let mark = flag == .pick ? "Picked" : flag == .reject ? "Rejected" : ""
        return [name, issue?.badgeTitle ?? "", export?.title ?? "", virtualCopy == nil ? "" : "Virtual copy", copyName ?? "", mark,
                rating > 0 ? "\(min(5, rating)) of 5 stars" : "", edits.cropped ? "Cropped" : "", developed && !trying ? "Developed" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Whether Develop changed anything besides the crop, which has its own mark.
    var developed: Bool {
        let edit = edits
        if edit.glow != nil || edit.repairs != nil { return true }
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
    /// The space below the frame, for the stars.
    static func margin(_ side: CGFloat) -> CGFloat { min(18, max(14, (side * 0.21).rounded())) }
    static func marks(_ photo: Photo, side: CGFloat, surface: Color = .well) -> PhotoMarks {
        let frame = CGSize(width: side - 2 * inset(side), height: side - margin(side) - inset(side))
        return PhotoMarks(photo, frame: frame, symbol: (margin(side) * 0.6).rounded(), inset: 2, below: photo.virtualCopy == nil ? 16 : 10, surface: surface)
    }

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
        return photo.flag == .reject ? PhotoMarks.rejected : 1
    }

    @Environment(\.workspaceAppearance) private var appearance

    var body: some View {
        let inset = Self.inset(side), surface: Color = current ? .mount : selected ? .selected : .well
        let marks = Self.marks(photo, side: side, surface: surface)
        let details = "Frame \(number) · " + photo.frameDescription(issue: issue, export: export)

        VStack(spacing: 0) {
            FrameView(engine: engine, photo: photo, edge: 640, originalRevision: originalRevision, photoOpacity: photoOpacity,
                      marks: marks, issue: issue)
                .labelStyle(.iconOnly)
                .frame(width: marks.frame.width, height: marks.frame.height)
                .overlay(alignment: .bottomLeading) {
                    if photo.virtualCopy != nil {
                        // A turned corner, as Lightroom users know it.
                        Path { fold in
                            fold.addLines([.zero, CGPoint(x: 10, y: 10), CGPoint(x: 0, y: 10)])
                            fold.closeSubpath()
                        }.fill(Color.active).frame(width: 10, height: 10).padding(.bottom, marks.places.lift)
                    }
                }
                .overlay { if let export { marks.export(export) } }
                .padding(.top, inset)
            caption(width: marks.frame.width, size: marks.symbol)
                .frame(width: marks.frame.width, height: Self.margin(side))
        }
        .frame(width: side)
        .foregroundStyle(current || selected ? Color.active : .restInk)
        .background(current || selected ? surface : .clear,
                    in: RoundedRectangle(cornerRadius: current ? appearance.mountRadius : appearance == .dark ? 0 : appearance.thumbnailRadius + inset))
        .overlay { if current { PhotoRim(photo: photo.id, width: 1.5) } }
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(details)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(current || selected ? .isSelected : [])
        .help(issue.map { details + "\n" + $0.badgeHelp } ?? details)
    }

    /// Stars from the left edge, and at the right a quiet mark for an edited photo. The smallest frames only fit five stars.
    private func caption(width: CGFloat, size: CGFloat) -> some View {
        let edited = width - size - 4, both = Stars.size(fitting: edited, upTo: size) >= 8
        return HStack(spacing: 0) {
            Stars(count: photo.rating, size: Stars.size(fitting: both ? edited : width, upTo: size))
            Spacer(minLength: 0)
            if both, photo.developed { Glyph(.adjust, size: size).foregroundStyle(current ? Color.ink : appearance.caption) }
        }
    }
}
