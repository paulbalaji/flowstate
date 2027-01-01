import SwiftUI
import Grain

extension URL {
    var folderLabel: String {
        let parent = deletingLastPathComponent().lastPathComponent
        return parent.isEmpty || parent == "/" || parent == "Volumes" ? lastPathComponent : parent + " / " + lastPathComponent
    }
}

/// A single-level browser. Only an explicit choice writes the binding, even
/// when the photographer chooses the directory already on screen.
struct ImportBrowser: View {
    @Environment(\.workspaceAppearance) private var appearance
    @Binding var folder: URL
    let title: String
    // Locate also needs a way to confirm the initial directory.
    var importKeyboard: WorkspaceKeys.Focus?
    private var importing: Bool { importKeyboard != nil }
    var selected = true
    var other: (() -> Void)?
    var foundCard: ((URL) -> Void)?

    var recent = [URL]()
    var sources = Set<URL>()
    var mounted: () async -> [URL] = { await BrowserPlace.mounted() }

    private var cards: [BrowserPlace] {
        var available = volumes.filter(\.card)
        for source in sources where !available.contains(where: { $0.url.path == source.path }) {
            available.append(BrowserPlace(url: source, name: source.lastPathComponent, card: true))
        }
        return available
    }

    @ViewState private var history = [URL]()
    @ViewState private var volumes = [BrowserPlace]()
    @ViewState private var children = [BrowserPlace]()
    @ViewState private var displayed: URL?
    @ViewState private var location = ""
    @ViewState private var problem: String?
    @ViewState private var loading: Task<Void, Never>?
    @ViewState private var revision = 0
    @FocusState private var editingPath: Bool
    @ViewState private var enteringPath: WorkspaceKeys.Typing?

