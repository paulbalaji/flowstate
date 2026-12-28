import Grain
import SwiftUI

/// Everything drawn on a photo in the filmstrip, Grid, Compare and Try has one corner of its own:
///   top left       flag
///   top right      a warning about the original or the preview
///   bottom left    stack count or virtual copy, never both
///   bottom right   what a preset will do in Try
///   middle         export
/// Stars are never on the photo. `Stars` draws them below it.
@MainActor struct PhotoMarks {
    static let smallCount: CGFloat = 10

    let frame: CGSize
    /// Width of a symbol, and the plate around it.
    let symbol: CGFloat, inset: CGFloat
    /// Grid has room for words.
    var words: Bool { inset > 2 }
    var height: CGFloat { symbol + 2 * inset }
    let places: WorkspaceLayout.Marks

    /// `below` is the height of what can be at the bottom left. In Compare at 100% the photo fills its frame.
    init(_ photo: Photo, frame: CGSize, symbol: CGFloat, inset: CGFloat, below: CGFloat, fills: Bool = false) {
        (self.frame, self.symbol, self.inset) = (frame, symbol, inset)
        let height = symbol + 2 * inset, square = CGSize(width: height, height: height)
        // Room is kept for the flag even without one, so that P moves nothing.
        places = WorkspaceLayout.Marks(frame: frame, photo: fills ? frame : photo.shownSize, flag: square, warning: height, below: below,
                                       small: photo.virtualCopy == nil ? Self.smallCount : below, centre: square)
    }

    static func grid(_ photo: Photo, frame: CGSize) -> PhotoMarks { PhotoMarks(photo, frame: frame, symbol: 12, inset: 4, below: 24) }

    func flag(_ flag: Flag) -> some View {
        ZStack {
            if flag != .none {
                FlagMark(flag: flag, size: symbol).frame(width: symbol, height: symbol).foregroundStyle(Color.active).photoPlate(inset)
            }
        }
        .padding(.leading, places.flag.x).padding(.top, places.flag.y)
        .frame(width: frame.width, height: frame.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    func export(_ mark: ExportMark) -> some View {
        // A plate the other way round, so what got no file can't pass for a photo that still waits. That one is dim too.
        let failed = mark == .unfinished
        return Image(systemName: mark.symbol).resizable().scaledToFit().frame(width: symbol, height: symbol).photoPlate(inset, fill: failed ? .warning : nil)
            .foregroundStyle(failed ? Color.well : .ink)
            .padding(.top, places.centreTop)
            .frame(width: frame.width, height: frame.height, alignment: .top)
    }
}

/// The one warning at the top right. A problem with the original comes before one with its preview, and the tooltip has both.
struct WarningMark: View {
    let marks: PhotoMarks
    let symbol: String
    var title = ""
    let help: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if marks.words, !title.isEmpty {
                HStack(spacing: 5) { icon; Text(title).font(.system(size: Style.small, weight: .medium)) }.fixedSize()
                    .frame(height: marks.symbol).photoPlate(marks.inset)
            }
            icon.photoPlate(marks.inset)
        }
        .foregroundStyle(Color.warning).help(help)
        .frame(width: marks.places.warningRoom, alignment: .trailing)
        .padding(.trailing, marks.places.warningRight).padding(.top, marks.places.flag.y)
        .frame(width: marks.frame.width, height: marks.frame.height, alignment: .topTrailing)
    }

    private var icon: some View {
        Image(systemName: symbol).resizable().scaledToFit().frame(width: marks.symbol, height: marks.symbol)
    }
}

/// One star for each given, below the photo. Nothing without a rating.
struct Stars: View {
    let count: Int
    var size: CGFloat = 10

    /// The largest stars of which five fit, so that every photo in a row has the same ones.
    static func size(fitting width: CGFloat, upTo largest: CGFloat) -> CGFloat { min(largest, ((width + 1) / 5 - 1).rounded(.down)) }

    var body: some View {
        let count = min(5, max(0, count))
        if count > 0 {
            Canvas { context, _ in
                for i in 0..<count {
                    let centre = CGPoint(x: size / 2 + CGFloat(i) * (size + 1), y: size * 0.53)
                    var star = Path()
                    star.addLines((0..<10).map { corner in
                        let angle = Double(corner) * .pi / 5 - .pi / 2, reach = (corner % 2 == 0 ? 0.53 : 0.235) * size
                        return CGPoint(x: centre.x + cos(angle) * reach, y: centre.y + sin(angle) * reach)
                    })
                    star.closeSubpath()
                    context.fill(star, with: .foreground)
                }
            }
            .frame(width: CGFloat(count) * (size + 1) - 1, height: size)
            .accessibilityElement().accessibilityLabel("\(count) of 5 stars")
        }
    }
}

/// Picks and rejects differ in shape first. Red only repeats it.
struct FlagMark: View {
    let flag: Flag
    var size: CGFloat = 12

    var body: some View {
        if flag == .reject { Glyph(.reject, size: size, label: "Rejected").foregroundStyle(Color.danger) }
        else if flag == .pick { Glyph(.pick, size: size, label: "Picked") }
    }
}
