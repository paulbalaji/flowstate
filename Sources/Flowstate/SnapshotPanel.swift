import Grain
import SwiftUI

struct SnapshotPanel: View {
    let lib: Library

    var body: some View {
        let snapshots = lib.active?.snapshots ?? []
        SidebarGroup("Snapshots", empty: snapshots.isEmpty) {
            ForEach(snapshots) { snapshot in
                HStack {
                    Button { lib.applySnapshot(snapshot) } label: {
                        Text(snapshot.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, Style.indent)
                    }.buttonStyle(SidebarRowStyle()).disabled(lib.originalOffline).help("Apply \(snapshot.name)")
                    Menu {
                        Button("Rename…") { lib.beginSnapshot(snapshot) }
                        Button("Delete", role: .destructive) { lib.deleteSnapshot(snapshot) }
                    } label: {
                        Image(systemName: "ellipsis").accessibilityLabel("Rename or delete snapshot \(snapshot.name)")
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }.disabled(!lib.canVersion)
            }
        } actions: { _ in
            Button { lib.beginSnapshot() } label: { Image(systemName: "plus") }
                .buttonStyle(HeadingButtonStyle(shown: true)).accessibilityLabel("New snapshot").help("New Snapshot (⌘N)").disabled(!lib.canVersion)
        }
    }
}
