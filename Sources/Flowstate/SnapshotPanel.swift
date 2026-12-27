import Grain
import SwiftUI

struct SnapshotPanel: View {
    let lib: Library
    @ViewState private var expanded = true

    var body: some View {
        Divider().padding(.vertical, 6)
        HStack {
            Button { expanded.toggle() } label: {
                HStack {
                    DisclosureMark(open: expanded)
                    SectionTitle("Snapshots")
                    Spacer()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { expanded = true; lib.beginSnapshot() } label: { Image(systemName: "plus") }
                .buttonStyle(.plain).help("New Snapshot (⌘N)").disabled(!lib.canVersion)
        }
        if expanded {
            ForEach(lib.active?.snapshots ?? []) { snapshot in
                HStack {
                    Button { lib.applySnapshot(snapshot) } label: {
                        Text(snapshot.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Apply \(snapshot.name)")
                    Menu {
                        Button("Rename…") { lib.beginSnapshot(snapshot) }
                        Button("Delete", role: .destructive) { lib.deleteSnapshot(snapshot) }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }.disabled(!lib.canVersion).padding(.leading, 12)
            }
        }
    }
}
