import Grain
import GrainZig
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
    /// A rejected photo that is neither current nor under the pointer. Its mark stays as it is.
    static let rejected = 0.4

    let frame: CGSize
    /// Width of a symbol, and the plate around it.
    let symbol: CGFloat, inset: CGFloat
    /// Grid has room for words.
    var words: Bool { inset > 2 }
    var height: CGFloat { symbol + 2 * inset }
    let places: WorkspaceLayout.Marks
    /// Size of the photo with its crop and turns.
    private let photo: CGSize
    /// What is behind the photo, for a flag beside a narrow or a dimmed one.
    let surface: Color

    /// `below` is the height of what can be at the bottom left. In Compare at 100% the photo fills its frame.
    init(_ photo: Photo, frame: CGSize, symbol: CGFloat, inset: CGFloat, below: CGFloat, surface: Color, fills: Bool = false) {
        (self.frame, self.symbol, self.inset, self.surface) = (frame, symbol, inset, surface)
        self.photo = photo.shownSize
        let height = symbol + 2 * inset, square = CGSize(width: height, height: height)
        // Room is kept for the flag even without one, so that P moves nothing.
        places = WorkspaceLayout.Marks(frame: frame, photo: fills ? frame : photo.shownSize, flag: square, warning: height, below: below,
                                       small: photo.virtualCopy == nil ? Self.smallCount : below, centre: square)
    }

    static func grid(_ photo: Photo, frame: CGSize, surface: Color) -> PhotoMarks { PhotoMarks(photo, frame: frame, symbol: 12, inset: 4, below: 24, surface: surface) }

    /// Where the flag is, in fractions of the photo as it lies in the frame, or of the whole photo if only `part` is shown.
    fileprivate func flagArea(in part: CGRect?) -> CGRect {
        let scale = min(frame.width / max(1, photo.width), frame.height / max(1, photo.height))
        let shown = part ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let size = part == nil ? CGSize(width: photo.width * scale, height: photo.height * scale) : frame
        guard size.width > 0, size.height > 0 else { return .zero }
        let left = (frame.width - size.width) / 2, top = (frame.height - size.height) / 2
        let x = places.flag.x + inset - left, y = places.flag.y + inset + symbol / 14 - top
        let across = shown.width / size.width, down = shown.height / size.height
        return CGRect(x: shown.minX + x * across, y: shown.minY + y * down, width: symbol * across, height: symbol * 12 / 14 * down)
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

/// The flag lies on the photo itself, light on a dark corner and dark on a light one.
struct PhotoFlag: View {
    let photo: Photo.ID
    let flag: Flag
    let marks: PhotoMarks
    /// Nil until there is a picture. The flag then stays as it was.
    let tones: PhotoTones?
    var opacity = 1.0
    /// Whether being rejected dims the photo here.
    var dims = false
    /// The part of the photo in the frame at 100%, in fractions of it.
    var part: CGRect?
    /// There is no picture and none will come.
    var missing = false
    @ViewState private var last: Shown?

    private struct Shown: Equatable {
        let photo: Photo.ID, look: PhotoTones.Look
    }

    private static let inks: sg_flag_inks = {
        func luminance(_ colour: Color) -> Double {
            let light = colour.resolve(in: EnvironmentValues())
            return 0.2126 * Double(light.linearRed) + 0.7152 * Double(light.linearGreen) + 0.0722 * Double(light.linearBlue)
        }
        return sg_flag_inks(light: luminance(.flagLight), dark: luminance(.flagDark), red: luminance(.danger))
    }()

    var body: some View {
        if flag != .none {
            // Cells are used again for other photos.
            let before = last?.photo == photo ? last?.look : nil
            let look = tones == nil && !missing && before != nil ? before! : PhotoTones.look(
                on: tones, flag: marks.flagArea(in: part), whole: part == nil, opacity: opacity,
                other: flag != .reject || !dims ? opacity : opacity == 1 ? PhotoMarks.rejected : 1, surface: Double(marks.surface.resolve(in: EnvironmentValues()).red),
                inks: Self.inks, rejected: flag == .reject, last: before)
            FlagMark(flag: flag, size: marks.symbol, outline: !look.outlined ? nil : look.ink == .dark ? .flagLight : .flagDark)
                .foregroundStyle(look.ink == .red ? Color.danger : look.ink == .dark ? .flagDark : .flagLight)
                .frame(width: marks.symbol, height: marks.symbol).padding(marks.inset)
                .padding(.leading, marks.places.flag.x).padding(.top, marks.places.flag.y)
                .frame(width: marks.frame.width, height: marks.frame.height, alignment: .topLeading)
                .allowsHitTesting(false)
                // The empty frame must not bias the first choice of ink when the preview arrives.
                .onChange(of: tones == nil ? nil : Shown(photo: photo, look: look), initial: true) {
                    if let shown = $1 { last = shown }
                }
        }
    }
}

/// The one warning at the top right. A problem with the original comes before one with its preview, and the tooltip has both.
struct WarningMark: View {
    let marks: PhotoMarks
    let symbol: String
    var title = ""
    let help: String
    var colour = Color.warning

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if marks.words, !title.isEmpty {
                HStack(spacing: 5) { icon; Text(title).font(.system(size: Style.small, weight: .medium)) }.fixedSize()
                    .frame(height: marks.symbol).photoPlate(marks.inset)
            }
            icon.photoPlate(marks.inset)
        }
        .foregroundStyle(colour).help(help)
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
                    let left = CGFloat(i) * (size + 1), centre = CGPoint(x: left + size / 2, y: size * 0.53)
                    var star = Path()
                    star.addLines((0..<10).map { (corner: Int) -> CGPoint in
                        let angle: CGFloat = CGFloat(corner) * .pi / 5 - .pi / 2
                        let reach: CGFloat = size * (corner % 2 == 0 ? 0.53 : 0.235)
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
    var outline: Color?

    var body: some View {
        if flag != .none {
            Glyph(flag == .reject ? .reject : .pick, size: size, label: flag == .reject ? "Rejected" : "Picked", outline: outline)
        }
    }
}
