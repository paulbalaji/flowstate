import Grain
import SwiftUI

struct FolderPanel: View {
    let lib: Library

    var body: some View {
        let rows = lib.folderRows
        let shown = Set(rows.map(\.id))
        // A tracked folder without photos in the list above still needs a row to be found by.
        let extra = lib.trackedFolders.filter { !shown.contains(PathKey($0.path)) }
        // Deep trees get narrower steps, so no level looks like the one above it and names keep their room.
        let step = min(12, 60 / CGFloat(max(1, rows.map(\.depth).max() ?? 0)))
        SidebarGroup("Folders", empty: rows.isEmpty && extra.isEmpty) {
            if lib.scanningFolders {
                HStack(spacing: 0) {
                    Text("Looking for new photos…").lineLimit(1)
                    Spacer(minLength: 6)
                    Button("Stop", action: lib.stopFolderScan).buttonStyle(HeadingButtonStyle(shown: true, symbol: false))
                        .accessibilityLabel("Stop looking for new photos")
                }.font(.system(size: Style.body)).foregroundStyle(Color.quietInk).padding(.leading, Style.indent).frame(height: Style.row)
            }
            LazyVStack(spacing: 0) {
                ForEach(rows, id: \.id) { row in
                    folder(row.path, name: row.name, count: row.count, open: row.hasChildren ? row.expanded : nil, inset: CGFloat(row.depth) * step)
                }
                ForEach(extra, id: \.self) { url in
                    folder(url.path, name: url.lastPathComponent, count: lib.photoCount(in: url.path), open: nil, inset: 0)
                }
            }
        } actions: { shown in
            HeadingMenu(title: "Track or show folders", shown: shown) { close in
                Button("Track Folder…") { close(); lib.chooseTrackedFolder() }.disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                if !lib.trackedFolders.isEmpty {
                    Button("Look for New Photos") { close(); lib.scanFolders() }.disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                }
                Button { close(); lib.includeSubfolders.toggle() } label: {
                    HStack {
                        Text("Show Photos in Subfolders")
                        Spacer()
                        if lib.includeSubfolders { Image(systemName: "checkmark").font(.system(size: 10, weight: .medium)) }
                    }
                }.accessibilityAddTraits(lib.includeSubfolders ? .isSelected : [])
            }
        }
    }

    private func folder(_ path: String, name: String, count: Int, open: Bool?, inset: CGFloat) -> some View {
        let tracked = lib.trackedFolder(at: path)
        let offline = tracked.map(lib.offlineFolders.contains) == true
        return SidebarRow(title: name, folder: true, count: count, note: offline ? "Offline" : "", open: open, toggle: { lib.toggleFolder(path) },
                          inset: inset, selected: lib.selectedFolder?.utf8.elementsEqual(path.utf8) == true) { lib.scope = .folder(path) }
            .help(path + (tracked == nil ? "" : offline ? "\nTracked, but the folder can’t be reached" : "\nTracked for new photos"))
            .contextMenu {
                if let tracked {
                    Button("Locate Folder…") { lib.locateFolder(tracked) }.disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                    Button("Look for New Photos", action: lib.scanFolders).disabled(!lib.canUpdateOriginals || lib.scanningFolders)
                    Button("Stop Tracking") { lib.stopTracking(tracked) }.disabled(!lib.canUpdateOriginals)
                }
            }
    }
}

extension Library {
    func chooseTrackedFolder() {
        guard canUpdateOriginals, !scanningFolders else { return }
        let panel = NSOpenPanel()
        panel.title = "Track Folder"
        panel.prompt = "Track"
        panel.message = "Choose a local folder. Review new photos and possible moves before updating the catalogue."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url { trackFolder(url) }
    }
}
