import Grain
import SwiftUI

struct EmptyContactSheet: View {
    let lib: Library
    let width: CGFloat
    let strip: CGFloat

    var body: some View {
        GeometryReader { area in
            let style = lib.workspace.grid_style
            let grid = WorkspaceLayout.Grid(width: self.width, preferred: lib.thumbnail,
                                            height: max(1, area.size.height - strip), style: style)
            let caption: CGFloat = style == 0 ? 0 : style == 1 ? 23 : 42
            let width = grid.cell + grid.gap, height = grid.height + caption + grid.gap
            let slots = grid.columns * Int(ceil(area.size.height / height))
            // The invitation occupies the first few slots, even at the smallest thumbnail size.
            let span = min(grid.columns, max(2, Int(ceil(220 / width))))
            let rows = Int(ceil(108 / height))
            ZStack(alignment: .topLeading) {
                ForEach(0..<slots, id: \.self) { i in
                    let row = i / grid.columns, column = i % grid.columns
                    if row >= rows || column >= span {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.control.frame(height: max(1, grid.height - 5))
                            if style != 0 {
                                Text(String(i + 1)).font(.figures(Style.caption))
                                    .foregroundStyle(Color.quietInk).frame(height: 23)
                            }
                        }
                        .padding(.horizontal, 6).padding(.top, 5).frame(width: grid.cell)
                        .opacity(max(0.2, 1 - 0.8 * Double(i) / Double(slots)))
                        .offset(x: CGFloat(column) * width, y: CGFloat(row) * height)
                        .accessibilityHidden(true)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("No photos yet").font(.system(size: Style.title, weight: .medium)).foregroundStyle(Color.ink)
                    Text("Add a folder, or copy from a card.").font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
                    Button("Import photos…") { lib.sheet = .ingest }
                        .buttonStyle(StudioButtonStyle(primary: true)).disabled(lib.job != nil).padding(.top, 6)
                }.padding(10).frame(width: CGFloat(span) * width, alignment: .leading)
            }.padding(grid.inset)
        }.background(Color.panel).clipped()
    }
}