    private let notifications = NSWorkspace.shared.notificationCenter

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                SectionTitle(title)
                Spacer(minLength: 2)
                if let importKeyboard {
                    tool("Go to folder", "folder") { enteringPath = WorkspaceKeys.Typing(importKeyboard) }
                }
                tool("Back", "chevron.left") {
                    if let last = history.last { browse(last, .back) }
                }.disabled(history.isEmpty)
                tool("Parent folder", "arrow.up") { browse(folder.deletingLastPathComponent()) }
                    .disabled(!selected || folder.path == "/")
                tool("Refresh folders", "arrow.clockwise") { refresh() }
            }.padding(.leading, Style.edge).padding(.trailing, Style.edge - 7).frame(height: 36)
            if !importing { currentFolder }
            else if enteringPath != nil {
                pathEntry
            } else if let importKeyboard, selected, foundCard != nil {
                Button { enteringPath = WorkspaceKeys.Typing(importKeyboard) } label: {
                    Text(folder.folderLabel).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(BareButtonStyle()).padding(.horizontal, Style.edge).padding(.bottom, 8)
                .help(folder.path).accessibilityLabel("\(title) folder, \(folder.path)")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let problem { message(problem) }
                    // A late mount must not move a folder out from under the pointer.
                    let destination = importing && foundCard == nil
                    let folders = destination && !selected ? BrowserPlace.places : children
                    if destination {
                        ForEach(folders) { row($0) }
                    } else if importing, !folders.isEmpty { group("Folders", folders) }
                    if foundCard != nil {
                        ForEach(cards) { card in
                            HStack(spacing: 4) {
                                let dcim = card.url.appending(component: "DCIM", directoryHint: .isDirectory)
                                BrowserRow(title: card.name, symbol: "sdcard",
                                           selected: folder.pathComponents.starts(with: card.url.pathComponents)) {
                                    browse(dcim)
                                }.help(card.url.path)
                                tool("Eject " + card.name, "eject") { eject(card.url) }
                            }
                        }
                    }
                    let drives = volumes.filter { foundCard == nil || (!$0.card && !sources.contains($0.url)) }
                    if !drives.isEmpty { group(importing ? "Drives" : "Volumes", drives) }
                    if !destination { group("Places", BrowserPlace.places) }
                    if loading != nil { message("Reading folders…") }
                    if !importing, !folders.isEmpty { group("Folders", folders) }
                    if !recent.isEmpty {
                        group("Recent folders", recent.map { BrowserPlace(url: $0, name: $0.lastPathComponent) })
                    }
                }.padding(.horizontal, Style.edge).padding(.bottom, 6)
            }.id(displayed)

            if foundCard == nil || other != nil {
                Hairline()
                Button(other != nil ? "Choose files or folders…" : importing ? "Choose folder…" : "Choose other folder…", action: other ?? choose)
                    .buttonStyle(PanelActionStyle()).padding(.horizontal, Style.edge).frame(height: 41)
                    .help(other == nil ? "Choose or create a folder" : "Choose files or folders. Press ⇧⌘G in the chooser to type a path.")
            }
        }
        .frame(idealWidth: 220, maxHeight: .infinity).background(appearance == .dark ? Color.panel : .clear)
        .task(id: revision) {
            let roots = await mounted()
            guard !Task.isCancelled else { return }
            volumes = roots.map { BrowserPlace(url: $0, name: $0.lastPathComponent, icon: "externaldrive") }
            await withTaskGroup(of: BrowserPlace?.self) { group in
                let detect = foundCard != nil
                for url in roots { group.addTask { BrowserPlace.describe(url, detectCard: detect) } }
                for await place in group {
                    guard !Task.isCancelled else { return }
                    if let place, let index = volumes.firstIndex(where: { $0.url == place.url }) {
                        volumes[index] = place
                        if place.card { foundCard?(place.url) }
                    }
                }
            }
        }
        .onChange(of: selected ? folder : nil, initial: true) {
            guard selected else { loading?.cancel(); displayed = nil; children = []; history = []; return }
            if folder != displayed { browse(folder, .refresh) }
        }
        .onReceive(notifications.publisher(for: NSWorkspace.didMountNotification)) { _ in refresh() }
        .onReceive(notifications.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refresh() }
        .onDisappear {
            loading?.cancel()
            loading = nil
        }
    }

    private var folderName: String { title == "Folder" ? "folder" : "\(title.lowercased()) folder" }

    @ViewBuilder private var currentFolder: some View {
        Button { browse(folder) } label: {
            HStack(spacing: 6) {
                Text(folder.lastPathComponent).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("Use folder").fixedSize()
            }
        }
        .buttonStyle(SidebarRowStyle(notice: true)).padding(.horizontal, Style.edge)
        .accessibilityLabel("Select current \(folderName), \(folder.path)")
        .help(folder.path)

        pathEntry
    }

    private var pathEntry: some View {
        HStack(spacing: 2) {
            if importing {
                StudioField("Go to folder", text: $location, path: true, request: enteringPath, submit: go)
                    .accessibilityLabel("Go to \(folderName)")
            } else {
                StudioField("Go to folder", text: $location, path: true)
                    .focused($editingPath)
                    .accessibilityLabel("Go to \(folderName)")
                    .onSubmit { go() }
                    .submitScope()
            }
            tool("Open folder", "arrow.right") { go() }
        }.padding(.leading, Style.edge).padding(.trailing, Style.edge - 7).padding(.vertical, 6)
    }

    private func tool(_ name: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: Style.small, weight: .medium))
        }.buttonStyle(ToolButtonStyle(width: 22)).help(name).accessibilityLabel(name)
    }

    private func heading(_ name: String) -> some View {
        Text(name).font(.system(size: Style.body, weight: .medium)).foregroundStyle(Color.ink)
            .frame(height: Style.headerHeight).accessibilityAddTraits(.isHeader)
    }

    private func group(_ name: String, _ entries: [BrowserPlace]) -> some View {
        Group {
            heading(name)
            ForEach(entries) { row($0) }
            Color.clear.frame(height: Style.groupGap)
        }
    }

    private func row(_ place: BrowserPlace) -> some View {
        BrowserRow(title: place.name, symbol: place.icon, selected: selected && folder.standardizedFileURL == place.url.standardizedFileURL) {
            browse(place.url)
        }.help(place.url.path)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: Style.body)).foregroundStyle(appearance.caption)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, Style.indent).padding(.vertical, 4)
    }

    private func refresh() {
        revision += 1
        if selected { browse(folder, .refresh) }
    }

    private func eject(_ volume: URL) {
        Task {
            do { try await BrowserPlace.eject(volume) }
            catch { problem = error.localizedDescription }
        }
    }

    private func go() {
        guard !location.isEmpty else { return }
        let path = (location as NSString).expandingTildeInPath
        browse(URL(fileURLWithPath: path, isDirectory: true, relativeTo: folder).absoluteURL.standardized)
    }

    private enum Navigation { case select, back, refresh }

    private func browse(_ url: URL, _ navigation: Navigation = .select) {
        loading?.cancel()
        problem = nil
        if navigation == .refresh {
            location = url.path
            if url != displayed { children = [] }
        }
        editingPath = false
        loading = Task {
            defer { if !Task.isCancelled { loading = nil } }
            do {
                let entries = try await BrowserPlace.folders(in: url)
                try Task.checkCancellation()
                if navigation == .back { _ = history.popLast() }
                if navigation == .select && !folder.path.utf8.elementsEqual(url.path.utf8) { history.append(folder) }
                children = entries
                displayed = url
                // A refresh set the path before the read. Someone may be typing a new one by now.
                if navigation != .refresh { location = url.path; enteringPath = nil; folder = url }
            } catch {
                guard !Task.isCancelled else { return }
                if navigation == .refresh { children = [] }
                problem = "Can’t open \(url.lastPathComponent). Check the path or choose another folder to grant access."
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.begin { response in
            if response == .OK, let url = panel.url { browse(url) }
        }
    }
}

private struct BrowserPlace: Identifiable, Sendable {
    let url: URL
    let name: String
    /// Only cards and drives are worth telling apart.
    var icon: String?
    var card = false
    var id: URL { url }

    static let places = [
        BrowserPlace(url: .picturesDirectory, name: "Pictures"),
        BrowserPlace(url: .homeDirectory, name: "Home"),
        BrowserPlace(url: .downloadsDirectory, name: "Downloads")
    ]

    // Ask the kernel for cached mount points only. Foundation's volume
    // listing can wait for an unrelated drive before returning even one URL.
    @concurrent static func mounted() async -> [URL] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var mounts = Array(repeating: statfs(), count: Int(count) + 8)
        let bytes = Int32(mounts.count * MemoryLayout<Darwin.statfs>.stride)
        let loaded = getfsstat(&mounts, bytes, MNT_NOWAIT)
        guard loaded > 0 else { return [] }
        return mounts.prefix(Int(loaded)).compactMap { entry in
            guard entry.f_flags & UInt32(MNT_DONTBROWSE) == 0 else { return nil }
            var name = entry.f_mntonname
            let path = withUnsafeBytes(of: &name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    @concurrent static func eject(_ volume: URL) async throws {
        try NSWorkspace.shared.unmountAndEjectDevice(at: volume)
    }

    static func describe(_ url: URL, detectCard: Bool) -> BrowserPlace? {
        guard !Task.isCancelled,
              let info = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey]) else { return nil }
        let removable = info.volumeIsRemovable == true || info.volumeIsEjectable == true
        return BrowserPlace(url: url, name: info.volumeLocalizedName ?? url.lastPathComponent,
                            icon: removable ? "sdcard" : "externaldrive",
                            card: detectCard && removable && CardImport.volume(containing: url) != nil)
    }

    static func folders(in url: URL) async throws -> [BrowserPlace] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
        let items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys),
                                                                options: .skipsHiddenFiles)
        return try items.compactMap { item -> BrowserPlace? in
            try Task.checkCancellation()
            guard let info = try? item.resourceValues(forKeys: keys),
                  info.isDirectory == true, info.isPackage != true else { return nil }
            return BrowserPlace(url: item, name: item.lastPathComponent)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

private struct BrowserRow: View {
    let title: String
    let symbol: String?
    let selected: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @ViewState private var hovering = false

    var body: some View {
        let strong = contrast == .increased
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: selected ? "checkmark" : enabled ? (symbol ?? "folder") : "lock").frame(width: 16)
                Text(title).font(.fileName(Style.body)).fontWeight(selected ? .semibold : .regular)
                    .underline(hovering && enabled).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading).frame(height: 32)
            .chip(!enabled ? .well : selected ? .selected : hovering ? .control : .clear)
            .overlay {
                if focused || strong {
                    RoundedRectangle(cornerRadius: Style.radius)
                        .strokeBorder(.white, style: StrokeStyle(lineWidth: focused ? 2 : 1, dash: focused && strong ? [4, 3] : []))
                        .padding(focused ? -2 : 0)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(BareButtonStyle()).focused($focused).focusEffectDisabled()
        .onHover { hovering = $0 }
        .accessibilityLabel(title).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
