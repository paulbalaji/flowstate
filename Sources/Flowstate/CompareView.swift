import Grain
import SwiftUI

struct CompareView: View {
    let lib: Library
    let session: Compare

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { area in
                let count = session.state.count
                let columns = count == 3 || count > 4 ? 3 : 2
                let rows = (count + columns - 1) / columns
                let width = floor(area.size.width / CGFloat(columns))
                let height = floor(area.size.height / CGFloat(rows))
                // Keep each frame attached to its photo, even when it changes
                // places or moves in from just outside the comparison.
                ZStack(alignment: .topLeading) {
                    ForEach(session.upcoming, id: \.index) { pane in
                        let slot = (0..<count).first { session.pane($0).index == pane.index }
                        let i = slot ?? count
                        let photo = lib.photos[session.slots[pane.index]]
                        VStack(spacing: 0) {
                            FrameView(engine: lib.viewer, photo: photo, edge: 2048,
                                      originalRevision: lib.revision(for: photo))
                                .frame(width: max(0, width - 12), height: max(0, height - 36))
                                .contentShape(Rectangle())
                                .onTapGesture { if let slot { session.focus(slot, in: lib) } }
                            caption(photo, slot: i).frame(width: max(0, width - 12), height: 24)
                        }
                        .frame(width: width, height: height)
                        .overlay {
                            if i == session.state.active {
                                Rectangle().strokeBorder(Color.active, lineWidth: 1).allowsHitTesting(false)
                            }
                        }
                        .position(x: (CGFloat(i % columns) + 0.5) * width,
                                  y: (CGFloat(i / columns) + 0.5) * height)
                        .opacity(slot == nil ? 0 : 1)
                        .allowsHitTesting(slot != nil)
                        .accessibilityHidden(slot == nil)
                    }
                }
                .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
                .clipped()
            }
            .padding(6)
            toolbar
        }
        .background(Color.well)
    }

    private func caption(_ photo: Photo, slot: Int) -> some View {
        let active = session.state.active == slot
        return Button {
            if slot < session.state.count { session.focus(slot, in: lib) }
        } label: {
            HStack(spacing: 7) {
                if slot == 0 || session.state.count == 2 {
                    Text(slot == 0 ? "Select" : "Candidate").font(.system(size: Style.body, weight: .medium))
                }
                Text(photo.name).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle)
                if photo.virtualCopy != nil { Text("Virtual copy") }
                Spacer(minLength: 0)
                if photo.rating > 0 { Text(String(repeating: "★", count: min(5, photo.rating))).font(.figures(Style.small)) }
                FlagMark(flag: photo.flag, size: 12)
            }
            .font(.system(size: Style.small)).padding(.horizontal, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(active ? Color.active : .restInk)
            .background(active ? Color.mount : .panel)
        }
        .buttonStyle(BareButtonStyle()).accessibilityAddTraits(active ? .isSelected : [])
        .help("Mark this photo (↑ or ↓)")
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Button { lib.send(.grid) } label: { Glyph(.grid) }.help("Grid (G)").accessibilityLabel("Grid")
            Text("Compare").fontWeight(.medium).foregroundStyle(Color.active)
            Spacer()
            Button { session.step(-1, in: lib) } label: { Image(systemName: "chevron.left") }
                .help("Previous candidate (←)").accessibilityLabel("Previous candidate")
            Button("Swap") { session.swap(in: lib) }
                .buttonStyle(ToolButtonStyle(word: true, width: 48)).help("Swap Select and Candidate (Return)")
            Button { session.step(1, in: lib) } label: { Image(systemName: "chevron.right") }
                .help("Next candidate (→)").accessibilityLabel("Next candidate")
            Spacer()
        }
        .buttonStyle(ToolButtonStyle()).font(.system(size: Style.body))
        .padding(.horizontal, 8).frame(height: 32).background(Color.panel)
    }
}
