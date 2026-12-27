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

struct About: View {
    var body: some View {
        VStack(spacing: 0) {
            Image("howe-ridge").resizable().scaledToFill()
                .frame(width: 460, height: 270).clipped()
                .accessibilityLabel("Sunrise over Howe Ridge")
            HStack(spacing: 12) {
                Wordmark(height: 16)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(version).font(.figures(Style.small)).foregroundStyle(Color.quietInk)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Howe Ridge").font(.system(size: Style.body, weight: .medium))
                    Text("Jacob W. Frank, National Park Service").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
            }.padding(.horizontal, 16).frame(height: 60)
        }.background(Color.panel).foregroundStyle(Color.ink)
    }
}
