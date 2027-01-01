import SwiftUI

struct Wordmark: View {
    var height: CGFloat = 12
    private static let lettering = Bundle.main.url(forResource: "wordmark", withExtension: "svg").flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        if let lettering = Self.lettering {
            Image(nsImage: lettering).renderingMode(.template).resizable()
                .frame(width: height * 3916 / 682, height: height)
                .accessibilityLabel("flowstate")
        }
    }
}

/// The ƒ of the app icon without its black ground. Only for places without a photo, as red says rejected or missing beside one.
struct LogoMark: View {
    let height: CGFloat
    private static let bar = Color(red: 240 / 255, green: 29 / 255, blue: 16 / 255)

    var body: some View {
        Canvas { context, _ in
            let unit = height / 624
            context.scaleBy(x: unit, y: unit)
            context.translateBy(x: -100, y: -200)
            // Half of website/mark.svg. The other half is the same, turned around the middle.
            var curve = Path()
            curve.move(to: CGPoint(x: 71.6, y: 700))
            for (first, second, end) in [((111.9, 698.7), (149.2, 696.6), (189.1, 690.3)), ((378.8, 660.7), (348.3, 582.9), (451.7, 460.9)),
                                         ((506.5, 396.3), (526.7, 330.8), (600.6, 275.5)), ((697.5, 202.9), (835.4, 197.9), (951.6, 200))] {
                curve.addCurve(to: CGPoint(x: end.0, y: end.1), control1: CGPoint(x: first.0, y: first.1), control2: CGPoint(x: second.0, y: second.1))
            }
            curve.addLine(to: CGPoint(x: 952.4, y: 324))
            curve.addPath(curve.applying(CGAffineTransform(translationX: 1024, y: 1024).rotated(by: .pi)))
            context.fill(curve, with: .foreground)
            context.fill(Path(CGRect(x: 300, y: 456, width: 424, height: 112)), with: .color(Self.bar))
        }.frame(width: height * 824 / 624, height: height).accessibilityHidden(true)
    }
}

struct About: View {
    private static let photograph = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg").flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        VStack(spacing: 0) {
            if let photograph = Self.photograph {
                Image(nsImage: photograph).resizable().scaledToFill()
                    .frame(width: 460, height: 270).clipped()
                    .accessibilityLabel("Sunrise over Howe Ridge")
            }
            HStack(spacing: 12) {
                Wordmark(height: 16)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(version).font(.figures(Style.small)).captionInk()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Howe Ridge").font(.system(size: Style.body, weight: .medium))
                    Text("Jacob W. Frank, National Park Service").font(.system(size: Style.small)).captionInk()
                }
            }.padding(.horizontal, 16).frame(height: 60)
        }.modifier(PanelSurface(kind: .floating)).foregroundStyle(Color.ink)
    }
}
