import SwiftUI

/// A single-level browser. Only an explicit choice writes the binding, even
/// when the photographer chooses the directory already on screen.
struct ImportBrowser: View {
    @Binding var folder: URL
    let title: String

    @ViewState private var history = [URL]()
    @ViewState private var volumes = [BrowserPlace]()
    @ViewState private var children = [BrowserPlace]()
    @ViewState private var displayed: URL?
    @ViewState private var location = ""
    @ViewState private var problem: String?
    @ViewState private var loading: Task<Void, Never>?
    @ViewState private var revision = 0
    @FocusState private var editingPath: Bool

    private let notifications = NSWorkspace.shared.notificationCenter

    init(folder: Binding<URL>, title: String) {
        _folder = folder
        self.title = title
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                SectionTitle(title)
                Spacer(minLength: 2)
                tool("Back", "chevron.left") {
                    if let last = history.last { browse(last, .back) }
                }.disabled(history.isEmpty)
                tool("Parent folder", "arrow.up") { browse(folder.deletingLastPathComponent()) }
                    .disabled(folder.path == "/")
                tool("Refresh folders", "arrow.clockwise") { refresh() }
            }.padding(.leading, Style.edge).padding(.trailing, Style.edge - 7).frame(height: 36)
            Button { browse(folder) } label: {
                HStack(spacing: 6) {
                    Text(folder.lastPathComponent).font(.fileName(Style.body)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text("Use").foregroundStyle(Color.restInk)
                }
            }
            .buttonStyle(SidebarRowStyle(selected: true)).padding(.horizontal, Style.edge)
            .accessibilityLabel("Select current \(title.lowercased()) folder, \(folder.path)")
            .help(folder.path)

            HStack(spacing: 2) {
                StudioField("Go to folder", text: $location, path: true)
                    .focused($editingPath)
                    .accessibilityLabel("Go to \(title.lowercased()) folder")
                    .onSubmit { go() }
                    .submitScope()
                tool("Go to folder", "arrow.right") { go() }
            }.padding(.leading, Style.edge).padding(.trailing, Style.edge - 7).padding(.vertical, 6)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let problem { message(problem) }
                    group("Places", BrowserPlace.places)
                    if !volumes.isEmpty { group("Volumes", volumes) }
                    heading("Folders")
                    if loading != nil {
                        message("Reading folders…")
                    } else if children.isEmpty && problem == nil {
                        message("No folders in here")
                    }
                    ForEach(children) { row($0) }
                }.padding(.horizontal, Style.edge).padding(.bottom, 6)
            }.id(displayed)

            Hairline()
            Button("Choose other folder…") { choose() }
                .buttonStyle(PanelActionStyle()).padding(.horizontal, Style.edge).frame(height: 41)
                .help("Use the macOS folder chooser to grant access or create a folder.")
        }
        .frame(idealWidth: 220, maxHeight: .infinity).background(Color.panel)
        .task(id: revision) {
            let roots = await BrowserPlace.mounted()
            guard !Task.isCancelled else { return }
            volumes = roots.map { BrowserPlace(url: $0, name: $0.lastPathComponent, icon: "externaldrive") }
            await withTaskGroup(of: BrowserPlace?.self) { group in
                for url in roots { group.addTask { BrowserPlace.describe(url) } }
                for await place in group {
                    guard !Task.isCancelled else { return }
                    if let place, let index = volumes.firstIndex(where: { $0.url == place.url }) {
                        volumes[index] = place
                    }
                }
            }
        }
        .onChange(of: folder, initial: true) {
            if folder != displayed { browse(folder, .refresh) }
        }
        .onReceive(notifications.publisher(for: NSWorkspace.didMountNotification)) { _ in refresh() }
        .onReceive(notifications.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refresh() }
        .onDisappear {
            loading?.cancel()
            loading = nil
        }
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
        SidebarRow(title: place.name, folder: true, symbol: place.icon) { browse(place.url) }.help(place.url.path)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, Style.indent).padding(.vertical, 4)
    }

    private func refresh() {
        revision += 1
        browse(folder, .refresh)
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
            children = []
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
                location = url.path
                displayed = url
                if navigation != .refresh { folder = url }
            } catch {
                guard !Task.isCancelled else { return }
                problem = "Can’t open \(url.lastPathComponent). Check the path or use Choose other folder to grant access."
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

    static func describe(_ url: URL) -> BrowserPlace? {
        guard !Task.isCancelled,
              let info = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey]) else { return nil }
        let removable = info.volumeIsRemovable == true || info.volumeIsEjectable == true
        return BrowserPlace(url: url, name: info.volumeLocalizedName ?? url.lastPathComponent,
                            icon: removable ? "sdcard" : "externaldrive")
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
