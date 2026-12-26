import Grain
import SwiftUI

struct FolderPanel: View {
    @Bindable var lib: Library
    @ViewState private var open = true

    var body: some View {
        let rows = lib.folderRows
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if rows.isEmpty {
                    SectionTitle("Folders")
                } else {
                    Button { open.toggle() } label: {
                        HStack(spacing: 0) {
                            SectionTitle("Folders")
                            Spacer(minLength: 0)
                        }.frame(height: 23).contentShape(Rectangle())
                    }
                    .accessibilityLabel(open ? "Collapse folders" : "Expand folders")
                }
                Spacer(minLength: 0)
                Button(action: lib.chooseTrackedFolder) {
                    HStack(spacing: 3) {
                        if rows.isEmpty { Text("Track…") }
                        Image(systemName: "plus")
                    }
                }.buttonStyle(ToolButtonStyle(width: rows.isEmpty ? nil : 22, height: 20))
                .help("Track a folder for new photos and possible moves").accessibilityLabel("Track a folder")
                .disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                if !rows.isEmpty {
                    Button { open.toggle() } label: { DisclosureMark(open: open).frame(height: 23).contentShape(Rectangle()) }
                        .accessibilityHidden(true)
                }
            }
            if open && !rows.isEmpty {
                Toggle("Include subfolders", isOn: $lib.includeSubfolders)
                    .toggleStyle(StudioToggleStyle()).frame(height: 22)
                    .help("Include photos from nested folders in folder counts and selections")
                LazyVStack(spacing: 0) {
                    ForEach(rows, id: \.id) { folder($0) }
                }
            }
        }.buttonStyle(BareButtonStyle()).font(.system(size: 12))
    }

    private func arrow(_ expanded: Bool) -> some View {
        Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .bold)).foregroundStyle(Color.quietInk)
            .frame(width: 14, height: 23).contentShape(Rectangle())
    }

    private func folder(_ row: FolderRow) -> some View {
        let selected = lib.scope == .folder(row.path)
        let disclosure = (row.expanded ? "Collapse " : "Expand ") + row.path
        return HStack(spacing: 0) {
            if row.hasChildren {
                Button { lib.toggleFolder(row.path) } label: { arrow(row.expanded) }
                    .help(disclosure).accessibilityLabel(disclosure)
            } else {
                Color.clear.frame(width: 14, height: 1)
            }
            Button { lib.scope = .folder(row.path) } label: {
                HStack(spacing: 5) {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(String(row.count)).monospacedDigit().fixedSize()
                        .foregroundStyle(selected ? Color.ink : .quietInk)
                }.frame(height: 23).contentShape(Rectangle())
            }
            .help(row.path)
            .accessibilityLabel(row.path).accessibilityValue(photoCountLabel(row.count))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        // Preserve space for filenames and counts in the narrowest sidebar.
        .padding(.leading, CGFloat(min(row.depth, 5)) * 10).padding(.horizontal, 6)
        .foregroundStyle(selected ? Color.active : .restInk)
        .chip(selected ? .selected : .clear).padding(.horizontal, -6)
    }
}
