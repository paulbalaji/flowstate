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
                    Text(version).font(.figures(Style.small)).foregroundStyle(Color.quietInk)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Howe Ridge").font(.system(size: Style.body, weight: .medium))
                    Text("Jacob W. Frank, National Park Service").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                }
            }.padding(.horizontal, 16).frame(height: 60)
        }.modifier(PanelSurface(kind: .floating)).foregroundStyle(Color.ink)
    }
}
